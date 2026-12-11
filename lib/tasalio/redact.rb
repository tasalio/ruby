# frozen_string_literal: true

module Tasalio
  # What never leaves the app (section 19): values under secret keys, the app's own secrets, and anything shaped like
  # a credential. KEYS and PATTERNS are the server's contracts, held equal to spec/contracts by test/tables_test.rb.
  class Redact
    FILTERED = "[Filtered]"
    MIN_BYTES = 8
    SLACK = 1024
    KEYS = ["password", "passwd", "pwd", "passphrase", "secret", "token", "auth", "authorization", "api key", "apikey",
            "private key", "jwt", "bearer", "session", "session id", "sessionid", "sid", "cookie", "set cookie", "csrf",
            "xsrf", "credential", "credentials", "signature", "dsn", "connection string", "card number", "cvv", "cvc",
            "pin", "otp", "ssn", "iban"].freeze
    # name, RE2 source, flags, replacement, check
    PATTERNS = [
      ["pem_private_key", %q{-----BEGIN[A-Z ]*PRIVATE KEY-----(?:[\s\S]*?-----END[A-Z ]*PRIVATE KEY-----|[\s\S]*$)}, "", "[Filtered]", nil],
      ["url_userinfo", %q{([A-Za-z][A-Za-z0-9+.-]*://)[^/\s:@]*:[^/\s?#]*@}, "", "$1[Filtered]@", nil],
      ["query_secret", %q{([?&#;][^=&#\s]*(?:token|passw|pwd|secret|api[_-]?key|access[_-]?key|signature|credential|auth)[^=&#\s]*=|[?&#;](?:sig|key|code)=)[^&#\s"'<>]+}, "i", "$1[Filtered]", nil],
      ["assigned_secret", %q<([A-Za-z0-9_.-]*(?:password|passwd|passphrase|secret|api[_-]?key|token|private[_-]?key|credential)[A-Za-z0-9_.-]*["']?[ \t]*[:=][ \t]*["']?)([^\s"',;&{}\[][^\s"',;&{}]{3,})>, "i", "$1[Filtered]", nil],
      ["jwt", %q<\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{2,}(?:\.[A-Za-z0-9_-]*)?>, "", "[Filtered]", nil],
      ["vendor_key", %q<\b(?:[sr]k_(?:live|test)_[A-Za-z0-9]{10,}|[a-z]{3}_sk_[A-Za-z0-9]{10,}|sk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}|(?:AKIA|ASIA)[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,}|glpat-[A-Za-z0-9_-]{20,}|xox[abeoprs]-[A-Za-z0-9-]{10,}|shp(?:at|ca|pa|ss)_[a-fA-F0-9]{32}|npm_[A-Za-z0-9]{36}|SG\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43})>, "", "[Filtered]", nil],
      ["auth_scheme", %q<\b(Bearer|Basic)[ \t]+([A-Za-z0-9._~+/=-]{12,})>, "i", "$1 [Filtered]", "credential"],
      ["card", %q<\b[2-6](?:[ -]?[0-9]){12,18}\b>, "", "[Filtered]", "luhn"],
      ["iban", %q<\b[A-Z]{2}[0-9]{2}(?:[ ]?[A-Z0-9]){11,30}\b>, "", "[Filtered]", "iban_mod97"]
    ].freeze
    LUHN_DOUBLED = [0, 2, 4, 6, 8, 1, 3, 5, 7, 9].freeze
    CHECKS = {
      "credential" => ->(m) { m[2].match?(%r{[0-9._~+/=-]}) || (m[2].match?(/\A.+[A-Z]/) && m[2].match?(/[a-z]/)) },
      "luhn" => lambda do |m|
        next false if m.pre_match.match?(/[0-9]\.\z/) || m.post_match.match?(/\A\.[0-9]/)

        digits = m[0].delete("^0-9")
        sum = 0
        digits.reverse.each_char.with_index { |d, i| sum += i.odd? ? LUHN_DOUBLED[d.to_i] : d.to_i }
        digits.size.between?(13, 19) && (sum % 10).zero?
      end,
      "iban_mod97" => lambda do |m|
        s = m[0].delete(" ")
        s.size.between?(15, 34) && (s[4..] + s[0, 4]).each_char.reduce(0) { |r, c| ((r * (c > "9" ? 100 : 10)) + c.to_i(36)) % 97 } == 1
      end
    }.freeze
    # RE2 as Ruby reads it: ASCII classes and word boundaries, $ as the end of the text. An open run at the start of a
    # group the replacement keeps is left out: the result is the same, and a line is ruled out without trying every
    # start in every word.
    COMPILED = PATTERNS.map do |_, source, flags, replace, check|
      source = source.sub(/\A\(\[[^\]]+\]\*/, "(") if replace.start_with?("$1")
      [Regexp.new("(?a:#{source.gsub(/(?<!\\)\$/, '\\z')})", flags.include?("i") ? Regexp::IGNORECASE : 0),
       replace.gsub(/\$(\d)/, '\\\\\1'), CHECKS[check]].freeze
    end.freeze

    def self.words(key) = key.gsub(/([a-z0-9])([A-Z])|([A-Z])([A-Z][a-z])/, '\1\3 \2\4').downcase.scan(/[^\s_.-]+/)

    # keys: words ("api key") or Regexps, added to the built-in list. values: literal strings filtered anywhere.
    def initialize(keys = [], values = [])
      @keys = KEYS.dup
      @runs = {}
      @known = {}
      add(keys)
      literals = values.filter_map { |v| Normalize.text(v, 65_536) if String === v && v.bytesize >= MIN_BYTES }.uniq.sort_by { |v| -v.bytesize }
      @literal = literals.empty? ? nil : Regexp.union(literals)
    end

    def add(keys)
      @keys.concat(Array(keys).filter_map { |k| Regexp === k ? k : (k.to_s if String === k || Symbol === k) })
      @dotted, patterns = @keys.grep(Regexp).partition { |r| r.source.include?("\\.") }
      @pattern = patterns.empty? ? nil : Regexp.union(patterns)
      @keys.grep(String).each { |k| @runs[k] ||= self.class.words(k).freeze }
      @known = {}
      self
    end

    # A Regexp that names a dot is matched against the key's dotted path, as Rails' ParameterFilter does.
    def key?(key, path = key)
      known = @known[key]
      if known.nil?
        @known = {} if @known.size > 2000
        known = @known[key] = word_match?(key) || (@pattern ? @pattern.match?(key) : false)
      end
      known || @dotted.any? { |r| r.match?(path) }
    end

    # Valid UTF-8 in, the same string out unless something in it had to go.
    def text(string)
      return string if string.bytesize < MIN_BYTES

      string = string.gsub(@literal, FILTERED) if @literal&.match?(string)
      COMPILED.each do |pattern, replace, check|
        next unless pattern.match?(string)

        string = if check
                   string.gsub(pattern) { (m = $~) && check.call(m) ? replace.gsub(/\\(\d)/) { m[$1.to_i] } : m[0] }
                 else
                   string.gsub(pattern, replace)
                 end
      end
      string
    end

    # Redact before cutting: a secret that straddles the limit cannot slip past its pattern.
    def clip(value, bytes)
      Normalize.cut(text(Normalize.text(value, bytes + SLACK)), bytes)
    end

    # A line of source, cut to 256 bytes. The same lines come back with every error from one place, so what each
    # became is kept, for the 2,000 seen last.
    def line(string)
      @lines = {} if (@lines ||= {}).size > 2000
      @lines[string] ||= clip(string, 256)
    end

    private

    def word_match?(key)
      found = self.class.words(key)
      @runs.each_value.any? do |run|
        run.size == 1 ? found.include?(run[0]) : !run.empty? && found.each_cons(run.size).include?(run)
      end
    end
  end
end
