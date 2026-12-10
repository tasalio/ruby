# frozen_string_literal: true

# ruby bench/overhead.rb: the numbers in the README's Overhead section, beside the budgets of spec section 27. A counter
# over its budget fails the run; timings vary with the machine, so they only fail against a base. --base DIR runs the
# same workloads on the checkout in DIR and fails when a counter is over that one's by more than 10%, or a timing over
# twice it.
require "json"
require "objspace"
require "rbconfig"
require "socket"

flag = ->(name) { ARGV[ARGV.index(name) + 1] if ARGV.include?(name) }
require File.join(flag["--lib"] || File.expand_path("../lib", __dir__), "tasalio")

def clock(id = Process::CLOCK_MONOTONIC) = Process.clock_gettime(id)

# Sorted µs per call, after a warm-up on calls of their own.
def timed(n)
  (n / 10).times { |i| yield n + i }
  Array.new(n) do |i|
    t = clock
    yield i
    (clock - t) * 1_000_000
  end.sort
end

def percentile(sorted, p) = sorted[(sorted.size * p).ceil - 1]

# Bytes allocated per call: nothing is collected while it runs, so what the heap grew by is what was allocated.
def allocated(n)
  GC.start
  GC.disable
  before = ObjectSpace.memsize_of_all
  n.times { |i| yield i }
  (ObjectSpace.memsize_of_all - before) / n
ensure
  GC.enable
end

def retained
  GC.start
  before = ObjectSpace.memsize_of_all
  kept = yield
  GC.start
  [ObjectSpace.memsize_of_all - before, kept]
end

requests = Hash.new(0)
accept = lambda do |_method, url, *|
  path = URI(url).path
  requests[path] += 1
  [path.start_with?("/v1/batch", "/v1/errors") ? 202 : 200, {}, "{}"]
end
quiet = Logger.new(nil)
client = lambda do |**options|
  Tasalio::Client.new({ key: "tsl_sk_bench", host: "https://ingest.test", transport: accept, logger: quiet, flush_interval_ms: 3_600_000,
                        flush_at: 10_000_000, max_queue_size: 10_000_000, disabled_integrations: ["uncaught"] }.merge(options))
end
raised = lambda do |message|
  raise message
rescue RuntimeError => e
  e
end

n = 20_000
counters = {}
timings = {}

c = client.call
track = ->(i) { c.track("order_viewed", { "order_id" => i, "plan" => "pro" }) }
timings["track_us"] = percentile(timed(n, &track), 0.5)
counters["track_bytes"] = allocated(1000, &track)
c.close

c = client.call(max_errors_per_minute: 0)
first = Array.new(2200) { |i| raised["bench #{i}"] }
timings["capture_first_us"] = percentile(timed(2000) { |i| c.capture_exception(first[i]) }, 0.5)
again = Array.new(n + n / 10) { raised["the same again"] }
c.capture_exception(raised["the same again"])
timings["capture_deduplicated_us"] = percentile(timed(n) { |i| c.capture_exception(again[i]) }, 0.5)
c.close

c = client.call
env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/orders/7", "HTTP_HOST" => "app.test", "rack.url_scheme" => "https" }
bare = ->(_) { [200, {}, ["ok"]] }
wrapped = Tasalio::Middleware.new(bare, c)
base = timed(n) { bare.call(env.dup) }
request = timed(n) { wrapped.call(env.dup) }
timings["middleware_p50_us"] = percentile(request, 0.5) - percentile(base, 0.5)
timings["middleware_p99_us"] = percentile(request, 0.99) - percentile(base, 0.5)
counters["middleware_bytes"] = allocated(1000) { wrapped.call(env.dup) } - allocated(1000) { bare.call(env.dup) }
c.close

c = client.call
1000.times(&track)
requests.clear
t = clock(Process::CLOCK_PROCESS_CPUTIME_ID)
c.flush(10_000)
timings["send_cpu_us_per_record"] = (clock(Process::CLOCK_PROCESS_CPUTIME_ID) - t) * 1000
counters["requests_per_1000_events"] = requests["/v1/batch"]
c.close

# 1,000 records of 1 KiB each as queued. The client and its threads are there before the measure starts.
payload = { "a" => "x" * 250, "b" => "y" * 250, "c" => "z" * 250 }
c = client.call
c.track("warm")
c.flush(1000)
counters["queue_bytes_at_1000_records"], = retained { 1000.times { |i| c.track("event_#{i}", payload) } }
c.close(0)

# A real socket for the last counter: five flushes of events and errors should open one connection.
server = TCPServer.new("127.0.0.1", 0)
opened = 0
Thread.new do
  loop do
    socket = server.accept
    opened += 1
    Thread.new do
      while (line = socket.gets)
        status = line.split[1].start_with?("/v1/batch", "/v1/errors") ? 202 : 200
        length = 0
        while (header = socket.gets) && header != "\r\n"
          length = header.split(":")[1].to_i if header.downcase.start_with?("content-length")
        end
        socket.read(length)
        socket.write("HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}")
      end
    rescue IOError, SystemCallError
      nil
    end
  end
end
c = client.call(transport: nil, host: "http://127.0.0.1:#{server.addr[1]}")
c.instance_variable_get(:@config)&.join(5)
5.times do |i|
  c.track("event_#{i}")
  c.capture_message("message #{i}")
  c.flush(5000)
end
c.close
counters["connections_opened"] = opened

result = { "counters" => counters, "timings" => timings.transform_values { |v| v.round(2) } }
if ARGV.include?("--json")
  puts JSON.generate(result)
  exit
end

budgets = { "track_us" => 10, "track_bytes" => 4096, "capture_first_us" => 100, "capture_deduplicated_us" => 5,
            "middleware_p50_us" => 20, "middleware_p99_us" => 100, "middleware_bytes" => 8192, "send_cpu_us_per_record" => 5,
            "queue_bytes_at_1000_records" => 2 * 1024 * 1024, "requests_per_1000_events" => 1, "connections_opened" => 1 }
puts "Tasalio #{Tasalio::VERSION} on Ruby #{RUBY_VERSION}"
result.each_value do |group|
  group.each { |name, value| puts format("%-30s %12s%s", name, value, budgets[name] ? "   budget #{budgets[name]}" : "") }
end

over = counters.filter_map { |name, value| "#{name}: #{value} is over its budget of #{budgets[name]}" if value > budgets.fetch(name) }
if (dir = flag["--base"])
  before = JSON.parse(IO.popen([RbConfig.ruby, __FILE__, "--lib", File.join(dir, "lib"), "--json"], &:read))
  over += result.flat_map do |kind, group|
    limit = kind == "counters" ? 1.1 : 2.0
    group.filter_map do |name, value|
      was = before.dig(kind, name)
      "#{name}: #{value}, the base branch has #{was} (limit #{(was * limit).round(2)})" if was&.positive? && value > was * limit
    end
  end
end
puts over.empty? ? "within the gates" : "over:", over
exit 1 unless over.empty?
