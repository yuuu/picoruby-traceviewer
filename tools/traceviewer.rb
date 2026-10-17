# traceviewer -- turn a PicoRuby TraceViewer file (trace.bin) into
# something a person can look at.
#
#   ruby traceviewer.rb [-f html|perfetto] [-o OUTPUT] [--show-tracer] TRACE...
#
# TRACE is one or more trace files in recording order, e.g.
# "trace.bin.old trace.bin" after a rotation. The default output is a
# single self-contained HTML file (no network access needed) named after
# the last TRACE with ".html"; "-f perfetto" writes Chrome Trace Event
# JSON for https://ui.perfetto.dev or chrome://tracing ("-o -" writes to
# stdout).
#
# Runs on CRuby and on the host picoruby (mruby VM, mruby-io): it uses
# no gems, no regexps and no String#unpack.

module TraceViewerTool
  MAGIC = "PRTV"

  REC_CREATE     = 0x01
  REC_SWITCH_IN  = 0x02
  REC_SWITCH_OUT = 0x03
  REC_STATE      = 0x04
  REC_FREE       = 0x05
  REC_NAME       = 0x10
  REC_SYNC       = 0x11
  REC_DROP       = 0x12
  REC_MARK       = 0x13

  MARK_START = 1
  MARK_STOP  = 2
  MARK_FLUSH = 3

  ST_DORMANT   = 0x00
  ST_READY     = 0x02
  ST_RUNNING   = 0x03
  ST_WAITING   = 0x04
  ST_SUSPENDED = 0x08

  RS_SLEEP = 0x01
  RS_MUTEX = 0x02
  RS_JOIN  = 0x04
  RS_QUEUE = 0x08

  ID_OVERFLOW = 0xFFFF
  # Every flush runs in a new short-lived task; they never overlap, so
  # they share one lane under this id.
  ID_TRACER = 0x10000
  WRAP = 0x100000000

  class FormatError < StandardError; end

  # ---- binary helpers ----

  def self.u16(s, o)
    s.getbyte(o) | (s.getbyte(o + 1) << 8)
  end

  def self.u32(s, o)
    s.getbyte(o) | (s.getbyte(o + 1) << 8) | (s.getbyte(o + 2) << 16) | (s.getbyte(o + 3) << 24)
  end

  def self.u64(s, o)
    u32(s, o) | (u32(s, o + 4) << 32)
  end

  def self.read_file(path)
    data = nil
    File.open(path, "rb") { |f| data = f.read }
    data || ""
  end

  # ---- decoding ----

  # Returns [header, records]; each record is
  # [abs_time_us, task_id, type, arg, extra] where extra is the name
  # (NAME) or the lost-event count (DROP).
  def self.decode(path, data)
    raise FormatError, "#{path}: too short" if data.bytesize < 32
    raise FormatError, "#{path}: not a TraceViewer file" unless data.byteslice(0, 4) == MAGIC
    header = {
      path: path,
      version: u16(data, 4),
      header_size: u16(data, 6),
      record_size: u16(data, 8),
      tick_unit_ms: u16(data, 10),
      timer_hz: u32(data, 12),
      start_us: u64(data, 16),
      timeslice_ticks: u16(data, 24),
      flags: u16(data, 26),
      ring_size: u32(data, 28)
    }
    raise FormatError, "#{path}: unsupported version #{header[:version]}" if header[:version] != 1
    raise FormatError, "#{path}: unexpected record size" if header[:record_size] != 8
    records = []
    cur = header[:start_us]
    pos = header[:header_size]
    size = data.bytesize
    while pos + 8 <= size
      lo = u32(data, pos)
      id = u16(data, pos + 4)
      type = data.getbyte(pos + 6)
      arg = data.getbyte(pos + 7)
      pos += 8
      extra = nil
      if type == REC_NAME
        len = arg & 0x3F
        slots = (len + 7) / 8
        break if size < pos + slots * 8 # truncated tail
        extra = data.byteslice(pos, len)
        pos += slots * 8
        records << [cur, id, type, arg, extra]
        next
      elsif type == REC_DROP
        break if size < pos + 8
        extra = u32(data, pos)
        pos += 8
      end
      if type == REC_SYNC
        cur = lo | (id << 32)
      else
        t = (cur - (cur % WRAP)) + lo
        if t - cur > WRAP / 2
          t -= WRAP
        elsif cur - t > WRAP / 2
          t += WRAP
        end
        cur = t
      end
      records << [cur, id, type, arg, extra]
    end
    [header, records]
  end

  # ---- model ----

  def self.status_name(status, reason)
    case status
    when ST_DORMANT then "finished"
    when ST_READY then "ready"
    when ST_RUNNING then "running"
    when ST_SUSPENDED then "suspended"
    when ST_WAITING
      case reason
      when RS_SLEEP then "waiting (sleep)"
      when RS_JOIN then "waiting (join)"
      when RS_QUEUE then "waiting (queue)"
      when RS_MUTEX then "waiting (mutex)"
      else "waiting"
      end
    else "status 0x#{status.to_s(16)}"
    end
  end

  # Why a run slice ended, from the status it switched out with
  def self.out_name(status, reason)
    status == ST_READY ? "preempted / passed" : status_name(status, reason)
  end

  def self.new_task(id)
    {
      id: id, name: nil, tracer: false, priority: nil,
      cpu: 0, slices: 0, max_slice: 0,
      preempted: 0, sleeps: 0, queue_waits: 0, joins: 0, suspends: 0,
      created: nil, ended: nil, freed: nil, first: nil, last: nil
    }
  end

  def self.build(inputs)
    tasks = {}
    order = []
    slices = []   # [id, start, end, status, reason]
    spans = []    # [id, start, end, status, reason]  (not running)
    marks = []    # [time, kind, id, arg]
    running = {}  # id => start
    state = {}    # id => [status, reason, since]
    headers = []
    dropped = 0
    flushes = 0
    t_min = nil
    t_max = nil
    count = 0
    alias_of = {}

    i = 0
    while i < inputs.size
      header, records = inputs[i]
      headers << header
      j = 0
      while j < records.size
        t, id, type, arg, extra = records[j]
        j += 1
        count += 1
        if type == REC_NAME
          if (arg & 0x80) != 0
            alias_of[id] = ID_TRACER
            id = ID_TRACER
            extra = "TraceViewer (flusher)"
          end
          task = tasks[id]
          unless task
            task = new_task(id)
            tasks[id] = task
            order << id
          end
          task[:name] = extra
          task[:tracer] = id == ID_TRACER
          next
        end
        id = alias_of[id] || id
        next if type == REC_SYNC
        t_min = t if t_min.nil? || t < t_min
        t_max = t if t_max.nil? || t_max < t

        if type == REC_MARK
          flushes += 1 if arg == MARK_FLUSH
          marks << [t, arg == MARK_FLUSH ? "flush" : (arg == MARK_START ? "start" : "stop"), 0, 0]
          next
        end
        if type == REC_DROP
          dropped += extra
          marks << [t, "drop", 0, extra]
          next
        end

        task = tasks[id]
        unless task
          task = new_task(id)
          tasks[id] = task
          order << id
        end
        task[:first] = t if task[:first].nil?
        task[:last] = t
        status = arg & 0x0F
        reason = arg >> 4

        case type
        when REC_CREATE
          task[:priority] = arg
          task[:created] = t
          marks << [t, "create", id, arg]
          close_state(spans, state, id, t)
          state[id] = [ST_READY, 0, t]
        when REC_SWITCH_IN
          task[:priority] = arg
          # A switch-out lost to a drop: end whatever still runs here
          k = 0
          ids = running.keys
          while k < ids.size
            other = ids[k]
            slices << [other, running[other], t, ST_READY, 0]
            running.delete(other)
            k += 1
          end
          close_state(spans, state, id, t)
          running[id] = t
        when REC_SWITCH_OUT
          start = running[id]
          if start
            dur = t - start
            slices << [id, start, t, status, reason]
            task[:cpu] += dur
            task[:slices] += 1
            task[:max_slice] = dur if task[:max_slice] < dur
            running.delete(id)
          end
          count_out(task, status, reason)
          if status == ST_DORMANT
            task[:ended] = t
            marks << [t, "end", id, 0]
          else
            state[id] = [status, reason, t]
          end
        when REC_STATE
          next if running[id] # the switch-out will tell
          close_state(spans, state, id, t)
          if status == ST_DORMANT
            task[:ended] = t
            marks << [t, "end", id, 0]
          else
            state[id] = [status, reason, t]
            marks << [t, "state", id, arg]
          end
        when REC_FREE
          close_state(spans, state, id, t)
          task[:freed] = t
        end
      end
      i += 1
    end

    t_min ||= 0
    t_max ||= t_min
    ids = running.keys
    k = 0
    while k < ids.size
      slices << [ids[k], running[ids[k]], t_max, ST_RUNNING, 0]
      k += 1
    end
    ids = state.keys
    k = 0
    while k < ids.size
      close_state(spans, state, ids[k], t_max)
      k += 1
    end

    {
      headers: headers, tasks: tasks, order: order.sort, slices: slices,
      spans: spans, marks: marks, t_min: t_min, t_max: t_max,
      dropped: dropped, flushes: flushes, records: count
    }
  end

  def self.close_state(spans, state, id, t)
    st = state[id]
    return unless st
    spans << [id, st[2], t, st[0], st[1]] if st[2] < t
    state.delete(id)
  end

  def self.count_out(task, status, reason)
    case status
    when ST_READY then task[:preempted] += 1
    when ST_SUSPENDED then task[:suspends] += 1
    when ST_WAITING
      if reason == RS_SLEEP
        task[:sleeps] += 1
      elsif reason == RS_QUEUE
        task[:queue_waits] += 1
      elsif reason == RS_JOIN
        task[:joins] += 1
      end
    end
  end

  def self.task_label(task)
    name = task[:name]
    return "(untracked tasks)" if task[:id] == ID_OVERFLOW
    return "task ##{task[:id]}" if name.nil? || name.empty?
    name
  end

  # ---- text helpers ----

  def self.json_str(s)
    out = "\""
    i = 0
    n = s.bytesize
    while i < n
      b = s.getbyte(i)
      if b == 0x22
        out << "\\\""
      elsif b == 0x5C
        out << "\\\\"
      elsif b < 0x20 || b == 0x3C || b == 0x3E || b == 0x26
        h = b.to_s(16)
        h = "0" + h if h.size < 2
        out << "\\u00" << h
      else
        out << s.byteslice(i, 1)
      end
      i += 1
    end
    out << "\""
  end

  def self.html_esc(s)
    out = ""
    i = 0
    n = s.bytesize
    while i < n
      c = s.byteslice(i, 1)
      if c == "&"
        out << "&amp;"
      elsif c == "<"
        out << "&lt;"
      elsif c == ">"
        out << "&gt;"
      elsif c == "\""
        out << "&quot;"
      else
        out << c
      end
      i += 1
    end
    out
  end

  def self.pad3(n)
    s = n.to_s
    s = "0" + s while s.size < 3
    s
  end

  # Microseconds as a short human duration
  def self.dur(us)
    if us < 1000
      "#{us} µs"
    elsif us < 1_000_000
      "#{us / 1000}.#{pad3(us % 1000)} ms"
    else
      ms = us / 1000
      "#{ms / 1000}.#{pad3(ms % 1000)} s"
    end
  end

  def self.percent(part, whole)
    return "-" if whole <= 0
    pm = (part * 1000 + whole / 2) / whole
    "#{pm / 10}.#{pm % 10}%"
  end

  # ---- HTML ----

  def self.to_html(model, opts)
    t0 = model[:t_min]
    span = model[:t_max] - t0
    tasks = model[:tasks]
    order = model[:order]
    lane_of = {}
    js = "{\"span\":#{span},\"tasks\":["
    i = 0
    while i < order.size
      task = tasks[order[i]]
      lane_of[order[i]] = i
      js << "," if 0 < i
      js << "{\"id\":#{task[:id]},\"name\":#{json_str(task_label(task))},\"tracer\":#{task[:tracer]},\"prio\":#{task[:priority] || -1}}"
      i += 1
    end
    js << "],\"slices\":["
    list = model[:slices]
    i = 0
    while i < list.size
      s = list[i]
      js << "," if 0 < i
      js << "[#{lane_of[s[0]]},#{s[1] - t0},#{s[2] - t0},#{s[3]},#{s[4]}]"
      i += 1
    end
    js << "],\"spans\":["
    list = model[:spans]
    i = 0
    while i < list.size
      s = list[i]
      js << "," if 0 < i
      js << "[#{lane_of[s[0]]},#{s[1] - t0},#{s[2] - t0},#{s[3]},#{s[4]}]"
      i += 1
    end
    js << "],\"marks\":["
    list = model[:marks]
    i = 0
    while i < list.size
      m = list[i]
      js << "," if 0 < i
      lane = m[2] == 0 ? -1 : lane_of[m[2]]
      js << "[#{m[0] - t0},#{json_str(m[1])},#{lane},#{m[3]}]"
      i += 1
    end
    js << "],\"showTracer\":#{opts[:show_tracer] ? true : false}}"

    # Summary
    headers = model[:headers]
    h0 = headers[0]
    files = []
    i = 0
    while i < headers.size
      files << html_esc(headers[i][:path])
      i += 1
    end
    total_cpu = 0
    rows = ""
    i = 0
    while i < order.size
      task = tasks[order[i]]
      total_cpu += task[:cpu]
      avg = task[:slices] > 0 ? task[:cpu] / task[:slices] : 0
      life = if task[:ended]
               "finished"
             elsif task[:freed]
               "freed"
             else
               "alive"
             end
      rows << "<tr#{task[:tracer] ? ' class="tracer"' : ''}>" \
              "<td>#{html_esc(task_label(task))}#{task[:tracer] ? ' <span class="tag">tracer</span>' : ''}</td>" \
              "<td class=\"n\">#{task[:id] == ID_TRACER ? '-' : task[:id]}</td>" \
              "<td class=\"n\">#{task[:priority] || '-'}</td>" \
              "<td class=\"n\">#{dur(task[:cpu])}</td>" \
              "<td class=\"n\">#{percent(task[:cpu], span)}</td>" \
              "<td class=\"n\">#{task[:slices]}</td>" \
              "<td class=\"n\">#{dur(avg)}</td>" \
              "<td class=\"n\">#{dur(task[:max_slice])}</td>" \
              "<td class=\"n\">#{task[:preempted]}</td>" \
              "<td class=\"n\">#{task[:sleeps]}</td>" \
              "<td class=\"n\">#{task[:queue_waits]}</td>" \
              "<td class=\"n\">#{task[:joins]}</td>" \
              "<td class=\"n\">#{task[:suspends]}</td>" \
              "<td>#{life}</td></tr>\n"
      i += 1
    end
    idle = span - total_cpu
    idle = 0 if idle < 0
    facts = [
      ["Span", dur(span)],
      ["Tasks", order.size.to_s],
      ["Switches", model[:slices].size.to_s],
      ["Busy", "#{dur(total_cpu)} (#{percent(total_cpu, span)})"],
      ["Idle / scheduler", "#{dur(idle)} (#{percent(idle, span)})"],
      ["Dropped events", model[:dropped].to_s],
      ["Flushes", model[:flushes].to_s],
      ["Tick", "#{h0[:tick_unit_ms]} ms × #{h0[:timeslice_ticks]} per timeslice"],
      ["Ring buffer", "#{h0[:ring_size]} bytes"],
      ["Records", model[:records].to_s]
    ]
    facts_html = ""
    i = 0
    while i < facts.size
      warn = facts[i][0] == "Dropped events" && model[:dropped] > 0
      facts_html << "<div class=\"fact#{warn ? ' warn' : ''}\"><dt>#{facts[i][0]}</dt><dd>#{warn ? '<span aria-hidden="true">⚠ </span>' : ''}#{facts[i][1]}</dd></div>"
      i += 1
    end

    html = template
    html = splice(html, "__TITLE__", html_esc("Trace: " + files.join(", ")))
    html = splice(html, "__FILES__", files.join(", "))
    html = splice(html, "__FACTS__", facts_html)
    html = splice(html, "__ROWS__", rows)
    html = splice(html, "__DATA__", js)
    html
  end

  def self.splice(str, marker, value)
    i = str.index(marker)
    return str unless i
    str[0, i] + value + str[(i + marker.size)..-1]
  end

  # ---- Perfetto / Chrome Trace Event JSON ----

  def self.to_perfetto(model)
    t0 = model[:t_min]
    tasks = model[:tasks]
    order = model[:order]
    out = "{\"displayTimeUnit\":\"ms\",\"traceEvents\":[\n"
    out << "{\"ph\":\"M\",\"pid\":1,\"tid\":0,\"name\":\"process_name\",\"args\":{\"name\":\"PicoRuby tasks\"}}"
    out << ",\n{\"ph\":\"M\",\"pid\":2,\"tid\":0,\"name\":\"process_name\",\"args\":{\"name\":\"PicoRuby task states\"}}"
    i = 0
    while i < order.size
      task = tasks[order[i]]
      name = json_str(task_label(task))
      out << ",\n{\"ph\":\"M\",\"pid\":1,\"tid\":#{task[:id]},\"name\":\"thread_name\",\"args\":{\"name\":#{name}}}"
      out << ",\n{\"ph\":\"M\",\"pid\":1,\"tid\":#{task[:id]},\"name\":\"thread_sort_index\",\"args\":{\"sort_index\":#{task[:id]}}}"
      out << ",\n{\"ph\":\"M\",\"pid\":2,\"tid\":#{task[:id]},\"name\":\"thread_name\",\"args\":{\"name\":#{name}}}"
      i += 1
    end
    list = model[:slices]
    i = 0
    while i < list.size
      s = list[i]
      task = tasks[s[0]]
      out << ",\n{\"ph\":\"X\",\"pid\":1,\"tid\":#{s[0]},\"ts\":#{s[1] - t0},\"dur\":#{s[2] - s[1]}," \
             "\"name\":#{json_str(task_label(task))},\"cat\":\"run\",\"args\":{\"ended\":#{json_str(out_name(s[3], s[4]))}}}"
      i += 1
    end
    list = model[:spans]
    i = 0
    while i < list.size
      s = list[i]
      out << ",\n{\"ph\":\"X\",\"pid\":2,\"tid\":#{s[0]},\"ts\":#{s[1] - t0},\"dur\":#{s[2] - s[1]}," \
             "\"name\":#{json_str(status_name(s[3], s[4]))},\"cat\":\"state\"}"
      i += 1
    end
    list = model[:marks]
    i = 0
    while i < list.size
      m = list[i]
      kind = m[1]
      if kind == "flush" || kind == "drop" || kind == "start" || kind == "stop"
        args = kind == "drop" ? ",\"args\":{\"lost\":#{m[3]}}" : ""
        out << ",\n{\"ph\":\"i\",\"s\":\"g\",\"pid\":1,\"tid\":0,\"ts\":#{m[0] - t0},\"name\":\"#{kind}\"#{args}}"
      else
        out << ",\n{\"ph\":\"i\",\"s\":\"t\",\"pid\":1,\"tid\":#{m[2]},\"ts\":#{m[0] - t0},\"name\":\"#{kind}\"}"
      end
      i += 1
    end
    out << "\n]}\n"
  end

  # ---- CLI ----

  def self.usage
    "usage: traceviewer.rb [-f html|perfetto] [-o OUTPUT] [--show-tracer] TRACE..."
  end

  def self.main(argv)
    format = "html"
    output = nil
    show = false
    files = []
    i = 0
    while i < argv.size
      a = argv[i]
      if a == "-f" || a == "--format"
        i += 1
        format = argv[i]
      elsif a == "-o" || a == "--output"
        i += 1
        output = argv[i]
      elsif a == "--show-tracer"
        show = true
      elsif a == "-h" || a == "--help"
        puts usage
        return 0
      else
        files << a
      end
      i += 1
    end
    if files.empty? || (format != "html" && format != "perfetto")
      $stderr.puts usage
      return 2
    end
    inputs = []
    i = 0
    while i < files.size
      inputs << decode(files[i], read_file(files[i]))
      i += 1
    end
    model = build(inputs)
    text = format == "html" ? to_html(model, show_tracer: show) : to_perfetto(model)
    output ||= files[-1] + (format == "html" ? ".html" : ".json")
    if output == "-"
      print text
    else
      File.open(output, "w") { |f| f.write(text) }
      $stderr.puts "wrote #{output} (#{model[:order].size} tasks, #{model[:slices].size} slices, #{model[:dropped]} dropped)"
    end
    0
  rescue => e
    $stderr.puts "traceviewer: #{e.message}"
    1
  end

  def self.template
    <<~'HTML'
      <!doctype html>
      <html lang="en">
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>__TITLE__</title>
      <style>
      :root {
        color-scheme: light;
        --surface: #fcfcfb; --panel: #f3f2ef; --lane-alt: #f6f5f2; --grid: #e4e2dc;
        --text: #0b0b0b; --text-2: #52514e; --muted: #8a8984;
        --run: #2a78d6; --ready: #eb6834; --wait: #1baf7a; --susp: #6250d6;
        --critical: #e34948; --flush: #8a8984;
      }
      @media (prefers-color-scheme: dark) {
        :root:not([data-theme="light"]) {
          color-scheme: dark;
          --surface: #1a1a19; --panel: #232322; --lane-alt: #1f1f1e; --grid: #34332f;
          --text: #f0efec; --text-2: #c3c2b7; --muted: #8f8e86;
          --run: #3987e5; --ready: #d95926; --wait: #199e70; --susp: #9085e9;
          --critical: #e66767; --flush: #8f8e86;
        }
      }
      :root[data-theme="dark"] {
        color-scheme: dark;
        --surface: #1a1a19; --panel: #232322; --lane-alt: #1f1f1e; --grid: #34332f;
        --text: #f0efec; --text-2: #c3c2b7; --muted: #8f8e86;
        --run: #3987e5; --ready: #d95926; --wait: #199e70; --susp: #9085e9;
        --critical: #e66767; --flush: #8f8e86;
      }
      * { box-sizing: border-box; }
      body { margin: 0; background: var(--surface); color: var(--text);
        font: 14px/1.45 system-ui, -apple-system, "Segoe UI", sans-serif; }
      main { max-width: 1400px; margin: 0 auto; padding: 20px 16px 40px; }
      h1 { font-size: 20px; margin: 0 0 2px; }
      h2 { font-size: 16px; margin: 28px 0 10px; }
      .sub { color: var(--text-2); margin: 0 0 16px; word-break: break-all; }
      dl.facts { display: flex; flex-wrap: wrap; gap: 8px; margin: 0 0 18px; }
      .fact { background: var(--panel); border-radius: 8px; padding: 8px 12px; min-width: 120px; }
      .fact dt { color: var(--text-2); font-size: 12px; }
      .fact dd { margin: 0; font-variant-numeric: tabular-nums; font-weight: 600; }
      .fact.warn dd { color: var(--critical); }
      .toolbar { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin-bottom: 8px; }
      button { font: inherit; color: var(--text); background: var(--panel); border: 1px solid var(--grid);
        border-radius: 6px; padding: 3px 10px; cursor: pointer; }
      button:hover { border-color: var(--muted); }
      label.chk { display: inline-flex; gap: 6px; align-items: center; color: var(--text-2); }
      .hint { color: var(--muted); font-size: 12px; }
      .legend { display: flex; flex-wrap: wrap; gap: 14px; color: var(--text-2); font-size: 12px; margin: 0 0 8px; }
      .legend i { display: inline-block; width: 14px; height: 10px; border-radius: 2px; margin-right: 5px; vertical-align: -1px; }
      .legend i.mk { width: 2px; height: 12px; border-radius: 0; }
      .viewer { display: grid; grid-template-columns: minmax(90px, 180px) 1fr; border: 1px solid var(--grid);
        border-radius: 8px; overflow: hidden; background: var(--surface); }
      .labels { border-right: 1px solid var(--grid); background: var(--panel); }
      .labels div { height: 30px; padding: 0 10px; display: flex; align-items: center; gap: 6px;
        white-space: nowrap; overflow: hidden; text-overflow: ellipsis; font-size: 13px; }
      .labels div.axis { height: 26px; color: var(--muted); font-size: 12px; }
      .labels .tag, td .tag { font-size: 10px; color: var(--text-2); border: 1px solid var(--grid); border-radius: 4px; padding: 0 4px; }
      .plot { position: relative; overflow: hidden; touch-action: none; cursor: grab; }
      .plot.drag { cursor: grabbing; }
      svg { display: block; width: 100%; user-select: none; }
      svg text { fill: var(--muted); font-size: 11px; font-variant-numeric: tabular-nums; }
      #tip { position: fixed; pointer-events: none; z-index: 10; display: none; max-width: 320px;
        background: var(--panel); color: var(--text); border: 1px solid var(--grid); border-radius: 6px;
        padding: 6px 9px; font-size: 12px; box-shadow: 0 2px 10px rgba(0,0,0,.15); }
      #tip b { display: block; margin-bottom: 2px; }
      #tip .k { color: var(--text-2); }
      .tablewrap { overflow-x: auto; }
      table { border-collapse: collapse; width: 100%; font-size: 13px; }
      th, td { padding: 5px 8px; border-bottom: 1px solid var(--grid); text-align: left; white-space: nowrap; }
      th { color: var(--text-2); font-weight: 600; font-size: 12px; }
      td.n, th.n { text-align: right; font-variant-numeric: tabular-nums; }
      tr.tracer td { color: var(--text-2); }
      .note { color: var(--muted); font-size: 12px; margin-top: 10px; }
      </style>
      </head>
      <body>
      <main>
      <h1>PicoRuby task trace</h1>
      <p class="sub">__FILES__</p>
      <dl class="facts">__FACTS__</dl>

      <h2>Timeline</h2>
      <div class="toolbar">
        <button id="zin" title="Zoom in (W, +)">Zoom in</button>
        <button id="zout" title="Zoom out (S, -)">Zoom out</button>
        <button id="fit" title="Show everything (0)">Fit</button>
        <label class="chk"><input type="checkbox" id="showTracer"> Show the TraceViewer flusher task</label>
        <span class="hint">Wheel or W/S to zoom, drag or A/D to pan, hover for details.</span>
      </div>
      <div class="legend">
        <span><i style="background:var(--run)"></i>Running</span>
        <span><i style="background:var(--ready)"></i>Ready (runnable, not running)</span>
        <span><i style="background:var(--wait)"></i>Waiting (sleep / queue / join)</span>
        <span><i style="background:var(--susp)"></i>Suspended</span>
        <span><i class="mk" style="background:var(--flush)"></i>Flush</span>
        <span><i class="mk" style="background:var(--critical)"></i>Dropped events</span>
      </div>
      <div class="viewer">
        <div class="labels" id="labels"></div>
        <div class="plot" id="plot"><svg id="svg"></svg></div>
      </div>
      <p class="note">State bands sit under each lane. Wakeups made by the tick interrupt (end of a sleep or a queue
        timeout) are not recorded, so a waiting band lasts until the task next runs.</p>

      <h2>Per-task summary</h2>
      <div class="tablewrap">
      <table>
        <thead><tr><th>Task</th><th class="n">ID</th><th class="n">Prio</th><th class="n">CPU time</th><th class="n">% of span</th>
          <th class="n">Runs</th><th class="n">Avg run</th><th class="n">Max run</th><th class="n">Preempted</th>
          <th class="n">Sleeps</th><th class="n">Queue waits</th><th class="n">Joins</th><th class="n">Suspends</th><th>State</th></tr></thead>
        <tbody>
      __ROWS__
        </tbody>
      </table>
      </div>
      </main>
      <div id="tip" role="tooltip"></div>
      <script>
      (function () {
        "use strict";
        var D = __DATA__;
        var LANE = 30, AXIS = 26, BAR = 14, BAND = 5;
        var STATUS = {0: "finished", 2: "ready", 3: "running", 4: "waiting", 8: "suspended"};
        var REASON = {1: "sleep", 2: "mutex", 4: "join", 8: "queue"};
        function stName(st, rs) {
          var s = STATUS[st] || ("status " + st);
          if (st === 4 && REASON[rs]) s += " (" + REASON[rs] + ")";
          return s;
        }
        function outName(st, rs) { return st === 2 ? "preempted / passed" : stName(st, rs); }
        function fmt(us) {
          var a = Math.abs(us);
          if (a < 1000) return Math.round(us) + " µs";
          if (a < 1e6) return (us / 1000).toFixed(a < 1e4 ? 3 : 2) + " ms";
          return (us / 1e6).toFixed(3) + " s";
        }
        function esc(s) { return String(s).replace(/[&<>"]/g, function (c) {
          return {"&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;"}[c]; }); }

        var nT = D.tasks.length, i;
        var laneSlices = [], laneSpans = [], laneMarks = [], globalMarks = [];
        for (i = 0; i < nT; i++) { laneSlices.push([]); laneSpans.push([]); laneMarks.push([]); }
        D.slices.forEach(function (s) { laneSlices[s[0]].push(s); });
        D.spans.forEach(function (s) { laneSpans[s[0]].push(s); });
        D.marks.forEach(function (m) { if (m[2] < 0) globalMarks.push(m); else laneMarks[m[2]].push(m); });
        function byStart(a, b) { return a[1] - b[1]; }
        for (i = 0; i < nT; i++) { laneSlices[i].sort(byStart); laneSpans[i].sort(byStart); }

        var span = Math.max(D.span, 1);
        var v0 = 0, v1 = span;
        var showTracer = D.showTracer;
        var chk = document.getElementById("showTracer");
        chk.checked = showTracer;
        var lanes = [];
        var svg = document.getElementById("svg"), plot = document.getElementById("plot");
        var labels = document.getElementById("labels"), tip = document.getElementById("tip");

        function computeLanes() {
          lanes = [];
          for (var k = 0; k < nT; k++) if (showTracer || !D.tasks[k].tracer) lanes.push(k);
          var h = '<div class="axis">time</div>';
          lanes.forEach(function (k) {
            var t = D.tasks[k];
            h += '<div title="' + esc(t.name) + ' (id ' + t.id + ')">' + esc(t.name) +
              (t.tracer ? ' <span class="tag">tracer</span>' : '') + '</div>';
          });
          labels.innerHTML = h;
        }

        // first index whose end >= t (arrays are sorted and non-overlapping per lane)
        function firstEnding(arr, t) {
          var lo = 0, hi = arr.length;
          while (lo < hi) { var mid = (lo + hi) >> 1; if (arr[mid][2] < t) lo = mid + 1; else hi = mid; }
          return lo;
        }
        function niceStep(raw) {
          var p = Math.pow(10, Math.floor(Math.log10(raw))), m = raw / p;
          return (m < 1.5 ? 1 : m < 3.5 ? 2 : m < 7.5 ? 5 : 10) * p;
        }
        var COLORS = {2: "var(--ready)", 4: "var(--wait)", 8: "var(--susp)"};

        function render() {
          var W = plot.clientWidth || 800;
          var H = AXIS + lanes.length * LANE;
          var k = W / (v1 - v0);
          var px = 1 / k; // microseconds per pixel
          var out = [];
          svg.setAttribute("height", H);
          svg.setAttribute("viewBox", "0 0 " + W + " " + H);
          // lanes background
          lanes.forEach(function (lane, row) {
            if (row % 2) out.push('<rect x="0" y="' + (AXIS + row * LANE) + '" width="' + W + '" height="' + LANE + '" fill="var(--lane-alt)"/>');
          });
          // axis + grid
          var step = niceStep(110 * px);
          var t = Math.ceil(v0 / step) * step;
          for (; t <= v1; t += step) {
            var x = (t - v0) * k;
            out.push('<line x1="' + x + '" x2="' + x + '" y1="' + (AXIS - 6) + '" y2="' + H + '" stroke="var(--grid)" stroke-width="1"/>');
            out.push('<text x="' + (x + 3) + '" y="' + (AXIS - 9) + '">' + fmt(t) + '</text>');
          }
          // state bands + run slices, merging what falls within one pixel
          lanes.forEach(function (lane, row) {
            var y = AXIS + row * LANE;
            drawMerged(out, laneSpans[lane], y + 4 + BAR + 2, BAND, k, px, function (s) { return COLORS[s[3]] || "var(--muted)"; }, 0.85);
            drawMerged(out, laneSlices[lane], y + 4, BAR, k, px, function () { return "var(--run)"; }, 1);
            laneMarks[lane].forEach(function (m) {
              if (m[0] < v0 || m[0] > v1) return;
              var x = (m[0] - v0) * k;
              if (m[1] === "create") out.push('<path d="M' + x + ' ' + (y + 2) + 'l4 4l-4 4z" fill="var(--text-2)"/>');
              else if (m[1] === "end") out.push('<path d="M' + (x - 3) + ' ' + (y + 3) + 'l6 6m0 -6l-6 6" stroke="var(--text-2)" stroke-width="1.5"/>');
            });
          });
          globalMarks.forEach(function (m) {
            if (m[0] < v0 || m[0] > v1) return;
            var x = (m[0] - v0) * k;
            if (m[1] === "drop") out.push('<line x1="' + x + '" x2="' + x + '" y1="' + AXIS + '" y2="' + H + '" stroke="var(--critical)" stroke-width="2"/>');
            else if (m[1] === "flush") out.push('<line x1="' + x + '" x2="' + x + '" y1="' + AXIS + '" y2="' + H + '" stroke="var(--flush)" stroke-width="1" stroke-dasharray="3 3"/>');
            else out.push('<line x1="' + x + '" x2="' + x + '" y1="' + AXIS + '" y2="' + H + '" stroke="var(--text-2)" stroke-width="1"/>');
          });
          svg.innerHTML = out.join("");
        }

        function drawMerged(out, arr, y, h, k, px, colorOf, opacity) {
          var i = firstEnding(arr, v0), n = arr.length;
          var cs = -1, ce = -1, cc = null;
          function flush() {
            if (cs < 0) return;
            var x0 = (cs - v0) * k, x1 = (ce - v0) * k;
            var w = Math.max(x1 - x0, 1);
            out.push('<rect x="' + x0.toFixed(1) + '" y="' + y + '" width="' + w.toFixed(1) + '" height="' + h + '" rx="' + (h > 6 && w > 6 ? 2 : 0) + '" fill="' + cc + '" fill-opacity="' + opacity + '"/>');
          }
          for (; i < n; i++) {
            var s = arr[i];
            if (s[1] > v1) break;
            var c = colorOf(s);
            if (cs >= 0 && c === cc && s[1] - ce < px) { ce = Math.max(ce, s[2]); continue; }
            flush();
            cs = s[1]; ce = s[2]; cc = c;
          }
          flush();
        }

        function hitIn(arr, t, slack) {
          var i = firstEnding(arr, t - slack);
          if (i < arr.length && arr[i][1] <= t + slack) return arr[i];
          return null;
        }

        function onMove(ev) {
          if (dragging) return;
          var r = svg.getBoundingClientRect();
          var x = ev.clientX - r.left, y = ev.clientY - r.top;
          var k = r.width / (v1 - v0);
          var t = v0 + x / k, slack = 3 / k;
          var row = Math.floor((y - AXIS) / LANE);
          var html = null;
          if (y >= AXIS && row >= 0 && row < lanes.length) {
            var lane = lanes[row], task = D.tasks[lane];
            var yIn = y - AXIS - row * LANE;
            var s = yIn <= 4 + BAR + 1 ? hitIn(laneSlices[lane], t, slack) : null;
            if (s) {
              html = "<b>" + esc(task.name) + " — running</b>" +
                '<span class="k">start</span> ' + fmt(s[1]) + "<br>" +
                '<span class="k">duration</span> ' + fmt(s[2] - s[1]) + "<br>" +
                '<span class="k">ended</span> ' + outName(s[3], s[4]);
            } else {
              var b = hitIn(laneSpans[lane], t, slack);
              if (b) {
                html = "<b>" + esc(task.name) + " — " + stName(b[3], b[4]) + "</b>" +
                  '<span class="k">from</span> ' + fmt(b[1]) + "<br>" +
                  '<span class="k">duration</span> ' + fmt(b[2] - b[1]);
              }
            }
            if (!html) html = "<b>" + esc(task.name) + "</b>id " + task.id + (task.prio >= 0 ? ", priority " + task.prio : "") + "<br>" + fmt(t);
          } else if (y < AXIS) {
            html = fmt(t);
          }
          if (!html) { tip.style.display = "none"; return; }
          tip.innerHTML = html;
          tip.style.display = "block";
          var tx = ev.clientX + 14, ty = ev.clientY + 14;
          var tw = tip.offsetWidth, th = tip.offsetHeight;
          if (tx + tw > window.innerWidth - 8) tx = ev.clientX - tw - 14;
          if (ty + th > window.innerHeight - 8) ty = ev.clientY - th - 14;
          tip.style.left = tx + "px"; tip.style.top = ty + "px";
        }

        function clampView() {
          var w = v1 - v0, minW = 20;
          if (w < minW) { var c = (v0 + v1) / 2; v0 = c - minW / 2; v1 = c + minW / 2; w = minW; }
          if (w > span) { v0 = 0; v1 = span; return; }
          if (v0 < 0) { v1 -= v0; v0 = 0; }
          if (v1 > span) { v0 -= v1 - span; v1 = span; }
        }
        function zoom(f, atX) {
          var W = plot.clientWidth || 800;
          var t = v0 + (atX === undefined ? W / 2 : atX) / W * (v1 - v0);
          v0 = t - (t - v0) * f; v1 = t + (v1 - t) * f;
          clampView(); render();
        }
        function pan(frac) { var d = (v1 - v0) * frac; v0 += d; v1 += d; clampView(); render(); }

        plot.addEventListener("wheel", function (ev) {
          ev.preventDefault();
          var r = plot.getBoundingClientRect();
          if (Math.abs(ev.deltaX) > Math.abs(ev.deltaY)) { pan(ev.deltaX / r.width); return; }
          zoom(ev.deltaY > 0 ? 1.25 : 0.8, ev.clientX - r.left);
        }, {passive: false});
        var dragging = false, dragX = 0, dragV0 = 0, dragV1 = 0;
        plot.addEventListener("pointerdown", function (ev) {
          dragging = true; dragX = ev.clientX; dragV0 = v0; dragV1 = v1;
          plot.classList.add("drag"); plot.setPointerCapture(ev.pointerId); tip.style.display = "none";
        });
        plot.addEventListener("pointermove", function (ev) {
          if (!dragging) { onMove(ev); return; }
          var W = plot.clientWidth || 800;
          var d = (ev.clientX - dragX) / W * (dragV1 - dragV0);
          v0 = dragV0 - d; v1 = dragV1 - d; clampView(); render();
        });
        function endDrag() { dragging = false; plot.classList.remove("drag"); }
        plot.addEventListener("pointerup", endDrag);
        plot.addEventListener("pointercancel", endDrag);
        plot.addEventListener("pointerleave", function () { if (!dragging) tip.style.display = "none"; });
        document.getElementById("zin").onclick = function () { zoom(0.5); };
        document.getElementById("zout").onclick = function () { zoom(2); };
        document.getElementById("fit").onclick = function () { v0 = 0; v1 = span; render(); };
        chk.onchange = function () { showTracer = chk.checked; computeLanes(); render(); };
        document.addEventListener("keydown", function (ev) {
          if (ev.target && ev.target.tagName === "INPUT") return;
          var key = ev.key.toLowerCase();
          if (key === "w" || key === "+" || key === "=") zoom(0.8);
          else if (key === "s" || key === "-") zoom(1.25);
          else if (key === "a" || key === "arrowleft") pan(-0.15);
          else if (key === "d" || key === "arrowright") pan(0.15);
          else if (key === "0") { v0 = 0; v1 = span; render(); }
        });
        window.addEventListener("resize", render);
        computeLanes();
        render();
      })();
      </script>
      </body>
      </html>
    HTML
  end
end

if __FILE__ == $0 || $0.end_with?("traceviewer.rb")
  code = TraceViewerTool.main(ARGV)
  exit(code) if code != 0
end
