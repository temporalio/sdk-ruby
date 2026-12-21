# frozen_string_literal: true

# Benchmark for illegal call validator overhead (see https://github.com/temporalio/sdk-ruby/issues/644).
#
# Measures, with a configurable heap size:
#   * live: wall time of a workflow doing N sequential local activities (~1 activation each) on a live worker
#   * replay: wall time of replaying that workflow's history with WorkflowReplayer
#   * bystander: throughput of unrelated Ruby code while the worker is running but idle (penalty of any
#     process-global hooks left enabled; compare against --mode off)
#   * outside: per-call cost of commonly-instrumented methods called outside any workflow
#
#   bundle exec ruby --yjit extra/illegal_call_bench.rb --objs 1000000 --activations 200 --mode default
#   bundle exec ruby --yjit extra/illegal_call_bench.rb --objs 1000000 --activations 200 --mode off

# rubocop:disable Style/Documentation, Style/DocumentationMethod, Style/GlobalVars

require_relative '../lib/temporalio/activity'
require_relative '../lib/temporalio/client'
require_relative '../lib/temporalio/testing'
require_relative '../lib/temporalio/worker'
require_relative '../lib/temporalio/worker/workflow_replayer'
require_relative '../lib/temporalio/workflow'

require 'json'
require 'logger'
require 'optparse'
require 'securerandom'

module IllegalCallBench
  class NoopActivity < Temporalio::Activity::Definition
    def execute(val) = val
  end

  class BenchWorkflow < Temporalio::Workflow::Definition
    def execute(count)
      total = 0
      count.times do |i|
        total += Temporalio::Workflow.execute_local_activity(NoopActivity, i, start_to_close_timeout: 30)
        # A bit of ordinary workflow code per activation so per-call hook cost is visible
        total += some_ruby_work(i)
      end
      total
    end

    private

    def some_ruby_work(idx)
      h = { a: idx, b: idx.to_s, c: [idx, idx + 1] }
      h.map { |k, v| "#{k}#{v}".length }.sum + (Temporalio::Workflow.now.to_i % 2)
    end
  end

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def self.bystander_work
    s = 0
    200.times { |i| s += i.to_s.length + [i, i].sum + { i => i }.size }
    s
  end

  def self.bystander_iter_per_sec(seconds)
    iters = 0
    start = now
    while now - start < seconds
      bystander_work
      iters += 1
    end
    iters / (now - start)
  end

  def self.measure_outside(iterations)
    {
      'Time.now' => -> { Time.now },
      'Kernel#rand' => -> { rand },
      'File.exist?' => -> { File.exist?('/nonexistent') },
      'Thread::Mutex#synchronize' => (m = Thread::Mutex.new
                                      -> { m.synchronize { nil } }),
      'Array#map(baseline)' => -> { [1].map { |x| x } }
    }.transform_values do |fn|
      fn.call
      start = now
      iterations.times { fn.call }
      ((now - start) / iterations * 1e9).round(1)
    end
  end
end

options = { objs: 1_000_000, activations: 200, mode: 'default', replays: 3, outside_iterations: 1_000_000 }
OptionParser.new do |opts|
  opts.on('--objs N', Integer, 'Extra live heap objects (ballast)') { |v| options[:objs] = v }
  opts.on('--activations N', Integer, 'Sequential local activities in workflow') { |v| options[:activations] = v }
  opts.on('--mode MODE', %w[default off approach_c approach_c_per_act],
          'Illegal call config: default, off, approach_c, approach_c_per_act') do |v|
    options[:mode] = v
  end
  opts.on('--replays N', Integer, 'Replay repetitions') { |v| options[:replays] = v }
  opts.on('--outside-iterations N', Integer, 'Iterations for outside-workflow call cost') do |v|
    options[:outside_iterations] = v
  end
  opts.on('--json', 'Print only JSON result') { options[:json] = true }
end.parse!

illegal_workflow_calls = options[:mode] == 'off' ? {} : Temporalio::Worker.default_illegal_workflow_calls
worker_tracing = case options[:mode]
                 when 'default' then :trace
                 when 'approach_c', 'approach_c_per_act' then :auto
                 else :off
                 end
static_check = %w[approach_c approach_c_per_act].include?(options[:mode]) ? :warn : :off
replayer_single_enable = options[:mode] == 'approach_c'

logger = Logger.new($stderr, level: Logger::WARN)
dev_server_existing_path = ENV.fetch('TEMPORAL_CLI_PATH', nil) || `which temporal`.strip
dev_server_existing_path = nil if dev_server_existing_path.empty?

result = { ruby: RUBY_DESCRIPTION, yjit: defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?, **options }

Temporalio::Testing::WorkflowEnvironment.start_local(logger:, dev_server_existing_path:) do |env|
  task_queue = "tq-#{SecureRandom.uuid}"
  # For approach_c modes, use a non-test client to simulate a production worker (illegal_call_tracing: :auto -> off)
  worker_client = if %w[approach_c approach_c_per_act].include?(options[:mode])
                    Temporalio::Client.new(**env.client.options.to_h)
                  else
                    env.client
                  end
  worker = Temporalio::Worker.new(
    client: worker_client, task_queue:, workflows: [IllegalCallBench::BenchWorkflow],
    activities: [IllegalCallBench::NoopActivity], illegal_workflow_calls:,
    illegal_call_tracing: worker_tracing, static_illegal_call_check: static_check, logger:
  )
  worker.run do
    # Warm up worker/workflow code paths before adding ballast
    env.client.execute_workflow(IllegalCallBench::BenchWorkflow, 5, id: "warm-#{SecureRandom.uuid}", task_queue:)

    $ballast = Array.new(options[:objs]) { |i| "s#{i}" }
    GC.start
    result[:live_objects] = ObjectSpace.count_objects[:TOTAL] - ObjectSpace.count_objects[:FREE]

    start = IllegalCallBench.now
    handle = env.client.start_workflow(IllegalCallBench::BenchWorkflow, options[:activations],
                                       id: "bench-#{SecureRandom.uuid}", task_queue:)
    handle.result
    live_secs = IllegalCallBench.now - start
    result[:live_ms] = (live_secs * 1000).round(1)
    result[:live_ms_per_activation] = (live_secs * 1000 / options[:activations]).round(3)

    result[:bystander_iter_per_sec] = IllegalCallBench.bystander_iter_per_sec(2).round(1)
    result[:live_outside_ns_per_call] = IllegalCallBench.measure_outside(options[:outside_iterations])

    history = handle.fetch_history
    replayer = Temporalio::Worker::WorkflowReplayer.new(
      workflows: [IllegalCallBench::BenchWorkflow], illegal_workflow_calls:,
      single_enable_tracer: replayer_single_enable, logger:
    )
    replayer.replay_workflow(history) # warm
    replay_times = Array.new(options[:replays]) do
      start = IllegalCallBench.now
      replayer.replay_workflow(history)
      (IllegalCallBench.now - start) * 1000
    end
    result[:replay_ms] = replay_times.map { |t| t.round(1) }
    result[:replay_ms_per_activation] = (replay_times.min / options[:activations]).round(3)
  end
end

result[:outside_ns_per_call] = IllegalCallBench.measure_outside(options[:outside_iterations])

if options[:json]
  puts JSON.generate(result)
else
  puts JSON.pretty_generate(result)
end

# rubocop:enable Style/Documentation, Style/DocumentationMethod, Style/GlobalVars
