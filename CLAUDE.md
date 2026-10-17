# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this gem is

`picoruby-traceviewer` records every mruby-task context switch on a PicoRuby
(mruby VM) device into a file, and `tools/traceviewer.rb` turns that file into
an HTML timeline or Perfetto JSON on the host. Read `README.md` first; it
documents the file format, the Ruby API and how the gem hooks into mruby-task.

- mruby VM (`build.picoruby?`) only; mruby/c (femtoruby) is not supported.
- The trace hook lives in mruby-task behind `MRB_USE_TASK_TRACE`. Until mruby
  ships it, `mrbgem.rake` applies `patches/mruby-task-trace-hook.patch` to the
  PicoRuby checkout's mruby submodule. The define changes the `mrb_state`
  layout, so every translation unit of a firmware (including ESP-IDF CMake
  sources) must agree on it.
- Platform code is only the microsecond clock in `ports/<platform>/`. On
  R2P2-ESP32, `ports/esp32/` is compiled by ESP-IDF's CMake, not by rake.

## Build & test

Point `TRACEVIEWER_PICORUBY_DIR` at a picoruby checkout (submodules
initialized):

```sh
TRACEVIEWER_PICORUBY_DIR=/path/to/picoruby rake build  # build/host/bin/picoruby
TRACEVIEWER_PICORUBY_DIR=/path/to/picoruby rake test   # test/*_test.rb (picotest)
ruby tools/traceviewer.rb -o out.html trace.bin         # host converter (CRuby)
```

## Coding rules (from PicoRuby's AGENTS.md)

- In `mrblib/`, use `while` loops with an explicit index instead of `each`,
  `times`, `map`, `loop` and friends (they create ireps and deepen the VM
  stack on small targets). Tests and `tools/` are exempt.
- Memoize an ivar into a local when it is read three or more times.
- Never write to the filesystem per event: events go to the RAM ring and the
  flusher task writes them out. A flush writes only what was buffered when it
  began, so it always ends.
