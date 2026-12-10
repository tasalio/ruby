# frozen_string_literal: true

require "logger"

module Tasalio
  # A ::Logger that sends each record as OTLP. Add it to a BroadcastLogger (Rails.logger.broadcast_to) or use it
  # directly: logger.info("loaded user", user_id: 7). An error-level record carrying an exception is also an error.
  class Logger < ::Logger
    SEVERITY = { DEBUG => [5, "debug"], INFO => [9, "info"], WARN => [13, "warn"], ERROR => [17, "error"],
                 FATAL => [21, "fatal"], UNKNOWN => [21, "unknown"] }.freeze
    LEVELS = { "debug" => DEBUG, "info" => INFO, "warn" => WARN, "warning" => WARN, "error" => ERROR, "fatal" => FATAL,
               "off" => UNKNOWN + 1 }.freeze

    # level is the client's log_level. A BroadcastLogger may raise it with its own, and never lowers what is sent.
    def initialize(client, level: INFO)
      super(nil, level: level)
      @client = client
      @floor = level
    end

    %i[debug info warn error fatal unknown].each do |name|
      severity = const_get(name.upcase)
      define_method(name) do |message = nil, attributes = nil, *, &block|
        emit(severity, block ? block.call : message, attributes)
        true
      end
    end

    def add(severity, message = nil, progname = nil, &block)
      message = block ? block.call : progname if message.nil?
      emit(severity || UNKNOWN, message, nil)
      true
    end
    alias log add

    def <<(message)
      emit(UNKNOWN, message, nil)
    end

    private

    def emit(severity, message, attributes)
      return if severity < level || severity < @floor || Thread.current[:tasalio_internal] || !@client.active?

      @client.log(severity, message, attributes)
    rescue StandardError
      nil
    end
  end
end
