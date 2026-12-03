# frozen_string_literal: true

# ruby -Ilib bench/overhead.rb: the numbers in the README's Overhead section.
require "tasalio"
require "zlib"

def now(clock = Process::CLOCK_MONOTONIC) = Process.clock_gettime(clock)

def rss_mb = File.read("/proc/self/status")[/VmRSS:\s+(\d+)/, 1].to_i / 1024.0

def per_call(n)
  n.times { yield } # warm up
  t = now
  n.times { yield }
  (now - t) / n * 1_000_000
end

down = ->(*) { [0, {}, ""] }
before = rss_mb
held = Tasalio::Client.new(key: "tsl_sk_bench", transport: down, flush_interval_ms: 3_600_000, flush_at: 1_000_000)
line = "x" * 1024
1_000.times do |i|
  held.logger.info("#{line} #{i}")
  held.track("event_#{i}", { "plan" => "pro", "i" => i })
  held.start_span("span #{i}") { nil }
end
GC.start
bytes = held.transport.instance_variable_get(:@bytes)
puts format("queue at its cap (1,000 each of 1 KB logs, events, spans): %.1f MB of records, %.1f MB RSS", bytes / 1e6, rss_mb - before)

accept = ->(_m, url, _h, _b, _t) { [url.include?("/v1/batch") || url.include?("/v1/errors") ? 202 : 200, {}, "{}"] }
client = Tasalio::Client.new(key: "tsl_sk_bench", transport: accept, flush_interval_ms: 60_000)
env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/orders/7", "HTTP_HOST" => "app.test", "rack.url_scheme" => "https" }
bare = ->(_) { [200, {}, ["ok"]] }
busy = lambda do |_|
  client.track("order_viewed", { "order_id" => 7 })
  client.logger.info("showed order 7")
  [200, {}, ["ok"]]
end
wrapped = Tasalio::Middleware.new(bare, client)
busy_wrapped = Tasalio::Middleware.new(busy, client)

n = 20_000
base = per_call(n) { bare.call(env.dup) }
puts format("request, middleware only (scope + server span): %.1f µs added", per_call(n) { wrapped.call(env.dup) } - base)
puts format("request, plus one event and one log:          %.1f µs added", per_call(n) { busy_wrapped.call(env.dup) } - base)
client.flush(10_000)

sender = Tasalio::Client.new(key: "tsl_sk_bench", transport: accept, flush_interval_ms: 3_600_000, flush_at: 1_000_000)
t = now(Process::CLOCK_PROCESS_CPUTIME_ID)
1_000.times { |i| sender.track("event_#{i}", { "plan" => "pro", "i" => i }) }
sender.flush(10_000)
puts format("send path, 1,000 events from track to one gzipped POST: %.1f ms CPU", (now(Process::CLOCK_PROCESS_CPUTIME_ID) - t) * 1000)
