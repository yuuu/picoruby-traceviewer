class TraceViewerTest < Picotest::Test
  PATH = "/tmp/picoruby_traceviewer_test.bin"

  def setup
    TraceViewer.start
    TraceViewer.path = PATH
  end

  def teardown
    TraceViewer.path = nil
    File.unlink(PATH) if File.exist?(PATH)
    TraceViewer.start
  end

  def read_trace
    data = nil
    File.open(PATH, "rb") { |f| data = f.read }
    data
  end

  def u16(s, o)
    s.getbyte(o) | (s.getbyte(o + 1) << 8)
  end

  # [type, id, arg] of every record after the header
  def records(data)
    list = []
    pos = u16(data, 6)
    while pos + 8 <= data.bytesize
      type = data.getbyte(pos + 6)
      arg = data.getbyte(pos + 7)
      list << [type, u16(data, pos + 4), arg]
      pos += 8
      pos += ((arg & 0x3F) + 7) / 8 * 8 if type == 0x10
      pos += 8 if type == 0x12
    end
    list
  end

  def run_some_tasks
    a = Task.new(name: "tv-a") { 3.times { Task.pass } }
    b = Task.new(name: "tv-b") { sleep 0.01 }
    a.join
    b.join
  end

  def test_recording_is_on_from_the_start
    assert TraceViewer.enabled?
  end

  def test_switches_are_counted
    before = TraceViewer.stats[:recorded]
    run_some_tasks
    assert before < TraceViewer.stats[:recorded]
  end

  def test_flush_writes_header_and_records
    run_some_tasks
    written = TraceViewer.flush
    assert 0 < written
    data = read_trace
    assert_equal "PRTV", data.byteslice(0, 4)
    assert_equal 1, u16(data, 4)
    assert_equal 32, u16(data, 6)
    assert_equal 8, u16(data, 8)
    types = records(data).map { |r| r[0] }
    assert types.include?(0x02) # SWITCH_IN
    assert types.include?(0x03) # SWITCH_OUT
    assert types.include?(0x13) # flush marker
    assert data.include?("tv-a")
    assert data.include?("tv-b")
  end

  def test_switch_out_reports_why
    run_some_tasks
    TraceViewer.flush
    outs = records(read_trace).select { |r| r[0] == 0x03 }.map { |r| r[2] }
    assert outs.include?(0x02)              # READY: Task.pass
    assert outs.include?(0x04 | (0x01 << 4)) # WAITING / SLEEP
    assert outs.include?(0x00)              # DORMANT: finished
  end

  def test_stop_and_start
    TraceViewer.stop
    assert_false TraceViewer.enabled?
    before = TraceViewer.stats[:recorded]
    run_some_tasks
    assert_equal before, TraceViewer.stats[:recorded]
    TraceViewer.start
    assert TraceViewer.enabled?
  end

  def test_flush_appends
    run_some_tasks
    TraceViewer.flush
    size1 = read_trace.bytesize
    run_some_tasks
    TraceViewer.flush
    assert size1 < read_trace.bytesize
  end

  def test_reset_starts_the_file_over
    run_some_tasks
    TraceViewer.flush
    TraceViewer.reset
    TraceViewer.flush
    data = read_trace
    assert_equal "PRTV", data.byteslice(0, 4)
    assert_false records(data).any? { |r| r[0] == 0x02 }
  end

  def test_no_path_no_write
    TraceViewer.path = nil
    unless TraceViewer::AUTO_OUTPUT || ENV["TRACEVIEWER_PATH"]
      assert_equal 0, TraceViewer.flush
    end
  end
end
