# Run on a device with picoruby-traceviewer in the build, or on a host:
#   TRACEVIEWER_PATH=/tmp/trace.bin picoruby example/tasks.rb
#   ruby tools/traceviewer.rb /tmp/trace.bin
q = Task::Queue.new
producer = Task.new(name: "producer") do
  i = 0
  while i < 20
    q.push(i)
    sleep 0.1
    i += 1
  end
  q.push(nil)
end
consumer = Task.new(name: "consumer") do
  while v = q.pop
    x = 0
    j = 0
    while j < 2000
      x += j
      j += 1
    end
  end
end
spinner = Task.new(name: "spinner", priority: 130) do
  k = 0
  while k < 50
    Task.pass
    k += 1
  end
end
busy = Task.new(name: "busy") do
  t = 0
  while t < 300000
    t += 1
  end
end
sleeper = Task.new(name: "sleeper") do
  3.times { sleep 0.05 }
end
sleeper.join
consumer.join
p TraceViewer.stats
