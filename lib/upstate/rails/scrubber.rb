# frozen_string_literal: true

module Upstate
  module Rails
    # Scrubs everything an error report carries before it leaves the process. Messages are the
    # highest-risk field, so the masks are deliberately aggressive: a false positive costs a
    # readable word, a miss leaks a secret.
    module Scrubber
      FILTERED = "[FILTERED]"
      MAX_MESSAGE_BYTES = 1024
      # Messages are cut to this many characters before any pattern runs, which bounds regex work.
      MAX_INPUT_CHARS = 8192
      MAX_PATH_BYTES = 200
      MAX_FRAMES = 40

      # The parameter names Rails filters by default, used when the app configures none.
      DEFAULT_FILTERS = %w[passw email secret token _key crypt salt certificate otp ssn cvv cvc upstate_follow].freeze

      # A quoted value runs to its closing quote, or to the end of the text when it is unterminated.
      # A value inside JSON that was itself put in a string (\"a b\") ends at the matching \" ;
      # inside it \\\" is an escaped quote and \\\\ an escaped backslash.
      ESCAPED_VALUE = /\\"(?:[^\\]|\\\\(?:\\"|\\\\|.)|\\(?!"))*+(?:\\")?/m
      # Escaped twice or more (\\\"a b\\\"): where the value ends cannot be told reliably when it holds
      # quotes, so the rest of the message is masked.
      DEEP_ESCAPED_VALUE = /\\{2,}".*/m
      VALUE = /#{DEEP_ESCAPED_VALUE}|#{ESCAPED_VALUE}|"(?:[^"\\]++|\\.)*+"?|'(?:[^'\\]++|\\.)*+'?|[^\s&,;)}\]]++/
      SEPARATOR = /\s*+(?:=>|:|=)\s*+/

      PATTERNS = [
        # Authorization schemes and bearer tokens.
        [/\b(?:Bearer|Basic)\s+[A-Za-z0-9\-._~+\/]+=*/i, "[FILTERED]"],
        [/\bToken\s+[A-Za-z0-9\-._~+\/]{8,}=*/i, "[FILTERED]"],
        # Credentials inside URLs: scheme://user:pass@host
        [%r{\b([a-z][a-z0-9+.\-]{1,20}://)[^\s/@:]{1,128}(?::[^\s/@]{0,128})?@}i, '\1[FILTERED]@'],
        # Email addresses.
        [/[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9\-]{1,63}(?:\.[A-Za-z0-9\-]{1,63}){1,5}/, "[FILTERED]"],
        # JSON web tokens.
        [/\beyJ[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}(?:\.[A-Za-z0-9_\-]*)?/, "[FILTERED]"],
        # Well-known credential prefixes.
        [/\b(?:sk|pk|rk|whsec|ghp|gho|ghu|ghs|github_pat|xox[abprs]|AKIA|ASIA|AIza|glpat|npm|SG)[_\-]?[A-Za-z0-9_\-]{8,}/, "[FILTERED]"],
        # Card-like digit runs (13 to 19 digits, optionally grouped).
        [/\b(?:\d[ \-]?){13,19}\b/, "[FILTERED]"],
        # Long hex runs.
        [/\b[0-9a-fA-F]{20,}\b/, "[FILTERED]"]
      ].freeze

      # Base64, base64url and random-id runs. Masked when 20 or more characters long and holding
      # a digit, or when 32 or more characters long.
      LONG_RUN = %r{[A-Za-z0-9+/_\-]{20,}={0,2}}

      module_function

      # `filters` is the app's filter_parameters (strings, symbols, regexps; procs are ignored).
      def message(text, filters: parameter_filters)
        s = text.to_s.dup
        s = s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "?") unless s.encoding == Encoding::UTF_8 && s.valid_encoding?
        s = s[0, MAX_INPUT_CHARS] if s.length > MAX_INPUT_CHARS
        s = filter_pairs(s, filters)
        PATTERNS.each { |pattern, replacement| s = s.gsub(pattern, replacement) }
        s = s.gsub(LONG_RUN) { |m| (m.length >= 32 || m.match?(/\d/)) && !m.include?(FILTERED) ? FILTERED : m }
        s = s.gsub(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/, " ")
        truncate_bytes(s, MAX_MESSAGE_BYTES)
      rescue StandardError
        FILTERED
      end

      PAIR = /(?<key>[\\"':]{0,7}[\w.\-\[\]]{1,128}[\\"']{0,7})(?<sep>#{SEPARATOR})/
      VALUE_AT = /\G#{VALUE}/

      # key=value, "key":"value", key: value, key => value, :key=>"value" where the key matches
      # one of the app's filters. Each filter is applied to the extracted key with its own
      # semantics (strings and symbols match as a case-insensitive substring, as Rails'
      # ParameterFilter does; regexps keep their anchors and options). An unfiltered pair is
      # skipped past its separator so a filtered pair inside its value is still found.
      def filter_pairs(text, filters)
        list = Array(filters).select { |f| f.is_a?(Regexp) || f.is_a?(String) || f.is_a?(Symbol) }
        return text if list.empty?

        out = +""
        pos = 0
        while (m = PAIR.match(text, pos))
          out << text[pos...m.begin(0)]
          name = m[:key].gsub(/\A[\\"':]+|[\\"']+\z/, "")
          if list.any? { |f| key_matches?(f, name) }
            out << m[:key] << m[:sep] << FILTERED
            if text[m.end(0)] == "{" || text[m.end(0)] == "["
              # A filtered object or array: redact the rest of the message rather than guess
              # where it ends.
              pos = text.length
            else
              value = VALUE_AT.match(text, m.end(0))
              pos = value ? value.end(0) : m.end(0)
            end
          else
            out << m[:key] << m[:sep]
            pos = m.end(0)
          end
        end
        out << text[pos..].to_s
      end

      def key_matches?(filter, name)
        case filter
        when Regexp then filter.match?(name)
        else name.downcase.include?(filter.to_s.downcase) && !filter.to_s.empty?
        end
      rescue StandardError
        false
      end

      def parameter_filters
        configured = ::Rails.application&.config&.filter_parameters
        extra = Upstate::Rails.config.filter_parameters
        # The defaults are always applied on top of the app's own filters (and Proc filters, which
        # cannot be applied to free text, are ignored): over-masking beats leaking.
        Array(configured).reject { |f| f.respond_to?(:call) && !f.is_a?(Regexp) } + Array(extra) + DEFAULT_FILTERS
      rescue StandardError
        DEFAULT_FILTERS
      end

      def truncate_bytes(string, limit)
        return string if string.bytesize <= limit

        cut = string.byteslice(0, limit)
        cut = cut.byteslice(0, cut.bytesize - 1) until cut.valid_encoding? || cut.empty?
        cut
      end

      def short(text, limit = 200)
        truncate_bytes(text.to_s.gsub(/[[:cntrl:]]/, " "), limit)
      end

      # A job name as Upstate accepts it: 1 to 200 bytes of word characters and `: # / . -`, so
      # no spaces. Anything else becomes `_`; nil when nothing is left to name the job.
      def job_name(text)
        name = text.to_s.scrub("").gsub(/[^A-Za-z0-9_:#\/.\-]/, "_")[0, 200]
        name.empty? ? nil : name
      end

      # One backtrace frame: path relative to the app root, gems collapsed to gem:<name>, no
      # source lines or locals.
      def frame(path, line, label, root: ::Rails.root.to_s)
        path = path.to_s
        in_app = false
        rel =
          if (m = path.match(%r{/gems/([^/]+?)-\d[^/]*/}))
            "gem:#{m[1]}"
          elsif (m = path.match(%r{/lib/ruby/(?:site_ruby/|vendor_ruby/)?\d[\d.]*/(.+)\z}))
            "ruby:#{m[1]}"
          elsif !root.empty? && path.start_with?("#{root}/")
            in_app = true
            path.delete_prefix("#{root}/")
          elsif path.start_with?("(")
            path
          else
            "ext:#{File.basename(path)}"
          end
        in_app = false if rel.start_with?("vendor/")
        item = {"path" => short(rel, MAX_PATH_BYTES), "in_app" => in_app}
        item["path"] = "unknown" if item["path"].empty?
        item["line"] = line.to_i.clamp(0, 10_000_000) if line
        fn = short(label)
        item["fn"] = fn unless fn.empty?
        item
      end

      def frames(exception, root: ::Rails.root.to_s)
        locations = exception.backtrace_locations
        list =
          if locations
            locations.first(MAX_FRAMES).map { |l| frame(l.absolute_path || l.path, l.lineno, l.base_label, root: root) }
          else
            Array(exception.backtrace).first(MAX_FRAMES).map do |line|
              m = line.match(/\A(.+?):(\d+)(?::in [`'](.*)')?\z/)
              m ? frame(m[1], m[2], m[3], root: root) : nil
            end.compact
          end
        list
      rescue StandardError
        []
      end

      def user_agent_class(ua)
        s = ua.to_s
        return nil if s.empty?

        case s
        when /bot|crawl|spider|slurp|monitor|uptime|curl|wget|python-requests|go-http|libwww/i then "bot"
        when /iPhone|iPad|Android|Mobile/i then "mobile"
        when /Mozilla|Chrome|Safari|Firefox|Edge|Opera/i then "browser"
        else "api_client"
        end
      end
    end
  end
end
