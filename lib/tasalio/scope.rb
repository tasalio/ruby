# frozen_string_literal: true

require "securerandom"

module Tasalio
  # One unit of work's state: identity, annotations for errors (tags, context, breadcrumbs) and for events (registered).
  class Scope
    MAX_BREADCRUMBS = 50

    attr_accessor :user_id, :device_id, :session_id, :trace_id, :parent_span_id, :sampled, :env, :ended
    attr_reader :tags, :context, :registered, :breadcrumbs

    def initialize(client, tags: {}, context: {}, registered: {})
      @client = client
      @tags = tags
      @context = context
      @registered = registered
      @breadcrumbs = []
    end

    # The copy ends with this scope: a pool thread that first ran in a request never keeps its identity.
    def fork
      copy = dup
      copy.ended = nil
      copy.instance_variable_set(:@origin, self)
      copy.instance_variable_set(:@tags, @tags.dup)
      copy.instance_variable_set(:@context, @context.dup)
      copy.instance_variable_set(:@registered, @registered.dup)
      copy.instance_variable_set(:@breadcrumbs, @breadcrumbs.dup)
      copy
    end

    def ended? = !!(ended || @origin&.ended?)

    # A unit of work starts from what the process set at startup, never from another actor.
    def fresh
      s = Scope.new(@client, tags: @tags.dup, context: @context.dup, registered: @registered.dup)
      s.trace_id = SecureRandom.hex(16)
      s
    end

    def set_user(user = nil, *)
      guard(:set_user) do
        if user.nil?
          @user_id = nil
        else
          raw = Hash === user ? (user[:id] || user["id"]) : user
          raw = raw.id if !(String === raw || Integer === raw) && raw.respond_to?(:id)
          id = Normalize.id(raw)
          next @client.say(:warn, "set_user ignored an invalid user id", :invalid_user) unless id

          @user_id = id
        end
      end
    end

    def set_tag(key = nil, value = nil, *)
      guard(:set_tag) do
        next @client.say(:warn, "set_tag needs a string key", :set_tag) unless (String === key || Symbol === key) && !key.to_s.empty?
        next @client.say(:warn, "a tag value must be a string, number or boolean", :set_tag) unless [String, Symbol, Numeric, TrueClass, FalseClass].any? { |t| t === value }
        next @client.say(:warn, "at most 32 tags", :set_tag) if @tags.size >= 32 && !@tags.key?(key.to_s)

        @tags[Normalize.text(key, 32)] = Normalize.text(value, 200)
      end
    end

    def set_tags(map = nil, *)
      guard(:set_tags) do
        next @client.say(:warn, "set_tags needs a hash", :set_tags) unless Hash === map

        map.each { |k, v| set_tag(k, v) }
      end
    end

    # set_context(name, hash) sets one named block; set_context(hash) merges keys into the error context.
    def set_context(name = nil, map = nil, *)
      guard(:set_context) do
        if Hash === name && map.nil?
          (copy(name) || {}).each { |k, v| @context[k] = v }
        elsif (String === name || Symbol === name) && !name.to_s.empty?
          map.nil? ? @context.delete(name.to_s) : @context[name.to_s] = copy(map, 2)
        else
          @client.say(:warn, "set_context needs a name and a hash", :set_context)
        end
      end
    end

    def register(map = nil, *)
      guard(:register) do
        next @client.say(:warn, "register needs a hash", :register) unless Hash === map

        (Normalize.copy(map, redact: @client.event_redact) || {}).each { |k, v| @registered[k] = v }
      end
    end

    def unregister(key = nil, *)
      guard(:unregister) { @registered.delete(key.to_s) if String === key || Symbol === key }
    end

    def add_breadcrumb(crumb = nil, *)
      guard(:add_breadcrumb) do
        crumb = { "message" => crumb } if String === crumb
        next @client.say(:warn, "add_breadcrumb needs a hash or a message", :breadcrumb) unless Hash === crumb

        crumb = Normalize.copy(crumb, depth: 3, bytes: 255 + Redact::SLACK)
        crumb["timestamp"] ||= Time.now.utc.iso8601(3)
        crumb = @client.hook(:before_breadcrumb, crumb, nil)
        next unless crumb

        crumb = copy(crumb, 3)

        @breadcrumbs << crumb
        @breadcrumbs.shift while @breadcrumbs.size > MAX_BREADCRUMBS
      end
    end

    # Clears everything, registered properties included, then re-applies the configured tags and context.
    def reset(*)
      guard(:reset) do
        @user_id = @device_id = @session_id = @env = nil
        @registered = {}
        @breadcrumbs = []
        @tags = @client.initial_tags.dup
        @context = @client.initial_context.dup
      end
    end

    private

    def copy(value, depth = 3)
      Normalize.copy(value, redact: @client.redact, depth: depth)
    end

    def guard(name)
      yield
      nil
    rescue StandardError, SystemStackError => e
      @client.say(:warn, "#{name} failed: #{e.class}", name)
      nil
    end
  end
end
