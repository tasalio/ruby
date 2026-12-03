# frozen_string_literal: true

require_relative "helper"

# Runs every spec fixture case for this SDK's capabilities against the public API, with a scripted transport.
# Only what reaches the wire is asserted.
class FixturesTest < Minitest::Test
  SPEC = File.expand_path("../spec", __dir__)
  MANIFEST = JSON.parse(File.read(File.expand_path("../tasalio-spec.json", __dir__)))
  CAPS = MANIFEST["capabilities"]

  class Script
    attr_reader :requests

    def initialize(respond, config, config_status, mode)
      @respond = (respond || []).dup
      @config = config || {}
      @config_status = config_status || 200
      @mode = mode
      @requests = []
      @lock = Mutex.new
    end

    def call(method, url, headers, body, timeout)
      raise "transport throws" if @mode == "throws"

      if @mode == "unreachableHost"
        sleep timeout
        raise Timeout::Error, "unreachable"
      end
      uri = URI(url)
      return [@config_status, {}, JSON.generate(@config)] if uri.path == "/v1/config"

      raw = headers["Content-Encoding"] == "gzip" ? Zlib.gunzip(body) : body
      parsed = begin
        raw && JSON.parse(raw)
      rescue JSON::ParserError
        raw
      end
      @lock.synchronize do
        @requests << { "method" => method, "path" => uri.path, "query" => URI.decode_www_form(uri.query.to_s).to_h,
                       "headers" => headers, "body" => parsed }
        i = @respond.index { |r| r["endpoint"].nil? || r["endpoint"] == uri.path }
        r = i && @respond.delete_at(i)
        raise Errno::ECONNREFUSED if r && r["status"].zero?
        next [r["status"], r["headers"] || {}, r.key?("body") ? JSON.generate(r["body"]) : ""] if r

        if %w[/v1/batch /v1/errors].include?(uri.path)
          [202, {}, JSON.generate("received" => 1, "rejected" => 0, "errors" => [])]
        else
          [200, {}, "{}"]
        end
      end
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

  module FakeNet
    def connect = Thread.current[:fake_net] ? nil : super

    def request(req, body = nil, &block)
      return super unless (log = Thread.current[:fake_net])

      log << { "url" => "https://#{address}#{req.path}", "headers" => req.each_header.to_h }
      res = Net::HTTPOK.new("1.1", "200", "OK")
      res.instance_variable_set(:@read, true)
      res.instance_variable_set(:@body, "")
      res
    end
  end
  Net::HTTP.prepend(FakeNet)
  Net::HTTP.prepend(Tasalio::NetHTTP)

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
      else raise "unknown hostile kind #{kind}"
      end
    end
  end

  def self.camel_to_snake(name) = name.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase

  def self.load_cases
    out = []
    %w[scenarios otlp heartbeats config].each do |file|
      JSON.parse(File.read("#{SPEC}/fixtures/#{file}.json"))["scenarios"].each { |c| out << [file, c] }
    end
    JSON.parse(File.read("#{SPEC}/fixtures/hostile.json"))["cases"].each { |c| out << ["hostile", c] }
    out
  end

  load_cases.each do |file, kase|
    next unless CAPS.include?(kase["capability"])

    define_method("test_#{file}: #{kase["name"]}") do
      skip MANIFEST["skipped"][kase["name"]] if MANIFEST["skipped"].key?(kase["name"])

      Runner.new(self, kase).run
    end
  end

  class Runner
    def initialize(test, kase)
      @t = test
      @case = kase
      @hostile = kase.key?("kinds") || kase["steps"]&.any? { |s| s.to_s.include?("hostile(") } || kase["host"] || kase["options"].to_s.include?("hostile(")
      @fake = []
      @memo = {}
    end

    def run
      raw = @case["options"]
      raw = materialize(raw)
      @mode = (Hash === raw && raw.delete("$runtime"))
      names = @case["clients"] || ["main"]
      @scripts = {}
      @logs = {}
      @clients = names.to_h do |name|
        script = Script.new(@case["respond"], @case["config"], @case["configStatus"], Hash === raw ? (raw["transport"] || @mode) : nil)
        log = Log.new(Hash === raw && raw["logger"] == "throws")
        @scripts[name] = script
        @logs[name] = log
        [name, Tasalio::Client.new(options(raw, script, log))]
      end
      @clients.each_value { |c| c.instance_variable_get(:@config)&.join(3) }
      Tasalio.instance_variable_set(:@client, @clients.values.first)
      Thread.current[:fake_net] = @fake
      run_steps(@case["steps"] || [])
      check_host(@case["host"]) if @case["host"]
      @closing&.join(5)
      check(@case["expect"] || {})
    ensure
      Thread.current[:fake_net] = nil
      Tasalio.instance_variable_set(:@client, nil)
      @clients&.each_value { |c| c.close(50) }
    end

    def options(raw, script, log)
      return nil if raw.nil? && @case.key?("options")

      opts = { key: "tsl_sk_test", host: "https://ingest.test", flush_interval_ms: 60_000, transport: script, logger: log }
      (Hash === raw ? raw : {}).each do |k, v|
        case k
        when "writeKey" then opts[:key] = v
        when "shutdownTimeout" then opts[:shutdown_timeout_ms] = v
        when "hooks" then hooks(v, opts)
        when "logger", "transport" then nil
        when "onError" then opts[:on_error] = v
        else opts[FixturesTest.camel_to_snake(k).to_sym] = v
        end
      end
      opts
    end

    def hooks(kind, opts)
      if kind == "poisonProperty"
        opts[:before_track] = ->(e) { e["poison"] = Float::NAN if e["name"] == "poison"; e }
      else
        %i[before_send before_track before_breadcrumb before_send_log before_send_span].each { |h| opts[h] = ->(_) { raise "hook throws" } }
      end
    end

    def materialize(value)
      case value
      when Array then value.map { |v| materialize(v) }
      when Hash then value.transform_values { |v| materialize(v) }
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
      when "hostFetch" then host_fetch(args[0])
      when /\Alogger\.(\w+)\z/ then client.logger.public_send(Regexp.last_match(1), *args)
      when "close"
        return client.close(*args) unless step["await"] == false

        @closing = Thread.new { client.close(*args) }
        sleep 0.001 until client.closing?
        nil
      when "awaitClose" then @closing.value
      when "scope"
        scope = client.scope
        nested.each { |s| m = FixturesTest.camel_to_snake(s["do"]); scope.public_send(m, *materialize(s["args"] || [])) if scope.respond_to?(m) }
        nil
      else
        method = FixturesTest.camel_to_snake(step["do"])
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

    def host_fetch(url)
      uri = URI(url)
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https") { |http| http.request(Net::HTTP::Get.new(uri)) }
      nil
    end

    # Net::HTTP is Ruby's host function: through the wrapper it must return the same response and raise the same error.
    def check_host(hosts)
      return unless hosts.any? { |h| h.start_with?("fetch") }

      Thread.current[:fake_net] = []
      res = Net::HTTP.start("api.example", 443, use_ssl: true) { |http| http.request(Net::HTTP::Get.new("/ok")) }
      @t.assert_equal "200", res.code
      Thread.current[:fake_net] = nil
      @t.assert_raises(Errno::ECONNREFUSED, SocketError, Net::OpenTimeout) { Net::HTTP.get(URI("http://127.0.0.1:9/")) }
    end

    # Wire items, flattened as the fixtures describe them.
    def items(client_name, endpoint, field)
      out = []
      @scripts[client_name].requests.each do |r|
        body = r["body"]
        case field
        when "checkIn"
          next unless r["path"].start_with?("/v1/check-ins/")

          token, signal = r["path"].delete_prefix("/v1/check-ins/").split("/", 2)
          out << { "token" => token, "signal" => signal.to_s, "rid" => r["query"]["rid"], "body" => body.to_s }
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
      (expect["requests"] || {}).each do |endpoint, n|
        got = @scripts[main].requests.count { |r| r["path"] == endpoint && records?(r) }
        @t.assert_equal n, got, "requests to #{endpoint}"
      end
      (expect["sent"] || []).each { |e| @t.assert find(e), "sent: #{JSON.generate(e)}\nwire: #{wire(e)}" }
      (expect["notSent"] || []).each { |e| @t.refute find(e), "not sent: #{JSON.generate(e)}" }
      (expect["errorCount"] || {}).each do |message, n|
        got = items(main, "/v1/errors", "item").count { |i| i.dig("exceptions", 0, "value") == message }
        @t.assert_equal n, got, "occurrences of #{message}"
      end
      (expect["report"] || []).each do |want|
        reports = @scripts[main].requests.flat_map { |r| (Hash === r["body"] && r["body"].dig("client_report", "discarded")) || [] }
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

    def wire(entry)
      field = (%w[item identify checkIn] & entry.keys).first
      JSON.generate(items(entry["client"] || @clients.keys.first, entry["endpoint"], field)).byteslice(0, 3000)
    end

    def find(entry)
      field = (%w[item identify checkIn] & entry.keys).first
      candidates = items(entry["client"] || @clients.keys.first, entry["endpoint"], field)
      found = candidates.find do |c|
        match?(entry[field], c) &&
          (entry["differs"] || {}).all? { |k, label| !blank?(c[k]) && c[k] != @memo[label] } &&
          (entry["same"] || {}).all? { |k, label| !blank?(c[k]) && c[k] == @memo[label] } &&
          (!entry["maxTopLevelKeys"] || entry["maxTopLevelKeys"]["of"].flat_map { |f| (c[f] || {}).keys }.uniq.size <= entry["maxTopLevelKeys"]["max"])
      end
      (entry["capture"] || {}).each { |k, label| @memo[label] = found[k] } if found
      found
    end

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

        Hash === got && want.all? { |k, v| match?(v, got[k]) }
      when Array then Array === got && want.each_with_index.all? { |v, i| match?(v, got[i]) }
      else want == got
      end
    end
  end
end
