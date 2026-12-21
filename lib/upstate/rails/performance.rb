# frozen_string_literal: true

require "digest"
require "set"
require "ipaddr"
require "net/http"

module Upstate
  module Rails
    # Where a request's or job's time went, plus slow-request samples and N+1 hints, for Upstate's
    # Signals. Everything is decided in this process: query text is normalised (literals and bind
    # values removed) before it is kept, and N+1 hints carry a fingerprint, counts and times only.
    #
    # Nothing is collected while Upstate's answer for this environment is "off" (the default, and
    # the answer of a server that predates this). With it on, each request or job keeps a small
    # in-memory trace (spans are capped, and the slowest are kept); at the end of the request the
    # time buckets go into the per-minute rollups, and the slowest trace per endpoint per minute may
    # be kept as a sample, following the sampling level Upstate returns:
    #
    # * `slowest`:  the slowest few traces per hour, across all endpoints.
    # * `above_p95`: a trace slower than the p95 this process has seen for that endpoint (default).
    # * `all`:      the slowest trace of every endpoint every minute (three per endpoint in the first
    #               minutes after the process boots, which is when a new revision is warming up).
    #
    # Fail-open: nothing here raises into a request or job.
    class Performance
      SCHEMA = 1
      WINDOW_SECONDS = 60
      KEY = :upstate_rails_trace

      MAX_SPANS = 8 # spans kept in a sample
      MAX_RAW_SPANS = 96 # spans a live trace holds before it starts dropping the shortest
      MAX_RAW_SQL_BYTES = 1024 # statements are cut to this on arrival, so a bulk insert costs no memory
      MAX_QUERY_KEYS = 128 # distinct statements one trace tracks for N+1
      MAX_BIND_SIGNATURES = 64
      MAX_SAMPLE_BYTES = 16 * 1024
      MAX_SECTION_BYTES = 48 * 1024 # the contract allows 64 KiB; the reporter stays under 48
      MAX_SAMPLES_PER_MINUTE = 20
      MAX_N1_PER_MINUTE = 100
      MAX_BATCH_ENDPOINTS = 200 # the contract's caps per batch
      MAX_BATCH_JOBS = 100
      MAX_BATCH_SAMPLES = 20
      MAX_BATCH_HINTS = 30
      MAX_HINT_QUERY_BYTES = 512
      MAX_DEPTH = 7
      MAX_N1_PER_REQUEST = 3
      MAX_CALL_SITE_FRAMES = 80 # stack frames read to find the app's own line
      MAX_CALL_SITE_PATH_BYTES = 170
      NOT_APP_FRAME = %r{(\A|/)(vendor|node_modules|\.bundle|gems)/}
      N1_MIN_REPEATS = 5
      N1_MIN_DISTINCT = 2
      SLOWEST_PER_HOUR = 3
      P95_MIN_OBSERVATIONS = 20
      MAX_HISTORY_NAMES = 500
      HISTORY_HALVE_AT = 5000
      DEPLOY_WINDOW_SECONDS = 900
      DEPLOY_SAMPLES_PER_ENDPOINT = 3
      RETAIN_MINUTES = 15
      MAX_SQL_BYTES = 1024
      LEVELS = %i[slowest above_p95 all].freeze
      SKIPPED_SQL = %w[SCHEMA TRANSACTION].freeze
      # What is removed from a statement, by dialect. Strings run to the end of the text when
      # unterminated; dollar-quoted strings go too. A statement with a backslash is withheld whole
      # on every dialect (whether it escapes a quote depends on a server mode this reporter cannot
      # see). Double-quoted text is an identifier only on PostgreSQL; on MySQL and SQLite it can be
      # a string, so it goes. MySQL `#` comments go to the end of the line.
      # Block comments nest on PostgreSQL only; on MySQL and SQLite the first `*/` ends one.
      # Square brackets quote identifiers on SQLite only (on PostgreSQL they build arrays).
      NESTED_COMMENT = '(?<c>/\\*(?:(?!/\\*|\\*/).|\\g<c>)*(?:\\*/|\\z))'
      FLAT_COMMENT = '/\\*.*?(?:\\*/|\\z)'
      COMMON_LITERALS = '\\$\\$.*?(?:\\$\\$|\\z)|\\$(?<tag>[\\p{L}_][\\p{L}\\p{N}_]*)\\$.*?(?:\\$\\k<tag>\\$|\\z)|\\$\\d+|\\b(?:0[xXbBoO][0-9a-fA-F_]+|\\d[\\d_]*(?:\\.[\\d_]*)?(?:[eE][+-]?\\d[\\d_]*)?)\\b|(?<!\\w)\\.\\d[\\d_]*(?:[eE][+-]?\\d[\\d_]*)?\\b'
      LITERALS = {
        postgres: Regexp.new("--[^\\r\\n]*|#{NESTED_COMMENT}|'(?:[^']|'')*(?:'|\\z)|\"(?:[^\"]|\"\")*(?:\"|\\z)|#{COMMON_LITERALS}", Regexp::MULTILINE),
        mysql: Regexp.new("--(?=[\\s\\x00-\\x1f]|\\z)[^\\n]*|#[^\\n]*|#{FLAT_COMMENT}|`(?:[^`]|``)*(?:`|\\z)|'(?:[^']|'')*(?:'|\\z)|\"(?:[^\"]|\"\")*(?:\"|\\z)|#{COMMON_LITERALS}", Regexp::MULTILINE),
        sqlite: Regexp.new("--[^\\n]*|#{FLAT_COMMENT}|`(?:[^`]|``)*(?:`|\\z)|\\[[^\\]]*(?:\\]|\\z)|'(?:[^']|'')*(?:'|\\z)|\"(?:[^\"]|\"\")*(?:\"|\\z)|#{COMMON_LITERALS}", Regexp::MULTILINE)
      }.freeze
      PLAIN_QUOTED_NAME = /\A(?:`[A-Za-z_][A-Za-z0-9_$]*`|\[[A-Za-z_][A-Za-z0-9_$]*\])\z/
      PLAIN_IDENTIFIER = /\A"[A-Za-z_][A-Za-z0-9_$]*"\z/
      WITHHELD = "[query withheld]"
      PLACEHOLDER_LIST = /\?(?:\s*,\s*\?)+/

      # One request's or job's spans and sums while it runs. Not shared between threads.
      class Trace
        attr_reader :kind, :started, :epoch, :db_ms, :http_ms, :view_ms, :spans, :dropped, :total, :queries
        attr_accessor :in_http, :parent, :owner, :sampled

        # `started` is the wall-clock start (for the sample's timestamp); span offsets come from
        # the monotonic clock, as ActiveSupport's events do.
        def initialize(kind, started, epoch = 0)
          @kind = kind
          @started = started
          @epoch = epoch
          @origin = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @db_ms = 0.0
          @http_ms = 0.0
          @spans = []
          @dropped = 0
          @total = 0
          @min_index = nil
          @view_ms = 0.0
          @renders = []
          @parent = nil
          @queries = {}
          @in_http = false
        end

        # `start` is a monotonic time in seconds, `ms` the duration in milliseconds.
        def sql(sql, binds, start, ms, dialect = nil)
          @db_ms += ms
          dialect = Performance.checked_dialect(sql, dialect)
          if sql.is_a?(String) && sql.bytesize > MAX_RAW_SQL_BYTES
            sql = sql.byteslice(0, MAX_RAW_SQL_BYTES).scrub("")
          end
          keep(:sql, sql, start, ms, dialect)
          count_query(sql, binds, ms, dialect)
        end

        def http(host, start, ms)
          @http_ms += ms
          keep(:http, host, start, ms)
        end

        # A render starts (a template or a partial). Pairs with `render_end`; the queries run in
        # between are what `db_ms` gained meanwhile, however many there are.
        def render_begin
          @renders << [Process.clock_gettime(Process::CLOCK_MONOTONIC), @db_ms, 0.0, 0.0]
        end

        # A render's own view time: its duration minus the queries run in it and minus the renders
        # nested in it (those count themselves), so templates, partials and layouts add up
        # without double counting.
        def render_end(identifier)
          started, db0, children_ms, children_db = @renders.pop
          return unless started

          ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0
          db_inside = @db_ms - db0
          keep(:render, identifier, started, ms)
          @view_ms += [ms - children_ms - (db_inside - children_db), 0.0].max
          if (parent = @renders.last)
            parent[2] += ms
            parent[3] += db_inside
          end
        end

        def absorb(child)
          @db_ms += child.db_ms
          @http_ms += child.http_ms
          # Inside one of our renders the child's time is already part of that render's own time.
          @view_ms += child.view_ms if @renders.empty?
        end

        private

        # Holds MAX_RAW_SPANS entries; once full, a longer span replaces the shortest held one.
        def keep(kind, name, start, ms, dialect = nil)
          @total += 1
          entry = [kind, name, [(start - @origin) * 1000.0, 0.0].max, ms, dialect]
          if @spans.size < MAX_RAW_SPANS
            @spans << entry
            @min_index = nil
          else
            @min_index ||= shortest_index
            if ms > @spans[@min_index][3]
              @spans[@min_index] = entry
              @min_index = nil
            end
            @dropped += 1
          end
        end

        def shortest_index
          best = 0
          @spans.each_with_index { |s, i| best = i if s[3] < @spans[best][3] }
          best
        end

        # Statements are counted by their text. With bind values separate from the text (prepared
        # statements) the text repeats as is; with literals inline the text is normalised first.
        # Distinct binds are counted by a hash signature; the values are never read or kept.
        def count_query(sql, binds, ms, dialect)
          return unless sql.is_a?(String)

          prepared = binds.is_a?(Array) && !binds.empty?
          key = Performance.shape_key(sql, dialect)
          return if key.nil?

          entry = @queries[key]
          if entry.nil?
            return if @queries.size >= MAX_QUERY_KEYS

            entry = @queries[key] = [0, 0.0, {}, sql, dialect, nil]
          end
          entry[0] += 1
          entry[1] += ms
          # Where the repeat runs, found once per statement shape in a request, on its second run.
          entry[5] ||= Performance.call_site if entry[0] == 2
          signature = prepared ? (bind_signature(binds) ^ sql.hash) : sql.hash
          entry[2][signature] = true if entry[2].size < MAX_BIND_SIGNATURES
        end

        # A hash over the bind values, never the values: distinct signatures mean distinct binds.
        def bind_signature(binds)
          signature = 0
          binds.each do |bind|
            value = bind.respond_to?(:value_before_type_cast) ? bind.value_before_type_cast : bind
            signature = (signature * 31) ^ value.hash
          end
          signature
        end
      end

      # Brackets each template or partial render, so the queries inside it are not counted as view.
      class RenderSubscriber
        def start(_name, _id, _payload)
          Thread.current[KEY]&.render_begin
        rescue StandardError
          nil
        end

        def finish(name, _id, payload)
          Thread.current[KEY]&.render_end(payload[:identifier].to_s)
        rescue StandardError
          nil
        end
      end

      # Placeholder for a nested start while collection is off: records nothing.
      class Inert < Trace
        def sql(*) = nil

        def http(*) = nil

        def render_begin = nil

        def render_end(_identifier) = nil

        def absorb(*) = nil
      end

      class << self
        def instance
          @instance ||= new
        end

        # Replaces the singleton (tests).
        def reset!
          @instance = nil
        end

        def level
          Settings.instance.sampling
        end

        # True while Upstate's answer says collect and nothing disables reporting here.
        def enabled?
          !Upstate::Rails.verifying? && Errors.possible? && level != :off
        rescue StandardError
          false
        end

        # Same, plus the settings thread kept alive in a forked worker, and the reporter thread
        # running (a web process otherwise starts it only on its first error).
        def enabled_here?
          Settings.instance.ensure_polling
          return false if level == :off || !Errors.possible? || Upstate::Rails.verifying?

          Reporter.instance.ensure_running
          true
        rescue StandardError
          false
        end

        def current_trace
          Thread.current[KEY]
        end

        # Starts a trace for a request or job. One started inside another (a job run inline from a
        # controller) nests: it is restored to the outer one by `take_trace`, which adds its sums to it.
        # While collection is off a nested start still pushes an inert trace, so starts and takes pair.
        def start_trace(kind, owner = nil)
          outer = Thread.current[KEY]
          trace = if enabled_here? then Trace.new(kind, Time.now, instance.epoch)
          elsif outer then Inert.new(kind, Time.now)
          end
          trace&.parent = outer
          trace&.owner = owner
          Thread.current[KEY] = trace
        rescue StandardError
          Thread.current[KEY] = nil
        end

        # Ends the current trace; nil when there was none (or it was inert). With `owner:` (the job
        # instance), only a trace that job started is taken: a completion event with no start (an
        # argument that failed to deserialize) must not consume an enclosing trace.
        def take_trace(owner: nil)
          trace = Thread.current[KEY]
          return nil unless trace
          return nil if owner && !trace.owner.equal?(owner)

          Thread.current[KEY] = trace.parent
          trace.parent&.absorb(trace) unless trace.is_a?(Inert)
          trace.is_a?(Inert) ? nil : trace
        end

        # Run on the whole statement, before any truncation: a statement that can change the quoting
        # mode is never relaxed.
        def checked_dialect(sql, dialect)
          return dialect unless dialect == :postgres_scs && sql.is_a?(String)

          (sql.match?(MODE_CHANGE) || sql.match?(/;(?!\s*\z)/)) ? :postgres : dialect
        rescue StandardError
          :postgres
        end

        # SQL with every literal and bind removed: no values can remain in the result.
        def normalize_sql(sql, dialect = nil)
          dialect ||= Performance.dialect
          # An unknown dialect gets no text at all: its quoting rules (q'(..)', U&'..') are not ours.
          return WITHHELD unless LITERALS.key?(dialect) || dialect == :postgres_scs

          scan_sql(sql, dialect)
        end

        # [text, reason]: the reason is nil when the statement is shown, otherwise why it is withheld.
        # `loose` is the opt-in looser rule: it drops the non-ASCII input check and allows non-ASCII
        # letters in identifiers (every literal is still replaced; the ambiguity, `$`, backslash,
        # single-statement and output checks still apply).
        def scan_sql_reason(sql, dialect, loose = false)
          dialect ||= Performance.dialect
          return [WITHHELD, "unknown_database"] unless LITERALS.key?(dialect) || dialect == :postgres_scs

          reason = catch(:withheld) { return [scan_sql!(sql, dialect, loose), nil] }
          [WITHHELD, reason]
        end

        # The same scan for an unknown dialect, used only to tell statement shapes apart locally
        # (a hash that is never sent).
        def shape_text(sql, dialect)
          scan_sql(sql, (LITERALS.key?(dialect) || dialect == :postgres_scs) ? dialect : :sqlite)
        end

        # `:postgres_scs` is PostgreSQL on a connection that reports standard_conforming_strings
        # on: a backslash inside a plain '..' literal is an ordinary character there.
        def scan_sql(sql, dialect)
          catch(:withheld) { return scan_sql!(sql, dialect, false) }
          WITHHELD
        end

        def scan_sql!(sql, dialect, loose)
          scs = dialect == :postgres_scs
          dialect = :postgres if scs
          s = sql.to_s.scrub("?")
          # Relaxed mode lets non-ASCII text reach the regexps, which are UTF-8.
          throw :withheld, "unclear_quoting" if (scs || loose) && !s.ascii_only? && s.encoding != Encoding::UTF_8
          throw :withheld, "unclear_quoting" if scs && s.bytesize > 4096

          s = s.byteslice(0, 4096).scrub("") if s.bytesize > 4096
          # A bytea hex literal ('\x41..') cannot be misread in either standard_conforming_strings
          # mode: the backslash is followed only by `x` and hex digits, so it never escapes a quote.
          # It is replaced first, on PostgreSQL only; any other backslash still withholds.
          s = s.gsub(BYTEA_HEX_LITERAL, "?") if dialect == :postgres && !scs
          # Raw-input gate: a `$` that is not a `$<digits>` placeholder, a backslash or any
          # non-ASCII character could be the start of a quoting form this scanner does not know.
          # With standard_conforming_strings on, backslashes and non-ASCII are allowed in the input
          # only so the literal scan can remove them with the literal that holds them; whatever is
          # left outside a literal fails the output gate below.
          # The looser rule drops the non-ASCII check only. A `$` that is not a placeholder still
          # withholds (it can join an identifier and a quoted value into a false delimiter), and so
          # does a backslash unless standard_conforming_strings is on (it can escape a quote).
          raw_gate = if loose
            scs ? /\$(?!\d)/ : /\$(?!\d)|\\/
          else
            scs ? /\$(?!\d)/ : /\$(?!\d)|\\|[^\x00-\x7f]/
          end
          throw :withheld, "unclear_quoting" if raw_gate && s.match?(raw_gate)
          # The setting is read after the statement ran. A statement that can change it (SET,
          # set_config) may have been parsed in the other mode, so it is never relaxed.
          throw :withheld, "unclear_quoting" if scs && s.match?(MODE_CHANGE)

          s = strip_edge_comments(s, scs && !loose)
          throw :withheld, "unclear_quoting" unless s
          # Statement-type allowlist: only data statements carry text. SET, SHOW, PRAGMA, CALL,
          # transaction control, EXPLAIN, DDL and anything unrecognised can hold bare values
          # (`SET application_name = x`) that no literal scan would find.
          throw :withheld, "not_a_query" unless s.match?(DATA_STATEMENT)

          # Fail closed. Dialects disagree on how comments, brackets, backticks and control
          # characters interact with quotes, and a wrong guess leaves a literal in the text. So a
          # statement that has a quote and also anything one dialect could read differently is
          # withheld whole, rather than guessed at.
          throw :withheld, "unclear_quoting" if ambiguous?(s, dialect)

          escape_form = false
          s = s.gsub(LITERALS.fetch(dialect)) do |m|
            if scs
              # E'..' and U&'..' / U&".." read backslashes as escapes: never trusted. Outside a
              # plain '..' literal a backslash is never allowed, nor is non-ASCII outside a literal
              # or quoted name (comments included); what is left outside tokens fails the output gate.
              at = Regexp.last_match.begin(0)
              window = s[[at - 3, 0].max...at]
              escape_form = true if window.match?(UNICODE_ESCAPE_PREFIX) || (m.start_with?("'") && window.match?(ESCAPE_STRING_PREFIX))
              escape_form = true if m.start_with?("-", "#", "/*") && m.match?(/\\|[^\x00-\x7f]/)
              escape_form = true if m.start_with?('"') && m.include?("\\")
            end
            if m.start_with?("-", "#", "/*") then " "
            elsif m.start_with?('"') && dialect == :postgres && m.match?(PLAIN_IDENTIFIER) then m
            elsif m.start_with?("`", "[") && m.match?(PLAIN_QUOTED_NAME) then m
            else "?"
            end
          end
          throw :withheld, "unclear_quoting" if escape_form

          # One statement at most. Strings and comments are already gone, so a `;` inside quotes
          # (`'&nbsp;'`) is not counted; any other `;` but a single trailing one withholds the text
          # (`SELECT 1; SET application_name = x`).
          throw :withheld, "multiple_statements" if s.sub(/;\s*\z/, "").include?(";")

          s = s.gsub(PLACEHOLDER_LIST, "?").gsub(/\s+/, " ").strip
          throw :withheld, "unsafe_output" unless safe_output?(s, loose)
          s
        end

        MODE_CHANGE = /set_config|standard_conforming_strings|\breset\b|\bdiscard\b/i
        # An `E` or `U&` just before a quote, unless it ends a word of letters (DATE, LIKE). A digit or `$`
        # before it (`$1E'..'`) is not trusted.
        ESCAPE_STRING_PREFIX = /(?:\A|[^\p{L}_])[Ee]\z/
        UNICODE_ESCAPE_PREFIX = /(?:\A|[^\p{L}_])[Uu]&\z/

        # A quote not preceded by a word character, quote or backslash (so not E'..', x'..' or an
        # escaped quote), then `\x`, hex digits only, and the closing quote.
        BYTEA_HEX_LITERAL = /(?<![A-Za-z0-9_$'\\])'\\x[0-9A-Fa-f]*'(?!')/

        DATA_STATEMENT = /\A\s*\(*\s*(?:select|insert|update|delete|with|merge)(?![A-Za-z0-9_])/i

        # `#`, backtick and `[` open a comment or a quoted name only on MySQL and SQLite. On
        # PostgreSQL they are ordinary characters inside a string literal (`'[]'`, `'#tag'`), and
        # the PostgreSQL literal scan already handles every quoting form it has. Outside a
        # literal they still make a PostgreSQL statement ambiguous, except `[` in a balanced
        # `ARRAY[...]` (array syntax), because a malformed statement could otherwise be read two ways.
        AMBIGUITY_MARKERS = {
          postgres: %r{--|/\*|\*/|\$[^\d\s]|[\r\f\v\x00-\x08\x0e-\x1f]},
          mysql: %r{--|/\*|\*/|#|`|\[|\$[^\d\s]|[\r\f\v\x00-\x08\x0e-\x1f]},
          sqlite: %r{--|/\*|\*/|#|`|\[|\$[^\d\s]|[\r\f\v\x00-\x08\x0e-\x1f]}
        }.freeze
        POSTGRES_LITERAL = /'(?:[^']|'')*'/
        POSTGRES_OUTSIDE_LITERAL = /#|`/
        # A PostgreSQL array, checked as a whole once literals are marked `?`: elements are `?`,
        # numbers, placeholders, null/true/false, parenthesised values or nested arrays, each with
        # optional `::type` casts, separated by commas. Anything else inside the brackets (a bare
        # word, two values with no comma) means the quotes did not line up the way the statement
        # was written (`ARRAY[1'b], '::x'`), so the array is not trusted and the statement is withheld.
        POSTGRES_ARRAY = /ARRAY\s*(?<arr>\[\s*(?:(?<e>(?:\(\s*\g<e>\s*\)|\?|-?\d[\d.]*|\$\d+|null|true|false|\g<arr>)(?:\s*::\s*[a-z_]\w*(?:\s+(?:varying|precision))?)*)(?:\s*,\s*\g<e>)*)?\s*\])/i
        PLAIN_DOUBLE_QUOTED = /"[A-Za-z_][A-Za-z0-9_$]*"/
        # Output gate: ASCII identifiers, `?`, operators and punctuation, and plain quoted names.
        # Bare brackets are allowed for PostgreSQL array syntax (`ARRAY[?, ?]`): what is inside them
        # must still pass this gate, and digits and quotes never do.
        # No quote, backtick, dollar sign, backslash or non-ASCII character may remain otherwise.
        SAFE_OUTPUT = /\A(?:[A-Za-z_?\s(),.;*=<>!+\-\/%|&^~:@\[\]]|[A-Za-z_][A-Za-z0-9_]*|"[A-Za-z_][A-Za-z0-9_]*"|`[A-Za-z_][A-Za-z0-9_]*`|\[[A-Za-z_][A-Za-z0-9_]*\])*\z/
        # The looser rule allows non-ASCII letters in identifiers; nothing else changes.
        SAFE_OUTPUT_LOOSE = Regexp.new(SAFE_OUTPUT.source.gsub("A-Za-z") { "\\p{L}" }.gsub("0-9") { "\\p{N}" }.force_encoding(Encoding::UTF_8), Regexp::FIXEDENCODING)

        # A leading or trailing comment with plain text in it (the usual query-tag comment) reads the
        # same on every dialect, so it can go without ruling the statement ambiguous.
        #
        # The body is plain text or single-quoted values of plain text (sqlcommenter format, such as
        # `/*application='App',action='create'*/`). A value holding a quote, backslash, slash or
        # star does not match, so the statement is still withheld. Stripping only removes text, and
        # what remains still goes through the literal scan and the output gate. The body cannot
        # contain `/*`, so a match cannot begin inside an earlier string literal and still end the
        # statement.
        COMMENT_BODY = %q{(?:[^'"\\/*]*+|\s*[A-Za-z0-9_.~%-]+='[^'"\\/*]*'(?:\s*,\s*[A-Za-z0-9_.~%-]+='[^'"\\/*]*')*+\s*)}
        LEADING_COMMENT = Regexp.new("\\A\\s*/\\*#{COMMENT_BODY}\\*/\\s*")
        TRAILING_BLOCK_COMMENT = Regexp.new("\\s*/\\*#{COMMENT_BODY}\\*/\\s*;?\\s*\\z")
        TRAILING_LINE_COMMENT = /\s*--[ \t][^\r\n'"\\]*\z/

        # Nil when `strict` and a removed comment held a backslash or non-ASCII character.
        def strip_edge_comments(sql, strict = false)
          [LEADING_COMMENT, TRAILING_BLOCK_COMMENT, TRAILING_LINE_COMMENT].reduce(sql) do |text, rx|
            text.sub(rx) { |m| return nil if strict && m.match?(/\\|[^\x00-\x7f]/); "" }
          end
        end

        # `#` or a backtick outside a literal, or a `[` outside a well-formed `ARRAY[...]`.
        def postgres_marked_outside_literal?(sql)
          # A literal leaves a `?`, so the text on either side cannot join into one token.
          bare = sql.gsub(POSTGRES_LITERAL, "?")
          # A quote left over is an unterminated literal: brackets near it cannot be trusted.
          return true if bare.include?("'") && bare.include?("[")

          bare.match?(POSTGRES_OUTSIDE_LITERAL) ||
            bare.gsub(POSTGRES_ARRAY, "").include?("[")
        end

        def ambiguous?(sql, dialect)
          marked = sql.match?(AMBIGUITY_MARKERS.fetch(dialect)) ||
            (dialect == :postgres && postgres_marked_outside_literal?(sql))
          return false unless marked

          sql.include?("'") || sql.gsub(PLAIN_DOUBLE_QUOTED, "").include?('"')
        end

        def safe_output?(text, loose = false)
          return text.match?(SAFE_OUTPUT_LOOSE) && !text.match?(/(?<![\p{L}\p{N}_])\d/) if loose

          text.ascii_only? && text.match?(SAFE_OUTPUT) && !text.match?(/(?<![A-Za-z0-9_])\d/)
        end

        # The query text for one trace step: [name, withheld reason, shown_more]. `loose` is nil, or
        # :project / :app for the switch that turned the looser rule on. `shown_more` is that same
        # value when the text is shown only because of it.
        def step_text(sql, dialect, loose)
          sql_cache(:step, [dialect, loose], 256)[sql] ||= begin
            text, reason = scan_sql_reason(sql, dialect, !loose.nil?)
            text = Scrubber.message(text) unless reason
            if reason.nil? && !safe_output?(text, !loose.nil?)
              text = WITHHELD
              reason = "unsafe_output"
            end
            shown_more = loose if loose && reason.nil? && scan_sql_reason(sql, dialect, false)[1]
            [text.freeze, reason, shown_more].freeze
          end
        end

        # One bounded cache per kind and dialect, keyed by statement text.
        def sql_cache(kind, dialect, limit)
          @sql_caches ||= {}
          cache = (@sql_caches[[kind, dialect || :default]] ||= {})
          cache.clear if cache.size >= limit
          cache
        end

        # The span text for a statement: normalised, then scrubbed. Cached by statement text,
        # because the same few statements make up most traffic.
        def sql_text(sql, dialect = nil)
          sql_cache(:text, dialect, 256)[sql] ||= begin
            text = Scrubber.message(normalize_sql(sql, dialect))
            (safe_output?(text) ? text : WITHHELD).freeze # the gate runs again on what is actually sent
          end
        end

        # Statements with the same normalised text are one shape, whatever their literals or the
        # length of an IN list.
        def shape_key(sql, dialect = nil)
          cache = sql_cache(:shape, dialect, 512)
          cache.fetch(sql) do
            text = shape_text(sql, dialect)
            cache[sql] = (text == WITHHELD) ? nil : text.hash # withheld statements share no shape
          end
        end

        # The first line of the app's own code on the stack, `app/models/post.rb:12`: relative to
        # the app root, never an absolute path, and never a gem's or a vendored frame. Nil when
        # there is none. Called on the second run of a repeated statement only.
        def call_site(locations = caller_locations(1, MAX_CALL_SITE_FRAMES))
          root = app_root_prefix
          return nil unless root

          Array(locations).each do |location|
            path = location.absolute_path || location.path
            next unless path.is_a?(String) && path.start_with?(root)

            relative = path.delete_prefix(root)
            next if relative.match?(NOT_APP_FRAME)
            return nil if relative.bytesize > MAX_CALL_SITE_PATH_BYTES

            return "#{relative}:#{location.lineno}"
          end
          nil
        rescue StandardError
          nil
        end

        def app_root_prefix
          root = defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root
          root ? "#{root.to_s.chomp("/")}/" : nil
        end

        def hint_query(sql, dialect = nil)
          Scrubber.truncate_bytes(sql_text(sql, dialect), MAX_HINT_QUERY_BYTES)
        end

        # Cached, so a repeated prepared statement is normalised once.
        def fingerprint(sql, dialect = nil)
          sql_cache(:fingerprint, dialect, 512)[sql] ||= Digest::SHA1.hexdigest(shape_text(sql, dialect))[0, 16]
        end

        # The dialect of the connection that ran a statement (cached by adapter class).
        def dialect_of(connection)
          return nil unless connection

          @connection_dialects ||= {}
          dialect = (@connection_dialects[connection.class] ||= classify(connection.class.name.to_s))
          dialect == :postgres && standard_conforming_strings?(connection) ? :postgres_scs : dialect
        rescue StandardError
          nil
        end

        # libpq tracks the server's standard_conforming_strings setting on every connection, so
        # this is a read of the client's copy: no query. Unknown or off is false.
        # A connection seen with the setting anything but on stays unrelaxed for good: a statement
        # prepared while it was off may still run after it is switched on.
        def standard_conforming_strings?(connection)
          return false if connection.instance_variable_get(:@upstate_scs_off)

          raw = connection.instance_variable_get(:@raw_connection) || connection.raw_connection
          on = raw.respond_to?(:parameter_status) && raw.parameter_status("standard_conforming_strings") == "on"
          connection.instance_variable_set(:@upstate_scs_off, true) unless on
          on
        rescue StandardError
          false
        end

        def classify(adapter)
          if adapter.match?(/postg/i) then :postgres
          elsif adapter.match?(/mysql|trilogy/i) then :mysql
          elsif adapter.match?(/sqlite/i) then :sqlite
          else :other # unknown: no SQL text is ever sent for it
          end
        end

        # :postgres, :mysql, :sqlite or :other (unknown), from the primary connection.
        def dialect
          @dialect ||= begin
            classify(::ActiveRecord::Base.connection_db_config.adapter.to_s)
          end
        rescue StandardError
          :other
        end

        NUMERIC_HOST = /\A(?:0x\h+|\d+)(?:\.(?:0x\h+|\d+))*\z/i

        # `METHOD host` for an outbound call. An IP address, however written (IPv4, IPv6 with or
        # without brackets or a zone, IPv4-mapped IPv6, or a numeric form like 2130706433), is
        # sent as `[ip]`: the app never sends IP addresses. Host names stay as they are.
        def http_name(verb, host)
          bare = host.to_s.strip.delete_prefix("[").delete_suffix("]")
          ip = bare.include?(":") || bare.match?(NUMERIC_HOST) || ip_literal?(bare.sub(/%.*\z/, ""))
          "#{verb.to_s.strip} #{ip ? "[ip]" : host.to_s.strip}".strip
        end

        def ip_literal?(text)
          IPAddr.new(text)
          true
        rescue StandardError
          false
        end

        def install_http!
          return if @http_installed || !defined?(::Net::HTTP)

          @http_installed = true
          ::Net::HTTP.prepend(NetHTTP)
        end
      end

      # Times outbound `Net::HTTP` calls made while a request or job has a trace (the host name
      # only; never the path, query, headers or body).
      module NetHTTP
        def request(*args, &block)
          trace = Thread.current[KEY]
          return super if trace.nil? || trace.in_http

          verb = args.first.is_a?(::Net::HTTPGenericRequest) ? args.first.method.to_s : "HTTP"

          trace.in_http = true
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          begin
            super
          ensure
            trace.in_http = false
            trace.http(Performance.http_name(verb, address), start, (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0)
          end
        end
      end

      def initialize(clock: -> { Time.now })
        @clock = clock
        @mutex = Mutex.new
        @booted_at = Upstate::Rails::BOOTED_AT.to_f
        reset_state
      end

      # Ends a trace. Returns [db_ms, view_ms, http_ms] for the rollup. Takes the sampling
      # decision, and keeps the slowest trace per endpoint per minute (and its N+1 hints).
      def finish(trace, name:, duration_ms:, status: nil, db_ms: nil, view_ms: nil, error: false, request_id: nil)
        db = (db_ms || trace.db_ms).to_f
        view = view_ms.nil? ? trace.view_ms : view_ms.to_f
        http = trace.http_ms
        # A trace that crossed a disable contributes no timings (the counts still count).
        return [db_ms.to_f, 0.0, 0.0] if Performance.level == :off || trace.epoch != epoch

        remember(trace, name, duration_ms.to_f, status, db, view, http, request_id)
        [db, view, http]
      rescue StandardError
        [db_ms.to_f, view_ms.to_f, 0.0]
      end

      # The `performance` section for a batch: closed minutes after `sent_through` (an epoch
      # minute or nil), as {section:, through:}; nil when there is nothing to send.
      def payload(sent_through, rollup: Upstate::Rails.rollup, job_rollup: Upstate::Rails.job_rollup)
        # A forked child sends nothing inherited. The epoch is read before the snapshot, so a
        # discard during it makes the snapshot stale rather than current.
        epoch = @mutex.synchronize do
          reset_state if @pid != Process.pid
          @epoch
        end
        now = @clock.call
        current = now.to_i / 60
        floor = current - RETAIN_MINUTES
        after = [sent_through || (floor - 1), floor - 1].max
        endpoints = breakdown_items(rollup, "endpoint", now, after)
        jobs = breakdown_items(job_rollup, "job", now, after)
        samples, hints = closed_detail(current, after)
        # The contract's caps for one batch: keep the newest rows, the slowest samples, the worst hints.
        endpoints = endpoints.last(MAX_BATCH_ENDPOINTS)
        jobs = jobs.last(MAX_BATCH_JOBS)
        samples = samples.max_by(MAX_BATCH_SAMPLES) { |sample| sample["duration_ms"] }
        hints = hints.max_by(MAX_BATCH_HINTS) { |hint| hint["total_ms"] }
        return nil if endpoints.empty? && jobs.empty? && samples.empty? && hints.empty?

        section = {
          "schema" => SCHEMA,
          "window_seconds" => WINDOW_SECONDS,
          "endpoints" => endpoints, "jobs" => jobs, "samples" => samples, "n_plus_one" => hints
        }
        {section: fit(section), through: current - 1, epoch: epoch}
      end

      # The minutes up to `through` were delivered (or deliberately dropped): free their detail.
      def release(through, samples_sent = 0)
        @mutex.synchronize do
          hour = @clock.call.to_i / 3600
          @hour_emitted[hour] = @hour_emitted[hour].to_i + samples_sent
          @hour_emitted.delete_if { |h, _| h < hour - 1 }
          @samples.delete_if { |minute, _| minute <= through }
          @hints.delete_if { |minute, _| minute <= through }
        end
      end

      def discard!
        @mutex.synchronize { reset_state }
        # Timings that came from traces go too (the ordinary counts stay).
        [Upstate::Rails.rollup, Upstate::Rails.job_rollup].each(&:clear_performance!)
      rescue StandardError
        nil
      end

      # Changes whenever buffered detail is thrown away (performance went off, or this is a forked
      # child), so a trace that began before cannot add to what is buffered after.
      def epoch
        @mutex.synchronize do
          reset_state if @pid != Process.pid
          @epoch
        end
      end

      private

      def reset_state
        @pid = Process.pid
        @epoch = @epoch.to_i + 1
        @samples = {} # minute => {[kind, name] => [sample, ...]}
        @hints = {} # minute => {[kind, name, fingerprint] => hint}
        @history = {} # [kind, name] => 12 duration buckets + an observation count
        @hour = nil
        @hour_slowest = []
        @hour_emitted = {}
      end

      def remember(trace, name, duration_ms, status, db, view, http, request_id = nil)
        kind = trace.kind
        key = [kind, name]
        now = @clock.call
        minute = now.to_i / 60
        level = Performance.level
        return if level == :off

        hints = trace_hints(trace)
        cap = nil

        @mutex.synchronize do
          reset_state if @pid != Process.pid
          return if trace.epoch != @epoch
          prune(minute)
          wanted = wants_sample?(key, duration_ms, minute, level, now)
          note_duration(key, duration_ms)
          cap = wanted
          store_hints(minute, key, hints) unless hints.empty?
        end
        return unless cap

        sample = build_sample(trace, kind, name, duration_ms, status, db, view, http, now, request_id)
        trace.sampled = true if sample
        @mutex.synchronize { store_sample(minute, key, sample, duration_ms, now, trace.epoch) } if sample
      end

      def prune(minute)
        floor = minute - RETAIN_MINUTES
        @samples.delete_if { |m, _| m < floor }
        @hints.delete_if { |m, _| m < floor }
      end

      # Under the mutex. True when this trace should be built into a sample.
      def wants_sample?(key, duration_ms, minute, level, now)
        return false unless LEVELS.include?(level)

        held = (@samples[minute] || {})[key] || []
        limit = endpoint_limit(level, now)
        return false if held.size >= limit && duration_ms <= held.map { |s| s[:duration] }.min
        return false if held.size < limit && minute_total(minute) >= MAX_SAMPLES_PER_MINUTE

        case level
        when :slowest then slowest_hour?(duration_ms, now)
        when :above_p95
          p95 = p95_ms(key)
          !p95.nil? && duration_ms > p95
        else true
        end
      end

      def minute_total(minute)
        (@samples[minute] || {}).each_value.sum(&:size)
      end

      def endpoint_limit(level, now)
        level == :all && now.to_f - @booted_at < DEPLOY_WINDOW_SECONDS ? DEPLOY_SAMPLES_PER_ENDPOINT : 1
      end

      def slowest_hour?(duration_ms, now)
        hour = now.to_i / 3600
        if @hour != hour
          @hour = hour
          @hour_slowest = []
        end
        @hour_slowest.size < SLOWEST_PER_HOUR || duration_ms > @hour_slowest.min
      end

      def record_slowest(duration_ms)
        @hour_slowest << duration_ms
        @hour_slowest = @hour_slowest.sort.last(SLOWEST_PER_HOUR)
      end

      # p95 by duration bucket: the upper bound of the bucket holding the 95th percentile of what
      # this process has seen for the endpoint. Nil until it has seen enough to say.
      def p95_ms(key)
        h = @history[key]
        return nil if h.nil? || h[ActionRollup::BUCKETS_MS.size + 1] < P95_MIN_OBSERVATIONS

        total = h[ActionRollup::BUCKETS_MS.size + 1]
        seen = 0
        ActionRollup::BUCKETS_MS.each_with_index do |upper, i|
          seen += h[i]
          return upper if seen >= total * 0.95
        end
        nil # the p95 is in the open-ended bucket: nothing to be above
      end

      def note_duration(key, duration_ms)
        h = @history[key]
        if h.nil?
          return if @history.size >= MAX_HISTORY_NAMES

          h = @history[key] = Array.new(ActionRollup::BUCKETS_MS.size + 2, 0)
        end
        count_at = ActionRollup::BUCKETS_MS.size + 1
        h[ActionRollup.bucket_index(duration_ms)] += 1
        h[count_at] += 1
        return unless h[count_at] > HISTORY_HALVE_AT

        (0..count_at).each { |i| h[i] /= 2 }
      end

      def store_sample(minute, key, sample, duration_ms, now, trace_epoch)
        reset_state if @pid != Process.pid
        return if trace_epoch != @epoch || Performance.level == :off

        list = ((@samples[minute] ||= {})[key] ||= [])
        limit = endpoint_limit(Performance.level, now)
        if list.size >= limit
          shortest = list.min_by { |s| s[:duration] }
          return if duration_ms <= shortest[:duration]

          list.delete(shortest)
          if (i = @hour_slowest.index(shortest[:duration]))
            @hour_slowest.delete_at(i)
          end
        elsif minute_total(minute) >= MAX_SAMPLES_PER_MINUTE
          return
        end
        list << {duration: duration_ms, hash: sample}
        record_slowest(duration_ms)
      end

      def store_hints(minute, key, hints)
        by_key = (@hints[minute] ||= {})
        hints.each do |hint|
          hint_key = [key[0], key[1], hint["fingerprint"]]
          held = by_key[hint_key]
          if held.nil?
            next if by_key.size >= MAX_N1_PER_MINUTE

            by_key[hint_key] = hint
          elsif hint["total_ms"] > held["total_ms"]
            by_key[hint_key] = hint
          end
        end
      end

      # N+1 hints from one trace: a statement run N1_MIN_REPEATS or more times with at
      # least two distinct binds. The fingerprint, the statement's shape (no values) and counts.
      def trace_hints(trace)
        found = trace.queries.each_value.filter_map do |count, total_ms, binds, sql, dialect, call_site|
          next if count < N1_MIN_REPEATS || binds.size < N1_MIN_DISTINCT

          hint = {"fingerprint" => Performance.fingerprint(sql, dialect), "query" => Performance.hint_query(sql, dialect), "repeats" => [count, 100_000].min,
                  "distinct_binds" => binds.size, "total_ms" => total_ms.round}
          hint["call_site"] = call_site if call_site
          hint
        end
        found.sort_by { |h| -h["total_ms"] }.first(MAX_N1_PER_REQUEST)
      end

      def build_sample(trace, kind, name, duration_ms, status, db, view, http, now, request_id = nil)
        kept = trace.spans.max_by(MAX_SPANS) { |s| s[3] }.sort_by { |s| [s[2], -s[3]] }
        spans = kept.each_with_index.map do |(span_kind, span_name, offset, ms, span_dialect), i|
          {"name" => span_text(span_kind, span_name, span_dialect), "kind" => span_kind.to_s, "start_offset_ms" => offset.round(1),
           "duration_ms" => ms.round(1), "depth" => [depth(kept, i), MAX_DEPTH].min}
        end
        sample = {
          "minute" => minute_label(now.to_i / 60),
          "kind" => (kind == :job) ? "job" : "endpoint",
          "name" => Scrubber.job_name(name),
          "at" => trace.started.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
          "duration_ms" => duration_ms.round(1),
          "deploy_window" => now.to_f - @booted_at < DEPLOY_WINDOW_SECONDS,
          "spans_total" => trace.total,
          "spans_dropped" => [trace.total - spans.size, 0].max,
          "spans" => spans
        }
        sample["status"] = status.to_i if status
        sample["request_id"] = request_id if Tracing.usable_request_id?(request_id)
        return nil if sample["name"].nil?

        while JSON.generate(sample).bytesize > MAX_SAMPLE_BYTES && !sample["spans"].empty?
          drop = sample["spans"].each_index.min_by { |i| sample["spans"][i]["duration_ms"] }
          sample["spans"].delete_at(drop)
          sample["spans_dropped"] += 1
        end
        sample
      rescue StandardError
        nil
      end

      def depth(spans, index)
        mine = spans[index]
        spans.each_with_index.count do |other, j|
          next false if j == index

          contains = other[2] <= mine[2] && other[2] + other[3] >= mine[2] + mine[3]
          contains && (other[3] > mine[3] || (other[3] == mine[3] && j < index))
        end
      end

      def span_text(kind, name, dialect = nil)
        case kind
        when :sql then Performance.sql_text(name, dialect)
        when :render then Scrubber.short(relative_template(name.to_s), 200)
        when :http then Scrubber.short(Performance.http_name(*name.to_s.split(" ", 2)), 200)
        else Scrubber.short(name.to_s, 200)
        end
      end

      def relative_template(identifier)
        root = "#{::Rails.root}/"
        return File.basename(identifier) unless identifier.start_with?(root)

        identifier.delete_prefix(root).delete_prefix("app/views/")
      end

      def minute_label(minute)
        Time.at(minute * 60).utc.strftime("%Y-%m-%dT%H:%M:00Z")
      end

      def breakdown_items(rollup, kind, now, after)
        out = []
        rollup.closed_minutes(now).each do |minute, closed|
          next if minute <= after

          closed[:items].each do |name, e|
            clean = Scrubber.job_name(name)
            next if clean.nil?

            out << {"minute" => minute_label(minute), "name" => clean, "count" => e["count"], "errors" => e["errors"],
                    "duration_buckets" => e["buckets"], "db_ms" => e["db_ms"].round, "view_ms" => e["view_ms"].to_f.round,
                    "http_ms" => e["http_ms"].to_f.round, "total_ms" => e["total_ms"].round}
          end
        end
        out
      end

      def closed_detail(current, after)
        @mutex.synchronize do
          samples = []
          @samples.each do |minute, by_key|
            next if minute <= after || minute >= current

            by_key.each_value { |list| list.each { |s| samples << s[:hash] } }
          end
          hints = []
          @hints.each do |minute, by_key|
            next if minute <= after || minute >= current

            by_key.each do |(kind, name, _), hint|
              hints << hint.merge("endpoint" => Scrubber.job_name(name), "kind" => (kind == :job) ? "job" : "endpoint", "minute" => minute_label(minute))
            end
          end
          # At the slowest level at most SLOWEST_PER_HOUR samples go out in an hour, the slowest first.
          if Performance.level == :slowest
            allowed = [SLOWEST_PER_HOUR - @hour_emitted[@clock.call.to_i / 3600].to_i, 0].max
            samples = samples.max_by(allowed) { |sample| sample["duration_ms"] }
          end
          [samples, hints.select { |h| h["endpoint"] }]
        end
      end

      # Keeps the section within MAX_SECTION_BYTES: the smallest samples go first, then the weakest
      # hints, then the oldest breakdown rows. Never an error; what is cut is simply not sent.
      def fit(section)
        size = -> { JSON.generate(section).bytesize }
        {"samples" => "duration_ms", "n_plus_one" => "total_ms"}.each do |field, order|
          section[field] = section[field].sort_by { |item| -item[order] }
          section[field].pop while size.call > MAX_SECTION_BYTES && !section[field].empty?
        end
        %w[endpoints jobs].each do |field|
          section[field].shift while size.call > MAX_SECTION_BYTES && !section[field].empty?
        end
        section
      end
    end
  end
end
