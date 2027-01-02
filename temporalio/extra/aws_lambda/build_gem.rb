# frozen_string_literal: true

require 'rake'

Rake.application.init
Rake.application.load_rakefile

# The dock image disables host native tasks, but rake-compiler's cross task still requires one to rewire.
# Cross mode also keeps gem packaging from compiling for the host after building the target extension.
Rake::Task.define_task(:native)
Rake::Task[:cross].invoke
Rake::Task["native:#{ENV.fetch('RUBY_TARGET')}"].invoke
Rake::Task[:gem].invoke
