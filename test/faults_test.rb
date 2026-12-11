# frozen_string_literal: true

require_relative "helper"
require "socket"
require "rbconfig"

# The ingest misbehaves in every way we know; the app's responses and latency must not notice.
class FaultsTest < Minitest::Test
  class Stub
    attr_reader :port, :connections
    attr_writer :mode

    def ended = @ended.size

    def initialize(mode)
      @mode = mode
      @seen = Queue.new
      @connections = 0
      @ended = Queue.new
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      return @server.close if mode == :down

      Thread.new do
        loop do
          s = @server.accept
          @connections += 1
          Thread.new(s) { |c| serve(c) }
        end
      rescue IOError
        nil
      end
    end

    def url = "http://127.0.0.1:#{@port}"
    def close = @server.close

    def seen
      out = []
      out << @seen.pop until @seen.empty?
      out
    end

    def messages = seen.select { |p, _| p == "/v1/errors" }.flat_map { |_, b| JSON.parse(b)["errors"] }.map { |e| e.dig("exceptions", 0, "value") }

    private

    # :keep answers every request on one connection; :stale resets a kept connection's second request unanswered.
    def serve(s)
      return s.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii")) if @mode == :reset

      sleep(2) if @mode == :slow_accept

      served = 0
      loop do
        head = +""
        head << s.readpartial(4096) until head.include?("\r\n\r\n")
        head, body = head.split("\r\n\r\n", 2)
        length = head[/content-length: *(\d+)/i, 1].to_i
        body = body.b
        body << s.read(length - body.bytesize) if body.bytesize < length
        path = head[/\A\w+ ([^ ?]+)/, 1]
        @seen << [path, head.match?(/content-encoding: *gzip/i) ? Zlib.gunzip(body) : body]
        served += 1
        break s.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii")) if @mode == :stale && served == 2
        break answer(s, path) unless %i[keep stale].include?(@mode)

        reply(s, path.start_with?("/v1/batch", "/v1/errors") ? 202 : 200, "", close: false)
      end
    rescue StandardError
      nil
    ensure
      s.close
      @ended << 1
    end

    def answer(s, path)
      case @mode
      when :ok, :slow_accept then reply(s, path.start_with?("/v1/batch", "/v1/errors") ? 202 : 200)
      when :stall
        s.write("HTTP/1.1 202 X\r\nContent-Type: application/json\r\nContent-Length: 1024\r\n\r\n")
        sleep(2)
      when :slow then sleep(10) && reply(s, 200)
      when :garbage then s.write("\x00\xFFnot http at all\r\n\r\n".b)
      when 429 then reply(s, 429, "Retry-After: 60\r\n")
      when 413 then sleep(0.03) && reply(s, 413) # each split half costs a round trip; close must still keep its budget
      when :drip
        s.write("HTTP/1.1 202 X\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n")
        100.times { sleep(0.1) && s.write(" ") }
      else reply(s, @mode)
      end
    end

    def reply(s, status, extra = "", close: true)
      s.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n#{extra}Content-Length: 2\r\n#{"Connection: close\r\n" if close}\r\n{}")
    end
  end

  APP = lambda do |env|
    client = env["tasalio.client"]
    client&.track("page_viewed")
    client&.logger&.info("handled #{env["PATH_INFO"]}")
    case env["PATH_INFO"]
    when "/missing" then [404, {}, ["no"]]
    when "/boom" then raise ArgumentError, "app broke"
    else [200, {}, ["ok"]]
    end
  end

  def call(app, path, client = nil)
    app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => path, "HTTP_HOST" => "app.test", "tasalio.client" => client)[0]
  rescue ArgumentError
    :raised
  end

  def run_requests(app, client = nil)
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    statuses = 100.times.map { |i| call(app, %w[/ok /missing /boom][i % 3], client) }
    [statuses, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t]
  end

  [:down, :slow, 500, 429, 413, :reset, :garbage].each do |mode|
    define_method("test_ingest_#{mode}") do
      stub = Stub.new(mode)
      client = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, flush_interval_ms: 50, flush_at: 10, shutdown_timeout_ms: 500)
      app = Tasalio::Middleware.new(APP, client)
      run_requests(APP) # warm up
      base_statuses, base = run_requests(APP)
      statuses, took = run_requests(app, client)
      assert_equal base_statuses, statuses, "the app answers as it would without the SDK"
      assert_operator (took - base) / 100, :<, 0.005, "added latency per request"

      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_equal 1, client.with_heartbeat("tok") { 1 }
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, :<, 0.05, "a heartbeat never waits on the ingest"

      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      refute client.close
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, :<, 2.0, "close is bounded"
    ensure
      stub&.close
    end
  end

  # The rows of responses.json that a fault of the mock ingest plays: nothing was stored, so the record is kept and
  # goes again. A kept-alive connection the ingest closed is the one case retried at once, inside the same request.
  FAULTS = { "hang" => :slow, "drip" => :drip, "headers-then-stall" => :stall, "reset" => :reset, "garbage" => :garbage,
             "slow-accept" => :slow_accept, "close-idle-sockets" => :stale }.freeze
  JSON.parse(File.read(File.expand_path("../spec/fixtures/responses.json", __dir__)))["cases"].select { |c| c["fault"] }.each do |c|
    define_method("test_fault: #{c["name"]}") do
      stub = Stub.new(FAULTS.fetch(c["fault"]))
      client = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, flush_interval_ms: 60_000, request_timeout_ms: 300,
                                   logger: Logger.new(nil))
      client.instance_variable_get(:@config).join(2)
      client.track("kept")
      assert_equal "retry", c["action"]
      if c["wait"] == 0
        assert client.flush, "retried at once on a new connection"
        assert_operator stub.connections, :>=, 2
      else
        refute client.flush(600), "nothing was stored"
        stub.mode = :ok
        assert client.flush(3000), "the record was kept and goes again"
      end
      names = stub.seen.select { |p, _| p == "/v1/batch" }.flat_map { |_, b| JSON.parse(b)["batch"] }.map { |e| e["name"] }
      assert_equal ["kept"], names.uniq, "the same record, sent again after the fault"
    ensure
      stub&.close
    end
  end

  def test_a_dripping_ingest_is_cut_off_at_request_timeout_ms
    stub = Stub.new(:drip)
    client = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, request_timeout_ms: 500)
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(Timeout::Error) { client.transport.request("POST", "/v1/batch", {}, "{}") }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, :<, 0.75, "one deadline per request, however slowly the body comes"
  ensure
    stub&.close
  end

  def test_one_kept_alive_connection_serves_every_flush
    stub = Stub.new(:keep)
    client = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, flush_interval_ms: 60_000)
    10.times do |i|
      client.capture_message("flush #{i}")
      assert client.flush
    end
    assert client.close
    assert_equal 10, stub.messages.size
    assert_equal 1, stub.connections
  ensure
    stub&.close
  end

  def test_close_closes_the_kept_connection
    stub = Stub.new(:keep)
    client = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, flush_interval_ms: 60_000)
    client.capture_message("before close")
    assert client.close
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    sleep(0.01) until stub.ended == stub.connections || Process.clock_gettime(Process::CLOCK_MONOTONIC) - t > 2
    assert_equal [1, 1], [stub.connections, stub.ended]
  ensure
    stub&.close
  end

  def test_a_kept_connection_the_ingest_dropped_is_retried_once_on_a_new_one
    stub = Stub.new(:stale)
    client = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, flush_interval_ms: 60_000)
    3.times { assert_equal 202, client.transport.request("POST", "/v1/batch", {}, "{}")[0] }
  ensure
    stub&.close
  end

  def test_ok_ingest_receives_everything
    stub = Stub.new(:ok)
    client = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, flush_interval_ms: 60_000)
    statuses, = run_requests(Tasalio::Middleware.new(APP, client), client)
    assert_equal 33, statuses.count(:raised)
    assert client.close
    assert_equal ["app broke"] * 33, stub.messages, "each anonymous request is an actor of its own"
  ensure
    stub&.close
  end

  # Puma cluster with preload_app!: records queued in the master are not sent again by its workers.
  def test_forked_workers_send_only_their_own_records
    skip "no fork on this platform" unless Process.respond_to?(:fork)

    stub = Stub.new(:ok)
    client = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, flush_interval_ms: 60_000)
    client.capture_message("queued in master")
    pids = 2.times.map do |i|
      fork do
        client.capture_message("from worker #{i}")
        exit!(client.flush(3000) ? 0 : 1)
      end
    end
    pids.each do |pid|
      Process.wait(pid)
      assert $?.success?, "worker flush"
    end
    client.capture_message("master after fork")
    assert client.close
    assert_equal ["from worker 0", "from worker 1", "master after fork", "queued in master"], stub.messages.sort
  ensure
    stub&.close
  end

  def ruby(script, url)
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    _, status = Process.wait2(spawn(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script, url, err: File::NULL))
    [status, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t]
  end

  def test_exit_is_bounded_when_the_ingest_hangs
    stub = Stub.new(:slow)
    boot = 'require "tasalio"; Tasalio.init(key: "tsl_sk_test", host: ARGV[0], shutdown_timeout_ms: 1000)'
    _, base = ruby("#{boot}; exit", stub.url)
    status, took = ruby("#{boot}; Tasalio.capture_message(\"bye\"); Tasalio.logger.info(\"bye\")", stub.url)
    assert status.success?
    assert_operator took - base, :<, 1.5, "exit waits at most shutdown_timeout_ms"
  ensure
    stub&.close
  end

  BOOT = 'require "tasalio"; Tasalio.init(key: "tsl_sk_test", host: ARGV[0], flush_interval_ms: 60_000, %s); Tasalio.client.instance_variable_get(:@config).join; '

  def test_handle_signals_false_leaves_the_queue_unsent_on_a_signal
    stub = Stub.new(:ok)
    ruby(format(BOOT, "handle_signals: false") + 'Tasalio.capture_message("unsent"); Process.kill("TERM", Process.pid); sleep 5', stub.url)
    ruby(format(BOOT, "handle_signals: true") + 'Tasalio.capture_message("sent"); Process.kill("INT", Process.pid); sleep 5', stub.url)
    assert_equal ["sent"], stub.messages
  ensure
    stub&.close
  end

  def test_exit_bang_flushes_the_queue
    stub = Stub.new(:ok)
    ruby(format(BOOT, "debug: false") + 'Tasalio.capture_message("before exit!"); exit!(0)', stub.url)
    assert_equal ["before exit!"], stub.messages
  ensure
    stub&.close
  end

  # Section 11: a run still open when the process exits fails, exit! sends its code, a signal is a fail with none.
  def test_a_heartbeat_run_the_process_ends_is_closed_on_the_way_out
    stub = Stub.new(:ok)
    ruby(format(BOOT, "debug: false") + 'Thread.new { Tasalio.with_heartbeat("open-run") { sleep } }; sleep 0.2', stub.url)
    ruby(format(BOOT, "debug: false") + 'Tasalio.with_heartbeat("hard-exit") { exit!(9) }', stub.url)
    ruby(format(BOOT, "debug: false") + 'Tasalio.with_heartbeat("killed") { Process.kill("TERM", Process.pid); sleep 5 }', stub.url)
    sent = stub.seen.select { |p, _| p == "/v1/check-ins" }.map { |_, b| JSON.parse(b).values_at("handle", "status", "exitCode") }
    assert_equal [["open-run", "start", nil], ["open-run", "fail", nil], ["hard-exit", "start", nil], ["hard-exit", "fail", 9],
                  ["killed", "start", nil], ["killed", "fail", nil]], sent
  ensure
    stub&.close
  end

  # Section 16.3: the child gets its own lock and no heartbeats; the child of a closed client stays closed.
  if Process.respond_to?(:fork)
    def test_a_forked_child_starts_clean_and_a_closed_client_stays_closed
      stub = Stub.new(:ok)
      client = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, flush_interval_ms: 60_000)
      closed = Tasalio::Client.new(key: "tsl_sk_test", host: stub.url, flush_interval_ms: 60_000)
      closed.close
      client.start_heartbeat("parent-worker")
      held = client.instance_variable_get(:@lock)
      held.lock
      pid = fork do
        [client, closed].each(&:after_fork)
        ok = client.transport.next_beat.nil? && !client.capture_message("from the child").empty? && client.flush(3000) &&
             closed.capture_message("from a closed client").empty? && !closed.flush
        exit!(ok ? 0 : 1)
      end
      held.unlock
      Process.wait(pid)
      assert $?.success?
      refute_nil client.transport.next_beat, "the parent keeps its own"
      assert client.close
      assert_equal ["from the child"], stub.messages
    ensure
      stub&.close
    end
  end

  def test_concurrent_init_builds_one_client
    stub = Stub.new(:ok)
    script = 'require "tasalio"; ids = 8.times.map { Thread.new { Tasalio.init(key: "tsl_sk_test", host: ARGV[0]).object_id } }.map(&:value); exit(ids.uniq.size)'
    status, = ruby(script, stub.url)
    assert_equal 1, status.exitstatus
  ensure
    stub&.close
  end

  def test_a_crash_is_reported_and_the_process_still_dies
    stub = Stub.new(:ok)
    status, = ruby('require "tasalio"; Tasalio.init(key: "tsl_sk_test", host: ARGV[0]); raise "crashed"', stub.url)
    assert_equal 1, status.exitstatus
    assert_equal ["crashed"], stub.messages
  ensure
    stub&.close
  end
end
