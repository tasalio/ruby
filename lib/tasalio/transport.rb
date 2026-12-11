# frozen_string_literal: true

require "json"
require "net/http"
require "stringio"
require "time"
require "zlib"

module Tasalio
  # Monotonic time and waits. The fixtures run on a clock of their own.
  module Clock
    def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    def self.sleep(seconds) = Kernel.sleep(seconds)
  end

  # The queue and the one background sender of a client. spec/fixtures/responses.json is its state machine.
  class Transport
    ENDPOINTS = { event: "/v1/batch", identify: "/v1/batch", error: "/v1/errors", log: "/v1/logs", span: "/v1/traces" }.freeze
    GOVERNS = { "/v1/batch" => %w[event identify], "/v1/errors" => %w[error] }.freeze
    MAX_ITEMS = { "/v1/batch" => 1000, "/v1/errors" => 50, "/v1/logs" => 1000, "/v1/traces" => 1000 }.freeze
    ORDER = %w[/v1/errors /v1/batch /v1/logs /v1/traces].freeze # one exit deadline, spent on errors first (section 16.3)
    MAX_BYTES = 5_242_880
    MAX_PINGS = 100
    PING_ATTEMPTS = 3
    CORE = %i[event identify error].freeze
    CATEGORIES = %w[event identify error log span].freeze
    USER_AGENT = "tasalio-ruby/#{VERSION}".freeze
    HOUR = 3600
    SIX_HOURS = 21_600
    NETWORK_WAIT = 300
    LOCAL_FLOOR = 10 # a 408 or a 503 without Retry-After waits like ingest's own 503, which asks for ten seconds
    MAX_ATTEMPTS = 10
    MONTHLY = %w[monthly_cap_exceeded monthly_error_cap_exceeded project_monthly_cap_exceeded
                 project_monthly_error_cap_exceeded].freeze
    RESETS = [IOError, Errno::ECONNRESET, Errno::ECONNABORTED, Errno::EPIPE, OpenSSL::SSL::SSLError].freeze

    # data is the record's JSON, serialised once at push; for a check_in it is { "path", "body", "auth", "id" }.
    # A plain object, so queue arithmetic is by identity: two identical records are still two.
    # floor_at is the wait the server asked for, which a flush keeps; next_at adds our own backoff for the sender.
    class Item
      attr_accessor :category, :data, :attempts, :next_at, :floor_at, :bytes

      def initialize(category, data, bytes)
        @category = category
        @data = data
        @bytes = bytes
        @attempts = 0
        @next_at = @floor_at = 0.0
      end
    end

    attr_reader :responses

    def self.decide(endpoint, status, headers, body, now = Time.now)
      h = (headers || {}).to_h { |k, v| [k.to_s.downcase, Array(v).first.to_s] }
      return { action: :shutdown, code: "redirect" } if (300..399).cover?(status) # whatever its body: most redirects carry a page
      return { action: :retry, wait: NETWORK_WAIT, network: true, code: "html" } if h["content-type"].to_s.downcase.start_with?("text/html")

      code = (Hash === body ? body["error"] || body["message"] : nil).to_s
      otlp = !GOVERNS.key?(endpoint)
      asked = retry_after(h["retry-after"], now)
      after = asked && [asked, HOUR].min
      case status
      when 200..299 then { action: :drop, code: "ok" }
      when 400 then code.match?(/gzip/i) ? { action: :degrade, degrade: :disable_gzip, code: code } : { action: :drop, invalid: true, code: code }
      when 401, 403
        if otlp
          status == 401 ? { action: :shutdown, code: code } : { action: :hold, wait: HOUR, categories: %w[log span], code: code }
        elsif code.empty? # not ingest's envelope: a proxy's refusal says nothing of the key
          { action: :retry, wait: NETWORK_WAIT, network: true, code: "http_#{status}" }
        else
          { action: :shutdown, code: code }
        end
      when 413 then { action: :split, code: code }
      when 429
        return { action: :retry, wait: after, code: code } if otlp

        governed = GOVERNS[endpoint]
        secs, named = categories(h["x-ratelimit-categories"])
        cats = named & governed
        secs = nil if cats.empty?
        cats = governed if cats.empty?
        billing = MONTHLY.include?(code)
        wait = secs&.positive? ? [secs, HOUR].min : after
        wait = [asked || SIX_HOURS, SIX_HOURS].min if billing
        { action: :hold, wait: wait, categories: cats, billing: billing, code: code }
      when 0, 408, 500..599
        return { action: :drop, invalid: true, code: code } if otlp && ![0, 408, 502, 503, 504].include?(status)
        return { action: :retry, wait: after, code: code } if after

        # local: no header set the wait, so an explicit flush lifts it
        { action: :retry, wait: ([408, 503].include?(status) ? LOCAL_FLOOR : nil), local: true, code: code }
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
      @clock = @opts[:clock] || Clock
      @gzip = true
      @responses = {}
      @dead = {}
      @refused = {}
      reset
    end

    def reset
      @pid = Process.pid
      @queues = Hash.new { |h, category| h[category] = [] } # one per category: the oldest of each is first
      @size = 0
      @bytes = 0
      @holds = {}
      @paused_until = 0.0
      @batch = [@opts[:max_batch_size], 1].max
      @strikes = Hash.new(0)
      @reports = Hash.new(0)
      @counts = Mutex.new # any thread counts a drop, under @lock or not
      @overhead = Hash.new(0)
      @beats = {} # a forked child does not inherit its parent's heartbeats
      @lock = Mutex.new
      @cv = ConditionVariable.new
      @send_lock = Mutex.new
      @close_lock = Mutex.new
      @thread = nil
      @http = nil # nor its connection
      @http_lock = Mutex.new
    end

    def after_fork
      reset if Process.pid != @pid
    end

    # true when queued. A record that cannot be serialised costs only itself. front: ahead of its own queue.
    def push(category, data, front: false)
      after_fork
      json = category == :check_in ? data : JSON.generate(data)
      bytes = category == :check_in ? 0 : json.bytesize
      return count("invalid", category) && false if bytes > MAX_BYTES

      @lock.synchronize do
        while (over = full?(category, bytes)) && (victim = victim_for(category, over))
          take([victim], "queue_overflow")
        end
        return count("queue_overflow", category) && false if full?(category, bytes)

        item = Item.new(category, json, bytes)
        front ? @queues[category].unshift(item) : @queues[category] << item
        @size += 1
        @bytes += bytes
        @overhead["queue_high_water"] = @size if @size > @overhead["queue_high_water"]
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
      @counts.synchronize { @reports[[reason, category.to_s]] += quantity } if CATEGORIES.include?(category.to_s)
      @client.debug("dropped #{quantity} #{category} (#{reason})")
      true
    end

    def kick
      @lock.synchronize { @cv.signal }
      start
    end

    # Sends what is queued, errors first. A flush tries every record at once unless the server asked it to wait; after
    # a failed attempt of its own it follows the retry schedule, when the wait fits its deadline, unless the attempt got
    # no answer, which is left to the sender's next pass. background: the sender's pass, which keeps to the schedule
    # throughout. Pings go in the order they were made: one that meets a network error, a timeout, 408 or 5xx is tried
    # again, 1 s then 2 s later, before the next goes (section 11).
    def flush(timeout, background: false)
      return false if @stopped

      after_fork
      deadline = now + timeout
      sending(deadline) do
        @deadline = deadline
        @unanswered = {}.compare_by_identity
        targets = @lock.synchronize { queued }
        tried = {}.compare_by_identity
        due = ->(i) { background || tried[i] ? i.next_at : i.floor_at }
        ok = true
        loop do
          break if @stopped || paused? || now >= deadline

          pending = @lock.synchronize { targets & queued }
          break if pending.empty?

          t = now
          pings, records = pending.partition { |i| i.category == :check_in }
          records.reject! { |i| @unanswered[i] }
          ping = pings.first
          ping = nil if ping && due.call(ping) > t
          ready = records.select { |i| due.call(i) <= t && !held?(i.category, t) }
          if ready.empty? && ping.nil?
            wake = (records.map { |i| [due.call(i), @holds[i.category.to_s] || 0].max } + pings.first(1).map(&due)).min
            break if wake.nil? || wake > deadline

            @clock.sleep(wake - t)
            next
          end
          ready.each { |i| tried[i] = true }
          ready.group_by { |i| ENDPOINTS[i.category] }.sort_by { |endpoint, _| ORDER.index(endpoint) }.each do |endpoint, items|
            until items.empty? || @stopped || paused? || now >= deadline
              ok = false if deliver(endpoint, items.shift([MAX_ITEMS[endpoint], @batch].min)) == false
            end
          end
          next unless ping && !@stopped && !paused? && now < deadline

          tried[ping] = true
          ok = false unless send_ping(ping)
        end
        send_report unless @stopped || paused? || now >= deadline
        ok && !@stopped && (@lock.synchronize { targets & queued }).empty?
      end
    end

    # The sender's lock, waited for no longer than the deadline: a request stuck in the background never holds a
    # flush or close past its budget.
    def sending(deadline)
      until @send_lock.try_lock
        return false if now >= deadline

        Kernel.sleep(0.005)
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
          @beats.clear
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

    # A heartbeat that answered 404 is gone for the life of the process.
    def dead?(id) = @dead.key?(id)

    # One heartbeat per handle: a second start_heartbeat returns the first.
    def heartbeat(handle)
      beat = @lock.synchronize { @beats[handle] ||= yield }
      kick
      beat
    end

    def stop_heartbeat(handle)
      @lock.synchronize { @beats.delete(handle) }
    end

    def request(method, path, headers, body, deadline = nil)
      timeout = @opts[:request_timeout_ms] / 1000.0
      timeout = [[deadline - now, 0.05].max, timeout].min if deadline
      was = Thread.current[:tasalio_internal]
      Thread.current[:tasalio_internal] = true # what the HTTP client logs while we send is not the app's log
      @send.call(method, @opts[:host] + path, headers.merge("User-Agent" => USER_AGENT), body, timeout)
    ensure
      Thread.current[:tasalio_internal] = was
    end

    # Pings the heartbeats that are due. The sender calls it on each wake.
    def beat
      t = now
      @lock.synchronize { @beats.values.select { |b| b.due?(t) } }.each(&:ping)
    end

    def next_beat
      @lock.synchronize { @beats.each_value.map(&:next_at).min }
    end

    def now = @clock.now

    private

    # One kept-alive connection per client, shared by the sender and the config request (section 15.2).
    def http(method, url, headers, body, timeout)
      uri = URI(url)
      req = (method == "GET" ? Net::HTTP::Get : Net::HTTP::Post).new(uri)
      headers.each { |k, v| req[k] = v }
      req.body = body if body
      res = Timeout.timeout(timeout) { @http_lock.synchronize { exchange(uri, req, timeout) } } # net/http's own timeouts are per read
      [res.code.to_i, res.each_header.to_h, res.body.to_s]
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
      @overhead["connections"] += 1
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

    def held?(category, t)
      (@holds[category.to_s] || 0) > t
    end

    # After an HTML answer (a captive portal, a proxy's error page) nothing is sent until the wait is over.
    def paused? = @paused_until > now

    def start
      return if @thread&.alive? || !@closed.nil?

      @thread = Thread.new { run }
      @thread.report_on_exception = false
    rescue ThreadError
      nil
    end

    def run
      Thread.current[:tasalio_internal] = true
      while @closed.nil?
        @lock.synchronize { @cv.wait(@lock, idle) }
        break unless @closed.nil?

        begin
          beat
          flush(@opts[:shutdown_timeout_ms] / 1000.0, background: true)
        rescue StandardError => e
          @client.say(:warn, "the background send failed: #{e.class}: #{Tasalio::Errors.message(e)}", :sender)
        end
      end
    end

    # Under @lock: until the next flush, heartbeat or ping retry, whichever is first.
    def idle
      due = @beats.each_value.map(&:next_at)
      ping = @queues[:check_in].first
      due << ping.next_at if ping && ping.next_at.positive? && !paused?
      [[@opts[:flush_interval_ms] / 1000.0, *due.map { |at| at - now }].min, 0.01].max
    end

    def body_for(endpoint, chunk, report, overhead = {})
      list = ->(items) { "[#{items.map(&:data).join(",")}]" }
      body = case endpoint
             when "/v1/batch"
               %({"batch":#{list.call(chunk.select { |i| i.category == :event })},"identify":#{list.call(chunk.select { |i| i.category == :identify })},"sent_at":"#{Time.now.utc.iso8601(3)}"})
             when "/v1/errors" then %({"errors":#{list.call(chunk)},"sent_at":"#{Time.now.utc.iso8601(3)}"})
             when "/v1/logs"
               %({"resourceLogs":[{"resource":#{JSON.generate(@client.resource)},"scopeLogs":[{"scope":#{JSON.generate(@client.otel_scope)},"logRecords":#{list.call(chunk)}}]}]})
             else
               %({"resourceSpans":[{"resource":#{JSON.generate(@client.resource)},"scopeSpans":[{"scope":#{JSON.generate(@client.otel_scope)},"spans":#{list.call(chunk)}}]}]})
             end
      return body if report.empty? && overhead.empty?

      client_report = { "discarded" => report.map { |(r, c), q| { "reason" => r, "category" => c, "quantity" => q } } }
      client_report["overhead"] = overhead unless overhead.empty?
      "#{body.chomp("}")},\"client_report\":#{JSON.generate(client_report)}}"
    end

    # false when a record was refused for good; nil when some are kept for later.
    def deliver(endpoint, chunk, gzip: @gzip)
      return nil if now >= @deadline # a 413 split or a retry never runs past the flush's budget

      governed = GOVERNS.key?(endpoint)
      report = governed ? @counts.synchronize { @reports.dup } : {}
      overhead = governed ? @overhead.slice("queue_high_water", "requests", "bytes_raw", "bytes_sent") : {}
      json = body_for(endpoint, chunk, report, overhead)
      return split(endpoint, chunk) if json.bytesize > MAX_BYTES

      status, headers, raw, cut = post(endpoint, json, gzip)
      body = parse(raw)
      @responses[endpoint] = [status, body]
      d = self.class.decide(endpoint, status, headers, body)
      @client.debug("#{endpoint} answered #{status} #{d[:code]}")
      # A timeout or a reset halves the next batch; a refused connection says nothing of the link's speed.
      @batch = cut ? [@batch / 2, 1].max : [@opts[:max_batch_size], 1].max if cut || (200..299).cover?(status)
      case d[:action]
      when :drop
        if (200..299).cover?(status)
          commit(report)
          overhead.each { |k, v| k == "queue_high_water" ? @overhead[k] = @size : @overhead[k] -= v }
        end
        resolve(chunk)
        if d[:invalid]
          chunk.each { |i| count("invalid", i.category) }
          @client.say(:warn, "#{endpoint} refused a batch (#{status} #{d[:code]}); it was dropped", :"refused#{endpoint}")
          return false
        end
        accepted(endpoint, chunk, body)
      when :retry
        if d[:network]
          @paused_until = now + d[:wait]
          @client.say(:warn, "#{endpoint} answered with an HTML page, not Tasalio's answer; sending waits #{d[:wait]}s", :html)
          nil
        else
          chunk.each { |i| @unanswered[i] = true } if status.zero?
          d[:local] ? retry_later(chunk, nil, d[:wait] || 0) : retry_later(chunk, d[:wait])
        end
      when :hold
        d[:categories].each do |cat|
          @strikes[cat] += 1
          @holds[cat] = now + (d[:wait] || backoff(@strikes[cat]))
          @client.debug("holding #{cat} records for #{(@holds[cat] - now).round}s (#{status} #{d[:code]})")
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
      @overhead["requests"] += 1
      @overhead["bytes_raw"] += json.bytesize
      @overhead["bytes_sent"] += body.bytesize
      status, answer, raw = request("POST", endpoint, headers, body, deadline)
      [status, answer, raw, status.zero?]
    rescue StandardError, Timeout::Error => e
      @client.debug("#{endpoint} failed: #{e.class}: #{Tasalio::Errors.message(e)}")
      [0, {}, "", Timeout::Error === e || RESETS.any? { |reset| reset === e }]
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

    # wait is what the server asked for, which a flush keeps to; ours is the least we wait before trying by ourselves.
    def retry_later(chunk, wait, ours = 0)
      t = now
      pause = backoff(chunk.first.attempts + 1) # one wait for the chunk: its records go again together
      spent, kept = chunk.partition { |i| (i.attempts += 1) >= MAX_ATTEMPTS }
      @lock.synchronize { take(spent, "send_error") } unless spent.empty? # at once: one by one is a pass over the queue each
      kept.each do |i|
        i.floor_at = t + (wait || 0)
        i.next_at = t + [wait || 0, pause, ours].max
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

    # :count when the record's own queue is full (events, identifies and errors share one; logs, spans and pings each
    # have theirs), :bytes when every queue together would pass max_queue_bytes.
    def full?(category, bytes)
      return (:count if @queues[:check_in].size >= MAX_PINGS) if category == :check_in

      max = @opts[:max_queue_size]
      return :count if (CORE.include?(category) ? CORE.sum { |c| @queues[c].size } : @queues[category].size) >= max

      :bytes if @bytes + bytes > @opts[:max_queue_bytes]
    end

    # A log or span only ever evicts a log or span, and at the byte cap the oldest span goes first, then the oldest
    # log, then the oldest event; an error only when nothing else is left (section 16.1). The newest ping is dropped.
    def victim_for(category, over)
      order = if !CORE.include?(category) then over == :bytes ? %i[span log] : [category == :check_in ? nil : category]
              elsif over == :bytes then %i[span log event identify error]
              else %i[event identify error]
              end
      order.compact.each { |c| return @queues[c].first unless @queues[c].empty? }
      nil
    end

    # true when the ping was taken or waits for its next attempt; false when it was refused or given up.
    def send_ping(item)
      data = item.data
      if @dead[data["id"]]
        resolve([item])
        return true
      end
      headers = { "Content-Type" => data["auth"] ? "application/json" : "text/plain" }
      headers["Authorization"] = "Bearer #{@opts[:key]}" if data["auth"]
      status, answer, raw = begin
        request("POST", data["path"], headers, data["body"], @deadline)
      rescue StandardError, Timeout::Error
        [0, {}, ""]
      end
      html = !(300..399).cover?(status) && answer.to_h.any? { |k, v| k.to_s.casecmp?("content-type") && Array(v).first.to_s.downcase.start_with?("text/html") }
      if html || [0, 408].include?(status) || status >= 500
        item.attempts += 1
        if item.attempts < PING_ATTEMPTS
          item.next_at = now + item.attempts
          return true
        end
        @client.say(:warn, "a heartbeat check-in was not delivered after #{PING_ATTEMPTS} attempts (#{status.zero? ? "no answer" : status})", :check_in)
      elsif (200..299).cover?(status)
        refused = (body = parse(raw)) && Hash === body && body["config_refused"]
        if refused && !@refused[[data["id"], refused]]
          @refused[[data["id"], refused]] = true
          @client.say(:warn, "the monitor settings sent with a check-in were not applied: #{Normalize.text(refused, 200)}", refused)
        end
        resolve([item])
        return true
      elsif status == 404
        @dead[data["id"]] = true
        @client.say(:error, "a heartbeat does not exist in Tasalio (404); no more check-ins are sent for it until the process restarts. Pass monitor: to create it, or check its name or token.", [:check_in_404, data["id"]])
      elsif status == 429
        @client.say(:warn, "a heartbeat check-in was rate limited (429) and dropped", :check_in_429)
      else
        why = (body = parse(raw)) && Hash === body ? body.values_at("error", "message").grep(String).join(": ") : ""
        @client.say(:error, "a heartbeat check-in was refused (#{status} #{Normalize.text(why, 200)})", [:check_in, status])
      end
      resolve([item])
      false
    end

    def commit(report)
      @counts.synchronize do
        report.each do |k, q|
          @reports[k] -= q
          @reports.delete(k) unless @reports[k].positive?
        end
      end
    end

    def send_report
      report = @counts.synchronize { @reports.dup }
      return if report.empty? || held?("event", now)

      status, = post("/v1/batch", body_for("/v1/batch", [], report), @gzip)
      commit(report) if (200..299).cover?(status)
    end

    def backoff(attempt)
      [0.5 * (2**(attempt - 1)), 300].min * (0.8 + (rand * 0.4))
    end
  end
end
