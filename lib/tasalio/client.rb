# frozen_string_literal: true

require "json"
require "logger"
require "securerandom"
require "time"

module Tasalio
  class Client
    DEFAULTS = {
      key: nil, host: "https://in.tasalio.com", enabled: true, debug: false, release: nil, environment: "production",
      service: nil, server_name: nil, errors: true, events: true, logs: true, traces: true,
      error_sample_rate: 1.0, event_sample_rate: 1.0, traces_sample_rate: 1.0,
      flush_at: 100, flush_interval_ms: 5000, max_queue_size: 10_000, max_queue_bytes: 16_777_216, max_batch_size: 1000,
      request_timeout_ms: 10_000, shutdown_timeout_ms: 2000, handle_signals: true,
      send_default_pii: false, redacted_keys: [], redact_values: [], redact_env_values: true, request_headers: [],
      source_context_lines: 5, log_level: "info", max_logs_per_second: 1000, max_errors_per_minute: 100, heartbeats: nil,
      ignore_errors: [],
      before_send: nil, before_track: nil, before_breadcrumb: nil, before_send_log: nil, before_send_span: nil,
      integrations: [], default_integrations: true, disabled_integrations: [], trace_propagation_targets: [],
      logger: nil, initial_scope: nil, transport: nil, clock: nil, sidekiq_report_after_retries: false
    }.freeze
    ENV_NAMES = { key: "TASALIO_KEY", host: "TASALIO_HOST", enabled: "TASALIO_ENABLED", debug: "TASALIO_DEBUG",
                  environment: "TASALIO_ENVIRONMENT", service: "TASALIO_SERVICE",
                  traces_sample_rate: "TASALIO_TRACES_SAMPLE_RATE", handle_signals: "TASALIO_HANDLE_SIGNALS",
                  log_level: "TASALIO_LOG_LEVEL", max_logs_per_second: "TASALIO_MAX_LOGS_PER_SECOND",
                  heartbeats: "TASALIO_HEARTBEATS" }.freeze
    RELEASE_ENV = %w[TASALIO_RELEASE VERCEL_GIT_COMMIT_SHA CF_PAGES_COMMIT_SHA RENDER_GIT_COMMIT RAILWAY_GIT_COMMIT_SHA
                     HEROKU_SLUG_COMMIT HEROKU_BUILD_COMMIT SOURCE_VERSION KAMAL_VERSION GITHUB_SHA
                     CI_MERGE_REQUEST_SOURCE_BRANCH_SHA CI_COMMIT_SHA BITBUCKET_COMMIT CIRCLE_SHA1 BUILD_SOURCEVERSION
                     CODEBUILD_RESOLVED_SOURCE_VERSION AWS_COMMIT_ID BUILDKITE_COMMIT DRONE_COMMIT_SHA SEMAPHORE_GIT_SHA
                     CIRRUS_CHANGE_IN_REPO CM_COMMIT GIT_CLONE_COMMIT_HASH TRAVIS_PULL_REQUEST_SHA COMMIT_REF GIT_COMMIT
                     BUILD_VCS_NUMBER].freeze
    CALLABLE = %i[before_send before_track before_breadcrumb before_send_log before_send_span logger transport].freeze
    NOISE = ["ResizeObserver loop limit exceeded", "ResizeObserver loop completed with undelivered notifications",
             "Script error.", "Non-Error promise rejection captured", "Non-Error exception captured"].freeze
    BOTS = %w[Googlebot Bingbot AhrefsBot SemrushBot YandexBot DuckDuckBot Baiduspider facebookexternalhit Twitterbot
              Applebot PetalBot HeadlessChrome PhantomJS Lighthouse Tasalio-Uptime].freeze
    BOT = Regexp.union(BOTS.map { |b| /#{Regexp.escape(b)}/i })
    QUIET_ENVIRONMENTS = %w[development dev local test testing].freeze
    TOKEN = /\A[0-9a-f]{32}\z/
    RUN_ID = /\A[A-Za-z0-9-]{1,36}\z/
    UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
    TIMESTAMP = /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)\z/
    OUTPUT_BYTES = 10_000
    LONG_VALUES = %w[exception.stacktrace db.query.text db.statement].freeze
    SQL = %w[db.query.text db.statement].freeze
    URLS = %w[url.full http.url].freeze
    PATHS = %w[url.path http.target].freeze
    STARTED = /\A(Started [A-Z]+ ".*" for )\S+/
    MAX_SPANS = 1000
    DEDUPE_WINDOW = 2.0
    PLAIN = [String, Symbol, Numeric, TrueClass, FalseClass, NilClass, Hash, Array].freeze
    IDENTITY = %w[user.id session.id device.id].freeze
    CONFIGURABLE = %i[errors events logs traces error_sample_rate event_sample_rate traces_sample_rate].freeze

    # redact filters errors, logs, spans and heartbeat output; event_redact filters event properties and traits
    # (Rails filter_parameters stay out of it).
    attr_reader :options, :transport, :logger, :initial_tags, :initial_context, :redact, :event_redact, :root

    def initialize(options = nil, defaults = {})
      @seen = ObjectSpace::WeakMap.new
      @said = {}
      @dedupe = {}
      @shapes = {}
      @runs = {}
      @lock = Mutex.new
      @pid = Process.pid
      @spans = Hash.new(0)
      @project_off = []
      @unsampled = false
      @scope_key = :"tasalio_scope_#{object_id}"
      @span_key = :"tasalio_span_#{object_id}"
      @options = { logger: Hash === options ? options[:logger] || options["logger"] : nil }
      @options = parse(options, defaults)
      @event_redact, @redact = redactors
      @request_headers = @options[:request_headers].grep(String).map(&:downcase)
      @log_floor = Tasalio::Logger::LEVELS.fetch(@options[:log_level])
      heartbeats = @options[:heartbeats]
      @scheduled = Hash === heartbeats ? heartbeats.to_h { |k, v| [Normalize.text(k, 255), v] } : [:all, "all"].include?(heartbeats)
      @heartbeats = [true, false].include?(heartbeats) ? heartbeats : !QUIET_ENVIRONMENTS.include?(@options[:environment].to_s.downcase)
      @root = Scope.new(self)
      seed(@options[:initial_scope])
      @logger = Tasalio::Logger.new(self, level: @log_floor)
      @state = start
    rescue StandardError, SystemStackError => e
      @state = :inert
      say(:error, "Tasalio could not start: #{e.class}: #{Tasalio::Errors.message(e)}", :init)
    end

    def active?
      refresh_config if @config_at && @transport.now >= @config_at
      @state == :on && !@remote_off && !@transport.stopped?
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

        hooked = @options[:before_track]
        context = lib_context(scope)
        payload = if Hash === properties && !properties.empty?
                    Normalize.copy(properties, redact: hooked ? nil : @event_redact, bytes: hooked ? 255 + Redact::SLACK : 255) || {}
                  else
                    {}
                  end
        payload = scope.registered.merge(payload) unless scope.registered.empty?
        payload = payload.first(255 - context.size).to_h if payload.size + context.size > 255
        id, timestamp = stamp(opts)
        event = { "name" => name.to_s, "event_id" => id, "timestamp" => timestamp, "user_id" => user,
                  "device_id" => device, "session_id" => session, "payload" => payload, "context" => context }.compact
        trace, span = ids(scope)
        event["trace_id"] = trace if trace
        event["span_id"] = span if span
        if hooked
          event = hook(:before_track, event, :event) or next
          %w[payload context].each { |k| event[k] = Normalize.copy(Hash === event[k] ? event[k] : {}, redact: @event_redact) || {} }
        end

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

    # One check-in of the heartbeat with this handle (section 11): status is start, ok, fail or an exit code. A value
    # of 32 hex characters is a token, pinged on its own route. Queued for the background sender, so the job never
    # waits on the network. true when queued.
    def check_in(handle = nil, status = nil, options = nil, *)
      guard(:check_in, false) do
        next false unless active?

        handle = handle.name if Symbol === handle
        next say(:warn, "check_in needs the heartbeat's handle", :check_in) || false unless String === handle && !handle.empty?
        next debug("heartbeats are off in #{@options[:environment]}; heartbeats: true sends them") || false unless @heartbeats

        token = TOKEN.match?(handle)
        unless token || @otlp
          next say(:warn, "a check-in by handle needs the secret key (tsl_sk_); nothing was sent", :check_in_key) || false
        end
        next false if @transport.dead?(handle)

        state, code = case status
                      when nil, "ok", :ok, 0, true then ["ok", nil]
                      when "start", :start then ["start", nil]
                      when "fail", :fail, false then ["fail", nil]
                      when Integer then ["fail", (status if status.between?(1, 255))]
                      when Numeric then ["fail", nil]
                      when Process::Status then status.success? ? ["ok", nil] : ["fail", status.exitstatus]
                      else next say(:warn, "check_in status is start, ok, fail or an exit code", :check_in) || false
                      end
        opts = hash(options)
        run = opts["run_id"]
        run = run.to_s if Integer === run
        run = nil unless String === run && RUN_ID.match?(run)
        output = opts["output"] || opts["body"]
        output = output_tail(output) unless output.nil?
        data = if token
                 path = +"/v1/check-ins/#{handle}"
                 path << "/#{code || state}" unless state == "ok"
                 path << "?rid=#{run}" if run
                 { "path" => path, "body" => output, "id" => handle }
               else
                 trace, span = ids(current)
                 duration = opts["duration_ms"]
                 body = { "handle" => handle, "status" => state, "runId" => run,
                          "durationMs" => (duration.round if Numeric === duration && duration.finite? && duration >= 0),
                          "exitCode" => code, "output" => output, "environment" => @options[:environment],
                          "release" => @options[:release], "traceId" => trace, "spanId" => span,
                          "eventId" => (opts["event_id"] if String === opts["event_id"] && UUID.match?(opts["event_id"])),
                          "monitor" => monitor_config(opts["monitor"]) }.compact
                 { "path" => "/v1/check-ins", "body" => JSON.generate(body), "auth" => true, "id" => handle }
               end
        unless @transport.push(:check_in, data)
          next say(:warn, "#{Transport::MAX_PINGS} check-ins are waiting to be sent; this one was dropped", :check_in_full) || false
        end

        @transport.kick
        true
      end
    end

    # start, the block as a unit of work, then ok, or fail when it raises: the error is captured once, tagged with
    # the handle and the run, and raised on. ok also when the block leaves early with break, next, return or throw;
    # exit sends its code. Option: monitor, the settings that create or update the heartbeat.
    def with_heartbeat(handle = nil, options = nil, *)
      return nil unless block_given?

      run = guard(:with_heartbeat) { open_run(handle, hash(options)) }
      return yield unless run

      status = :ok
      begin
        within(run[:scope]) do
          yield
        rescue SystemExit => e
          status = e.status
          raise
        rescue Exception => e # rubocop:disable Lint/RescueException
          status = :fail
          guard(:with_heartbeat) { fail_run(run, e) }
          raise
        end
      ensure
        guard(:with_heartbeat) { close_run(run, status) }
      end
    end
    alias monitor with_heartbeat

    # For a worker that runs for good: ok now and every interval_ms (60,000, at least 30,000), sent by the background
    # sender. Returns a heartbeat with tick and stop; once tick is used, a ping goes only after a tick.
    def start_heartbeat(handle = nil, options = nil, *)
      guard(:start_heartbeat) do
        handle = handle.name if Symbol === handle
        next say(:warn, "start_heartbeat needs the heartbeat's handle", :start_heartbeat) unless String === handle && !handle.empty?
        next nil unless active? && @heartbeats && (@otlp || TOKEN.match?(handle)) && !@transport.dead?(handle)

        ms = hash(options)["interval_ms"]
        interval = [Numeric === ms && ms.finite? ? ms : 60_000, 30_000].max / 1000.0
        created = nil
        beat = @transport.heartbeat(handle) { created = Heartbeat.new(self, handle, interval, @transport.now) }
        check_in(handle, :ok) if created
        beat
      end || Heartbeat.new(nil, nil, 0, 0)
    end

    def stop_heartbeat(handle)
      @transport&.stop_heartbeat(handle)
    end

    # The handle or token a scheduled job checks in with, nil when it has no heartbeat. A heartbeat counts against
    # the plan, so only the jobs the heartbeats hash names have one: under the handle or token given, or under the
    # job's own name when the value is true. heartbeats: :all names every job.
    def scheduled_heartbeat(name)
      return nil unless active? && @heartbeats && String === name

      given = Hash === @scheduled ? @scheduled[name] : @scheduled
      given = given.name if Symbol === given
      given = name.downcase.gsub(/[^a-z0-9_-]+/, "-")[0, 64] if given == true
      given if String === given && !given.empty? && (@otlp || TOKEN.match?(given))
    end

    # Heartbeat runs still open when the process exits fail; exit! gives its own code.
    def finish_runs(status = :fail)
      return if @runs.empty?

      guard(:with_heartbeat) { @runs.values.each { |run| close_run(run, status) } }
    end

    def flush(timeout_ms = nil, *)
      guard(:flush, false) do
        next true unless @transport
        next false if @state == :closed || Thread.current[:tasalio_hook] || Thread.current[:tasalio_internal]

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

    # Framework adapters: one request, one job, one outgoing request.

    def request(env)
      scope = guard(:request) { adopt(@root.fresh, headers_of(env)).tap { |s| s.env = env } }
      return yield unless scope

      span = guard(:request) do
        scope.sampled = false if BOT.match?(env["HTTP_USER_AGENT"].to_s)
        server_span(scope, env)
      end
      status = 500
      within(scope, span) do
        response = yield
        status = response[0].to_i if Array === response
        if status >= 500 && (error = env["action_dispatch.exception"] || env["sinatra.error"] || env["rack.exception"])
          guard(:request) { capture(error, nil, "mechanism" => { "type" => "framework", "handled" => false }) }
        end
        response
      rescue Exception => e # rubocop:disable Lint/RescueException
        unless e.is_a?(SignalException) || e.is_a?(SystemExit)
          guard(:request) { capture(e, nil, "mechanism" => { "type" => "framework", "handled" => false }) unless noise?(e) }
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
      heartbeat = meta && guard(:job) { scheduled_heartbeat(meta["heartbeat"]) }
      within(scope, span) do
        heartbeat ? with_heartbeat(heartbeat, "monitor" => meta["monitor"], "quiet" => quiet) { yield } : yield
      rescue Exception => e # rubocop:disable Lint/RescueException
        span&.error!(e.class.name)
        if quiet
          @seen[e] = true
        elsif !e.is_a?(SignalException) && !e.is_a?(SystemExit)
          guard(:job) { capture(e, nil, "mechanism" => { "type" => "job", "handled" => false }) }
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
        heartbeat, monitor = Fiber[:tasalio_heartbeat]
        meta = { "user_id" => scope.user_id, "device_id" => scope.device_id, "session_id" => scope.session_id,
                 "heartbeat" => heartbeat, "monitor" => monitor }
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
        span = child_span(req.method.to_s, "kind" => :client, "attributes" => { "http.request.method" => req.method.to_s, "url.full" => Normalize.url(url), "server.address" => host }) if traced?
        if target
          scope = current
          trace, span_id = ids(scope)
          req["traceparent"] ||= span&.traceparent || "00-#{trace}-#{span_id || SecureRandom.hex(8)}-#{sampled?(scope) ? "01" : "00"}" if trace
          ours = { "tasalio.device_id" => scope.device_id, "tasalio.session_id" => scope.session_id }.compact
          unless ours.empty?
            theirs = req["baggage"].to_s.split(",").map(&:strip).reject { |m| m.empty? || ours.key?(m.split("=", 2).first.strip) }
            req["baggage"] = (theirs + ours.map { |k, v| "#{k}=#{URI.encode_uri_component(v)}" }).join(",")
          end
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

    def traced?
      active? && @options[:traces] && @otlp && !@otel
    end

    # Whether a notification would become a span: checked before any work on its payload.
    def sampled_span?
      traced? && current_span&.sampled
    end

    # An ActiveSupport notification turned into a finished span under the current one.
    def notification_span(name, kind, duration, attributes)
      return unless sampled_span?

      parent = current_span
      Span.new(self, name, kind: kind, trace_id: parent.trace_id, parent_id: parent.span_id, attributes: attributes,
                           duration: duration).finish
    end

    # Internal: called by spans, the logger, the scope and the transport.

    def record_span(span)
      return unless traced?

      scope = current
      push_span(span.to_otlp({ "user.id" => scope.user_id, "session.id" => scope.session_id, "device.id" => scope.device_id }))
    end

    def push_span(data)
      return unless active? && @options[:traces] && @otlp

      over = @lock.synchronize do
        @spans.clear if @spans.size > 10_000 # every trace's count is forgotten at once: a trace still open may then pass MAX_SPANS
        (@spans[data["traceId"]] += 1) > MAX_SPANS
      end
      if over
        @transport.count("queue_overflow", :span)
        return
      end
      data = hook(:before_send_span, data, :span) or return
      @transport.push(:span, seal(data))
    end

    def log(severity, message, attributes)
      exception = Exception === message ? message : nil
      attrs = Hash === attributes ? attributes.dup : {}
      key = [:exception, "exception"].find { |k| Exception === attrs[k] }
      exception ||= attrs.delete(key) if key
      if exception && severity >= ::Logger::ERROR && @options[:errors]
        capture(exception, nil, "mechanism" => { "type" => "logger", "handled" => true })
      end
      return unless @options[:logs] && @otlp && severity >= @log_floor
      return unless admit_log?

      body = if Hash === message
               attrs = message.merge(attrs)
               JSON.generate(Normalize.copy(message, redact: @redact, bytes: 2048) || {})
             elsif exception && (message.nil? || message.equal?(exception))
               "#{Normalize.type_name(exception)}: #{Errors.message(exception)}"
             else
               message
             end
      body = Normalize.text(body, 32_768 + Redact::SLACK)
      body = body.sub(STARTED, '\\1[Filtered]') if !@options[:send_default_pii] && body.start_with?("Started ")
      scope = current
      trace, span = ids(scope)
      attrs = attrs.first(120).to_h if attrs.size > 120
      if exception
        attrs.merge!("exception.type" => Normalize.type_name(exception), "exception.message" => Errors.message(exception),
                     "exception.stacktrace" => Array(exception.backtrace).first(Errors::MAX_FRAMES).join("\n"))
      end
      attrs.merge!({ "user.id" => scope.user_id, "session.id" => scope.session_id, "device.id" => scope.device_id,
                     "request.id" => scope.env && scope.env["action_dispatch.request_id"] }.compact)
      number, text = Tasalio::Logger::SEVERITY.fetch(severity, [9, "info"])
      t = Tasalio.nanos.to_s
      record = { "timeUnixNano" => t, "observedTimeUnixNano" => t, "severityNumber" => number, "severityText" => text,
                 "body" => { "stringValue" => body }, "attributes" => Tasalio.otlp_attributes(attrs, @redact),
                 "traceId" => trace, "spanId" => span }.compact
      record = hook(:before_send_log, record, :log) or return
      @transport.push(:log, seal(record))
    end

    # Section 19 over one OTLP log record or span, ours or another instrumentation's, after its hook: the name, the
    # body and every attribute, cut to the limits.json otlp limits.
    def seal(record)
      record["name"] = @redact.clip(record["name"], 512) if String === record["name"]
      body = record["body"]
      body["stringValue"] = @redact.clip(body["stringValue"], 32_768) if Hash === body && String === body["stringValue"]
      status = record["status"]
      status["message"] = @redact.clip(status["message"], 1024) if Hash === status && String === status["message"]
      attributes = record["attributes"]
      record["attributes"] = attributes.first(128).filter_map { |a| seal_attribute(a) } if Array === attributes
      record
    end

    def resource
      @resource ||= { "attributes" => Tasalio.otlp_attributes(
        "service.name" => @options[:service] || File.basename($PROGRAM_NAME.to_s), "service.version" => @options[:release],
        "deployment.environment.name" => @options[:environment], "telemetry.sdk.name" => "tasalio-ruby",
        "telemetry.sdk.version" => VERSION, "telemetry.sdk.language" => "ruby", "process.pid" => Process.pid,
        "host.name" => @options[:server_name]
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

    # Runs a before_* hook: nil drops the record and counts it, a hook that raises drops only that record. A capture
    # made from inside a hook is queued without running the hooks again.
    def hook(name, record, category)
      fn = @options[name]
      return record if fn.nil? || Thread.current[:tasalio_hook]

      entered = Thread.current[:tasalio_hook] = true
      out = fn.call(record)
      return out if Hash === out

      say(:warn, "#{name} returned something that is not a record; it was dropped", :"#{name}_type") unless out.nil?
      drop(:before_send, category) if category
      nil
    rescue StandardError, SystemStackError => e
      say(:warn, "#{name} raised #{e.class}; the record was dropped", name)
      drop(:before_send, category) if category
      nil
    ensure
      Thread.current[:tasalio_hook] = nil if entered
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

    # A forked child starts over: its own lock (a parent's thread may have held this one), no open heartbeat runs,
    # and a sender with an empty queue.
    def after_fork
      return if @pid == Process.pid

      @pid = Process.pid
      @lock = Mutex.new
      @runs = {}
      @resource = nil
      @transport&.after_fork
      @config_at ||= @transport&.now # a fetch the parent had under way did not come along
    end

    # Process.exit! runs no at_exit hook: open heartbeat runs send its code, and the queue is flushed, here.
    def exiting(status)
      return if @pid != Process.pid

      finish_runs(status == true ? 0 : status == false ? 1 : status)
      flush
    end

    # A request error Rails itself answers with a 4xx (rescue_responses) is not one to report. Its cause does not
    # count: a 500 raised while handling a RecordNotFound is still a 500.
    def noise?(exception)
      defined?(::ActionDispatch::ExceptionWrapper) && ::ActionDispatch::ExceptionWrapper.new(nil, exception).rescue_response?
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
      @config&.join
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
        say(:warn, "a public key (tsl_pk_) sends errors and events only; logs, traces and heartbeats need the secret key (tsl_sk_)", :public_key) unless @otlp
        @transport = Transport.new(self)
        @code = @options.slice(*CONFIGURABLE)
        fetch_config
        :on
      end
    end

    # Section 23: the first set variable. An empty one, one holding its own name, or a $NAME or ${NAME} left unexpanded
    # by the platform, is skipped.
    def release_from(env)
      RELEASE_ENV.each do |name|
        value = env[name]
        value = pull_request_head(env) || value if name == "GITHUB_SHA" && env["GITHUB_EVENT_NAME"].to_s.start_with?("pull_request")
        return value unless value.to_s.empty? || value == name || value.match?(/\A\$\{?\w+\}?\z/)
      end
      nil
    end

    # Both redactors filter the app's own secrets as literals: redact_values, the SDK's key, and with redact_env_values
    # the value of every environment variable named like a secret.
    def redactors
      keys = @options[:redacted_keys]
      values = [@options[:key], *@options[:redact_values]]
      if @options[:redact_env_values]
        names = Redact.new(keys)
        # PWD and OLDPWD match "pwd", and the working directory would filter every path in every stack.
        ENV.each do |name, value|
          next unless name.valid_encoding? && value.valid_encoding?

          values << value if value.bytesize >= 12 && !value.match?(/\A\d+\z/) && !%w[PWD OLDPWD].include?(name) && names.key?(name)
        end
      end
      [Redact.new(keys, values), Redact.new(keys, values)]
    end

    def pull_request_head(env)
      JSON.parse(File.read(env["GITHUB_EVENT_PATH"].to_s)).dig("pull_request", "head", "sha")
    rescue StandardError
      nil
    end

    # Once at start, then again when its max-age (at least a minute) has passed. Each config replaces the last, so
    # one that lifts a restriction gives back the code's own value, never more (section 22).
    def fetch_config
      @config = Thread.new { remote_config }
      @config.report_on_exception = false
    end

    # The thread that takes the due time makes the one fetch.
    def refresh_config
      fetch_config if @lock.synchronize { @config_at.tap { @config_at = nil } }
    end

    def remote_config
      Thread.current[:tasalio_internal] = true
      status, headers, raw = @transport.request("GET", "/v1/config", { "Authorization" => "Bearer #{@options[:key]}" }, nil)
      ttl = [headers.to_h.find { |k, _| k.to_s.casecmp?("cache-control") }&.last.to_s[/max-age=(\d+)/, 1].to_i, 60].max
      return unless status == 200

      config = JSON.parse(raw)
      return unless Hash === config

      minimum = config["min_sdk_version"]["tasalio-ruby"] if Hash === config["min_sdk_version"]
      outdated = minimum && Gem::Version.new(minimum.to_s) > Gem::Version.new(VERSION)
      say(:warn, "this tasalio gem (#{VERSION}) is older than the project allows (#{minimum}); upgrade it. Nothing will be sent.", :min_sdk_version) if outdated
      services = Hash === config["services"] ? config["services"] : {}
      off = %i[errors events logs traces].select { |product| services[product.to_s] == false }
      rates = %i[error_sample_rate event_sample_rate traces_sample_rate].to_h do |rate|
        [rate, Numeric === config[rate.to_s] ? [@code[rate], config[rate.to_s]].min : @code[rate]]
      end
      @options.merge!(@code.slice(:errors, :events, :logs, :traces).to_h { |k, v| [k, v && !off.include?(k)] }, rates)
      @project_off = off
      @remote_off = config["enabled"] == false || outdated
    rescue StandardError, Timeout::Error => e
      debug("could not read /v1/config: #{e.class}")
    ensure
      @config_at = @transport.now + (ttl || 60)
    end

    def parse(options, defaults)
      given = Hash === options ? options : {}
      say(:warn, "init takes a hash of options", :options) unless options.nil? || Hash === options
      env = ENV.to_h
      out = DEFAULTS.merge(defaults)
      ENV_NAMES.each do |name, var|
        next if env[var].to_s.empty?
        next out[name] = :all if name == :heartbeats && env[var].casecmp?("all")

        out[name] = case name == :heartbeats ? true : DEFAULTS[name]
                    when true, false then !%w[false 0 no off].include?(env[var].downcase)
                    when Float then Float(env[var], exception: false) || DEFAULTS[name]
                    when Integer then Integer(env[var], exception: false)&.clamp(0, nil) || DEFAULTS[name]
                    else env[var]
                    end
      end
      given.each do |raw, value|
        next if value.nil?

        name = (String === raw || Symbol === raw ? raw : "").to_sym
        value = value.name if name == :log_level && Symbol === value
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
      %i[flush_at max_queue_size max_queue_bytes max_batch_size request_timeout_ms shutdown_timeout_ms source_context_lines
         max_logs_per_second max_errors_per_minute].each { |n| out[n] = out[n].finite? ? out[n].to_i : DEFAULTS[n] }
      out[:log_level] = out[:log_level].downcase
      unless Tasalio::Logger::LEVELS.key?(out[:log_level])
        say(:warn, "log_level is debug, info, warn, error, fatal or off; using info", :option_log_level)
        out[:log_level] = "info"
      end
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
      when nil
        case name
        when :initial_scope then Hash === value
        when :heartbeats then value == true || value == false || Hash === value || value == :all || value == "all"
        when :clock then value.respond_to?(:now) && value.respond_to?(:sleep)
        else String === value
        end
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
    # the root once the request or job it came from has ended, however many copies down.
    def current
      owner, scope = Fiber[@scope_key]
      return @root unless scope
      return @root if scope.ended?
      return scope if owner.equal?(Fiber.current)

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
      span = Fiber[@span_key]
      span unless span && Fiber[@scope_key]&.last&.ended?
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

    def hash(value)
      return {} unless Hash === value

      value.each_with_object({}) { |(k, v), h| h[snake(String === k ? k : Normalize.plain(k))] = v }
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
      @lib ||= { "$lib" => "tasalio-ruby", "$lib_version" => VERSION, "$spec" => SPEC, "release" => @options[:release],
                 "environment" => @options[:environment], "$server_name" => @options[:server_name] }.compact.freeze
      route = Normalize.route(scope.env)
      route ? @lib.merge("$route" => route) : @lib.dup
    end

    # A caller's own event id (a UUID) and timestamp (a Time or an ISO 8601 string) are sent as given.
    def stamp(opts)
      id = opts["event_id"]
      at = opts["timestamp"]
      [String === id && UUID.match?(id) ? id : SecureRandom.uuid,
       if Time === at then at.getutc.iso8601(3)
       elsif String === at && TIMESTAMP.match?(at) then at
       else now
       end]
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
      sets, onces = [sets, onces].map do |m|
        m.to_h { |k, v| [k, @event_redact.key?(k) ? Normalize::FILTERED : (String === v ? @event_redact.clip(v, 255) : v)] }
      end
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
      type = exception ? Normalize.text(Normalize.type_name(exception), 256) : "Message"
      value = exception ? Errors.message(exception, 8192 + Redact::SLACK) : Normalize.text(message, 8192 + Redact::SLACK)
      text = "#{type}: #{value}"
      shape = [text, user, device, (scope.trace_id unless user || device)] # anonymous actors are told apart by their unit of work
      return drop(:deduplicated, :error) || "" if repeat?(shape) # before any frame is read: a storm costs a lookup

      root = Tasalio.root
      lines = @options[:source_context_lines]
      synthetic = exception.nil? || exception.backtrace.nil? # never raised: the stack is the capture site's
      exceptions = if exception
                     Errors.chain(exception, root, lines)
                   else
                     [{ "type" => type, "value" => value, "stack" => Errors.here(root, lines) }]
                   end
      exceptions[0]["stack"] = Errors.here(root, lines) if exception && synthetic
      mechanism = { "type" => "manual", "handled" => true, "synthetic" => synthetic }
      mechanism.merge!(opts["mechanism"].transform_keys(&:to_s)) if Hash === opts["mechanism"]
      mechanism["handled"] = opts["handled"] if opts.key?("handled")
      return drop(:event_processor, :error) || "" if NOISE.any? { |n| text.include?(n) } || ignored?(exceptions, exception ? Errors.causes(exception) : [])

      trace, span = ids(scope)
      level = opts["level"].to_s
      level = "warning" if level == "warn"
      level = exception ? "error" : "info" unless %w[fatal error warning info].include?(level)
      id, timestamp = stamp(opts)
      error = { "event_id" => id, "timestamp" => timestamp, "level" => level, "release" => @options[:release],
                "environment" => @options[:environment], "exceptions" => exceptions, "mechanism" => mechanism,
                "user_id" => user, "device_id" => device, "session_id" => session, "trace_id" => trace, "span_id" => span,
                "tags" => scope.tags.merge(Hash === opts["tags"] ? opts["tags"] : {}),
                "context" => scope.context.merge(execution_context).merge(Hash === opts["context"] ? opts["context"] : {})
                                  .merge(lib_context(scope)),
                "breadcrumbs" => scope.breadcrumbs.dup, "request" => request_of(scope.env, opts["request"]),
                "fingerprint" => Array === opts["fingerprint"] ? opts["fingerprint"].first(8) : nil }
      if @options[:before_send]
        error = hook(:before_send, plain(error, nil), :error) or return ""
      end
      error = plain(error, @redact)
      return drop(:sample_rate, :error) || "" if !@unsampled && rand >= @options[:error_sample_rate]

      refused = admit(shape, text)
      return drop(refused, :error) || "" if refused

      @transport.push(:error, error) ? error["event_id"].to_s : ""
    end

    # An error's free-form parts as bounded plain data. With redact, after the hook, keys and values are filtered and
    # strings cut to their limits; without, for the hook, strings keep 1 KiB of slack so none is cut ahead of a pattern.
    def plain(error, redact)
      slack = redact ? 0 : Redact::SLACK
      { "tags" => [1, 200], "context" => [3, 255], "breadcrumbs" => [4, 255], "request" => [3, 1024],
        "fingerprint" => [1, 128] }.each do |key, (depth, bytes)|
        error[key] = Normalize.copy(error[key], redact: redact, depth: depth, bytes: bytes + slack) if error[key]
      end
      if redact
        Array(error["exceptions"]).each do |exception|
          next unless Hash === exception

          exception["value"] = redact.clip(exception["value"], 8192) if String === exception["value"]
          Array(exception["stack"]).each do |frame|
            next unless Hash === frame

            frame["context_line"] = redact.line(frame["context_line"]) if String === frame["context_line"]
            %w[pre_context post_context].each do |k|
              frame[k] = frame[k].map { |line| String === line ? redact.line(line) : line } if Array === frame[k]
            end
          end
        end
      end
      error.delete_if { |_, v| v.nil? || v == {} || v == [] }
    end

    # Under one lock: a repeat inside the fixed window of its shape and actor is :deduplicated; past
    # max_errors_per_minute of one shape, across actors, it is :ratelimit. The 50 shapes seen last are tracked.
    def admit(shape, text)
      t = Clock.now
      max = @options[:max_errors_per_minute]
      @lock.synchronize do
        @dedupe.shift while (oldest = @dedupe.first) && t - oldest[1] > DEDUPE_WINDOW # kept in the order they came
        next :deduplicated if @dedupe.key?(shape)

        if max.positive?
          since, sent = @shapes.delete(text) || [t, 0]
          since, sent = t, 0 if t - since >= 60
          @shapes[text] = [since, sent + 1]
          @shapes.shift if @shapes.size > 50
          next :ratelimit if sent >= max
        end
        @dedupe[shape] = t
        nil
      end
    end

    def repeat?(shape)
      started = @lock.synchronize { @dedupe[shape] }
      started && Clock.now - started < DEDUPE_WINDOW
    end

    # max_logs_per_second with a burst of ten times the rate. Past it the newest line is dropped before any work.
    def admit_log?
      rate = @options[:max_logs_per_second]
      return true if rate.zero?

      t = Clock.now
      admitted = @lock.synchronize do
        @log_tokens = [(@log_tokens || rate * 10) + ((t - (@log_at || t)) * rate), rate * 10].min
        @log_at = t
        @log_tokens >= 1 && (@log_tokens -= 1)
      end
      return true if admitted

      @transport.count("ratelimit", :log)
      say(:warn, "more than max_logs_per_second (#{rate}) log lines a second; the newest are dropped", :log_valve)
      false
    end

    def seal_attribute(attribute)
      return nil unless Hash === attribute

      key = attribute["key"]
      value = attribute["value"]
      return nil unless String === key && Hash === value
      return attribute if IDENTITY.include?(key)

      text = value["stringValue"]
      if @redact.key?(key) || (key.include?(".header.") && Normalize::SECRET_HEADER.match?(key))
        text = Normalize::FILTERED
      elsif String === text
        text = Normalize.url(text) if URLS.include?(key)
        text = Normalize.path(text) if PATHS.include?(key)
        text = Normalize.sql(text) if SQL.include?(key)
        text = @redact.clip(text, LONG_VALUES.include?(key) ? 16_384 : 2048)
      else
        return attribute
      end
      kept = Normalize.text(key, 255)
      return attribute if kept.equal?(key) && value.size == 1 && text.equal?(value["stringValue"]) # nothing had to go

      { "key" => kept, "value" => { "stringValue" => text } }
    end

    def open_run(handle, opts)
      handle = handle.name if Symbol === handle
      id = SecureRandom.uuid
      scope = current.equal?(@root) ? @root.fresh : current.fork
      scope.set_tag("heartbeat.handle", handle) if String === handle && !TOKEN.match?(handle)
      scope.set_tag("heartbeat.run_id", id)
      run = { handle: handle, id: id, scope: scope, started: Clock.now, quiet: opts["quiet"] }
      return nil unless within(scope) { check_in(handle, :start, "run_id" => id, "monitor" => opts["monitor"]) }

      @lock.synchronize { @runs[id] = run }
      run
    end

    def fail_run(run, error)
      run[:output] = "#{Normalize.type_name(error)}: #{Errors.message(error)}"
      return if run[:quiet] || SignalException === error

      id = capture(error, nil, "mechanism" => { "type" => "job", "handled" => false })
      run[:event_id] = id unless id.empty?
    end

    def close_run(run, status)
      return unless @lock.synchronize { @runs.delete(run[:id]) }

      within(run[:scope]) do
        check_in(run[:handle], status, "run_id" => run[:id], "duration_ms" => (Clock.now - run[:started]) * 1000,
                                       "output" => run[:output], "event_id" => run[:event_id])
      end
    end

    # schedule is only ever a cron string: an interval (3600, 1.hour) goes as interval_seconds, a whole number.
    def monitor_config(given)
      return nil unless Hash === given

      raw = given.transform_keys(&:to_s)
      config = (Normalize.copy(raw, depth: 1) || {}).slice("name", "timezone", "grace")
      schedule, every = raw.values_at("schedule", "interval_seconds")
      every = schedule if schedule.is_a?(Numeric)
      if every.is_a?(Numeric) && every.to_f.finite?
        config["interval_seconds"] = every.to_i
      elsif String === schedule
        config["schedule"] = Normalize.text(schedule, 255)
      end
      config unless config.empty?
    end

    # The last 10,000 bytes, redacted before they are cut, so the line that failed survives.
    def output_tail(value)
      raw = String === value ? value : Normalize.plain(value)
      keep = OUTPUT_BYTES + Redact::SLACK
      raw = raw.byteslice(-keep, keep) if raw.bytesize > keep
      Normalize.tail(@redact.text(Normalize.text(raw, 4 * keep)), OUTPUT_BYTES)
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
      route = Normalize.route(env)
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

    def request_of(env, given)
      req = {}
      if Hash === env
        req["method"] = env["REQUEST_METHOD"]
        req["route"] = Normalize.route(env)
        req["url"] = "#{env["rack.url_scheme"]}://#{env["HTTP_HOST"] || env["SERVER_NAME"]}#{env["SCRIPT_NAME"]}#{req["route"] || Normalize.path(env["PATH_INFO"])}"
        params = env["action_dispatch.request.path_parameters"]
        req["controller"], req["action"] = params[:controller], params[:action] if Hash === params
        headers = env.select { |k, _| String === k && (k.start_with?("HTTP_") || %w[CONTENT_TYPE CONTENT_LENGTH].include?(k)) }
        req["headers"] = Normalize.headers(headers.to_h { |k, v| [k.delete_prefix("HTTP_").downcase.tr("_", "-"), v] },
                                           @options[:send_default_pii], @redact, @request_headers)
      end
      req.merge!(given) if Hash === given
      req.compact
    end

    def headers_of(request)
      env = request.respond_to?(:env) && !(Hash === request) ? request.env : request
      return {} unless Hash === env

      given = env["headers"] || env[:headers]
      if Hash === given
        given.to_h { |k, v| [k.to_s.downcase, Array === v ? v.join(",") : v] }
      else
        { "traceparent" => env["HTTP_TRACEPARENT"], "baggage" => env["HTTP_BAGGAGE"], "cookie" => env["HTTP_COOKIE"] }
      end
    end

    # traceparent and baggage first, the tsl_did and tsl_ses cookies when baggage is absent (section 4.4).
    def adopt(scope, headers)
      parent(scope, headers["traceparent"])
      baggage = String === headers["baggage"] ? headers["baggage"] : ""
      bag = baggage.split(",").to_h { |pair| pair.strip.split(";").first.to_s.split("=", 2).map { |s| URI.decode_uri_component(s.to_s.strip) } }
      device = bag["tasalio.device_id"]
      session = bag["tasalio.session_id"]
      if device.nil? && String === headers["cookie"]
        cookies = headers["cookie"].split(/[;,]/).to_h { |c| c.strip.split("=", 2) }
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
