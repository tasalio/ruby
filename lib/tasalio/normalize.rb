# frozen_string_literal: true

require "json"
require "time"

module Tasalio
  module Normalize
    FILTERED = Redact::FILTERED
    BLOCKED_IDS = %w[anonymous guest distinct_id distinctid device_id deviceid user_id userid id undefined null nan none
                     true false 0 [object\ object]].freeze
    TRAIT_ALIASES = { "email" => "$email", "name" => "$name", "username" => "$username", "avatar" => "$avatar",
                      "created" => "$created", "createdat" => "$created" }.freeze
    TRAIT_CANONICAL = TRAIT_ALIASES.values.uniq.freeze
    EACH_PAIR = Hash.instance_method(:each_pair)
    EACH = Array.instance_method(:each)
    CLASS_OF = Kernel.instance_method(:class)
    NAME_OF = Module.instance_method(:name)

    module_function

    # A JSON-safe copy, bounded by depth, nodes and string bytes, that runs none of the app's code (section 19.7): a
    # value that is not plain data is sent as its class name. With redact, values under its keys are filtered and
    # every string passes its patterns before it is cut.
    def copy(value, redact: nil, depth: 3, bytes: 255, nodes: [2000], path: nil)
      nodes[0] -= 1
      return nil if nodes[0].negative?

      case value
      when nil, true, false, Integer then value
      when Float then value.finite? ? value : nil
      when String then redact ? redact.clip(value, bytes) : text(value, bytes)
      when Symbol then copy(value.name, redact: redact, bytes: bytes)
      when Hash
        return "[Truncated]" if depth <= 0

        out = {}
        EACH_PAIR.bind_call(value) do |k, v|
          break if nodes[0].negative?

          key = text(k, 128)
          next if out.key?(key)

          full = path ? "#{path}.#{key}" : key
          out[key] = redact&.key?(key, full) ? FILTERED : copy(v, redact: redact, depth: depth - 1, bytes: bytes, nodes: nodes, path: full)
        end
        out
      when Array
        return "[Truncated]" if depth <= 0

        out = []
        EACH.bind_call(value) do |v|
          break if nodes[0].negative?

          out << copy(v, redact: redact, depth: depth - 1, bytes: bytes, nodes: nodes, path: path)
        end
        out
      when Time then value.getutc.iso8601(3)
      when Exception then copy("#{type_name(value)}: #{Errors.message(value)}", redact: redact, bytes: bytes)
      when URI::Generic then url(value.to_s)
      else
        if (defined?(::Date) && ::Date === value) || (defined?(::ActiveSupport::TimeWithZone) && ::ActiveSupport::TimeWithZone === value)
          value.iso8601
        elsif defined?(::Rack::Request) && ::Rack::Request === value
          { "method" => value.env["REQUEST_METHOD"], "route" => route(value.env) }.compact
        elsif Numeric === value
          copy(value.to_f)
        else
          text(value, bytes)
        end
      end
    rescue StandardError, SystemStackError
      nil
    end

    # Valid UTF-8 of at most bytes, cut on a code point. Anything that is not text is named, never asked.
    def text(value, bytes)
      s = String === value ? value : plain(value)
      s = utf8(s) unless s.encoding == Encoding::UTF_8
      s = s.scrub("\uFFFD") unless s.valid_encoding?
      cut(s, bytes)
    rescue StandardError
      ""
    end

    def cut(string, bytes) = string.bytesize > bytes ? string.byteslice(0, bytes).scrub("") : string

    # The last bytes of a string, starting on a code point.
    def tail(string, bytes) = string.bytesize > bytes ? string.byteslice(-bytes, bytes).scrub("") : string

    def plain(value)
      case value
      when Symbol then value.name
      when nil then ""
      when Numeric, true, false then value.to_s
      else "[#{type_name(value)}]"
      end
    end

    def type_name(value)
      klass = Kernel === value ? CLASS_OF.bind_call(value) : (class << value; self; end).superclass
      NAME_OF.bind_call(klass) || "Object"
    end

    # Binary and ASCII strings are read as UTF-8; anything else (Windows-1252, Shift_JIS) is transcoded.
    def utf8(s)
      return s.dup.force_encoding(Encoding::UTF_8) if s.encoding == Encoding::BINARY || s.encoding == Encoding::US_ASCII

      s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "\uFFFD")
    rescue EncodingError
      s.dup.force_encoding(Encoding::UTF_8)
    end

    SAFE_HEADERS = %w[accept accept-language content-length content-type host referer user-agent].freeze
    SECRET_HEADER = /auth|token|secret|password|passwd|pwd|key|jwt|bearer|sso|saml|csrf|xsrf|credential|session|sid|identity|signature|cookie/
    ID_SEGMENT = /\A(?:[0-9]+|.*@.*|(?=.{16}).*[0-9].*|(?=.{16})[0-9a-fA-F-]+)\z/m

    IP_HEADER = /forwarded|(?:\A|-)ip(?:\z|-)/

    # The seven safe headers, those named in request_headers, or every one with send_default_pii (section 19.4).
    def headers(headers, pii, redact, extra = [])
      headers.each_with_object({}) do |(key, value), out|
        name = key.to_s.downcase
        next unless String === value && out.size < 50
        next unless pii || SAFE_HEADERS.include?(name) || (extra.include?(name) && !IP_HEADER.match?(name))

        out[key] = if SECRET_HEADER.match?(name) || redact.key?(name) then FILTERED
                   elsif name == "referer" then url(value)
                   else redact.clip(value, 1024)
                   end
      end
    end

    def path(path)
      path.to_s.split(/[?#]/, 2).first.to_s.split("/", -1).map do |s|
        plain = s.include?("%") || !s.ascii_only? ? s.b.gsub(/%(\h\h)/) { $1.hex.chr }.force_encoding(Encoding::UTF_8).scrub : s
        ID_SEGMENT.match?(plain) ? "*" : s
      end.join("/")
    end

    def url(url)
      scheme, authority, rest = %r{\A([a-z][a-z0-9+.-]*:)?(//[^/?#]*)?(.*)\z}im.match(text(url, 8192)).captures
      "#{scheme}#{authority&.sub(%r{\A//.*@}m, "//")}#{path(rest)}"
    end

    DOLLAR_QUOTE = /\$(?:[A-Za-z_]\w*)?\$/
    SQL_STRING = /[xXeEbBnN]?'(?:[^'\\]|''|\\.)*'/m
    SQL_QUOTED = /"(?:[^"\\]|""|\\.)*"/m
    SQL_NUMBER = /\b0[xX]\h+|(?<![\w$.])\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/

    # A statement with every literal masked: '…', X'…', E'…', $tag$…$tag$, 0x… and numbers, and "…" where the database
    # reads it as a string (quoted: MySQL). Cut to 16 KiB first, so a statement of any size costs the same.
    def sql(statement, quoted: false)
      s = text(statement, 16_384)
      out = +""
      from = 0
      while (open = DOLLAR_QUOTE.match(s, from))
        close = s.index(open[0], open.end(0)) # an unclosed one runs to the end, as the database reads it
        out << mask(s[from...open.begin(0)], quoted) << "?"
        from = close ? close + open[0].size : s.size
      end
      out << mask(s[from..], quoted)
    end

    def mask(sql, quoted)
      sql = sql.gsub(SQL_STRING, "?")
      sql = sql.gsub(SQL_QUOTED, "?") if quoted
      sql.gsub(SQL_NUMBER, "?")
    end


    # The route template of a Rack env, where Rails or Sinatra left one.
    def route(env)
      return nil unless Hash === env

      pattern = env["action_dispatch.route_uri_pattern"] || (route = env["action_dispatch.route"]) && route.path.spec
      if pattern
        pattern.to_s.delete_suffix("(.:format)")
      elsif (route = env["sinatra.route"])
        route.to_s.split(" ", 2).last
      end
    end

    # nil when the value is not a usable id (section 4.3).
    def id(value)
      s = case value
          when Integer then value.to_s
          when String then (value.encoding == Encoding::UTF_8 ? value : utf8(value)).strip
          end
      return nil if s.nil? || s.empty? || s.bytesize > 255 || !s.valid_encoding? || BLOCKED_IDS.include?(s.downcase)

      s
    rescue StandardError
      nil
    end

    def fnv(unit)
      hash = 0x811c9dc5
      unit.to_s.b.each_byte { |b| hash = ((hash ^ b) * 0x01000193) & 0xffffffff }
      hash.to_f / 0xffffffff
    end

    # Section 5 traits: returns [set, set_once, unset, drops].
    def traits(set, set_once, unset)
      drops = []
      sets = trait_map(set, drops)
      onces = trait_map(set_once, drops)
      onces.each_key do |k|
        next unless sets.key?(k)

        drops << { "key" => k, "code" => "conflicting_op" }
        onces.delete(k)
      end
      unsets = []
      Array(Array === unset ? unset : nil).each do |k|
        unless String === k && !k.empty?
          drops << { "key" => "", "code" => "invalid_type" }
          next
        end
        if sets.key?(k) || onces.key?(k)
          drops << { "key" => k, "code" => "conflicting_op" }
        else
          unsets << k
        end
      end
      [sets, onces, unsets, drops]
    end

    def trait_map(map, drops)
      out = {}
      return out unless Hash === map

      map.each do |raw, value|
        key = String === raw || Symbol === raw ? raw.to_s : ""
        key = TRAIT_ALIASES.fetch(key.downcase, key)
        if key.empty?
          drops << { "key" => "", "code" => "invalid_type" }
        elsif key.start_with?("$") && !TRAIT_CANONICAL.include?(key)
          drops << { "key" => key, "code" => "reserved_key" }
        elsif !(String === value || Numeric === value || value == true || value == false) || (Float === value && !value.finite?)
          drops << { "key" => key, "code" => "invalid_type" }
        elsif String === value && value.bytesize > 255
          drops << { "key" => key, "code" => "value_too_large" }
        elsif key.bytesize > 128
          drops << { "key" => key, "code" => "key_too_large" }
        else
          out[key] = value
        end
      end
      out
    end
  end
end
