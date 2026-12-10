# frozen_string_literal: true

require "json"
require "time"

module Tasalio
  module Normalize
    FILTERED = "[Filtered]"
    REDACTED = ["password", "passwd", "pwd", "secret", "token", "auth", "authorization", "api key", "apikey", "private key",
                "jwt", "bearer", "session", "session id", "sessionid", "sid", "cookie", "set cookie", "csrf", "xsrf",
                "credential", "credentials", "card number", "cvv", "ssn", "iban"].freeze
    BLOCKED_IDS = %w[anonymous guest distinct_id distinctid device_id deviceid user_id userid id undefined null nan none
                     true false 0 [object\ object]].freeze
    TRAIT_ALIASES = { "email" => "$email", "name" => "$name", "username" => "$username", "avatar" => "$avatar",
                      "created" => "$created", "createdat" => "$created" }.freeze
    TRAIT_CANONICAL = TRAIT_ALIASES.values.uniq.freeze

    module_function

    # A JSON-safe copy, bounded by depth, nodes and string bytes, with redacted keys filtered.
    # Anything hostile (cycles, raising accessors, invalid UTF-8, NaN) costs only itself.
    def copy(value, redact: REDACTED, depth: 3, bytes: 255, nodes: [2000], path: nil)
      nodes[0] -= 1
      return nil if nodes[0].negative?

      case value
      when nil, true, false, Integer then value
      when Float then value.finite? ? value : nil
      when String then text(value, bytes)
      when Symbol then text(value.to_s, bytes)
      when Hash
        return "[Truncated]" if depth <= 0

        out = {}
        value.each do |k, v|
          break if nodes[0].negative?

          key = text(String === k || Symbol === k ? k.to_s : k.inspect, 128)
          next if out.key?(key)

          full = path ? "#{path}.#{key}" : key
          out[key] = redacted?(key, redact, full) ? FILTERED : copy(v, redact: redact, depth: depth - 1, bytes: bytes, nodes: nodes, path: full)
        end
        out
      when Array
        return "[Truncated]" if depth <= 0

        out = []
        value.each do |v|
          break if nodes[0].negative?

          out << copy(v, redact: redact, depth: depth - 1, bytes: bytes, nodes: nodes, path: path)
        end
        out
      when Time then value.utc.iso8601(3)
      else
        return value.iso8601 if value.respond_to?(:iso8601)

        text(value.to_s, bytes)
      end
    rescue StandardError, SystemStackError
      nil
    end

    def text(value, bytes)
      s = value.to_s
      s = utf8(s) unless s.encoding == Encoding::UTF_8
      s = s.scrub("�") unless s.valid_encoding?
      s.bytesize > bytes ? s.byteslice(0, bytes).scrub("") : s
    rescue StandardError
      ""
    end

    # Binary and ASCII strings are read as UTF-8; anything else (Windows-1252, Shift_JIS) is transcoded.
    def utf8(s)
      return s.dup.force_encoding(Encoding::UTF_8) if s.encoding == Encoding::BINARY || s.encoding == Encoding::US_ASCII

      s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "�")
    rescue EncodingError
      s.dup.force_encoding(Encoding::UTF_8)
    end

    RUNS = Hash.new { |h, r| h[r] = words(r).freeze } # the redact lists are configuration, so this stays small

    # A Regexp that names a dot is matched against the key's dotted path, as Rails' ParameterFilter does.
    def redacted?(key, extra = REDACTED, path = key)
      found = words(key)
      extra.any? do |r|
        next r.match?(r.source.include?("\\.") ? path : key) if Regexp === r
        next false unless String === r && !(run = RUNS[r]).empty?

        run.size == 1 ? found.include?(run[0]) : found.each_cons(run.size).include?(run)
      end
    end

    SAFE_HEADERS = %w[accept accept-language content-length content-type host referer user-agent].freeze
    SECRET_HEADER = /auth|token|secret|password|passwd|pwd|key|jwt|bearer|sso|saml|csrf|xsrf|credential|session|sid|identity|signature|cookie/
    ID_SEGMENT = /\A(?:[0-9]+|.*@.*|(?=.{16}).*[0-9].*|(?=.{16})[0-9a-fA-F-]+)\z/m

    def headers(headers, pii, redact)
      headers.each_with_object({}) do |(key, value), out|
        name = key.to_s.downcase
        next unless String === value && (pii || SAFE_HEADERS.include?(name)) && out.size < 50

        out[key] = if SECRET_HEADER.match?(name) || redacted?(name, redact) then FILTERED
                   elsif name == "referer" then url(value)
                   else value
                   end
      end
    end

    def path(path)
      path.to_s.split(/[?#]/, 2).first.to_s.split("/", -1).map do |s|
        ID_SEGMENT.match?(s.b.gsub(/%(\h\h)/) { $1.hex.chr }.force_encoding(Encoding::UTF_8).scrub) ? "*" : s
      end.join("/")
    end

    def url(url)
      scheme, authority, rest = %r{\A([a-z][a-z0-9+.-]*:)?(//[^/?#]*)?(.*)\z}im.match(text(url, 8192)).captures
      "#{scheme}#{authority&.sub(%r{\A//.*@}m, "//")}#{path(rest)}"
    end

    def words(key) = key.gsub(/([a-z0-9])([A-Z])|([A-Z])([A-Z][a-z])/, '\1\3 \2\4').downcase.scan(/[^\s_.-]+/)

    # nil when the value is not a usable id (section 4.3).
    def id(value)
      s = case value
          when Integer then value.to_s
          when String then value.strip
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
        key = raw.to_s
        key = TRAIT_ALIASES.fetch(key.downcase, key)
        if key.start_with?("$") && !TRAIT_CANONICAL.include?(key)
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
