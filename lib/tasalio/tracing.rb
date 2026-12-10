# frozen_string_literal: true

require "securerandom"

module Tasalio
  KIND = { internal: 1, server: 2, client: 3, producer: 4, consumer: 5 }.freeze

  # A span of our own small tracer, sent as OTLP/JSON when it ends.
  class Span
    attr_reader :trace_id, :span_id, :parent_id, :sampled

    def initialize(client, name, kind: :internal, trace_id: nil, parent_id: nil, sampled: true, attributes: {})
      @client = client
      @name = name.to_s
      @kind = KIND.fetch(kind, 1)
      @trace_id = trace_id || SecureRandom.hex(16)
      @span_id = SecureRandom.hex(8)
      @parent_id = parent_id
      @sampled = sampled
      @attributes = attributes
      @start = Tasalio.nanos
      @status = 0
    end

    def set_attribute(key = nil, value = nil, *)
      @attributes[key.to_s] = value if String === key || Symbol === key
      self
    end

    def name=(name)
      @name = name.to_s if String === name
    end

    def error!(message = nil)
      @status = 2
      @message = message.to_s if message
      self
    end

    def traceparent
      "00-#{@trace_id}-#{@span_id}-#{@sampled ? "01" : "00"}"
    end

    def finish(*)
      return if @ended

      @ended = true
      @client.record_span(self) if @sampled
    rescue StandardError => e
      @client.say(:warn, "a span failed to end: #{e.class}", :span)
    end

    def to_otlp(identity)
      status = { "code" => @status }
      status["message"] = Normalize.text(@message, 1024) if @message && @status == 2
      { "traceId" => @trace_id, "spanId" => @span_id, "parentSpanId" => @parent_id, "kind" => @kind,
        "name" => Normalize.text(@name, 1024), "startTimeUnixNano" => @start.to_s, "endTimeUnixNano" => Tasalio.nanos.to_s,
        "attributes" => Tasalio.otlp_attributes(@client.span_attributes(@attributes.merge(identity))), "status" => status }.compact
    end
  end

  def self.nanos
    Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
  end

  # OTLP attributes from any map: one bad value (NaN, invalid UTF-8, a raising to_s) costs only itself.
  def self.otlp_attributes(map)
    map.filter_map do |k, v|
      value = case v
              when nil then next
              when true, false then { "boolValue" => v }
              when Integer then { "intValue" => v.to_s }
              when Float then v.finite? ? { "doubleValue" => v } : next
              when String then { "stringValue" => Normalize.text(v, 4096) }
              when Hash, Array then { "stringValue" => JSON.generate(Normalize.copy(v, redact: [], bytes: 1024)) }
              else { "stringValue" => Normalize.text(v.to_s, 4096) }
              end
      { "key" => Normalize.text(k, 256), "value" => value }
    rescue StandardError, SystemStackError
      nil
    end
  end

  # Net::HTTP: a CLIENT span per request, and traceparent and baggage to the propagation targets.
  module NetHTTP
    def request(req, body = nil, &block)
      client = Tasalio.client
      return super if !started? || Thread.current[:tasalio_internal] || client.nil? || !client.active?

      client.outgoing(req, self) { super }
    end
  end
end
