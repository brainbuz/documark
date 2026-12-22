# frozen_string_literal: true

require_relative 'conditionals'

module Documark
  # Processes Documark tags and directives for rendering.
  module TagProcessor
    # ── Block/semantic/directive tag patterns ──────────────────────────────────
    # Matches a @{ ... } line that is the entire (stripped) line
    BLOCK_TAG_RE      = /\A@\{([^}]*)\}\z/
    # Matches a @[element attrs] line that is the entire (stripped) line
    SEMANTIC_TAG_RE   = /\A@\[([a-zA-Z][a-zA-Z0-9_-]*)([^\]]*)\]\z/
    # Matches a @[/element] closing line
    SEMANTIC_CLOSE_RE = %r{\A@\[/([a-zA-Z][a-zA-Z0-9_-]*)\]\z}
    # Unified @() directive matcher. Captures:
    #   m[1] — directive name (first word inside parens)
    #   m[2] — raw args string (may be empty); stripped of leading/trailing
    #          whitespace and the trailing 'begin' token if present
    #   m[3] — 'begin' if this is a block opener, nil otherwise
    DIRECTIVE_RE   = /\A@\(\s*([a-z][a-z0-9-]*)(?:\s+(.*?))?\s*(begin)?\s*\)\z/
    # Closer for a block directive: @( end )
    BLOCK_CLOSE_RE = /\A@\(\s*end\s*\)\z/

    # ── Index patterns ─────────────────────────────────────────────────────────
    # Matches the full @(# term) index directive. m[1]=term phrase.
    # Always emits an empty anchor; never wraps. Run BEFORE
    # INDEX_SHORTHAND_RE so the @# opener of a full form isn't consumed
    # by the shorthand regex.
    INDEX_FULL_RE      = /@\(#\s*(.+?)\s*\)/
    # Matches the @# shorthand: @# word. The "word" is one or more
    # Unicode letter characters (\p{L}) — accented Latin and non-Latin
    # scripts are all treated as letters. Anything that is NOT a letter
    # (digits, punctuation, emoji, symbols, whitespace) terminates the
    # word. Authors who need digits, punctuation, or symbols inside an
    # index term must use the full form @(# term).
    INDEX_SHORTHAND_RE = /@#\s*(\p{L}+)/

    # ── Placeholder, escaping, defaults ────────────────────────────────────────
    # Matches placeholder comments emitted by preprocess. The captured group
    # is a decimal integer key into opts['_registry'], which maps IDs to the
    # HTML strings to be restored by postprocess.
    PLACEHOLDER_RE    = /<!--DMTAG:(\d+):DMTAG-->/
    # Sentinel used internally to protect \@ escape sequences during inline processing
    ESCAPE_SENTINEL   = "\x00DMAT\x00"

    DEFAULT_TOC_DEPTH = 3

    # ── Public API ─────────────────────────────────────────────────────────────

    module_function

    # Phase 1: replace @{} and @[] directives with numeric-ID placeholder
    # comments. Returns the transformed body string. Markdown content is left
    # untouched so Kramdown processes it normally.
    #
    # opts may contain:
    #   "toc"        => { "depth" => Integer (default 3), "title" => String|nil }
    #   "input_path" => String  — absolute path to the source document; used to
    #                             resolve relative @( include ) paths.
    #
    # After the call, opts['_registry'] holds the ID→HTML map consumed by
    # postprocess, and opts['toc_emitted'] / opts['index_emitted'] are set.
    def preprocess(body, opts = {})
      opts ||= {}
      opts['_registry'] ||= {}
      pp = Preprocessor.new(body, opts)
      result = pp.run
      # Surface emission flags to the caller via the shared opts hash so
      # downstream renderers (e.g. PDF post-processing) can react to the
      # presence of @(toc) / @(index) without re-parsing the body.
      if opts.is_a?(Hash)
        opts['toc_emitted']   = pp.instance_variable_get(:@toc_emitted)
        opts['index_emitted'] = pp.instance_variable_get(:@index_emitted)
      end
      result
    end

    # Phase 2: substitute numeric-ID placeholders with stored HTML. Pass the
    # same opts hash that was given to preprocess so the registry is shared.
    def postprocess(html, opts = {})
      registry = (opts || {})['_registry'] || {}
      html.gsub(PLACEHOLDER_RE) { registry[Regexp.last_match(1).to_i] || '' }
    end

    # Convenience method: preprocess + postprocess without Kramdown in between.
    # Used directly by unit tests; real rendering goes through render_html.rb.
    def process(body, opts = {})
      postprocess(preprocess(body, opts), opts)
    end

    # Store an HTML fragment in the registry and return a placeholder comment
    # containing only its integer ID. Always succeeds — no content restrictions.
    def make_placeholder(html, registry)
      id = registry.size + 1
      registry[id] = html
      "<!--DMTAG:#{id}:DMTAG-->"
    end

    # Parse @{} / @[] attribute string into an HTML attribute string.
    # Supports: .classname  #id  data-key="value"  data-key=value
    def build_attrs(str)
      return "" if str.nil? || str.strip.empty?

      classes    = []
      id         = nil
      data_attrs = {}

      str.scan(/\.([a-zA-Z][a-zA-Z0-9_-]*)/) { |m| classes << m[0] }
      str.scan(/#([a-zA-Z][a-zA-Z0-9_-]*)/)  { |m| id = m[0] }

      # Quoted data attributes first
      str.scan(/(data-[a-zA-Z][a-zA-Z0-9_-]*)="([^"]*)"/) { |k, v| data_attrs[k] = v }
      # Unquoted data attributes (||= so quoted value takes precedence)
      str.scan(/(data-[a-zA-Z][a-zA-Z0-9_-]*)=(\S+)/) do |k, v|
        data_attrs[k] ||= v.delete('"')
      end

      parts = []
      parts << %( class="#{classes.join(' ')}") unless classes.empty?
      parts << %( id="#{id}") if id
      data_attrs.each { |k, v| parts << %( #{k}="#{v}") }
      parts.join
    end

    # ── DirectiveMixin ─────────────────────────────────────────────────────────
    # Methods for built-in directives that need direct access to preprocessor
    # state. Inline @(# term) / @# index registration also lives here since it
    # runs from within _inline, not the directive dispatcher.
    module DirectiveMixin
      # Expand @(toc) into:
      #   <nav id="toc">                       (placeholder, opaque to Kramdown)
      #     <h2 class="toc-title">{title}</h2> (placeholder, only if title set)
      #     * TOC                              (Kramdown TOC marker; emits <ul id="markdown-toc">)
      #     {:toc}
      #   </nav>                               (placeholder)
      #
      # The depth (h1..hN) is controlled by the layout's toc.depth setting.
      # We honor it by injecting Kramdown's document option once at the top
      # of the output. Only one @(toc) per document is permitted; a second
      # occurrence is a hard error.
      def _emit_toc
        raise StandardError, "Multiple @(toc) directives are not supported" if @toc_emitted

        toc_opts = @opts.is_a?(Hash) ? (@opts['toc'] || {}) : {}
        depth    = (toc_opts['depth'] || DEFAULT_TOC_DEPTH).to_i
        title    = toc_opts['title']

        # Kramdown reads toc_levels as a document-level option. Inject it at
        # the very top of the output so it applies before the {:toc} marker.
        @out.unshift(%({::options toc_levels="1..#{depth}" /}), "")

        @out << _placeholder(%(<nav id="toc">))
        @out << _placeholder(%(<h2 class="toc-title">#{title}</h2>)) if title && !title.to_s.strip.empty?
        @out << ""
        @out << "* TOC"
        @out << "{:toc}"
        @out << ""
        @out << _placeholder("</nav>")

        @toc_emitted = true
      end

      # Expand @(index) into a sorted list of registered index entries.
      # Output structure:
      #   <nav id="index" class="...">
      #     <h2 class="index-title ...">{title}</h2>   (only if title set)
      #     <dl class="...">
      #       <dt class="...">{term}</dt>
      #       <dd class="..."><a href="#ix-...">1</a>, <a href="#ix-...">2</a></dd>
      #       ... (sorted alphabetically, case-insensitive, by term)
      #     </dl>
      #   </nav>
      #
      # If no entries are registered, emit nothing (silent skip).
      # Only one @(index) per document; a second occurrence is a hard error.
      # Class augmentation is configured via layout's index.classes.{nav,
      # title, dl, dt, dd} keys; user-supplied classes are appended to the
      # built-in ones.
      # Keep the index container and its class configuration together.
      # rubocop:disable-next Metrics/AbcSize
      def _emit_index
        raise StandardError, "Multiple @(index) directives are not supported" if @index_emitted

        @index_emitted = true
        return if @index_entries.empty?

        idx_opts = @opts.is_a?(Hash) ? (@opts['index'] || {}) : {}
        title    = idx_opts['title']
        classes  = idx_opts['classes'] || {}

        nav_class   = _join_classes(nil,           classes['nav'])
        title_class = _join_classes('index-title', classes['title'])
        dl_class    = _join_classes(nil,           classes['dl'])
        dt_class    = _join_classes(nil,           classes['dt'])
        dd_class    = _join_classes(nil,           classes['dd'])

        @out << _placeholder(%(<nav id="index"#{_class_attr(nav_class)}>))
        @out << _placeholder(%(<h2#{_class_attr(title_class)}>#{title}</h2>)) if title && !title.to_s.strip.empty?
        @out << _placeholder(%(<dl#{_class_attr(dl_class)}>))

        _emit_index_entries(dt_class, dd_class)

        @out << _placeholder("</dl>")
        @out << _placeholder("</nav>")
      end

      # Group identical terms, sort case-insensitively, and preserve entry order.
      def _emit_index_entries(dt_class, dd_class)
        grouped = @index_entries.group_by { |e| e['term'] }
                                .sort_by   { |term, _| term.downcase }

        grouped.each_with_index do |(term, entries), _|
          @out << _placeholder(%(<dt#{_class_attr(dt_class)}>#{term}</dt>))
          links = entries.map do |entry|
            %(<a href="##{entry['id']}"></a>)
          end.join(", ")
          @out << _placeholder(%(<dd#{_class_attr(dd_class)}>#{links}</dd>))
        end
      end

      # Register an index entry and return the anchor placeholder HTML.
      # The anchor wraps `wrapped_text` if non-nil; otherwise the anchor
      # is empty. ID format: ix-<slug>-<global-counter>. Counter increments
      # on every entry so duplicate terms get unique IDs.
      def _emit_index_entry(term, wrapped_text = nil)
        @index_counter += 1
        slug = _index_slug(term)
        # When the term has no alphanumeric characters at all (e.g. "!!!"),
        # the slug is empty. Drop the slug segment from the ID so we don't
        # produce "ix--N" (the doubled hyphen would be rejected by the
        # placeholder validator since '--' is illegal inside HTML comments).
        id = slug.empty? ? "ix-#{@index_counter}" : "ix-#{slug}-#{@index_counter}"
        @index_entries << { 'term' => term, 'id' => id }
        _placeholder(%(<a id="#{id}">#{wrapped_text}</a>))
      end

      # Build a slug from an index term: lowercase, runs of non-alphanumeric
      # collapsed to single hyphens, trim leading/trailing hyphens.
      def _index_slug(term)
        term.downcase.gsub(/[^a-z0-9]+/, '-').gsub(/\A-+|-+\z/, '')
      end

      # Join a built-in class name with a user-supplied class string.
      # Either may be nil/empty; result is nil if both are blank.
      def _join_classes(default, user)
        parts = []
        parts << default if default && !default.empty?
        parts << user.to_s.strip unless user.nil? || user.to_s.strip.empty?
        parts.empty? ? nil : parts.join(" ")
      end

      # Render a class="..." attribute when class is non-nil; otherwise "".
      def _class_attr(class_value)
        class_value ? %( class="#{class_value}") : ""
      end
    end

    # ── Preprocessor ───────────────────────────────────────────────────────────
    # Internal: walks the body line-by-line, replacing @{} and @[] directives
    # with self-describing HTML comment placeholders.
    #
    # Method-naming convention: methods prefixed with _ are internal helpers
    # not intended for external use. They aren't marked private because
    # nothing about calling them from outside would corrupt state, and the
    # _ prefix is sufficient signal to readers.
    # The document walk and its shared state belong together.
    # rubocop:disable-next Metrics/ClassLength
    class Preprocessor
      include DirectiveMixin

      # Read-only handles exposed to directive handlers via the ctx argument.
      attr_reader :data, :base_path

      def initialize(body, opts = {})
        @lines          = body.lines(chomp: true)
        @out            = []
        @opts           = opts
        @data           = opts['data'] || {}
        @opts['_registry'] ||= {}
        @toc_emitted    = false
        @index_emitted  = false
        @index_entries  = []
        @index_counter  = 0
        input_path = opts["input_path"]
        @base_path = opts['base_path'] || (input_path ? File.dirname(File.expand_path(input_path)) : Dir.pwd)
      end

      # Splice raw markdown text into the line stream at position +pos+ so
      # the run loop processes it as if it had been typed there. Handlers
      # returning mode: :passthrough invoke this via _apply_handler_result.
      def splice_lines(pos, text)
        @lines.insert(pos + 1, *text.lines(chomp: true))
      end

      # Look up handler in Directives, collect content for block forms,
      # invoke, and apply the returned {content:, mode:}. Returns the new
      # line index for the run loop to continue from.
      def _dispatch_directive(name, args, is_block, current_pos)
        handler = Documark::Directives.lookup(name)
        unless handler
          form = is_block ? "@(#{name} ... begin)" : "@(#{name})"
          raise StandardError,
                "documark: unknown directive #{form} — no built-in or " \
                "plugin-registered directive provides this. Check for a missing plugin."
        end

        kind = Documark::Directives.kind_for(name)
        if is_block && kind == :inline
          raise StandardError,
                "documark: directive @(#{name}) is single-line only; @( #{name} begin ) is not supported."
        elsif !is_block && kind == :block
          raise StandardError,
                "documark: directive @(#{name}) is block-only; use @( #{name} begin ) ... @( end )."
        end

        if is_block
          raw_lines, next_pos = _scan_raw_block(current_pos, name)
          result = handler.call(args, raw_lines.join("\n"), self)
          # A block handler that returns :passthrough replaces the ENTIRE block
          # (opener through matching @( end )) with its content, which is then
          # re-walked so nested directives inside it resolve. Splicing (as for
          # the inline form) would leave the original opener/end in the stream.
          if _passthrough?(result)
            content = (result[:content] || result['content']).to_s # rubocop:disable Documark/RequireStringHashKeys -- directive result API uses symbol keys
            @lines[current_pos...next_pos] = content.lines(chomp: true)
            return current_pos
          end
        else
          result = handler.call(args, nil, self)
          next_pos = current_pos + 1
        end

        _apply_handler_result(result, current_pos)
        next_pos
      end

      # True when a handler result requests passthrough splicing.
      def _passthrough?(result)
        result.is_a?(Hash) && (result[:mode] || result['mode']) == :passthrough # rubocop:disable Documark/RequireStringHashKeys -- directive result API uses symbol keys
      end

      # Apply a handler's return value. nil = handler did its own work.
      # Otherwise expect { content:, mode: } and either wrap in a placeholder
      # or splice the content into the line stream.
      def _apply_handler_result(result, current_pos)
        return if result.nil?
        unless result.is_a?(Hash)
          raise StandardError,
                "directive handler must return nil or a Hash with :content and :mode"
        end

        content = result[:content] || result['content'] # rubocop:disable Documark/RequireStringHashKeys -- directive result API uses symbol keys
        mode = result[:mode] || result['mode'] # rubocop:disable Documark/RequireStringHashKeys -- directive result API uses symbol keys
        case mode
        when :placeholder
          @out << _placeholder(content.to_s.strip)
        when :passthrough
          splice_lines(current_pos, content.to_s)
        else
          raise StandardError,
                "directive handler returned unknown mode #{mode.inspect} — expected :placeholder or :passthrough"
        end
      end

      # Scan a block-level construct starting at @lines[start_index] (which
      # is the opener line). Decides section-mode vs single-block by whether
      # the line right after the opener is blank. Emits open and close
      # placeholders around the content lines, calling _inline on each
      # content line so inline forms inside the block still get processed.
      # Returns the new index (one past the matched close, or end-of-input).
      # Both block modes share placeholder and position handling.
      # rubocop:disable-next Metrics/AbcSize
      def _scan_block(start_index:, open_html:, close_html:, close_detector:)
        open_ph  = _placeholder(open_html)
        close_ph = _placeholder(close_html)

        section_mode = @lines[start_index + 1].nil? || @lines[start_index + 1].strip.empty?
        i = start_index + 1

        @out << open_ph
        @out << ""

        if section_mode
          # Skip blank lines between opener and content.
          i += 1 while i < @lines.length && @lines[i].strip.empty?
          while i < @lines.length
            if close_detector.call(@lines[i].strip)
              @out << close_ph
              return i + 1
            end
            @out << _inline(@lines[i])
            i += 1
          end
          # Unterminated blocks still produce a closing placeholder.
        else
          # Single-block mode: consume up to the next blank line.
          while i < @lines.length && !@lines[i].strip.empty?
            @out << _inline(@lines[i])
            i += 1
          end
          @out << ""
        end
        @out << close_ph
        i
      end

      # Collect raw lines from after start_index until the MATCHING @( end ),
      # depth-aware: nested @( x ... begin ) ... @( end ) pairs are counted so
      # only the close that balances this opener terminates the block. Does NOT
      # run _inline — content is passed verbatim to block directive handlers.
      # Returns [lines_array, next_index].
      def _scan_raw_block(start_index, name)
        lines = []
        depth = 0
        i = start_index + 1
        while i < @lines.length
          stripped = @lines[i].strip
          if stripped.match?(BLOCK_CLOSE_RE)
            return [lines, i + 1] if depth.zero?

            depth -= 1
          elsif (m = stripped.match(DIRECTIVE_RE)) && m[3]
            depth += 1
          end
          lines << @lines[i]
          i += 1
        end
        warn "documark: @(#{name} begin) was never closed — treating rest of document as block content"
        [lines, i]
      end

      # Store html in the registry and return a placeholder comment with its ID.
      def _placeholder(html)
        TagProcessor.make_placeholder(html, @opts['_registry'])
      end

      # Process inline tag forms inside a single line:
      #   @{ .cls } word                 inline span wrapping the next word
      #   @{ .cls } phrase @{}           inline span wrapping the phrase
      #   @<el> word                     inline element wrapping the next word
      #   @<el attrs> phrase @</el>      inline element wrapping the phrase
      #   \@... (any of the above)       literal pass-through (backslash consumed)
      def _inline(line)
        return line unless line.include?('@')

        # Protect \@ escape sequences before any tag matching.
        result = line.gsub('\\@', ESCAPE_SENTINEL)

        result = _inline_spans(result) if result.include?('@{')

        result = _inline_elements(result) if result.include?('@<')

        result = _inline_index_entries(result) if result.include?('@#') || result.include?('@(#')

        # Restore escaped @-sigils (backslash consumed, bare @ remains).
        result.gsub(ESCAPE_SENTINEL, '@')
      end

      def _inline_spans(result)
        # @{ .cls } phrase @{}   → span around phrase (explicit close)
        result = _wrap_inline(
          result,
          /@\{([^}]+)\}(.*?)@\{\}/,
          open_html_for: ->(_m, attr_str) { "<span#{TagProcessor.build_attrs(attr_str)}>" },
          close_html: "</span>",
          content_for: ->(m) { m[2].strip }
        )

        # @{ .cls } word         → span around the next word (no close)
        _wrap_inline(
          result,
          /@\{([^}]+)\}\s*(\S+)/,
          open_html_for: ->(_m, attr_str) { "<span#{TagProcessor.build_attrs(attr_str)}>" },
          close_html: "</span>",
          content_for: ->(m) { m[2] }
        )
      end

      def _inline_elements(result)
        # @<el attrs> phrase @</el>  → element around phrase (explicit close)
        result = _wrap_inline(
          result,
          %r{@<([a-zA-Z][a-zA-Z0-9_-]*)([^>]*)>(.*?)@</\1>},
          open_html_for: ->(m, _attr_str) { "<#{m[1]}#{TagProcessor.build_attrs(m[2])}>" },
          close_html_for: ->(m) { "</#{m[1]}>" },
          content_for: ->(m) { m[3].strip }
        )

        # @<el attrs> word           → element around the next word (no close)
        _wrap_inline(
          result,
          /@<([a-zA-Z][a-zA-Z0-9_-]*)([^>]*)>\s*(\S+)/,
          open_html_for: ->(m, _attr_str) { "<#{m[1]}#{TagProcessor.build_attrs(m[2])}>" },
          close_html_for: ->(m) { "</#{m[1]}>" },
          content_for: ->(m) { m[3] }
        )
      end

      def _inline_index_entries(text)
        # Process the full form first so the shorthand cannot consume it.
        text = text.gsub(INDEX_FULL_RE) do
          term = Regexp.last_match(1).strip
          _emit_index_entry(term)
        end

        # Shorthand wraps the word and leaves trailing punctuation outside.
        text.gsub(INDEX_SHORTHAND_RE) do
          word = Regexp.last_match(1)
          _emit_index_entry(word, word)
        end
      end

      # Apply a single inline-form regex sweep, wrapping each match in
      # placeholders for open and close tags. Used by _inline for all four
      # inline forms (@{}-explicit, @{}-word, @<>-explicit, @<>-word).
      #
      # Either close_html (literal) or close_html_for (callable) must be
      # supplied; close_html_for takes precedence when given.
      # rubocop:disable-next Metrics/ParameterLists
      def _wrap_inline(text, regex, open_html_for:, content_for:, close_html: nil, close_html_for: nil)
        text.gsub(regex) do
          m         = Regexp.last_match
          attr_str  = m[1]
          open_ph   = _placeholder(open_html_for.call(m, attr_str))
          close_ph  = _placeholder(close_html_for ? close_html_for.call(m) : close_html)
          "#{open_ph}#{content_for.call(m)}#{close_ph}"
        end
      end

      # Single walk through the document. Block-level constructs (@(), @{},
      # @[]) are detected here; their content lines are passed through the
      # inline processor _inline so @<> and inline @{} spans get handled.
      # The ordered dispatch keeps tag precedence visible in one place.
      # rubocop:disable-next Metrics/AbcSize, Metrics/CyclomaticComplexity
      def run
        i = 0
        while i < @lines.length
          line = @lines[i].strip

          if line.start_with?('\\@')
            # Escaped @-sigil: strip the backslash, pass through as literal text.
            @out << @lines[i].sub('\\@', '@')
            i += 1
          elsif line.match(BLOCK_CLOSE_RE)
            raise StandardError,
                  "documark: unexpected @( end ) — no @( ... begin ) preceded this."
          elsif line.match(Conditionals::ELSE_RE)
            # @( else ) also matches DIRECTIVE_RE as an inline directive named
            # "else"; catch it here first. A well-formed @( else ) is consumed
            # inside a block by _scan_raw_block, so reaching it in run means it
            # is orphaned outside any @( if ... begin ) block.
            raise StandardError,
                  "documark: unexpected @( else ) — no open @( if ... begin )"
          elsif (m = line.match(DIRECTIVE_RE))
            name      = m[1]
            args      = (m[2] || '').strip
            is_block  = !m[3].nil?
            i = _dispatch_directive(name, args, is_block, i)
          elsif (m = line.match(BLOCK_TAG_RE))
            attrs = TagProcessor.build_attrs(m[1])
            i = _scan_block(
              start_index: i,
              open_html: "<div#{attrs}>",
              close_html: "</div>",
              close_detector: ->(stripped) { (cm = stripped.match(BLOCK_TAG_RE)) && cm[1].strip.empty? }
            )
          elsif (m = line.match(SEMANTIC_TAG_RE))
            element = m[1]
            attrs   = TagProcessor.build_attrs(m[2])
            i = _scan_block(
              start_index: i,
              open_html: "<#{element}#{attrs}>",
              close_html: "</#{element}>",
              close_detector: ->(stripped) { (cm = stripped.match(SEMANTIC_CLOSE_RE)) && cm[1] == element }
            )
          else
            @out << _inline(@lines[i])
            i += 1
          end
        end

        @out.join("\n")
      end
    end
  end
end
