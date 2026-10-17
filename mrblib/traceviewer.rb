# TraceViewer records every mruby-task context switch into a RAM ring
# buffer (C side) and appends it to a trace file from a short-lived,
# low-impact "TraceViewer" task. Convert the file on a host with
# tools/traceviewer.rb.
module TraceViewer
  DEFAULT_FILENAME = "trace.bin"
  DEFAULT_MAX_SIZE = 128 * 1024
  CHUNK_SIZE = 512

  @path = nil          # explicit path (TraceViewer.path=)
  @active_path = nil   # path of the file being written this boot
  @size = nil          # bytes in that file; nil: not started yet
  @max_size = DEFAULT_MAX_SIZE
  @rotate = true
  @written = 0
  @file_dropped = 0
  @rotations = 0
  @flushing = false
  @last_error = nil

  class << self
    # Where the trace goes. Explicit path, else ENV["TRACEVIEWER_PATH"],
    # else "#{ENV["HOME"]}/trace.bin" on a device (the R2P2 shell sets
    # HOME to /home). On POSIX hosts there is no default: nil means the
    # events stay in RAM until a path is given.
    def path
      return @active_path if @active_path
      return @path if @path
      env = ENV["TRACEVIEWER_PATH"]
      return env if env && !env.empty?
      return nil unless AUTO_OUTPUT
      home = ENV["HOME"]
      home = "/home" if home.nil? || home.empty?
      "#{home}/#{DEFAULT_FILENAME}"
    end

    # Switches to another file: the next flush starts it from scratch.
    def path=(new_path)
      @path = new_path
      @active_path = nil
      @size = nil
      self.__output = !path.nil?
      new_path
    end

    # Starts the trace file over: the next flush truncates it.
    def reset
      __discard
      @active_path = nil
      @size = nil
      true
    end

    attr_reader :max_size, :rotate, :last_error

    # Cap of the trace file in bytes. When the next chunk would cross it,
    # the file is renamed to "<path>.old" (rotate = true, the default) or
    # tracing stops (rotate = false).
    def max_size=(bytes)
      raise ArgumentError, "max_size too small" if bytes < 1024
      @max_size = bytes
    end

    def rotate=(bool)
      @rotate = bool ? true : false
    end

    def stats
      s = __stats
      s[:written] = @written
      s[:file_size] = @size || 0
      s[:file_dropped] = @file_dropped
      s[:rotations] = @rotations
      s[:path] = path
      s
    end

    # Writes everything buffered to the trace file now. Returns the bytes
    # written (0 when there is nowhere to write, or nothing to write).
    def flush
      return 0 if @flushing
      # Never append while PicoModem may be sending this file; the events
      # stay buffered until the next flush. (PicoModem.busy? is
      # missing on older PicoRuby: there writes are never held.)
      return 0 if Object.const_defined?(:PicoModem) &&
        PicoModem.respond_to?(:busy?) && PicoModem.busy?
      file_path = path
      return 0 if file_path.nil?
      @flushing = true
      written = 0
      file = nil
      begin
        budget = __begin_flush
        size = @size
        if size.nil?
          # A new session (boot, VM restart): keep the previous trace as
          # .old -- it is the one that shows what led up to a crash.
          if @rotate && File.exist?(file_path)
            old = "#{file_path}.old"
            File.unlink(old) if File.exist?(old)
            File.rename(file_path, old)
          end
          file = File.open(file_path, "w")
          head = __header(false)
          file.write(head)
          size = head.bytesize
          @active_path = file_path
          @size = size
        else
          file = File.open(file_path, "a")
        end
        max = @max_size
        while 0 < budget
          chunk = __read(CHUNK_SIZE)
          chunk_size = chunk.bytesize
          break if chunk_size == 0
          if max < size + chunk_size
            file.close
            file = nil
            unless @rotate
              @file_dropped += __discard
              stop
              break
            end
            old = "#{file_path}.old"
            File.unlink(old) if File.exist?(old)
            File.rename(file_path, old)
            @rotations += 1
            file = File.open(file_path, "w")
            head = __header(true)
            file.write(head)
            size = head.bytesize
            @size = size
          end
          file.write(chunk)
          __consume(chunk_size)
          size += chunk_size
          @size = size
          written += chunk_size
          budget -= chunk_size
        end
      rescue => e
        @last_error = e
      ensure
        file.close if file
        @flushing = false
      end
      @written += written
      written
    end

    # Body of the flusher task spawned by the C side
    def __flusher_body
      flush
      nil
    end
  end
end

TraceViewer.__setup { TraceViewer.__flusher_body }
TraceViewer.__output = !TraceViewer.path.nil?
