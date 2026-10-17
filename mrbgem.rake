MRuby::Gem::Specification.new('picoruby-traceviewer') do |spec|
  spec.license = 'MIT'
  spec.author  = 'Yuhei Okazaki'
  spec.summary = 'Records mruby-task context switches to a file for viewing on a host'

  unless build.picoruby?
    raise "picoruby-traceviewer supports only the mruby VM (picoruby) builds"
  end

  spec.add_dependency 'mruby-task'
  spec.add_dependency 'picoruby-machine'  # picorb_scheduler_service_add
  spec.add_dependency 'picoruby-env'
  if build.posix?
    spec.add_dependency 'mruby-io', gemdir: "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/mrbgems/mruby-io"
  else
    spec.add_dependency 'picoruby-vfs'
  end

  spec.cc.include_paths << "#{dir}/include"
  # picoruby-machine's hal.h is included by path: picoruby-mruby/include/hal.h
  # would shadow a bare "hal.h". This gem lives outside MRUBY_ROOT/mrbgems,
  # so a sibling-relative path does not work.
  spec.cc.include_paths << "#{MRUBY_ROOT}/mrbgems"

  # The trace hook lives in mruby-task behind MRB_USE_TASK_TRACE. It adds
  # fields to mrb_task_state (include/mruby.h), so the define has to be
  # build-wide like MRB_USE_TASK_SCHEDULER.
  spec.build.defines << 'MRB_USE_TASK_TRACE' unless spec.build.defines.include?('MRB_USE_TASK_TRACE')

  # Until mruby ships the hook, apply it to the mruby submodule. The patch
  # is skipped when it (or an equivalent upstream change) is already in.
  mruby_dir = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby"
  patch_file = "#{dir}/patches/mruby-task-trace-hook.patch"
  task_h = "#{mruby_dir}/mrbgems/mruby-task/include/task.h"
  if File.exist?(task_h) && !File.read(task_h).include?('mrb_task_set_trace_hook')
    check = `git -C #{mruby_dir} apply --check #{patch_file} 2>&1`
    unless $?.success?
      raise "picoruby-traceviewer: cannot apply #{File.basename(patch_file)} to #{mruby_dir}:\n#{check}"
    end
    sh "git -C #{mruby_dir} apply #{patch_file}"
    puts "Applied patch: #{File.basename(patch_file)}"
  end
end
