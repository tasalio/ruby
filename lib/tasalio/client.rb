# frozen_string_literal: true

require "json"
require "logger"
require "securerandom"
require "time"

module Tasalio
  class Client
    DEFAULTS = {
      key: nil, host: "https://in.tasalio.com", enabled: true, debug: false, release: nil, environment: "production",
      service: nil, errors: true, events: true, logs: true, traces: true,
      error_sample_rate: 1.0, event_sample_rate: 1.0, traces_sample_rate: 1.0,
      flush_at: 100, flush_interval_ms: 5000, max_queue_size: 1000, request_timeout_ms: 10_000, shutdown_timeout_ms: 2000,
      send_default_pii: false, redacted_keys: [], ignore_errors: [],
      before_send: nil, before_track: nil, before_breadcrumb: nil, before_send_log: nil, before_send_span: nil,
      integrations: [], default_integrations: true, disabled_integrations: [], trace_propagation_targets: [],
      logger: nil, heartbeats: {}, initial_scope: nil, transport: nil, sidekiq_report_after_retries: false
    }.freeze
    ENV_NAMES = { key: "TASALIO_KEY", host: "TASALIO_HOST", enabled: "TASALIO_ENABLED", debug: "TASALIO_DEBUG",
                  release: "TASALIO_RELEASE", environment: "TASALIO_ENVIRONMENT", service: "TASALIO_SERVICE",
                  traces_sample_rate: "TASALIO_TRACES_SAMPLE_RATE" }.freeze
    RELEASE_ENV = %w[TASALIO_RELEASE VERCEL_GIT_COMMIT_SHA CF_PAGES_COMMIT_SHA RENDER_GIT_COMMIT RAILWAY_GIT_COMMIT_SHA
                     HEROKU_SLUG_COMMIT HEROKU_BUILD_COMMIT SOURCE_VERSION KAMAL_VERSION GITHUB_SHA
                     CI_MERGE_REQUEST_SOURCE_BRANCH_SHA CI_COMMIT_SHA BITBUCKET_COMMIT CIRCLE_SHA1 BUILD_SOURCEVERSION
                     CODEBUILD_RESOLVED_SOURCE_VERSION AWS_COMMIT_ID BUILDKITE_COMMIT DRONE_COMMIT_SHA SEMAPHORE_GIT_SHA
                     CIRRUS_CHANGE_IN_REPO CM_COMMIT GIT_CLONE_COMMIT_HASH TRAVIS_PULL_REQUEST_SHA COMMIT_REF GIT_COMMIT
                     BUILD_VCS_NUMBER].freeze
    CALLABLE = %i[before_send before_track before_breadcrumb before_send_log before_send_span logger transport].freeze
    NOISE = ["ResizeObserver loop limit exceeded", "ResizeObserver loop completed with undelivered notifications",
             "Script error.", "Non-Error promise rejection captured", "Non-Error exception captured"].freeze
    MAX_SPANS = 1000
    DEDUPE_WINDOW = 2.0
    PLAIN = [String, Symbol, Numeric, TrueClass, FalseClass, NilClass, Hash, Array].freeze
    IDENTITY = %w[user.id session.id device.id].freeze

    # redact filters errors, logs and spans; event_redact filters event properties (Rails filter_parameters stay out).
    attr_reader :options, :transport, :logger, :initial_tags, :initial_context, :redact, :event_redact, :root

    def initialize(options = nil, defaults = {})
      @seen = ObjectSpace::WeakMap.new
      @said = {}
      @dedupe = {}
      @lock = Mutex.new
      @spans = Hash.new(0)
      @project_off = []
      @unsampled = false
      @scope_key = :"tasalio_scope_#{object_id}"
      @span_key = :"tasalio_span_#{object_id}"
      @options = { logger: Hash === options ? options[:logger] || options["logger"] : nil }
      @options = parse(options, defaults)
      @event_redact = Normalize::REDACTED + @options[:redacted_keys].filter_map { |k| Regexp === k ? k : (k.to_s if String === k || Symbol === k) }
      @redact = @event_redact.dup
      @root = Scope.new(self)
      seed(@options[:initial_scope])
      @logger = Tasalio::Logger.new(self)
      @state = start
    rescue StandardError, SystemStackError => e
      @state = :inert
      say(:error, "Tasalio could not start: #{e.class}: #{Tasalio::Errors.message(e)}", :init)
    end

    def active?
      @state == :on
    end

    # The public API (SPEC section 3). Every entry point is guarded; wrong arguments are logged no-ops.

    def capture_exception(error = nil, context = nil, *)
      guard(:capture_exception, "") do
        if String === error
          capture_message(error, context)
        elsif Exception === error
          capture(error, nil, hash(context))
        else
          say(:warn, "capture_exception needs an exception", :capture_exception)
          ""
        end
      end
    end

    def capture_message(message = nil, level = nil, context = nil, *)
      guard(:capture_message, "") do
        next say(:warn, "capture_message needs a string", :capture_message) || "" unless String === message || Symbol === message

        opts = Hash === level ? hash(level) : hash(context).merge("level" => level&.to_s)
        capture(nil, message.to_s, opts.compact)
      end
    end

    def track(name = nil, properties = nil, options = nil, *)
      guard(:track) do
        next unless want?(:events)

        opts = hash(options)
        unless (String === name || Symbol === name) && !name.to_s.empty?
          next refuse(:event, "track needs an event name")
        end
        next refuse(:event, "#{name} is reserved: names starting with $ are sent by the SDKs") if name.to_s.start_with?("$")

        scope = current
        user, device, session = identity(scope, opts)
        next refuse(:event, "track ignored an invalid user_id") if user == false || device == false

        context = lib_context(scope)
        payload = scope.registered.merge(Normalize.copy(Hash === properties ? properties : {}, redact: @event_redact) || {})
        payload = payload.first(255 - context.size).to_h if payload.size + context.size > 255
        event = { "name" => name.to_s, "event_id" => SecureRandom.uuid, "timestamp" => now, "user_id" => user,
                  "device_id" => device, "session_id" => session, "payload" => payload, "context" => context }.compact
        event = hook(:before_track, event, :event) or next

        unit = event["user_id"] || event["device_id"]
        rate = @options[:event_sample_rate]
        next drop(:sample_rate, :event) if !@unsampled && (unit ? Normalize.fnv(unit) : rand) >= rate

        @transport.push(:event, event)
        nil
      end
    end

    def identify(user_id = nil, set = nil, set_once = nil, options = nil, *)
      guard(:identify) do
        next unless active?

        id = Normalize.id(user_id)
        next refuse(:identify, "identify ignored an invalid user id") unless id

        scope = current
        scope.user_id = id
        device = hash(options)["device_id"]
        device = device ? Normalize.id(device) : scope.device_id
        send_traits(id, device, set, set_once, nil)
      end
    end

    def set_traits(set = nil, set_once = nil, *)
      guard(:set_traits) do
        next unless active?

        scope = current
        next say(:warn, "set_traits needs a user: call identify or set_user first", :set_traits) unless (user = scope.user_id)

        send_traits(user, scope.device_id, set, set_once, nil)
      end
    end

    def unset_traits(keys = nil, *)
      guard(:unset_traits) do
        next unless active?

        scope = current
        next say(:warn, "unset_traits needs a user: call identify or set_user first", :set_traits) unless (user = scope.user_id)

        send_traits(user, scope.device_id, nil, nil, Array(keys))
      end
    end

    def set_user(user = nil, *) = guard(:set_user) { current.set_user(user) }
    def set_tag(key = nil, value = nil, *) = guard(:set_tag) { current.set_tag(key, value) }
    def set_tags(map = nil, *) = guard(:set_tags) { current.set_tags(map) }
    def set_context(name = nil, map = nil, *) = guard(:set_context) { current.set_context(name, map) }
    def register(map = nil, *) = guard(:register) { current.register(map) }
    def unregister(key = nil, *) = guard(:unregister) { current.unregister(key) }
    def add_breadcrumb(crumb = nil, *) = guard(:add_breadcrumb) { current.add_breadcrumb(crumb) }
    def reset(*) = guard(:reset) { current.reset }

    # The scope of the current unit of work. Its setters are guarded like the client's.
    def scope
      current
    end

    # Runs the block in a fork of the current scope, or in the scope given. Returns what the block returns and lets
    # its exception through.
    def with_scope(scope = nil, *)
      unless block_given?
        say(:warn, "with_scope needs a block", :with_scope)
        return nil
      end
      next_scope = guard(:with_scope) { Scope === scope ? scope : current.fork }
      return yield if next_scope.nil?

      within(next_scope) { yield next_scope }
    end

    # Makes the scope current for the rest of this fiber; threads and fibers it starts get a copy.
    def enter_scope(scope = nil, *)
      guard(:enter_scope) { Fiber[@scope_key] = [Fiber.current, Scope === scope ? scope : @root.fresh] }
      nil
    end

    # A fresh scope for one request: a Rack env, a request object (#env), or { headers: { ... } }.
    def scope_from_request(request = nil, *)
      guard(:scope_from_request, nil) { adopt(@root.fresh, headers_of(request)) }
    end

    def start_span(name = nil, options = nil, *)
      unless block_given?
        say(:warn, "start_span needs a block", :start_span)
        return nil
      end
      span = guard(:start_span) { child_span(name.to_s, hash(options)) }
      return yield(Span.new(self, name.to_s, sampled: false)) unless span

      previous = Fiber[@span_key]
      Fiber[@span_key] = span
      begin
        yield span
      rescue Exception => e # rubocop:disable Lint/RescueException
        span.error!(e.class.name)
        raise
      ensure
        Fiber[@span_key] = previous
        span.finish
      end
    end

    # Queues the ping for the background sender (section 11): the job never waits on the network. true when queued.
    def check_in(token = nil, status = nil, options = nil, *)
      guard(:check_in, false) do
        next false unless active?
        next say(:warn, "check_in needs the heartbeat's token", :check_in) || false unless String === token && !token.empty?

        signal = case status
                 when nil, "ok", :ok, 0 then nil
                 when "start", :start, "fail", :fail then status.to_s
                 when Integer then status.between?(1, 255) ? status.to_s : "fail"
                 when Numeric then "fail"
                 when Process::Status then status.success? ? nil : status.exitstatus&.to_s || "fail"
                 else
                   next say(:warn, "check_in status is start, ok, fail or an exit code", :check_in) || false
                 end
        opts = hash(options)
        path = +"/v1/check-ins/#{URI.encode_www_form_component(token)}"
        path << "/#{signal}" if signal
        path << "?rid=#{URI.encode_www_form_component(opts["run_id"].to_s)}" if opts["run_id"]
        body = opts["body"] && Normalize.text(opts["body"], 10_000)
        @transport.push(:check_in, { "path" => path, "body" => body })
        @transport.kick
        true
      end
    end

    # ok also when the block leaves early with break, next, return or throw.
    def with_heartbeat(token = nil, *)
      return nil unless block_given?

      run = SecureRandom.uuid
      failed = false
      check_in(token, :start, run_id: run)
      begin
        yield
      rescue Exception => e # rubocop:disable Lint/RescueException
        failed = true
        check_in(token, :fail, run_id: run, body: "#{e.class}: #{Errors.message(e)}")
        raise
      ensure
        check_in(token, :ok, run_id: run) unless failed
      end
    end
    alias monitor with_heartbeat

    def flush(timeout_ms = nil, *)
      guard(:flush, false) do
        next true unless @transport
        next false if @state == :closed

        @transport.flush(ms(timeout_ms) / 1000.0)
      end
    end

    def close(timeout_ms = nil, *)
      guard(:close, false) do
        next true unless @transport

        @state = :closed
        @transport.close(ms(timeout_ms) / 1000.0)
      end
    end
    alias shutdown close

    def closing?
      @state == :closed
    end

    # Framework adapters: one request, one job, one outgoing request.

    def request(env)
      scope = guard(:request) { adopt(@root.fresh, headers_of(env)).tap { |s| s.env = env } }
      return yield unless scope

      span = guard(:request) { server_span(scope, env) }
      status = 500
      within(scope, span) do
        response = yield
        status = response[0].to_i if Array === response
        if status >= 500 && (error = env["sinatra.error"] || env["rack.exception"])
          capture(error, nil, "mechanism" => { "type" => "framework", "handled" => false })
        end
        response
      rescue Exception => e # rubocop:disable Lint/RescueException
        unless noise?(e) || e.is_a?(SignalException) || e.is_a?(SystemExit)
          capture(e, nil, "mechanism" => { "type" => "framework", "handled" => false })
        end
        raise
      ensure
        guard(:request) { end_server_span(span, env, status) } if span
        scope.ended = true
      end
    end

    # One job run. context names the job (class, id, queue, attempt) on its errors and span. quiet: a failure that
    # will be retried is not reported (Sidekiq's report_after_retries).
    def job(name, system, queue, meta, context = {}, quiet: false)
      meta = Hash === meta ? meta : nil
      scope = guard(:job) do
        s = (meta || current.equal?(@root)) ? @root.fresh : current.fork
        if meta
          parent(s, meta["traceparent"])
          s.user_id = Normalize.id(meta["user_id"])
          s.device_id = Normalize.id(meta["device_id"])
          s.session_id = Normalize.id(meta["session_id"])
        end
        s.set_context("job", context) unless context.empty?
        s
      end
      return yield unless scope

      span = guard(:job) { job_span(scope, name, system, queue, context["id"]) if traced? }
      heartbeat = meta && @options[:heartbeats][meta["heartbeat"].to_s]
      within(scope, span) do
        heartbeat ? with_heartbeat(heartbeat) { yield } : yield
      rescue Exception => e # rubocop:disable Lint/RescueException
        span&.error!(e.class.name)
        if quiet
          @seen[e] = true
        elsif !e.is_a?(SignalException) && !e.is_a?(SystemExit)
          capture(e, nil, "mechanism" => { "type" => "job", "handled" => false })
        end
        raise
      ensure
        span&.finish
        scope.ended = true
        @transport&.kick
      end
    end

    # What a job or an outgoing request carries forward: the trace and the identity.
    def propagation
      guard(:propagation, nil) do
        next nil unless active?

        scope = current
        trace, span = ids(scope)
        meta = { "user_id" => scope.user_id, "device_id" => scope.device_id, "session_id" => scope.session_id,
                 "heartbeat" => Fiber[:tasalio_heartbeat] }
        meta["traceparent"] = "00-#{trace}-#{span || SecureRandom.hex(8)}-#{sampled?(scope) ? "01" : "00"}" if trace
        meta.compact
      end
    end

    def outgoing(req, http)
      span = nil
      guard(:outgoing) do
        host = Normalize.text(http.address, 255)
        url = "#{http.use_ssl? ? "https" : "http"}://#{host}#{[80, 443].include?(http.port) ? "" : ":#{http.port}"}#{req.path}"
        target = targeted?(host, url)
        span = child_span(req.method.to_s, "kind" => :client, "attributes" => { "http.request.method" => req.method.to_s, "url.full" => Normalize.text(Normalize.url(url), 2048), "server.address" => host }) if traced?
        if target
          scope = current
          trace, span_id = ids(scope)
          req["traceparent"] = span&.traceparent || "00-#{trace}-#{span_id || SecureRandom.hex(8)}-#{sampled?(scope) ? "01" : "00"}" if trace
          baggage = { "tasalio.device_id" => scope.device_id, "tasalio.session_id" => scope.session_id }.compact.map { |k, v| "#{k}=#{v}" }
          req["baggage"] = ([req["baggage"]].compact + baggage).join(",") unless baggage.empty?
        end
      end
      response = yield
      guard(:outgoing) do
        span&.set_attribute("http.response.status_code", response.code.to_i)
        span&.error! if response.code.to_i >= 500
      end
      response
    rescue Exception => e # rubocop:disable Lint/RescueException
      span&.error!(e.class.name)
      raise
    ensure
      span&.finish
    end

    # Whether a notification would become a span: checked before any work on its payload.
    def sampled_span?
      traced? && current_span&.sampled
    end

    # An ActiveSupport notification turned into a finished span under the current one.
    def notification_span(name, kind, started_ns, attributes)
      return unless sampled_span?

      parent = current_span
      span = Span.new(self, name, kind: kind, trace_id: parent.trace_id, parent_id: parent.span_id, attributes: attributes)
      span.instance_variable_set(:@start, started_ns)
      span.finish
    end

    # Internal: called by spans, the logger, the scope and the transport.

    def record_span(span)
      return unless traced?

      scope = current
      push_span(span.to_otlp({ "user.id" => scope.user_id, "session.id" => scope.session_id, "device.id" => scope.device_id }))
    end

    def push_span(data)
      return unless active? && @options[:traces] && @otlp

      if (@spans[data["traceId"]] += 1) > MAX_SPANS
        @transport.count("queue_overflow", :span)
        return
      end
      @spans.clear if @spans.size > 10_000 # every trace's count is forgotten at once: a trace still open may then pass MAX_SPANS
      data = hook(:before_send_span, data, :span)
      @transport.push(:span, data) if data
    end

    def log(severity, message, attributes)
      exception = Exception === message ? message : nil
      attrs = Hash === attributes ? attributes.transform_keys(&:to_s) : {}
      exception ||= attrs.delete("exception") if Exception === attrs["exception"]
      if exception && severity >= ::Logger::ERROR && @options[:errors]
        capture(exception, nil, "mechanism" => { "type" => "logger", "handled" => true })
      end
      return unless @options[:logs] && @otlp

      body = exception && message.equal?(exception) ? "#{exception.class}: #{Errors.message(exception)}" : Normalize.text(message.is_a?(String) ? message : message.inspect, 65_536)
      scope = current
      trace, span = ids(scope)
      attrs = Normalize.copy(attrs, redact: @redact, depth: 3, bytes: 4096) || {}
      attrs.merge!("exception.type" => exception.class.name, "exception.message" => Errors.message(exception)) if exception
      attrs.merge!({ "user.id" => scope.user_id, "session.id" => scope.session_id, "device.id" => scope.device_id,
                     "request.id" => scope.env && scope.env["action_dispatch.request_id"] }.compact)
      number, text = Tasalio::Logger::SEVERITY.fetch(severity, [9, "info"])
      t = Tasalio.nanos.to_s
      record = { "timeUnixNano" => t, "observedTimeUnixNano" => t, "severityNumber" => number, "severityText" => text,
                 "body" => { "stringValue" => body }, "attributes" => Tasalio.otlp_attributes(attrs),
                 "traceId" => trace, "spanId" => span }.compact
      record = hook(:before_send_log, record, :log) or return
      @transport.push(:log, record)
    end

    # Our identity attributes stay: session.id would match the key list.
    def span_attributes(attributes)
      ours = attributes.slice(*IDENTITY)
      (Normalize.copy(attributes.except(*IDENTITY), redact: @redact, depth: 3, bytes: 4096) || {}).merge(ours)
    end

    def resource
      @resource ||= { "attributes" => Tasalio.otlp_attributes(
        "service.name" => @options[:service] || File.basename($PROGRAM_NAME.to_s), "service.version" => @options[:release],
        "deployment.environment.name" => @options[:environment], "telemetry.sdk.name" => "tasalio-ruby",
        "telemetry.sdk.version" => VERSION, "telemetry.sdk.language" => "ruby"
      ) }
    end

    def otel_scope
      { "name" => "tasalio-ruby", "version" => VERSION }
    end

    def initial_tags
      @initial_tags ||= {}
    end

    def initial_context
      @initial_context ||= {}
    end

    # Runs a before_* hook: nil drops the record and counts it, a hook that raises drops only that record.
    def hook(name, record, category)
      fn = @options[name]
      return record unless fn

      out = fn.call(record)
      return out if Hash === out

      say(:warn, "#{name} returned something that is not a record; it was dropped", :"#{name}_type") unless out.nil?
      drop(:before_send, category) if category
      nil
    rescue StandardError, SystemStackError => e
      say(:warn, "#{name} raised #{e.class}; the record was dropped", name)
      drop(:before_send, category) if category
      nil
    end

    # The SDK's own messages, once per cause a minute (section 20). Never raises.
    def say(level, message, cause = message)
      return nil if level == :debug && !@options&.dig(:debug)

      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if level != :debug
        repeat = @lock.synchronize do
          next true if @said[cause] && t - @said[cause] < 60

          @said.clear if @said.size > 1000
          @said[cause] = t
          false
        end
        return nil if repeat
      end
      was = Thread.current[:tasalio_internal]
      Thread.current[:tasalio_internal] = true
      (@options && @options[:logger] || Tasalio.default_logger).public_send(level, "[tasalio] #{message}")
      nil
    rescue StandardError
      nil
    ensure
      Thread.current[:tasalio_internal] = was
    end

    def debug(message)
      say(:debug, message)
    end

    def after_fork
      @transport&.after_fork
    end

    # What Rails itself answers with a 4xx (rescue_responses) is not an error to report, nor is an error it caused.
    def noise?(exception)
      return false unless defined?(::ActionDispatch::ExceptionWrapper)

      Errors.causes(exception).any? { |e| ::ActionDispatch::ExceptionWrapper.status_code_for_exception(e.class.name) < 500 }
    rescue StandardError
      false
    end

    # Runs a small send of every kind and prints what the server answered (rails tasalio:test). true when every signal
    # that is on was accepted.
    def self_test(out = $stdout)
      unless active?
        why = if !@options[:enabled] then "Tasalio is switched off (enabled is false)"
              elsif @options[:key].to_s.empty? then "the key is missing, set TASALIO_KEY"
              else "run with TASALIO_DEBUG=1 to see why"
              end
        return out.puts("nothing was sent: #{why}") || false
      end

      # What the project switched off is known before the test sends, and no sample rate holds its own signals back.
      @config.join
      @unsampled = true
      capture_message("Tasalio test error from #{@options[:service] || "ruby"}", "error")
      track("tasalio_test")
      @logger.info("Tasalio test log")
      with_scope(@root.fresh) { start_span("tasalio test span") { nil } }
      @unsampled = false
      ok = flush
      { "error" => [:errors, "/v1/errors"], "event" => [:events, "/v1/batch"],
        "log" => [:logs, "/v1/logs"], "span" => [:traces, "/v1/traces"] }.each do |signal, (option, path)|
        status, body = @transport.responses[path]
        line = if @project_off.include?(option) then "off: switched off in the project's settings"
               elsif !@options[option] then "off: the #{option} option is false"
               elsif status then "#{path.ljust(11)} #{status} #{JSON.generate(body)}"
               else
                 ok = false
                 @otlp || %i[errors events].include?(option) ? "not sent; run with TASALIO_DEBUG=1 to see why" : "not sent: logs and spans need the secret key (tsl_sk_…)"
               end
        out.puts("#{signal.ljust(8)} #{line}")
      end
      out.puts(ok ? "all accepted" : "not everything was accepted; see the lines above")
      ok
    end

    private

    def start
      env = ENV.to_h
      if !@options[:enabled]
        :inert
      elsif !(String === @options[:key]) || @options[:key].empty?
        say(:error, "Tasalio has no key: set TASALIO_KEY or pass key:. Nothing will be sent.", :no_key)
        :inert
      else
        @options[:release] ||= release_from(env)
        @options[:host] = @options[:host].chomp("/")
        @otlp = !@options[:key].start_with?("tsl_pk_")
        say(:warn, "a public key (tsl_pk_) sends errors and events only; logs and traces need the secret key (tsl_sk_)", :public_key) unless @otlp
        @transport = Transport.new(self)
        @config = Thread.new { remote_config }
        @config.report_on_exception = false
        :on
      end
    end

    # Section 1: the first set variable; an empty one, or one holding its own name (an unexpanded template), is skipped.
    def release_from(env)
      RELEASE_ENV.each do |name|
        value = env[name]
        value = pull_request_head(env) || value if name == "GITHUB_SHA" && env["GITHUB_EVENT_NAME"].to_s.start_with?("pull_request")
        return value unless value.to_s.empty? || value == name
      end
      nil
    end

    def pull_request_head(env)
      JSON.parse(File.read(env["GITHUB_EVENT_PATH"].to_s)).dig("pull_request", "head", "sha")
    rescue StandardError
      nil
    end

    def remote_config
      Thread.current[:tasalio_internal] = true
      status, _, raw = @transport.request("GET", "/v1/config", { "Authorization" => "Bearer #{@options[:key]}" }, nil)
      return unless status == 200

      config = JSON.parse(raw)
      return unless Hash === config

      minimum = config["min_sdk_version"]["tasalio-ruby"] if Hash === config["min_sdk_version"]
      if config["enabled"] == false
        @state = :inert
      elsif minimum && Gem::Version.new(minimum.to_s) > Gem::Version.new(VERSION)
        say(:warn, "this tasalio gem (#{VERSION}) is older than the project allows (#{minimum}); upgrade it. Nothing will be sent.", :min_sdk_version)
        @state = :inert
      end
      (Hash === config["services"] ? config["services"] : {}).each do |product, on|
        next unless on == false && %w[errors events logs traces].include?(product)

        @options[product.to_sym] = false
        @project_off << product.to_sym
      end
      %w[error_sample_rate event_sample_rate traces_sample_rate].each do |rate|
        @options[rate.to_sym] = [@options[rate.to_sym], config[rate]].min if Numeric === config[rate]
      end
    rescue StandardError, Timeout::Error => e
      debug("could not read /v1/config: #{e.class}")
    end

    def parse(options, defaults)
      given = Hash === options ? options : {}
      say(:warn, "init takes a hash of options", :options) unless options.nil? || Hash === options
      env = ENV.to_h
      out = DEFAULTS.merge(defaults)
      ENV_NAMES.each do |name, var|
        next if env[var].to_s.empty?

        out[name] = case DEFAULTS[name]
                    when true, false then !%w[false 0 no off].include?(env[var].downcase)
                    when Float then Float(env[var], exception: false) || DEFAULTS[name]
                    else env[var]
                    end
      end
      given.each do |raw, value|
        next if value.nil?

        name = raw.to_s.to_sym
        unless DEFAULTS.key?(name)
          say(:warn, "unknown option #{raw.inspect} ignored", :"option_#{raw}")
          next
        end
        if valid_option?(name, value)
          out[name] = value
        else
          say(:warn, "option #{name} has the wrong type; using the default", :"option_#{name}")
        end
      end
      %i[error_sample_rate event_sample_rate traces_sample_rate].each { |r| out[r] = out[r].to_f.clamp(0.0, 1.0) }
      out
    end

    def valid_option?(name, value)
      default = DEFAULTS[name]
      return value.nil? || value.respond_to?(:call) || (name == :logger && value.respond_to?(:warn)) if CALLABLE.include?(name)

      case default
      when true, false then value == true || value == false
      when Integer, Float then Numeric === value && value >= 0
      when Array then Array === value
      when Hash then Hash === value
      when nil then value.nil? || String === value || (name == :initial_scope && Hash === value)
      else String === value
      end
    end

    def seed(initial)
      return unless Hash === initial

      h = hash(initial)
      @root.set_user(h["user_id"]) if h["user_id"]
      @root.device_id = Normalize.id(h["device_id"])
      @root.set_tags(h["tags"])
      @root.set_context(h["context"]) if Hash === h["context"]
      @initial_tags = @root.tags.dup
      @initial_context = @root.context.dup
    end

    # Threads and fibers inherit Fiber storage by reference: a child gets its own copy of the scope on first use, and
    # the root once the request or job that owned it has ended.
    def current
      owner, scope = Fiber[@scope_key]
      return @root unless scope
      return scope if owner.equal?(Fiber.current)
      return @root if scope.ended

      scope = scope.fork
      Fiber[@scope_key] = [Fiber.current, scope]
      scope
    end

    def within(scope, span = Fiber[@span_key])
      previous = [Fiber[@scope_key], Fiber[@span_key]]
      Fiber[@scope_key] = [Fiber.current, scope]
      Fiber[@span_key] = span
      yield
    ensure
      Fiber[@scope_key], Fiber[@span_key] = previous
    end

    def current_span
      Fiber[@span_key]
    end

    def guard(name, fallback = nil)
      yield
    rescue StandardError, SystemStackError => e
      say(:warn, "#{name} failed: #{e.class}: #{Tasalio::Errors.message(e)}", name)
      fallback
    end

    def ms(value)
      Numeric === value && value >= 0 ? value : @options[:shutdown_timeout_ms]
    end

    def now
      Time.now.utc.iso8601(3)
    end

    def want?(product)
      say(:warn, "the client is closed; nothing more is sent", :closed) if @state == :closed
      active? && @options[product]
    end

    def traced?
      active? && @options[:traces] && @otlp && !@otel
    end

    def hash(value)
      return {} unless Hash === value

      value.each_with_object({}) { |(k, v), h| h[snake(k.to_s)] = v }
    end

    def snake(key)
      key.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
    end

    def refuse(category, message)
      say(:warn, message, message)
      drop(:invalid, category)
    end

    def drop(reason, category)
      @transport&.count(reason.to_s, category)
      nil
    end

    def lib_context(scope)
      ctx = { "$lib" => "tasalio-ruby", "$lib_version" => VERSION, "$spec" => SPEC, "release" => @options[:release],
              "environment" => @options[:environment] }
      route = route_of(scope.env)
      ctx["$route"] = route if route
      ctx.compact
    end

    # user, device, session for one call: a per-call id applies to that call only; an invalid one is false.
    def identity(scope, opts)
      user = opts.key?("user_id") ? (Normalize.id(opts["user_id"]) || false) : scope.user_id
      device = opts.key?("device_id") ? (Normalize.id(opts["device_id"]) || false) : scope.device_id
      [user, device, scope.session_id]
    end

    def send_traits(user, device, set, set_once, unset)
      sets, onces, unsets, drops = Normalize.traits(set, set_once, unset)
      say(:warn, "traits dropped: #{drops.map { |d| "#{d["key"]} (#{d["code"]})" }.join(", ")}", :traits) unless drops.empty?
      say(:warn, "a trait value of nil is refused; use unset_traits to remove a key", :trait_nil) if [set, set_once].any? { |m| Hash === m && m.value?(nil) }
      sets, onces = [sets, onces].map { |m| m.to_h { |k, v| [k, Normalize.redacted?(k, @event_redact) ? Normalize::FILTERED : v] } }
      entry = { "user_id" => user, "device_id" => device, "$set" => sets, "$set_once" => onces, "$unset" => unsets }
      entry.delete_if { |_, v| v.nil? || (v.respond_to?(:empty?) && v.empty?) }
      entry["timestamp"] = now
      @transport.push(:identify, entry)
    end

    def capture(exception, message, opts)
      return "" unless want?(:errors)
      return "" if (exception && @seen[exception]) || Thread.current[:tasalio_capturing] # a hook that reports again

      @seen[exception] = true if exception
      Thread.current[:tasalio_capturing] = true
      begin
        build(exception, message, opts)
      ensure
        Thread.current[:tasalio_capturing] = nil
      end
    end

    def build(exception, message, opts)
      scope = current
      user, device, session = identity(scope, opts)
      user = device = session = nil if user == false || device == false
      mechanism = { "type" => "manual", "handled" => true, "synthetic" => exception.nil? }
      mechanism.merge!(opts["mechanism"].transform_keys(&:to_s)) if Hash === opts["mechanism"]
      mechanism["handled"] = opts["handled"] if opts.key?("handled")
      root = Tasalio.root
      exceptions = if exception
                     Errors.chain(exception, root)
                   else
                     [{ "type" => "Message", "value" => Normalize.text(message, 8192), "stack" => Errors.here(root) }]
                   end
      trace, span = ids(scope)
      tags = Normalize.copy(scope.tags.merge(Hash === opts["tags"] ? opts["tags"] : {}), redact: @redact, depth: 1, bytes: 200) || {}
      context = scope.context.merge(execution_context).merge(Hash === opts["context"] ? opts["context"] : {})
      context = Normalize.copy(context, redact: @redact) || {}
      context.merge!(lib_context(scope))
      level = opts["level"].to_s
      level = "warning" if level == "warn"
      level = exception ? "error" : "info" unless %w[fatal error warning info].include?(level)
      error = { "event_id" => SecureRandom.uuid, "timestamp" => now, "level" => level, "release" => @options[:release],
                "environment" => @options[:environment], "exceptions" => exceptions, "mechanism" => mechanism,
                "user_id" => user, "device_id" => device, "session_id" => session, "trace_id" => trace, "span_id" => span,
                "tags" => tags, "context" => context, "breadcrumbs" => scope.breadcrumbs.dup,
                "request" => request_of(scope.env, opts["request"]),
                "fingerprint" => Array === opts["fingerprint"] ? opts["fingerprint"].first(8).map { |f| Normalize.text(f, 128) } : nil }
      error.delete_if { |_, v| v.nil? || v == {} || v == [] }
      first = exceptions.first || {}
      text = "#{first["type"]}: #{first["value"]}"
      return drop(:event_processor, :error) || "" if NOISE.any? { |n| text.include?(n) } || ignored?(exceptions, exception ? Errors.causes(exception) : [])

      error = hook(:before_send, error, :error) or return ""
      return drop(:sample_rate, :error) || "" if !@unsampled && rand >= @options[:error_sample_rate]
      return drop(:deduplicated, :error) || "" if repeat?(text, error)

      @transport.push(:error, error) ? error["event_id"].to_s : ""
    end

    # Rails.error.set_context and the executor's own context, whichever path captured first (plain values only).
    def execution_context
      return {} unless defined?(::ActiveSupport::ExecutionContext)

      ::ActiveSupport::ExecutionContext.to_h.select { |_, v| PLAIN.any? { |c| c === v } }
    end

    # Every rule is checked against the error and each of its causes.
    def ignored?(exceptions, chain)
      texts = exceptions.map { |e| "#{e["type"]}: #{e["value"]}" }
      @options[:ignore_errors].any? do |rule|
        case rule
        when String then !rule.empty? && texts.any? { |t| t.include?(rule) }
        when Regexp then texts.any? { |t| rule.match?(t) }
        when Class then chain.any? { |e| e.is_a?(rule) }
        else false
        end
      end
    end

    # A fixed window per error shape and actor: a repeat never extends it.
    def repeat?(text, error)
      key = [text, error["user_id"], error["device_id"]]
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @lock.synchronize do
        @dedupe.delete_if { |_, started| t - started > DEDUPE_WINDOW } if @dedupe.size > 100
        started = @dedupe[key]
        next true if started && t - started < DEDUPE_WINDOW

        @dedupe[key] = t
        false
      end
    end

    def ids(scope)
      if @otel && defined?(::OpenTelemetry::Trace) && (ctx = ::OpenTelemetry::Trace.current_span.context).valid?
        return [ctx.hex_trace_id, ctx.hex_span_id]
      end

      span = current_span
      span ? [span.trace_id, span.span_id] : [scope.trace_id, scope.parent_span_id]
    end

    def sampled?(scope)
      span = current_span
      return span.sampled if span
      return scope.sampled unless scope.sampled.nil?

      traced? && scope.trace_id && Normalize.fnv(scope.trace_id) < @options[:traces_sample_rate]
    end

    def child_span(name, opts)
      parent = current_span
      scope = current
      trace = parent&.trace_id || scope.trace_id || SecureRandom.hex(16)
      kind = KIND.key?(opts["kind"].to_s.to_sym) ? opts["kind"].to_s.to_sym : :internal
      attrs = Hash === opts["attributes"] ? opts["attributes"].transform_keys(&:to_s) : {}
      rate = @options[:traces_sample_rate]
      sampled = traced? && (parent ? parent.sampled : (scope.sampled.nil? ? @unsampled || Normalize.fnv(trace) < rate : scope.sampled))
      Span.new(self, name, kind: kind, trace_id: trace, parent_id: parent&.span_id || scope.parent_span_id,
                           sampled: sampled, attributes: attrs)
    end

    def server_span(scope, env)
      return nil unless traced?

      scope.sampled = Normalize.fnv(scope.trace_id) < @options[:traces_sample_rate] if scope.sampled.nil?
      Span.new(self, env["REQUEST_METHOD"].to_s, kind: :server, trace_id: scope.trace_id, parent_id: scope.parent_span_id,
                                                 sampled: scope.sampled,
                                                 attributes: { "http.request.method" => env["REQUEST_METHOD"].to_s,
                                                               "url.path" => Normalize.path(env["PATH_INFO"]),
                                                               "server.address" => (env["HTTP_HOST"] || env["SERVER_NAME"]).to_s.split(":").first })
    end

    def end_server_span(span, env, status)
      route = route_of(env)
      span.name = [env["REQUEST_METHOD"], route].compact.join(" ")
      span.set_attribute("url.path", route || Normalize.path(env["PATH_INFO"]))
      span.set_attribute("http.route", route) if route
      span.set_attribute("http.response.status_code", status)
      span.error! if status >= 500
      span.finish
    end

    def job_span(scope, name, system, queue, id)
      scope.sampled = Normalize.fnv(scope.trace_id) < @options[:traces_sample_rate] if scope.sampled.nil?
      parent = current_span
      Span.new(self, name.to_s, kind: :consumer, trace_id: scope.trace_id, parent_id: parent&.span_id || scope.parent_span_id,
                                sampled: parent ? parent.sampled : scope.sampled,
                                attributes: { "messaging.system" => system, "messaging.destination.name" => queue.to_s,
                                              "messaging.message.id" => id&.to_s }.compact)
    end

    def route_of(env)
      return nil unless Hash === env

      pattern = env["action_dispatch.route_uri_pattern"] || (route = env["action_dispatch.route"]) && route.path.spec
      if pattern
        pattern.to_s.delete_suffix("(.:format)")
      elsif (route = env["sinatra.route"])
        route.to_s.split(" ", 2).last
      end
    end

    def request_of(env, given)
      req = {}
      if Hash === env
        req["method"] = env["REQUEST_METHOD"]
        req["route"] = route_of(env)
        req["url"] = "#{env["rack.url_scheme"]}://#{env["HTTP_HOST"] || env["SERVER_NAME"]}#{env["SCRIPT_NAME"]}#{req["route"] || Normalize.path(env["PATH_INFO"])}"
        params = env["action_dispatch.request.path_parameters"]
        req["controller"], req["action"] = params[:controller], params[:action] if Hash === params
        headers = env.select { |k, _| String === k && (k.start_with?("HTTP_") || %w[CONTENT_TYPE CONTENT_LENGTH].include?(k)) }
        req["headers"] = Normalize.headers(headers.to_h { |k, v| [k.delete_prefix("HTTP_").downcase.tr("_", "-"), v] }, @options[:send_default_pii], @redact)
      end
      req.merge!(given.transform_keys(&:to_s)) if Hash === given
      Normalize.copy(req.compact, redact: @redact, depth: 3, bytes: 1024)
    end

    def headers_of(request)
      env = request.respond_to?(:env) && !(Hash === request) ? request.env : request
      return {} unless Hash === env

      given = env["headers"] || env[:headers]
      if Hash === given
        given.to_h { |k, v| [k.to_s.downcase, v] }
      else
        { "traceparent" => env["HTTP_TRACEPARENT"], "baggage" => env["HTTP_BAGGAGE"], "cookie" => env["HTTP_COOKIE"] }
      end
    end

    # traceparent and baggage first, the tsl_did and tsl_ses cookies when baggage is absent (section 4.4).
    def adopt(scope, headers)
      parent(scope, headers["traceparent"])
      baggage = String === headers["baggage"] ? headers["baggage"] : ""
      bag = baggage.split(",").to_h { |pair| pair.strip.split(";").first.to_s.split("=", 2).map { |s| URI.decode_www_form_component(s.to_s.strip) } }
      device = bag["tasalio.device_id"]
      session = bag["tasalio.session_id"]
      if device.nil? && String === headers["cookie"]
        cookies = headers["cookie"].split(";").to_h { |c| c.strip.split("=", 2) }
        device = cookies["tsl_did"]
        session = cookies["tsl_ses"]&.split(".")&.first
      end
      say(:warn, "ignored an invalid device id from the request", :blocked_device) if device && !Normalize.id(device)
      scope.device_id = Normalize.id(device) if device
      scope.session_id = Normalize.id(session) if session
      scope
    end

    def parent(scope, traceparent)
      m = /\A00-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})\z/.match(traceparent.to_s.strip.downcase) if String === traceparent
      return unless m && m[1] != "0" * 32 && m[2] != "0" * 16

      scope.trace_id = m[1]
      scope.parent_span_id = m[2]
      scope.sampled = m[3].to_i(16).odd?
    end

    def targeted?(host, url)
      @options[:trace_propagation_targets].any? do |t|
        case t
        when String then host == t || host.end_with?(".#{t}")
        when Regexp then t.match?(url)
        else false
        end
      end
    end
  end
end
