# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest"
require "json"
require "zlib"
require "socket"
require "open3"
require "rbconfig"
require "rails"
require "tasalio"
require "tasalio/rails"
require "tasalio/sidekiq"
require "fugit" # what sidekiq-cron and Solid Queue read a schedule with

# Runs one spec fixture case against the public API with a scripted transport. Only what reaches the wire is asserted.
# test/fixtures_test.rb defines a test per case; test/fixture_child.rb runs the cases that need a process of their own.
module FixtureRunner
  SPEC = File.expand_path("../spec", __dir__)
  MANIFEST = JSON.parse(File.read(File.expand_path("../tasalio-spec.json", __dir__)))
  CAPS = MANIFEST["capabilities"]
  INGEST = %w[/v1/batch /v1/errors /v1/logs /v1/traces /v1/check-ins].freeze

  # The fixtures' clock: `advance` moves it, and the waits between a ping's attempts run on it.
  class FakeClock
    attr_accessor :now

    def initialize = @now = 0.0
    def sleep(seconds) = @now += seconds
  end

  class Script
    attr_reader :requests
    attr_accessor :chatty

    def initialize(respond, config, config_status, mode)
      @respond = (respond || []).dup
      @config = config || {}
      @config_status = config_status || 200
      @mode = mode
      @requests = []
      @lock = Mutex.new
      @held = ConditionVariable.new
    end

    # A delayed answer is held until the scenario reaches its flush or close, so a call that waits on it is caught.
    def release
      @lock.synchronize do
        @released = true
        @held.broadcast
      end
    end

    def call(method, url, headers, body, timeout)
      raise "transport throws" if @mode == "throws"

      if @mode == "unreachableHost"
        sleep timeout
        raise Timeout::Error, "unreachable"
      end
      uri = URI(url)
      @chatty&.debug("#{method} #{uri.path}")
      return [@config_status, {}, JSON.generate(@config).gsub('"$lib"', '"tasalio-ruby"')] if uri.path == "/v1/config"

      raw = headers["Content-Encoding"] == "gzip" ? Zlib.gunzip(body) : body
      @lock.synchronize do
        @requests << FixtureRunner.recorded(method, uri, headers, raw)
        i = @respond.index { |r| r["endpoint"].nil? || r["endpoint"] == uri.path }
        r = i && @respond.delete_at(i)
        @held.wait(@lock, r["delayMs"] / 1000.0) if r && r["delayMs"] && !@released
        raise Timeout::Error, "no answer" if r && r["status"].zero?
        next [r["status"], r["headers"] || {}, r.key?("body") ? JSON.generate(r["body"]) : ""] if r

        FixtureRunner.accepted(uri.path)
      end
    end
  end

  def self.recorded(method, uri, headers, raw)
    text = raw.to_s.dup.force_encoding(Encoding::UTF_8)
    parsed = begin
      raw && JSON.parse(text)
    rescue JSON::ParserError
      raw
    end
    { "method" => method, "path" => uri.path, "query" => URI.decode_www_form(uri.query.to_s).to_h, "headers" => headers,
      "body" => parsed, "raw" => text, "strict" => raw.nil? || (text.valid_encoding? && (!text.start_with?("{") || Hash === parsed)) }
  end

  def self.accepted(path)
    if %w[/v1/batch /v1/errors].include?(path)
      [202, {}, JSON.generate("received" => 1, "rejected" => 0, "errors" => [])]
    else
      [200, {}, path.start_with?("/v1/check-ins") ? '{"ok":true}' : "{}"]
    end
  end

  # A real ingest on a local port, for a scenario that ends its own process: it records what a child SDK sends.
  class Recorder
    attr_reader :requests, :url

    def initialize
      @requests = []
      @server = TCPServer.new("127.0.0.1", 0)
      @url = "http://127.0.0.1:#{@server.addr[1]}"
      Thread.new do
        loop { Thread.new(@server.accept) { |s| serve(s) } }
      rescue IOError
        nil
      end
    end

    def close = @server.close

    private

    def serve(socket)
      loop do
        head = +""
        head << socket.readpartial(4096) until head.include?("\r\n\r\n")
        head, body = head.split("\r\n\r\n", 2)
        length = head[/content-length: *(\d+)/i, 1].to_i
        body = body.b
        body << socket.read(length - body.bytesize) if body.bytesize < length
        method, target = head.split(" ", 3)
        uri = URI("http://ingest.test#{target}")
        headers = head.lines.drop(1).to_h { |l| l.chomp.split(": ", 2) }
        @requests << FixtureRunner.recorded(method, uri, headers, head.match?(/content-encoding: *gzip/i) ? Zlib.gunzip(body) : body)
        status, _, answer = uri.path == "/v1/config" ? [200, {}, "{}"] : FixtureRunner.accepted(uri.path)
        socket.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{answer.bytesize}\r\n\r\n#{answer}")
      end
    rescue StandardError
      nil
    ensure
      socket.close
    end
  end

  class Log
    attr_reader :lines

    def initialize(throws = false)
      @lines = []
      @throws = throws
    end

    %i[debug info warn error fatal].each do |level|
      define_method(level) do |msg = nil|
        raise "logger throws" if @throws

        @lines << [level.to_s, msg]
      end
    end
  end

  # The app's own requests are answered here; the SDK's go on to the network (the unresolvableHost runtime).
  module FakeNet
    def connect = Thread.current[:fake_net] && !Thread.current[:tasalio_internal] ? nil : super

    def request(req, body = nil, &block)
      log = Thread.current[:fake_net]
      return super if log.nil? || Thread.current[:tasalio_internal]

      log << { "url" => "https://#{address}#{req.path}", "headers" => req.each_header.to_h }
      res = Net::HTTPOK.new("1.1", "200", "OK")
      res.instance_variable_set(:@read, true)
      res.instance_variable_set(:@body, "")
      res
    end
  end
  unless Net::HTTP.frozen? # the frozenGlobals runtime
    Net::HTTP.prepend(FakeNet)
    Net::HTTP.prepend(Tasalio::NetHTTP)
  end

  # Name resolution for the ingest host never answers.
  module HangingResolver
    def initialize(host, *, **)
      sleep if host == "unresolvable.test"
      super
    end
  end
  TCPSocket.prepend(HangingResolver)

  module Hostile
    class Throwing < BasicObject
      def method_missing(*) = ::Kernel.raise("hostile accessor")
      def respond_to_missing?(*) = ::Kernel.raise("hostile accessor")
    end

    class Replicating
      def to_s = Replicating.new
      def to_json(*) = Replicating.new.to_json
      def inspect = Replicating.new
    end

    class SideEffect
      class << self
        attr_accessor :calls
      end
      self.calls = 0
      %i[to_s inspect to_json as_json method_missing].each do |hook|
        define_method(hook) do |*|
          SideEffect.calls += 1
          "side effect"
        end
      end
    end

    def self.make(kind)
      case kind
      when "cycle" then h = { "a" => {} }; h["a"]["b"] = h; h["list"] = [h]; h
      when "throwing_accessor" then Throwing.new
      when "self_replicating" then Replicating.new
      when "no_json_form" then { "nan" => Float::NAN, "inf" => Float::INFINITY, "proc" => -> {}, "io" => $stdout, "big" => 2**100 }
      when "deep" then (1..20_000).reduce({}) { |inner, _| { "d" => inner } }
      when "huge" then "x" * 5_000_000
      when "bad_text" then (+"\xff\xfe\xfd").force_encoding(Encoding::UTF_8)
      when "null" then nil
      when "integer" then 42
      when "object" then {}
      when "list_of_null" then [nil]
      when "side_effect" then SideEffect.new
      when "huge_stack" then RuntimeError.new("boom").tap { |e| e.set_backtrace(["x" * 10_000_000]) }
      when "huge_sql" then "SELECT * FROM orders WHERE id IN (#{"1234, " * 170_000}0)"
      else raise "unknown hostile kind #{kind}"
      end
    end
  end

  def self.camel_to_snake(name) = name.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase

  def self.load_cases
    out = []
    %w[scenarios otlp heartbeats config redaction consent].each do |file|
      JSON.parse(File.read("#{SPEC}/fixtures/#{file}.json"))["scenarios"].each { |c| out << [file, c] }
    end
    JSON.parse(File.read("#{SPEC}/fixtures/hostile.json"))["cases"].each { |c| out << ["hostile", c] }
    JSON.parse(File.read("#{SPEC}/fixtures/release.json"))["cases"].each { |c| out << ["release", release_case(c)] }
    out.select { |_, c| CAPS.include?(c["capability"]) }
  end

  # release.json as a scenario: an event and an error, started in exactly the case's environment.
  def self.release_case(c)
    { "name" => c["name"], "capability" => c["capability"],
      "options" => (c["options"] || {}).merge("$env" => c["env"], "$wholeEnv" => true),
      "steps" => [{ "do" => "track", "args" => ["a"] }, { "do" => "captureMessage", "args" => ["b"] }, { "do" => "flush" }],
      "expect" => { "sent" => [{ "endpoint" => "/v1/batch", "item" => { "name" => "a", "context" => { "release" => c["release"] } } },
                               { "endpoint" => "/v1/errors", "item" => { "release" => c["release"] } }] } }
  end

  def self.find(file, name) = load_cases.find { |f, c| f == file && c["name"] == name }&.last

  # signal and crash end the process, and frozen globals cannot be thawed: those cases run in test/fixture_child.rb.
  def self.child_mode(kase)
    return "frozen" if Hash === kase["options"] && kase["options"]["$runtime"] == "frozenGlobals"

    "process" if JSON.generate(kase["steps"] || []).match?(/"do":"(signal|crash)"/)
  end

  class Runner
    def initialize(test, file, kase)
      @t = test
      @file = file
      @case = kase
      @hostile = kase.key?("kinds") || kase["steps"]&.any? { |s| s.to_s.include?("hostile(") } || kase["host"] || kase["options"].to_s.include?("hostile(")
      @fake = []
      @memo = {}
    end

    def run
      raw = @case["options"]
      raw = materialize(raw)
      @mode = (Hash === raw && raw.delete("$runtime"))
      env = Hash === raw && raw.delete("$env")
      whole = Hash === raw && raw.delete("$wholeEnv")
      was = ENV.to_h
      ENV.replace(whole ? env : was.merge(env)) if env
      @clock = FakeClock.new if @file == "heartbeats" || JSON.generate(@case["steps"] || []).include?('"do":"advance"')
      names = @case["clients"] || ["main"]
      @scripts = {}
      @logs = {}
      Hostile::SideEffect.calls = 0
      @clients = names.to_h do |name|
        script = Script.new(@case["respond"], @case["config"], @case["configStatus"], Hash === raw ? (raw["transport"] || @mode) : nil)
        log = Log.new(Hash === raw && raw["logger"] == "throws")
        @scripts[name] = script
        @logs[name] = log
        client = Tasalio::Client.new(options(raw, script, log))
        @hooked&.target = client.logger
        script.chatty = client.logger if @mode == "chattyHttp"
        [name, client]
      end
      ENV.replace(was) if env
      @clients.each_value { |c| c.instance_variable_get(:@config)&.join(@mode == "unresolvableHost" ? 0.05 : 3) }
      Tasalio.instance_variable_set(:@client, @clients.values.first)
      Tasalio.send(:install, @clients.values.first) if @mode == "frozenGlobals"
      Thread.current[:fake_net] = @fake
      run_steps(@case["steps"] || [])
      check_host(@case["host"]) if @case["host"]
      @closing&.join(5)
      check(@case["expect"] || {})
    ensure
      ENV.replace(was) if env
      Thread.current[:fake_net] = nil
      Tasalio.instance_variable_set(:@client, nil)
      @scripts&.each_value(&:release)
      @clients&.each_value { |c| c.close(50) }
    end

    # The SDK's own messages, sent to the logger it hooks.
    class Hooked
      attr_writer :target

      %i[debug info warn error fatal].each { |level| define_method(level) { |message = nil| @target&.public_send(level, message) } }
    end

    def options(raw, script, log)
      return nil if raw.nil? && @case.key?("options")

      opts = { key: "tsl_sk_test", host: "https://ingest.test", flush_interval_ms: 60_000, transport: script, logger: log }
      opts[:clock] = @clock if @clock
      opts[:shutdown_timeout_ms] = 10_000 if @file == "heartbeats" # a flush covers a ping's three attempts
      opts.merge!(host: "http://unresolvable.test", transport: nil) if @mode == "unresolvableHost"
      (Hash === raw ? raw : {}).each do |k, v|
        case k
        when "hooks" then hooks(v, opts)
        when "logger" then opts[:logger] = @hooked = Hooked.new if v == "hooked"
        when "transport" then nil
        when "onError" then opts[:on_error] = v
        else opts[FixtureRunner.camel_to_snake(k).to_sym] = v
        end
      end
      # A Ruby app names its scheduled jobs' heartbeats in the heartbeats hash.
      named = (@case["steps"] || []).select { |s| s["do"] == "scheduledJob" && s["args"][2] }.to_h { |s| s["args"].values_at(0, 2) }
      opts[:heartbeats] = named unless named.empty?
      @key = opts[:key]
      opts
    end

    def hooks(kind, opts)
      secret = "paid with xyz_sk_4eC39HqLyjWDarjtT1zdp7dc"
      case kind
      when "poisonProperty" then opts[:before_track] = ->(e) { e["poison"] = Float::NAN if e["name"] == "poison"; e }
      when "addSecret"
        opts[:before_track] = ->(e) { e["payload"]["note"] = secret; e }
        opts[:before_send] = ->(e) { e["exceptions"][0]["value"] = secret; e }
      when "reentrant"
        again = lambda do |record|
          client = @clients.values.first
          client.track("from a hook")
          client.capture_message("from a hook")
          client.flush
          record
        end
        opts[:before_track] = opts[:before_send] = again
      else
        %i[before_send before_track before_breadcrumb before_send_log before_send_span].each { |h| opts[h] = ->(_) { raise "hook throws" } }
      end
    end

    def materialize(value)
      case value
      when Array then value.map { |v| materialize(v) }
      when Hash then value.transform_values { |v| materialize(v) }
      when String then expand(value)
      else value
      end
    end

    def expand(value)
      value = value.gsub(/repeat\((.*?),(\d+)\)/) { $1 * $2.to_i }.gsub("$key") { @key || "tsl_sk_test" }
      case value
      when /\Aerror\((.*)\)\z/m then RuntimeError.new(Regexp.last_match(1))
      when /\Ahostile\((\w+)\)\z/ then Hostile.make(Regexp.last_match(1))
      when /\Aprops\((\d+)\)\z/ then (0...Regexp.last_match(1).to_i).to_h { |i| ["p#{i}", "v#{i}"] }
      when /\Abigint\((\d+)\)\z/ then Regexp.last_match(1).to_i
      else value
      end
    end

    def run_steps(steps)
      value = nil
      steps.each do |step|
        next if step["capability"] && !CAPS.include?(step["capability"])
        next if @child && !%w[track repeat signal crash].include?(step["do"])

        result = step_value(step)
        value = result[1] if result[0] == :value
      end
      value
    end

    def step_value(step)
      client = @clients[step["client"] || @clients.keys.first]
      args = materialize(step["args"] || [])
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = nil
      begin
        result = perform(client, step, args)
        return result if result.is_a?(Array) && result[0] == :value
      rescue Minitest::Assertion
        raise
      rescue StandardError => e
        raise e unless step.key?("throws")

        @t.assert_equal step["throws"], e.message, "#{step["do"]} threw the wrong error"
        return [:done]
      end
      @t.flunk("#{step["do"]} should have thrown #{step["throws"]}") if step.key?("throws")
      @t.assert_equal step["returns"], result, "#{step["do"]} returned #{result.inspect}" if step.key?("returns")
      if step["withinMs"]
        took = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000
        @t.assert_operator took, :<=, step["withinMs"], "#{step["do"]} blocked for #{took.round}ms"
      end
      [:done]
    end

    def perform(client, step, args)
      nested = step["steps"]
      case step["do"]
      when "value" then [:value, args[0]]
      when "instrument" then ActiveSupport::Notifications.instrument("sql.active_record", sql: args[0], name: "Order Load") { nil }
      when "throw" then raise args[0].to_s
      when "yield" then sleep 0.02
      when "withScope" then nested ? client.with_scope { run_steps(nested) } : client.with_scope(*args)
      when "enterScope"
        return client.enter_scope(*args) unless nested

        Fiber.new { client.enter_scope; run_steps(nested) }.resume
      when "scopeFromRequest" then client.enter_scope(client.scope_from_request(*args))
      when "parallel" then step["branches"].map { |b| Thread.new { run_steps(b) } }.each(&:join) && nil
      when "repeat" then args[0].times { run_steps(nested) } && nil
      when "startSpan" then client.start_span(*args) { run_steps(nested || []) }
      when "withHeartbeat" then client.with_heartbeat(*args) { run_steps(nested || []) }
      when "request" then request(client, args[0] || {}, nested)
      when "requestThatThrows" then request_that_throws(client, args[0])
      when "hostFetch" then host_fetch(args[0], args[1])
      when "query" then query(client, args[0])
      when "advance" then advance(client, args[0])
      when "scheduledJob" then scheduled_job(*args.first(2), nested)
      when "startHeartbeat" then (@heartbeat = client.start_heartbeat(*args)) && nil
      when /\Aheartbeat\.(tick|stop)\z/ then @heartbeat.public_send(Regexp.last_match(1))
      when "signal"
        Process.kill(args[0].delete_prefix("SIG"), Process.pid)
        sleep 10
      when "crash" then raise args[0]
      when "flush"
        @scripts.each_value(&:release)
        client.flush(*args)
      when /\Alogger\.(\w+)\z/ then client.logger.public_send(Regexp.last_match(1), *args)
      when "close"
        @scripts.each_value(&:release)
        return client.close(*args) unless step["await"] == false

        @closing = Thread.new { client.close(*args) }
        sleep 0.001 until client.instance_variable_get(:@state) == :closed
        nil
      when "awaitClose" then @closing.value
      when "scope"
        scope = client.scope
        nested.each { |s| m = FixtureRunner.camel_to_snake(s["do"]); scope.public_send(m, *materialize(s["args"] || [])) if scope.respond_to?(m) }
        nil
      else
        method = FixtureRunner.camel_to_snake(step["do"])
        return nil unless client.respond_to?(method)

        client.public_send(method, *args)
      end
    end

    def rack_env(req)
      req = {} unless Hash === req
      env = { "REQUEST_METHOD" => req["method"] || "GET", "PATH_INFO" => req["path"] || "/", "HTTP_HOST" => "app.test",
              "rack.url_scheme" => "https", "SCRIPT_NAME" => "" }
      (req["headers"] || {}).each { |k, v| env["HTTP_#{k.upcase.tr("-", "_")}"] = v }
      env
    end

    def request(client, req, nested)
      ran = false
      app = lambda do |env|
        env["action_dispatch.route_uri_pattern"] = "#{req["route"]}(.:format)" if Hash === req && req["route"]
        run_steps(nested || [])
        ran = true
        [Hash === req ? (req["status"] || 200) : 200, {}, ["ok"]]
      end
      response = Tasalio::Middleware.new(app, client).call(rack_env(req))
      @t.assert ran, "the app's handler ran"
      @t.assert_equal ["ok"], response[2]
      nil
    end

    def request_that_throws(client, message)
      error = RuntimeError.new(message.to_s)
      raised = begin
        Tasalio::Middleware.new(->(_) { raise error }, client).call(rack_env({}))
        nil
      rescue StandardError => e
        e
      end
      @t.assert_same error, raised, "the framework receives the app's own error"
      nil
    end

    # A statement through the ActiveRecord subscriber, inside a request.
    def query(client, sql)
      subscribers = Tasalio::Rails::Notifications.subscribe(client)
      request(client, {}, [{ "do" => "instrument", "args" => [sql] }])
    ensure
      subscribers&.each { |s| ActiveSupport::Notifications.unsubscribe(s) }
    end

    # Moves the clock a second at a time, stopping at each moment a heartbeat is due, and makes the sender's pass on
    # each, within what is left of the window, as its timer would.
    def advance(client, ms)
      target = @clock.now + (ms / 1000.0)
      while @clock.now < target
        step = [@clock.now + 1, target].min
        while (due = client.transport.next_beat) && due <= step
          @clock.now = due
          client.transport.beat
        end
        @clock.now = step
        client.transport.flush(target - step, background: true)
      end
      nil
    end

    # One run of a sidekiq-cron job: enqueued under Tasalio.scheduled with its schedule, then worked.
    def scheduled_job(name, schedule, nested)
      job = { "class" => name, "args" => [] }
      Tasalio.scheduled(name, Hash === schedule ? schedule["every"] : schedule) do
        Tasalio::Sidekiq::ClientMiddleware.new.call(nil, job, "default", nil) { nil }
      end
      Tasalio::Sidekiq::ServerMiddleware.new.call(nil, job, "default") { run_steps(nested || []) }
      nil
    end

    def host_fetch(url, headers)
      uri = URI(url)
      req = Net::HTTP::Get.new(uri)
      (headers || {}).each { |k, v| req[k] = v }
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https") { |http| http.request(req) }
      nil
    end

    # Net::HTTP is Ruby's host function: through the wrapper it must return the same response and raise the same error.
    def check_host(hosts)
      return unless hosts.any? { |h| h.start_with?("fetch") }

      unless Net::HTTP.frozen?
        Thread.current[:fake_net] = []
        res = Net::HTTP.start("api.example", 443, use_ssl: true) { |http| http.request(Net::HTTP::Get.new("/ok")) }
        @t.assert_equal "200", res.code
      end
      Thread.current[:fake_net] = nil
      @t.assert_raises(Errno::ECONNREFUSED, SocketError, Net::OpenTimeout) { Net::HTTP.get(URI("http://127.0.0.1:9/")) }
    end

    # Wire items, flattened as the fixtures describe them.
    def items(client_name, endpoint, field)
      out = []
      @scripts[client_name].requests.each do |r|
        body = r["body"]
        case field
        when "checkIn" then out << body if r["path"] == "/v1/check-ins" && Hash === body
        when "ping"
          next unless r["path"].start_with?("/v1/check-ins/")

          token, signal = r["path"].delete_prefix("/v1/check-ins/").split("/", 2)
          out << { "token" => token, "signal" => signal.to_s, "rid" => r["query"]["rid"], "body" => r["raw"],
                   "authorization" => r["headers"]["Authorization"] }
        when "identify"
          out.concat(body["identify"] || []) if r["path"] == endpoint
        else
          next unless r["path"] == endpoint && Hash === body

          case endpoint
          when "/v1/batch" then out.concat(body["batch"] || [])
          when "/v1/errors" then out.concat(body["errors"] || [])
          when "/v1/logs"
            body["resourceLogs"].each { |rl| rl["scopeLogs"].each { |sl| sl["logRecords"].each { |l| out << flat(l, rl["resource"]) } } }
          when "/v1/traces"
            body["resourceSpans"].each { |rs| rs["scopeSpans"].each { |ss| ss["spans"].each { |s| out << flat(s, rs["resource"]) } } }
          end
        end
      end
      out
    end

    def flat(record, resource)
      out = record.merge("attributes" => kv(record["attributes"]), "resource" => kv(resource["attributes"]))
      out["body"] = record["body"]["stringValue"] if Hash === record["body"]
      out
    end

    def kv(list)
      (list || []).to_h do |a|
        v = a["value"]
        [a["key"], v.key?("intValue") ? v["intValue"].to_i : v.values.first]
      end
    end

    def records?(r)
      b = r["body"]
      return true unless Hash === b
      return !(b["batch"].to_a.empty? && b["identify"].to_a.empty?) if r["path"] == "/v1/batch"
      return !b["errors"].to_a.empty? if r["path"] == "/v1/errors"

      true
    end

    def check(expect)
      main = @clients.keys.first
      requests = @scripts[main].requests
      (expect["requests"] || {}).each do |endpoint, n|
        got = requests.count { |r| r["path"] == endpoint && records?(r) }
        @t.assert_equal n, got, "requests to #{endpoint}"
      end
      (expect["sent"] || []).each { |e| @t.assert find(e), "sent: #{JSON.generate(e)}\nwire: #{wire(e)}" }
      (expect["notSent"] || []).each { |e| @t.refute find(e, ordered: false), "not sent: #{JSON.generate(e)}" }
      (expect["errorCount"] || {}).each do |message, n|
        got = items(main, "/v1/errors", "item").count { |i| i.dig("exceptions", 0, "value") == message }
        @t.assert_equal n, got, "occurrences of #{message}"
      end
      (expect["itemCount"] || {}).each { |endpoint, n| @t.assert_equal n, items(main, endpoint, "item").size, "items sent to #{endpoint}" }
      (expect["bodies"] || {}).each do |endpoint, want|
        bodies = requests.select { |r| r["path"] == endpoint && records?(r) }.map { |r| r["body"] }
        @t.refute_empty bodies, "requests to #{endpoint}"
        bodies.each { |body| @t.assert match?(want, body), "#{endpoint} body #{body}" }
      end
      (expect["neverSent"] || []).each do |secret|
        secret = expand(secret)
        @scripts.each_value { |s| s.requests.each { |r| @t.refute_includes r["raw"], secret, "#{r["path"]} carries a secret" } }
      end
      if expect["first"]
        @t.assert_equal expect["first"], requests.find { |r| INGEST.include?(r["path"]) && records?(r) }&.fetch("path"), "the first request with a record"
      end
      @t.assert_equal expect["sideEffects"], Hostile::SideEffect.calls, "app code run while normalising" if expect.key?("sideEffects")
      @t.assert requests.all? { |r| r["strict"] }, "every body is strict JSON" if expect["strictJson"]
      @t.assert_equal expect["exitCode"], @exit, "the process's exit code" if expect.key?("exitCode")
      (expect["report"] || []).each do |want|
        reports = requests.flat_map { |r| (Hash === r["body"] && r["body"].dig("client_report", "discarded")) || [] }
        @t.assert reports.any? { |got| match?(want, got) }, "report #{want} in #{reports}"
      end
      (expect["hostRequests"] || []).each do |want|
        @t.assert @fake.any? { |got| got["url"] == want["url"] && match?(want["headers"], got["headers"]) }, "host request #{want} in #{@fake}"
      end
      if expect["spanCount"]
        @t.assert_equal expect["spanCount"], items(main, "/v1/traces", "item").size, "spans sent"
      end
      logged = expect["logged"]
      lines = @logs[main].lines
      case logged
      when Array then logged.each { |level| @t.assert lines.any? { |l, _| l == level }, "logged at #{level}: #{lines}" }
      when Hash then @t.assert_equal logged["count"], lines.count { |l, _| l == logged["level"] }, "lines at #{logged["level"]}: #{lines}"
      end
    end

    # A scenario that ends its own process: a child SDK runs the steps against a real local ingest, and what arrived
    # there is checked as any other scenario's requests. Exiting "as it would have" is read off a bare Ruby given the
    # same signal, which on POSIX is the fixture's 143.
    def run_in_child
      recorder = Recorder.new
      child = [RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), File.expand_path("fixture_child.rb", __dir__)]
      _, status = Process.wait2(spawn(*child, "process", @file, @case["name"], recorder.url, err: File::NULL))
      @exit = status.exitstatus || (128 + status.termsig)
      if (signal = @case["steps"].find { |s| s["do"] == "signal" })
        bare = "Process.kill(#{signal["args"][0].delete_prefix("SIG").inspect}, Process.pid); sleep 10"
        _, plain = Process.wait2(spawn(RbConfig.ruby, "-e", bare, err: File::NULL))
        @t.assert_equal [plain.exitstatus, plain.termsig], [status.exitstatus, status.termsig], "the process exits as it would without the SDK"
        @exit = @case.dig("expect", "exitCode") if Gem.win_platform? # no signals there: Ruby's own exit is the reference
      end
      @clients = { "main" => nil }
      @scripts = { "main" => recorder }
      @logs = { "main" => Log.new }
      check(@case["expect"] || {})
    ensure
      recorder&.close
    end

    # In the child: the global client, as an app would have it, with its exit hook installed.
    def run_as_child(url)
      @child = true
      @clients = { "main" => Tasalio.init(key: "tsl_sk_test", host: url, flush_at: 100_000, flush_interval_ms: 60_000) }
      @scripts = {}
      run_steps(@case["steps"])
    end

    def wire(entry)
      field = (%w[item identify checkIn ping] & entry.keys).first
      JSON.generate(items(entry["client"] || @clients.keys.first, entry["endpoint"], field)).byteslice(0, 3000)
    end

    # In heartbeats.json `sent` is ordered: each entry matches an item sent after the one the entry before it matched.
    def find(entry, ordered: @file == "heartbeats")
      field = (%w[item identify checkIn ping] & entry.keys).first
      candidates = items(entry["client"] || @clients.keys.first, entry["endpoint"], field)
      from = ordered ? (@cursor ||= Hash.new(0))[[entry["endpoint"], field]] : 0
      index = (from...candidates.size).find do |i|
        c = candidates[i]
        match?(entry[field], c) &&
          (entry["differs"] || {}).all? { |k, label| !blank?(c[k]) && c[k] != @memo[label] } &&
          (entry["same"] || {}).all? { |k, label| !blank?(c[k]) && c[k] == @memo[label] } &&
          (!entry["maxTopLevelKeys"] || entry["maxTopLevelKeys"]["of"].flat_map { |f| (c[f] || {}).keys }.uniq.size <= entry["maxTopLevelKeys"]["max"])
      end
      return nil unless index

      @cursor[[entry["endpoint"], field]] = index + 1 if ordered
      found = candidates[index]
      (entry["capture"] || {}).each { |k, label| @memo[label] = found[k] }
      found
    end

    def logged?(level, text) = @logs.values.first.lines.any? { |l, m| l == level && m.to_s.include?(text) }

    def blank?(v) = v.nil? || (v.respond_to?(:empty?) && v.empty?)

    def match?(want, got)
      case want
      when nil then blank?(got)
      when "any" then !blank?(got)
      when Hash
        return got.to_s.include?(want["contains"]) if want.key?("contains")
        return Regexp.new(want["pattern"]).match?(got.to_s) if want.key?("pattern")
        return got == @memo[want["equals"]] if want.key?("equals")
        return want.values.all?(&:nil?) if got.nil?

        Hash === got && want.all? { |k, v| match?(v, got.key?(k) ? got[k] : got[k.downcase]) } # header names
      when Array then Array === got && want.each_with_index.all? { |v, i| match?(v, got[i]) }
      else want == got
      end
    end
  end
end
