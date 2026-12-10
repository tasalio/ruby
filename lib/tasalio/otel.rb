# frozen_string_literal: true

module Tasalio
  # An app that already runs the OpenTelemetry SDK keeps it: Tasalio adds a span processor that puts the scope's
  # identity on each span and sends it with the rest, and its own tracer stands aside.
  module OTel
    class Processor
      STATUS = { 0 => 1, 1 => 0, 2 => 2 }.freeze # OpenTelemetry Ruby counts OK 0, UNSET 1; OTLP counts UNSET 0, OK 1

      def initialize(client)
        @client = client
      end

      def on_start(span, _parent_context)
        scope = @client.scope
        { "user.id" => scope.user_id, "session.id" => scope.session_id, "device.id" => scope.device_id }
          .each { |k, v| span.set_attribute(k, v) if v }
      rescue StandardError
        nil
      end

      def on_finish(span)
        d = span.to_span_data
        return unless d.trace_flags.sampled?

        @client.push_span(
          "traceId" => d.hex_trace_id, "spanId" => d.hex_span_id,
          "parentSpanId" => d.parent_span_id == ::OpenTelemetry::Trace::INVALID_SPAN_ID ? nil : d.parent_span_id.unpack1("H*"),
          "name" => Normalize.text(d.name, 512 + Redact::SLACK), "kind" => KIND.fetch(d.kind, 1),
          "startTimeUnixNano" => d.start_timestamp.to_s, "endTimeUnixNano" => d.end_timestamp.to_s,
          "attributes" => Tasalio.otlp_attributes(d.attributes || {}, @client.redact),
          "status" => { "code" => STATUS.fetch(d.status.code, 0), "message" => Normalize.text(d.status.description, 1024) }
        )
      rescue StandardError
        nil
      end

      def force_flush(timeout: nil) = 0
      def shutdown(timeout: nil) = 0
    end

    def self.install(client)
      provider = ::OpenTelemetry.tracer_provider
      return unless provider.respond_to?(:add_span_processor)

      provider.add_span_processor(Processor.new(client))
      client.instance_variable_set(:@otel, true)
    end
  end
end
