#!/usr/bin/env ruby
# frozen_string_literal: true

# Demonstrates per-thread resource setup and teardown using a ThreadContextThreadPool behind a
# custom activity executor. Requires a Temporal server already running (default localhost:7233).
#
#   temporal server start-dev          # in another terminal
#   bundle exec ruby demo.rb

require 'securerandom'
require 'temporalio/activity'
require 'temporalio/client'
require 'temporalio/worker'

require_relative 'lib/database_thread_context'
require_relative 'lib/fake_database_connection'
require_relative 'lib/thread_context_activity_executor'
require_relative 'lib/thread_context_thread_pool'

ADDRESS = ENV.fetch('TEMPORAL_ADDRESS', 'localhost:7233')
NAMESPACE = ENV.fetch('TEMPORAL_NAMESPACE', 'default')
CONCURRENT_ACTIVITIES = 3   # activity slots, so at most this many threads run at once
TOTAL_ACTIVITIES = 6        # more than the slot count, so threads get reused
HOLD_SECONDS = 0.5          # keep each activity busy so they genuinely overlap

REGISTRY = ConnectionRegistry.new

def check(label)
  raise "FAILED: #{label}" unless yield

  puts "  PASS  #{label}"
end

class QueryActivity < Temporalio::Activity::Definition
  def execute(name)
    connection = DatabaseThreadContext.current_connection
    sleep HOLD_SECONDS
    connection.query("SELECT * FROM widgets WHERE name = '#{name}'")
  end
end

puts "Connecting to #{ADDRESS} (namespace #{NAMESPACE})..."
client = Temporalio::Client.connect(ADDRESS, NAMESPACE)

pool = ThreadContextThreadPool.new(thread_context: DatabaseThreadContext.new(REGISTRY))
executor = ThreadContextActivityExecutor.new(pool)

task_queue = "thread-context-demo-#{SecureRandom.uuid}"
worker = Temporalio::Worker.new(
  client:,
  task_queue:,
  activities: [QueryActivity],
  activity_executors: Temporalio::Worker::ActivityExecutor.defaults.merge(default: executor),
  tuner: Temporalio::Worker::Tuner.create_fixed(activity_slots: CONCURRENT_ACTIVITIES)
)

puts "Running #{TOTAL_ACTIVITIES} activities over #{CONCURRENT_ACTIVITIES} slots..."
results = worker.run do
  handles = TOTAL_ACTIVITIES.times.map do |i|
    client.start_activity(
      QueryActivity, "widget-#{i}",
      id: "query-#{i}-#{SecureRandom.uuid}",
      task_queue:,
      start_to_close_timeout: 30
    )
  end
  handles.map(&:result)
end

during_run = REGISTRY.stats
puts
puts "While the worker was running: #{during_run}"
results.each { |r| puts "  #{r}" }

connection_ids = results.map { |r| r[/connection (\d+)/, 1].to_i }.uniq.sort

puts
puts "Checks:"
check("every activity returned a result") { results.compact.size == TOTAL_ACTIVITIES }
check("more than one connection was used (#{connection_ids.inspect})") { connection_ids.size > 1 }
check("connections were open at the same time (max #{during_run[:max_concurrently_open]})") do
  during_run[:max_concurrently_open] > 1
end
check("a connection was reused across activities") { TOTAL_ACTIVITIES > connection_ids.size }
check("no more connections than slots (#{during_run[:created]} <= #{CONCURRENT_ACTIVITIES})") do
  during_run[:created] <= CONCURRENT_ACTIVITIES
end
check("connections were still open before shutdown") { during_run[:still_open] == connection_ids.size }

puts
puts "Shutting the pool down..."
pool.shutdown
deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
sleep(0.02) while REGISTRY.stats[:still_open].positive? &&
                  Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline

after_shutdown = REGISTRY.stats
puts "After shutdown: #{after_shutdown}"
check("every connection was closed") { after_shutdown[:still_open].zero? }
check("closed count matches created count") { after_shutdown[:closed] == after_shutdown[:created] }

puts
puts "Demo complete."
