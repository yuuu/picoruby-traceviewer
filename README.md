# picoruby-traceviewer

Records every task context switch of the mruby-task scheduler on a PicoRuby
(mruby VM) device, saves it to a file, and turns that file into a timeline
you can open in a browser on the host.

- Recording is **always on** while the gem is in the build: it starts with
  the VM, no code needed.
- Events go into a RAM ring buffer of fixed 8-byte records; the filesystem is
  never touched per event. A short-lived `TraceViewer` task appends the buffer
  to the trace file about once a second (or when the buffer is half full).
- On the host, `tools/traceviewer.rb` converts the file into a single
  self-contained HTML page (per-task lanes, zoom/pan, tooltips, a summary
  table), or into Chrome Trace Event JSON for [Perfetto](https://ui.perfetto.dev).

Only the mruby VM build (picoruby) is supported; mruby/c (femtoruby) is not.

## Installation

Add the gem to a PicoRuby (mruby VM) build config:

```ruby
conf.gem github: 'yuuu/picoruby-traceviewer'
```

The gem defines `MRB_USE_TASK_TRACE` build-wide and, until mruby-task ships
the trace hook, applies `patches/mruby-task-trace-hook.patch` to the mruby
under `<picoruby>/mrbgems/picoruby-mruby/lib/mruby` at build time (skipped
when the hook is already there).

### R2P2-ESP32

R2P2-ESP32 compiles platform code (`ports/esp32/`) with ESP-IDF's CMake, not
with rake, so the gem has to be on disk when CMake configures. Clone it into
R2P2-ESP32's project-root `mrbgems/` (changes there trigger a rebuild):

```sh
git clone https://github.com/yuuu/picoruby-traceviewer mrbgems/picoruby-traceviewer
```

Then, in `components/picoruby-esp32/`:

1. `build_config/{xtensa,riscv}-esp-picoruby.rb`:
   ```ruby
   conf.gem gemdir: File.expand_path('../../../mrbgems/picoruby-traceviewer', __dir__)
   ```
2. `CMakeLists.txt`, in the `PICORB_VM STREQUAL "mruby"` branch: add
   `-DMRB_USE_TASK_TRACE` to `ADDITIONAL_DEFINITIONS` (it changes the
   `mrb_state` layout, so the firmware sources must agree with libmruby), and
   add the port to the sources:
   ```cmake
   set(ADDITIONAL_SRCS
     ${COMPONENT_DIR}/../../mrbgems/picoruby-traceviewer/ports/esp32/traceviewer.c
   )
   ```

### Downloading while recording

Downloading the trace with picomodem while the flusher appends to it corrupts
the transfer (littlefs reports `Corrupted @ lfs_file_read`). On a PicoRuby
whose picomodem has `PicoModem.busy?`, writes are held during a session.
Otherwise run `TraceViewer.stop` (it flushes) before `get`.

## Device usage

Include the gem in the build (see [Installation](#installation)).
Nothing else is required: the trace is written to `$HOME/trace.bin`
(`/home/trace.bin` on R2P2) while your tasks run.

Download it with PicoModem from the host while the R2P2 shell is at its
prompt:

```sh
picoruby mrbgems/picoruby-picomodem/tools/picomodem.rb get /home/trace.bin
```

Then convert it:

```sh
ruby mrbgems/picoruby-traceviewer/tools/traceviewer.rb trace.bin          # -> trace.bin.html
ruby mrbgems/picoruby-traceviewer/tools/traceviewer.rb -f perfetto trace.bin  # -> trace.bin.json
```

The tool runs on CRuby and on the host `picoruby` alike.

### Ruby API

```ruby
TraceViewer.enabled?             # => true (recording starts at boot)
TraceViewer.stop                 # stop recording (a STOP marker is written) and free the
                                 # ring buffer once it has been flushed
TraceViewer.start                # resume recording
TraceViewer.flush                # write the buffer now; returns bytes written
TraceViewer.reset                # discard the buffer; the next flush starts the file over

TraceViewer.path                 # => "/home/trace.bin"
TraceViewer.path = "/home/t2.bin"  # switch files (the next flush truncates it)
TraceViewer.max_size = 64 * 1024 # file cap in bytes (default 128 KiB)
TraceViewer.rotate = true        # at the cap: rename to "<path>.old" and start over (default)
                                 # false: stop recording at the cap
TraceViewer.flush_interval_ms = 1000  # how often the buffer is flushed
TraceViewer.flush_priority = 128      # priority of the flusher task

TraceViewer.stats
# => {recorded: 1234, dropped: 0, buffered: 512, ring_size: 8192,
#     ring_allocated: 8192, tasks: 5, flushes: 12, written: 9876, file_size: 9908, file_dropped: 0,
#     rotations: 0, path: "/home/trace.bin"}
TraceViewer.last_error           # exception from the last failed write, if any
```

Each new session (a boot, or the first flush after `path=`/`reset`) moves
an existing file to `"<path>.old"` before starting over (while `rotate` is
true), so the trace leading up to a crash and reboot is kept.

While a PicoModem session runs (`PicoModem.busy?`), flushes are held so
the file is never appended to while it is being downloaded; events stay in
RAM (or are counted as dropped if the ring fills meanwhile).

Path resolution: `TraceViewer.path=` wins, then `ENV["TRACEVIEWER_PATH"]`,
then `"#{ENV["HOME"]}/trace.bin"` (falling back to `/home/trace.bin`). The
path is decided at the first flush, so the shell has set `HOME` by then.

After a rotation pass both files, oldest first:

```sh
ruby tools/traceviewer.rb trace.bin.old trace.bin
```

### POSIX (host) builds

On a host `$HOME` is your real home directory, and every test binary that
contains this gem would write there, so POSIX builds record into RAM but
write nothing until a path is given:

```sh
TRACEVIEWER_PATH=/tmp/trace.bin picoruby app.rb
ruby mrbgems/picoruby-traceviewer/tools/traceviewer.rb /tmp/trace.bin
```

When the last task finishes, a final flush runs before the scheduler returns,
so short host scripts get a complete file.

## What is recorded

| Event | When |
|---|---|
| `CREATE` | a task is created (with its priority) |
| `SWITCH_IN` | the scheduler starts running a task |
| `SWITCH_OUT` | the task gave the CPU back, with why: preempted / `Task.pass` (READY), `sleep` / `join` / `Task::Queue#pop` (WAITING + reason), suspended, finished |
| `STATE` | another context changed the task: suspend, resume, terminate, wakeup by a finished join target or a queue push |
| `FREE` | the task object was freed |
| `NAME` | id-to-name mapping, written when a task is first seen or renamed |
| `SYNC`, `DROP`, `MARK` | time anchors, lost-event counts, start/stop/flush markers |

Wakeups done by the tick interrupt (a `sleep` ending, a queue timeout) are
not recorded by themselves; they show up as the next `SWITCH_IN`, so in the
viewer a waiting band lasts until the task next runs.

The flusher's own runs are recorded too, flagged as the tracer task: the
viewer folds them into one "TraceViewer (flusher)" lane, hidden by default
(`--show-tracer` or the checkbox shows it). They never trigger another flush
by themselves.

### Lost events

When the ring buffer is full, new events are dropped (the oldest are kept so
the stream stays consistent) and counted; a `DROP` record with the count is
written as soon as there is room again. The viewer shows drops as red lines
and in the summary. If you see drops, flush more often
(`flush_interval_ms`), or build with a bigger buffer
(`TRACEVIEWER_RING_SIZE`, default 8192 bytes = 1024 records). A flusher
whose priority is lower than a task that never yields cannot run at all, so
keep `flush_priority` at or above the priority of busy tasks.

### Build-time options

| Define | Default | Meaning |
|---|---|---|
| `TRACEVIEWER_RING_SIZE` | 8192 | RAM ring buffer in bytes (multiple of 8) |
| `TRACEVIEWER_MAX_TASKS` | 32 | tasks that can hold an id at the same time; extra tasks are recorded under id 0xFFFF |
| `TRACEVIEWER_AUTO_START` | 1 | 1: recording starts at boot. 0: it starts at `TraceViewer.start` |

### RAM use

The ring buffer (`TRACEVIEWER_RING_SIZE`) and the task table (about 1.4 KB on a
32-bit target) come from the C heap (on ESP32 the ESP-IDF heap), not from the VM heap.

- They are allocated when recording first starts. With the default
  `TRACEVIEWER_AUTO_START=1` that is at boot.
- After `TraceViewer.stop` the ring buffer is freed as soon as the buffered
  events are written, or at once by `TraceViewer.reset`, which discards them.
  Without a path to write to, the events and the buffer stay in RAM until one of
  the two happens. The task table is kept, so that tasks keep their ids over a
  stop and start.
- `TraceViewer.start` allocates the ring buffer again, and raises
  `RuntimeError` when there is no memory for it.

To have the gem in a firmware at almost no RAM cost until it is needed, build
it with `conf.cc.defines << 'TRACEVIEWER_AUTO_START=0'`.

## How it hooks into mruby-task

mruby-task's existing `mrb_task_set_scheduler_hook` only says "the scheduler
is about to pick a task". This gem needs to know which task ran and why it
stopped, so it uses a new trace hook:

```c
/* mrbgems/mruby-task/include/task.h, under MRB_USE_TASK_TRACE */
enum mrb_task_trace_event {
  MRB_TASK_TRACE_CREATE, MRB_TASK_TRACE_SWITCH_IN, MRB_TASK_TRACE_SWITCH_OUT,
  MRB_TASK_TRACE_STATE, MRB_TASK_TRACE_FREE,
};
typedef void (*mrb_task_trace_func)(mrb_state *mrb, const mrb_task *t, int event, void *ud);
MRB_API void mrb_task_set_trace_hook(mrb_state *mrb, mrb_task_trace_func fn, void *ud);
```

Until it is in mruby upstream, `mrbgem.rake` applies
`patches/mruby-task-trace-hook.patch` to the mruby submodule (skipped when
`task.h` already declares the hook) and adds `MRB_USE_TASK_TRACE` to the
build's defines. Builds without the define pay nothing: every hook point
compiles away.

The flush decision runs as a scheduler service
(`picorb_scheduler_service_add`, picoruby-machine).

## Porting

The core is platform-independent. A port provides one function, the
microsecond clock, in `ports/<platform>/traceviewer.c`:

```c
uint64_t traceviewer_hal_now_us(void);
```

Provided: `posix` (`clock_gettime(CLOCK_MONOTONIC)`), `esp32`
(`esp_timer_get_time()`), `rp2040` (`time_us_64()`, also RP2350).

## File format

Little-endian. A 32-byte header, then 8-byte records. See
`include/traceviewer.h` for the authoritative description.

```
header: "PRTV" u16 version(1) u16 header_size(32) u16 record_size(8)
        u16 tick_unit_ms u32 timer_hz(1000000) u64 start_us
        u16 timeslice_ticks u16 flags(bit0: continuation after rotation)
        u32 ring_size
record: u32 time_us (low 32 bits) | u16 task_id | u8 type | u8 arg
```

`SWITCH_OUT`/`STATE` carry `status | reason << 4` (status: 0 dormant,
2 ready, 4 waiting, 8 suspended; reason: 1 sleep, 2 mutex, 4 join,
8 queue). `NAME` is followed by the name in `ceil(len / 8)` padded slots,
`DROP` by one slot holding the count. A reader extends timestamps by taking
the value nearest to the previous record's (starting from the header time);
`SYNC` records (task id = bits 32-47) give the full time and are written at
least every 2^30 µs.

## Development

This repo is a standalone mrbgem. Point `TRACEVIEWER_PICORUBY_DIR` at a
[picoruby](https://github.com/picoruby/picoruby) checkout (submodules
initialized) and use this repo's `Rakefile`:

```sh
TRACEVIEWER_PICORUBY_DIR=/path/to/picoruby rake build  # build/host/bin/picoruby
TRACEVIEWER_PICORUBY_DIR=/path/to/picoruby rake test   # test/*_test.rb (picotest)
```

The PicoRuby checkout is used as-is; build artifacts land in this repo's
`build/`.
The traceviewer patch is applied to that checkout's mruby
submodule, which then shows as modified.

## License

MIT
