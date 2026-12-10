# frozen_string_literal: true

require "json"
require "net/http"
require "stringio"
require "time"
require "zlib"

module Tasalio
  # The queue and the one background sender of a client. spec/fixtures/responses.json is its state machine.
  class Transport
    ENDPOINTS = { event: "/v1/batch", identify: "/v1/batch", error: "/v1/errors", log: "/v1/logs", span: "/v1/traces" }.freeze
    GOVERNS = { "/v1/batch" => %w[event identify], "/v1/errors" => %w[error] }.freeze
    MAX_ITEMS = { "/v1/batch" => 1000, "/v1/errors" => 50, "/v1/logs" => 1000, "/v1/traces" => 1000 }.freeze
    MAX_BYTES = 5_242_880
    MAX_QUEUE_BYTES = 16_777_216
    CORE = %i[event identify error].freeze
    CATEGORIES = %w[event identify error log span].freeze
    USER_AGENT = "tasalio-ruby/#{VERSION}".freeze
    SIX_HOURS = 21_600
    MAX_ATTEMPTS = 10
    MONTHLY = %w[monthly_cap_exceeded monthly_error_cap_exceeded project_monthly_cap_exceeded
                 project_monthly_error_cap_exceeded].freeze
    RESETS = [IOError, Errno::ECONNRESET, Errno::ECONNABORTED, Errno::EPIPE, OpenSSL::SSL::SSLError].freeze

    # data is the record's JSON, serialised once at push; for a check_in it is { "path", "body" }.
    # A plain object, so queue arithmetic is by identity: two identical records are still two.
    class Item
      attr_accessor :category, :data, :attempts, :next_at, :bytes

      def initialize(category, data, bytes)
        @category = category
        @data = data
        @bytes = bytes
        @attempts = 0
        @next_at = 0.0
      end
    end

    attr_reader :responses

    def self.decide(endpoint, status, headers, body, now = Time.now)
      h = (headers || {}).to_h { |k, v| [k.to_s.downcase, Array(v).first.to_s] }
      code = (Hash === body && (body["error"] || body["message"])).to_s
      otlp = !GOVERNS.key?(endpoint)
      after = retry_after(h["retry-after"], now)
      case status
      when 200..299 then { action: :drop, code: "ok" }
      when 300..399 then { action: :shutdown, code: "redirect" }
      when 400 then code.match?(/gzip/i) ? { action: :degrade, degrade: :disable_gzip, code: code } : { action: :drop, invalid: true, code: code }
      when 401 then { action: :shutdown, code: code }
      when 403 then otlp ? { action: :drop, invalid: true, code: code } : { action: :shutdown, code: code }
      when 413 then { action: :split, code: code }
      when 429
        return { action: :retry, wait: after, code: code } if otlp

        governed = GOVERNS[endpoint]
        secs, named = categories(h["x-ratelimit-categories"])
        cats = named & governed
        secs = nil if cats.empty?
        cats = governed if cats.empty?
        wait = secs&.positive? ? secs : after
        billing = MONTHLY.include?(code)
        wait = [wait || SIX_HOURS, SIX_HOURS].min if billing
        { action: :hold, wait: wait, categories: cats, billing: billing, code: code }
      when 0, 500..599
        return { action: :drop, invalid: true, code: code } if otlp && ![0, 502, 503, 504].include?(status)

        { action: :retry, wait: after, code: code }
      else { action: :drop, invalid: true, code: code }
      end
    end

    def self.retry_after(value, now)
      return nil if value.nil? || value.empty?
      return value.to_i if value.match?(/\A\d+\z/)

      [(Time.httpdate(value) - now).ceil, 0].max
    rescue ArgumentError
      nil
    end

    def self.categories(value)
      return [nil, []] if value.nil?

      secs, cats = value.split(",").first.to_s.split(":", 2)
      [secs.to_s.empty? ? nil : secs.to_i, cats.to_s.split(";").map(&:strip)]
    end

    def initialize(client)
      @client = client
      @opts = client.options
      @send = @opts[:transport] || method(:http)
      @gzip = true
      @responses = {}
      reset
    end

    def reset
      @pid = Process.pid
      @queues = Hash.new { |h, category| h[category] = [] } # one per category: the oldest of each is first
      @size = 0
      @bytes = 0
      @holds = {}
      @strikes = Hash.new(0)
      @reports = Hash.new(0)
      @lock = Mutex.new
      @cv = ConditionVariable.new
      @send_lock = Mutex.new
      @close_lock = Mutex.new
      @thread = nil
      @http = nil # a forked child leaves its parent's connection alone
      @http_lock = Mutex.new
    end

    def after_fork
      reset if Process.pid != @pid
    end

    # true when queued. A record that cannot be serialised costs only itself.
    def push(category, data)
      after_fork
      json = category == :check_in ? data : JSON.generate(data)
      bytes = category == :check_in ? 0 : json.bytesize
      return count("invalid", category) && false if bytes > MAX_BYTES

      @lock.synchronize do
        while (over = full?(category, bytes)) && (victim = victim_for(category, over))
          take([victim], "queue_overflow")
        end
        return count("queue_overflow", category) && false if full?(category, bytes)

        @queues[category] << Item.new(category, json, bytes)
        @size += 1
        @bytes += bytes
        @cv.signal if @size >= @opts[:flush_at]
      end
      start
      true
    rescue StandardError, SystemStackError => e
      @client.debug("dropped a #{category} that is not valid JSON: #{e.class}")
      count("invalid", category)
      false
    end

    def count(reason, category, quantity = 1)
      @reports[[reason, category.to_s]] += quantity if CATEGORIES.include?(category.to_s)
      @client.debug("dropped #{quantity} #{category} (#{reason})")
      true
    end

    def kick
      @lock.synchronize { @cv.signal }
      start
    end

    def flush(timeout)
      return false if @stopped

      after_fork
      deadline = now + timeout
      sending(deadline) do
        @deadline = deadline
        targets = @lock.synchronize { queued }
        ok = true
        loop do
          break if @stopped || now >= deadline

          pending = @lock.synchronize { targets & queued }
          break if pending.empty?

          t = now
          ready = pending.select { |i| i.next_at <= t && !held?(i.category, t) }
          if ready.empty?
            wake = pending.map { |i| [i.next_at, @holds[i.category.to_s] || 0].max }.min
            break if wake > deadline

            sleep(wake - t)
            next
          end
          pings, ready = ready.partition { |i| i.category == :check_in }
          pings.each { |i| ok = false unless ping(i) }
          ready.group_by { |i| ENDPOINTS[i.category] }.each do |endpoint, items|
            items.each_slice(MAX_ITEMS[endpoint]) { |chunk| ok = false if deliver(endpoint, chunk) == false }
          end
        end
        send_report unless @stopped || now >= deadline
        ok && !@stopped && (@lock.synchronize { targets & queued }).empty?
      end
    end

    # The sender's lock, waited for no longer than the deadline: a request stuck in the background never holds a
    # flush or close past its budget.
    def sending(deadline)
      until @send_lock.try_lock
        return false if now >= deadline

        sleep(0.005)
      end
      begin
        yield
      ensure
        @send_lock.unlock
      end
    end

    def close(timeout)
      @close_lock.synchronize do
        return @closed unless @closed.nil?

        ok = flush(timeout)
        @lock.synchronize do
          take(queued, "send_error")
          @cv.signal
        end
        @closed = ok
        disconnect_idle
        ok
      end
    end

    def stopped?
      @stopped
    end

    def request(method, path, headers, body, deadline = nil)
      timeout = @opts[:request_timeout_ms] / 1000.0
      timeout = [[deadline - now, 0.05].max, timeout].min if deadline
      @send.call(method, @opts[:host] + path, headers.merge("User-Agent" => USER_AGENT), body, timeout)
    end

    private

    # One kept-alive connection per client, shared by the sender and the config request (section 15.2).
    def http(method, url, headers, body, timeout)
      uri = URI(url)
      was = Thread.current[:tasalio_internal]
      Thread.current[:tasalio_internal] = true
      req = (method == "GET" ? Net::HTTP::Get : Net::HTTP::Post).new(uri)
      headers.each { |k, v| req[k] = v }
      req.body = body if body
      res = Timeout.timeout(timeout) { @http_lock.synchronize { exchange(uri, req, timeout) } } # net/http's own timeouts are per read
      [res.code.to_i, res.each_header.to_h, res.body.to_s]
    ensure
      Thread.current[:tasalio_internal] = was
    end

    # Under @http_lock. A kept connection the ingest closed as the request went out is retried once on a new one.
    def exchange(uri, req, timeout)
      fresh = !@http&.started?
      res = done = nil
      begin
        connect(uri, timeout) if fresh
        done = @http.request(req) { |r| res = r }
      rescue *RESETS
        raise if fresh || res

        fresh = true
        retry
      end
    ensure
      disconnect unless done && @closed.nil?
    end

    def connect(uri, timeout)
      disconnect
      @http = Net::HTTP.new(uri.host, uri.port)
      @http.use_ssl = uri.scheme == "https"
      @http.open_timeout = @http.read_timeout = @http.write_timeout = timeout
      @http.keep_alive_timeout = 30 # past flush_interval_ms; a close the server sends is seen before reuse
      @http.start
    end

    def disconnect
      @http.finish if @http&.started?
    end

    # A request still running when the client closes disconnects itself, as it sees @closed.
    def disconnect_idle
      disconnect if @http_lock.try_lock
    ensure
      @http_lock.unlock if @http_lock.owned?
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def held?(category, t)
      (@holds[category.to_s] || 0) > t
    end

    def start
      return if @thread&.alive? || !@closed.nil?

      @thread = Thread.new { run }
      @thread.report_on_exception = false
    rescue ThreadError
      nil
    end

    def run
      Thread.current[:tasalio_internal] = true
      interval = @opts[:flush_interval_ms] / 1000.0
      while @closed.nil?
        @lock.synchronize { @cv.wait(@lock, interval) }
        break unless @closed.nil?

        begin
          flush(@opts[:shutdown_timeout_ms] / 1000.0)
        rescue StandardError => e
          @client.say(:warn, "the background send failed: #{e.class}: #{Tasalio::Errors.message(e)}", :sender)
        end
      end
    end

    def body_for(endpoint, chunk, report)
      list = ->(items) { "[#{items.map(&:data).join(",")}]" }
      body = case endpoint
             when "/v1/batch"
               %({"batch":#{list.call(chunk.select { |i| i.category == :event })},"identify":#{list.call(chunk.select { |i| i.category == :identify })}})
             when "/v1/errors" then %({"errors":#{list.call(chunk)}})
             when "/v1/logs"
               %({"resourceLogs":[{"resource":#{JSON.generate(@client.resource)},"scopeLogs":[{"scope":#{JSON.generate(@client.otel_scope)},"logRecords":#{list.call(chunk)}}]}]})
             else
               %({"resourceSpans":[{"resource":#{JSON.generate(@client.resource)},"scopeSpans":[{"scope":#{JSON.generate(@client.otel_scope)},"spans":#{list.call(chunk)}}]}]})
             end
      return body if report.empty?

      discarded = report.map { |(r, c), q| { "reason" => r, "category" => c, "quantity" => q } }
      "#{body.chomp("}")},\"client_report\":#{JSON.generate("discarded" => discarded)}}"
    end

    # false when a record was refused for good; nil when some are kept for later.
    def deliver(endpoint, chunk, gzip: @gzip)
      return nil if now >= @deadline # a 413 split or a retry never runs past the flush's budget

      report = GOVERNS.key?(endpoint) ? @reports.dup : {}
      json = body_for(endpoint, chunk, report)
      return split(endpoint, chunk) if json.bytesize > MAX_BYTES

      status, headers, raw = post(endpoint, json, gzip)
      body = parse(raw)
      @responses[endpoint] = [status, body]
      d = self.class.decide(endpoint, status, headers, body)
      @client.debug("#{endpoint} answered #{status} #{d[:code]}")
      case d[:action]
      when :drop
        commit(report) if (200..299).cover?(status)
        resolve(chunk)
        if d[:invalid]
          chunk.each { |i| count("invalid", i.category) }
          @client.say(:warn, "#{endpoint} refused a batch (#{status} #{d[:code]}); it was dropped", :"refused#{endpoint}")
          return false
        end
        accepted(endpoint, chunk, body)
      when :retry
        retry_later(chunk, d[:wait])
      when :hold
        d[:categories].each do |cat|
          @strikes[cat] += 1
          @holds[cat] = now + (d[:wait] || backoff(@strikes[cat]))
          @client.debug("holding #{cat} records for #{(@holds[cat] - now).round}s (429 #{d[:code]})")
        end
        @client.say(:warn, "Tasalio's monthly cap is reached; sending resumes when it is raised or resets", :billing) if d[:billing]
        nil
      when :split then split(endpoint, chunk)
      when :degrade
        return false unless gzip

        @gzip = false
        deliver(endpoint, chunk, gzip: false)
      when :shutdown
        @stopped = true
        @lock.synchronize { take(queued, "send_error") }
        @client.say(:error, "#{endpoint} answered #{status} #{d[:code]}; Tasalio stopped sending. Check the key and host.", :shutdown)
        false
      end
    rescue JSON::GeneratorError, EncodingError
      resolve(chunk)
      chunk.each { |i| count("invalid", i.category) }
      false
    end

    def post(endpoint, json, gzip)
      deadline = [@deadline, now + (@opts[:request_timeout_ms] / 1000.0)].min # compression counts against it
      headers = { "Content-Type" => "application/json", "Authorization" => "Bearer #{@opts[:key]}" }
      body = json
      if gzip && json.bytesize > 1024
        body = Zlib.gzip(json)
        headers["Content-Encoding"] = "gzip"
      end
      request("POST", endpoint, headers, body, deadline)
    rescue StandardError, Timeout::Error => e
      @client.debug("#{endpoint} failed: #{e.class}: #{Tasalio::Errors.message(e)}")
      [0, {}, ""]
    end

    def parse(raw)
      raw.to_s.empty? ? nil : JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    def accepted(endpoint, chunk, body)
      @strikes.clear
      return true unless Hash === body

      %w[traits_dropped identify_ignored].each do |k|
        @client.say(:warn, "#{endpoint} #{k}: #{JSON.generate(body[k])}", :"#{k}") if Array === body[k] && !body[k].empty?
      end
      @client.debug("#{endpoint} suppressed #{body["suppressed"]} and capped #{body["capped"]}") if body["suppressed"].to_i.positive? || body["capped"].to_i.positive?
      rejected = Array(body["errors"]).select { |e| Hash === e }
      return true if rejected.empty?

      events = endpoint == "/v1/batch" ? chunk.select { |i| i.category == :event } : chunk
      rejected.each { |e| count("invalid", (events[e["index"].to_i] || chunk.first).category) }
      @client.say(:warn, "#{endpoint} rejected #{rejected.size} record(s): #{rejected.map { |e| e["code"] }.uniq.join(", ")}", :"rejected#{endpoint}")
      false
    end

    def retry_later(chunk, wait)
      t = now
      chunk.each do |i|
        i.attempts += 1
        if i.attempts >= MAX_ATTEMPTS
          resolve([i])
          count("send_error", i.category)
        else
          i.next_at = t + [wait || 0, backoff(i.attempts)].max
        end
      end
      @client.debug("#{chunk.size} #{chunk.first&.category} record(s) will be retried, attempt #{chunk.first&.attempts}")
      nil
    end

    def split(endpoint, chunk)
      if chunk.size == 1
        resolve(chunk)
        count("invalid", chunk[0].category)
        return false
      end
      half = chunk.size / 2
      [deliver(endpoint, chunk[0...half]), deliver(endpoint, chunk[half..])].include?(false) ? false : true
    end

    def resolve(items)
      @lock.synchronize { take(items) }
    end

    # Under @lock.
    def queued = @queues.values.flatten

    # Under @lock. With a reason, each removed record is counted as dropped.
    def take(items, reason = nil)
      items.group_by(&:category).each do |category, list|
        count(reason, category, list.size) if reason
        q = @queues[category]
        q.first.equal?(list[0]) && list.size == 1 ? q.shift : @queues[category] = q - list
        @size -= list.size
        @bytes -= list.sum(&:bytes)
      end
    end

    # :count when the record's class is at max_queue_size, :bytes when the queue would pass MAX_QUEUE_BYTES.
    def full?(category, bytes)
      max = @opts[:max_queue_size]
      return :count if (CORE.include?(category) ? CORE.sum { |c| @queues[c].size } : @queues[category].size) >= max

      :bytes if @bytes + bytes > MAX_QUEUE_BYTES
    end

    # The oldest event goes first and errors only after events (section 16.1); bytes may also come from logs and spans.
    def victim_for(category, over)
      order = CORE.include?(category) ? [%i[event identify], [:error]] : [[category]]
      order += [[:log], [:span], %i[event identify]] if over == :bytes
      order.flatten.each { |c| return @queues[c].first unless @queues[c].empty? }
      nil
    end

    # A heartbeat ping goes once, in order, and is never retried (section 11).
    def ping(item)
      return false if now >= @deadline

      send_ping(item)
    end

    def send_ping(item)
      status, = request("POST", item.data["path"], { "Content-Type" => "text/plain" }, item.data["body"], @deadline)
      return true if (200..299).cover?(status)

      @client.say(:warn, "the heartbeat ping answered #{status}#{"; check the heartbeat's token" if status == 404}", :check_in)
      false
    rescue StandardError, Timeout::Error => e
      @client.say(:warn, "the heartbeat ping failed: #{e.class}", :check_in)
      false
    ensure
      resolve([item])
    end

    def commit(report)
      report.each do |k, q|
        @reports[k] -= q
        @reports.delete(k) unless @reports[k].positive?
      end
    end

    def send_report
      return if @reports.empty? || held?("event", now)

      report = @reports.dup
      status, = post("/v1/batch", body_for("/v1/batch", [], report), @gzip)
      commit(report) if (200..299).cover?(status)
    end

    def backoff(attempt)
      [0.5 * (2**(attempt - 1)), 300].min * (0.8 + (rand * 0.4))
    end
  end
end
