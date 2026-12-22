# frozen_string_literal: true

require 'tempfile'
require 'open3'
require 'hexapdf'
require_relative 'runtime'

module Documark
  # Renders HTML pages as PDF documents.
  module RenderPdf
    module_function

    extend Documark::Runtime

    # Default WeasyPrint CSS for TOC page numbers. Injected unless the layout
    # sets toc.style: css (meaning the layout stylesheet handles it itself).
    DEFAULT_TOC_PRINT_CSS = <<~CSS
      ul#markdown-toc a::after {
        content: leader(dotted) " " target-counter(attr(href url), page);
      }
    CSS

    # Default WeasyPrint CSS for index page numbers. Injected unless the layout
    # sets index.style: css.
    DEFAULT_INDEX_PRINT_CSS = <<~CSS
      nav#index dd a::after {
        content: target-counter(attr(href url), page);
      }
    CSS

    # Build a <style> block containing any default print CSS not already
    # handled by the layout. A layout opts out of injection for a feature
    # by setting that feature's style key to 'css'.
    def _pdf_feature_styles(layout)
      toc_opts   = layout.is_a?(Hash) ? (layout['toc']   || {}) : {}
      index_opts = layout.is_a?(Hash) ? (layout['index'] || {}) : {}

      css = +""
      css << DEFAULT_TOC_PRINT_CSS   unless toc_opts['style'] == 'css'
      css << DEFAULT_INDEX_PRINT_CSS unless index_opts['style'] == 'css'

      css.empty? ? "" : "\n<style>@media print {\n#{css}}</style>"
    end

    # Build an {anchor_id => page_number} map by walking the rendered PDF's
    # named destinations. Page numbers are 1-based.
    def _read_anchor_pages(pdf_path)
      result = {}
      doc    = HexaPDF::Document.open(pdf_path)
      pages  = doc.pages.to_a
      doc.destinations.each do |name, dest|
        page_index = pages.index(dest.page)
        result[name.to_s] = page_index + 1 if page_index
      end
      result
    rescue StandardError => e
      warn "documark: could not read PDF for index dedupe: #{e.message}"
      {}
    end

    # Drop index links whose target page matches the previous kept link's
    # target page within the same term. Returns the rewritten HTML page
    # string, or the input unchanged if no anchors could be read or no
    # <nav id="index"> is present.
    def dedupe_index_pages(page, pdf_path)
      return page unless page.include?('<nav id="index"')

      anchor_pages = _read_anchor_pages(pdf_path)
      return page if anchor_pages.empty?

      page.gsub(%r{<dd\b[^>]*>(.*?)</dd>}m) do |dd|
        body  = Regexp.last_match(1)
        last  = nil
        kept  = body.scan(%r{<a\s+href="#(ix-[^"]+)"[^>]*>\s*</a>}).filter_map do |(id)|
          pg = anchor_pages[id]
          next nil if pg.nil? || pg == last

          last = pg
          %(<a href="##{id}"></a>)
        end
        kept.empty? ? dd : dd.sub(body, kept.join(", "))
      end
    end

    # Check for weasyprint availability. Raises StandardError with
    # an install-friendly message if not found; otherwise returns silently.
    def _require_weasyprint!
      system('weasyprint --version', out: File::NULL, err: File::NULL)
      # rubocop:disable-next Style/SpecialGlobalVars
      return if $?.success?

      raise StandardError,
            "documark: 'weasyprint' executable not found on PATH.\n" \
            "PDF output requires WeasyPrint. Install it via your system " \
            "package manager or `pip install weasyprint`, then re-run."
    end

    # Run WeasyPrint against the composed HTML, writing the PDF to output_path.
    # Appends any default print CSS not already handled by the layout.
    def render_pdf_with_weasy(page, output_path, layout = nil, base_url = nil)
      ordie do
        _require_weasyprint!

        Tempfile.create(['documark-', '.html']) do |tmp|
          tmp.write(page + _pdf_feature_styles(layout))
          tmp.flush

          args = ['weasyprint']
          args += ['--base-url', base_url] if base_url && !base_url.to_s.empty?
          args += [tmp.path, output_path]

          _stdout, stderr, status = Open3.capture3(*args)
          unless status.success?
            raise StandardError, "PDF render failed (exit #{status.exitstatus})\n" \
                                 "Command: #{args.join(' ')}\n" \
                                 "Stderr: #{stderr.strip}"
          end
        end
      end
    end

    # Public entry point. Render a PDF from the composed HTML page. When the
    # document emitted an @(index) and the layout opts into
    # index.limit_entry_per_page, runs a second pass that drops same-page
    # repeats and re-renders.
    def render_pdf(page, output_path, layout = nil, base_url = nil)
      render_pdf_with_weasy(page, output_path, layout, base_url)

      index_opts = layout.is_a?(Hash) ? (layout['index'] || {}) : {}
      return unless layout.is_a?(Hash) && layout['index_emitted']
      return unless index_opts['limit_entry_per_page']

      deduped = dedupe_index_pages(page, output_path)
      return if deduped.nil? || deduped == page

      render_pdf_with_weasy(deduped, output_path, layout, base_url)
    end
  end
end
