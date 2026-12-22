# frozen_string_literal: true

require 'rubygems/package'
require 'zlib'
require 'stringio'
require 'fileutils'
require 'pathname'
require 'tempfile'
require_relative 'runtime'
require_relative 'parser'
require_relative 'include'

module Documark
  # Container packing/unpacking.
  #
  # A Documark "container" is an ordinary document with one extra section
  # appended at the very end:
  #
  #   !! assets
  #   <base64 of a gzipped POSIX tar>
  #   !! end
  #
  # The tar holds the document's supporting files (css, images, includes)
  # so a document plus its assets travels as a single, still-readable file.
  # Text sections stay plain; only the assets are archived.
  #
  # Path handling is deliberately strict: every relative path packed or
  # unpacked must pass valid_asset_path?, and filesystem symlinks may not
  # redirect reads outside the source tree or writes outside the destination.
  module Container
    module_function

    extend Documark::Runtime

    # ── Path validation (security boundary) ──────────────────────────────────

    # A safe asset path is relative, /-separated, with no traversal, no empty
    # segments, no NUL, and no backslashes.
    # rubocop:disable-next Metrics/CyclomaticComplexity
    def valid_asset_path?(path)
      return false unless path.is_a?(String)
      return false if path.empty?
      return false if path.include?("\0")
      return false if path.include?("\\")
      return false if path.start_with?('/')
      return false if path.match?(/\A[A-Za-z]:/)

      # Keep trailing empty segments so "a//b" and "a/" are rejected.
      segments = path.split('/', -1)
      return false if segments.empty?

      segments.all? { |seg| !seg.empty? && seg != '.' && seg != '..' }
    end

    # Return true only for a regular file reached without traversing symlinks
    # below base_dir. This is used both while discovering assets and again at
    # the public encode_assets boundary.
    def safe_source_asset?(base_dir, relpath)
      return false unless valid_asset_path?(relpath)

      current = File.realpath(base_dir)
      segments = relpath.split('/')
      segments.each_with_index do |segment, index|
        current = File.join(current, segment)
        stat = File.lstat(current)
        return false if stat.symlink?

        last = index == segments.length - 1
        return false unless last ? stat.file? : stat.directory?
      end

      true
    rescue SystemCallError
      false
    end

    # ── Encode / decode ───────────────────────────────────────────────────────

    # Pack relpaths (all relative to base_dir) into base64(gzip(tar)).
    def encode_assets(relpaths, base_dir)
      tar_io = StringIO.new
      Gem::Package::TarWriter.new(tar_io) do |tar|
        relpaths.each do |relpath|
          raise StandardError, "documark: invalid asset path: #{relpath.inspect}" unless valid_asset_path?(relpath)
          unless safe_source_asset?(base_dir, relpath)
            raise StandardError, "documark: unsafe asset source (symlink or non-file): #{relpath.inspect}"
          end

          data = File.binread(File.join(base_dir, relpath))
          tar.add_file(relpath, 0o644) { |io| io.write(data) }
        end
      end
      tar_io.rewind

      gz_io = StringIO.new
      gz = Zlib::GzipWriter.new(gz_io)
      gz.write(tar_io.string)
      gz.finish

      # pack('m') is the base64 encoding Base64.encode64 uses internally: 60-char
      # lines with a trailing newline. Using it directly avoids depending on the
      # base64 gem, which is no longer a Ruby default gem.
      [gz_io.string].pack('m')
    end

    # Unpack a (possibly line-wrapped) base64 assets archive into dest_dir.
    # Rejects unsafe archive paths and symlinked destination components. Files
    # are replaced atomically so an existing hard link cannot redirect writes.
    def decode_assets(base64_string, dest_dir)
      raw = base64_string.to_s.gsub(/\s+/, '').unpack1('m')
      tar_bytes = Zlib::GzipReader.new(StringIO.new(raw)).read
      FileUtils.mkdir_p(dest_dir)
      dest_root = File.realpath(dest_dir)

      Gem::Package::TarReader.new(StringIO.new(tar_bytes)) do |tar|
        tar.each do |entry|
          name = entry.full_name
          path = entry.directory? ? name.delete_suffix('/') : name
          raise StandardError, "documark: unsafe path in assets archive: #{name}" unless valid_asset_path?(path)
          next if entry.directory?

          raise StandardError, "documark: non-file entry in assets archive: #{name}" unless entry.file?

          write_extracted_file(dest_root, path, entry.read)
        end
      end
    end

    # Create each parent directory one component at a time, refusing existing
    # symlinks and non-directories. This keeps archive-controlled components
    # inside the canonical extraction root.
    def safe_asset_parent_dir(dest_root, relpath)
      current = dest_root
      relpath.split('/')[0...-1].each do |segment|
        current = File.join(current, segment)
        begin
          Dir.mkdir(current)
        rescue Errno::EEXIST
          # The existing component is checked below.
        end

        stat = File.lstat(current)
        unless stat.directory? && !stat.symlink?
          raise StandardError, "documark: unsafe destination path component: #{current}"
        end
      end
      current
    end

    # Write by creating a temporary file in the checked parent and renaming it
    # into place. Final symlinks are rejected, and rename replaces a hard link
    # rather than following it. Use this for assets and the unpacked document.
    def write_extracted_file(dest_root, relpath, data)
      raise StandardError, "documark: unsafe destination path: #{relpath.inspect}" unless valid_asset_path?(relpath)

      parent = safe_asset_parent_dir(dest_root, relpath)
      dest = File.join(parent, File.basename(relpath))

      begin
        stat = File.lstat(dest)
        raise StandardError, "documark: unsafe destination file: #{dest}" unless stat.file? && !stat.symlink?
      rescue Errno::ENOENT
        # The destination does not exist yet.
      end

      Tempfile.create(['.documark-unpack-', '.tmp'], parent) do |tempfile|
        tempfile.binmode
        tempfile.write(data)
        tempfile.flush
        tempfile.chmod(0o644)
        File.rename(tempfile.path, dest)
      end
    end

    # ── Asset discovery ───────────────────────────────────────────────────────

    URL_RE           = /url\(\s*['"]?([^'")]+)['"]?\s*\)/i
    IMAGE_RE         = /!\[[^\]]*\]\(\s*([^)\s]+)/
    INCLUDE_RE       = /@\(\s*include\s+([^)]*)\)/
    SCHEME_RE        = /\A[a-z][a-z0-9+.-]*:/i

    # Discover every local supporting file referenced by a document (or layout).
    #
    #   sections — hash from Parser.split_documark_sections (body may be nil)
    #   layout   — parsed layout hash or nil
    #   base_dir — directory the document lives in; all paths resolve under it
    #
    # Returns a sorted, unique array of base_dir-relative paths that exist and
    # pass valid_asset_path?. URLs, data:, mailto:, fragment-only and absolute
    # refs are skipped; missing or unsafe files are warned about and skipped.
    def discover_assets(sections, layout, base_dir)
      base_dir = File.expand_path(base_dir)
      found = {}

      body = sections['body']
      if body
        body.scan(INCLUDE_RE) do |(args)|
          m = args.strip.match(Documark::Include::ARG_RE)
          add_ref(m[1] || m[2] || m[3], base_dir, from_dir: base_dir, into: found) if m
        end
        body.scan(IMAGE_RE) { |(ref)| add_ref(ref, base_dir, from_dir: base_dir, into: found) }
      end

      if layout
        Array(layout['stylesheets']).each { |ref| add_ref(ref, base_dir, from_dir: base_dir, into: found) }
        layout['style'].to_s.scan(URL_RE) { |(ref)| add_ref(ref, base_dir, from_dir: base_dir, into: found) }
      end

      discover_css_assets(found, base_dir)
      found.keys.sort
    end

    # Scan one level of CSS references, relative to each stylesheet.
    def discover_css_assets(found, base_dir)
      # Snapshot keys because add_ref may add new entries during the scan.
      # rubocop:disable-next Style/HashEachMethods
      found.keys.each do |rel|
        next unless rel.downcase.end_with?('.css')

        css_abs = File.join(base_dir, rel)
        next unless File.file?(css_abs)

        css_dir = File.dirname(css_abs)
        File.read(css_abs).scan(URL_RE) { |(ref)| add_ref(ref, base_dir, from_dir: css_dir, into: found) }
      end
    end

    # Resolve a single reference relative to from_dir, re-relativize it to
    # base_dir, and record it if it is a safe, existing local file.
    def add_ref(ref, base_dir, from_dir:, into:)
      ref = ref.to_s.strip
      return if ref.empty?
      return if ref.match?(SCHEME_RE)   # http:, https:, data:, mailto:, ...
      return if ref.start_with?('#')    # fragment-only
      return if ref.start_with?('/')    # absolute path

      # Strip any query string / fragment (e.g. font.woff2?v=1#frag).
      ref = ref.sub(/[?#].*\z/, '')
      return if ref.empty?

      abs = File.expand_path(ref, from_dir)
      rel = Pathname.new(abs).relative_path_from(Pathname.new(base_dir)).to_s

      unless valid_asset_path?(rel)
        warn "documark: skipping unsafe asset reference: #{ref}"
        return
      end

      unless File.file?(File.join(base_dir, rel))
        warn "documark: skipping missing asset: #{rel}"
        return
      end

      unless safe_source_asset?(base_dir, rel)
        warn "documark: skipping unsafe asset reference through symlink: #{rel}"
        return
      end

      into[rel] = true
    end

    # ── File-level pack / unpack ──────────────────────────────────────────────

    # Read a document, discover its assets, and write a container to
    # output_path: the original content verbatim followed by an !! assets
    # section. Refuses to double-pack an existing container.
    def pack_file(input_path, output_path)
      content  = File.read(input_path)
      sections = Parser.split_documark_sections(content)

      unless sections['assets'].nil?
        raise StandardError, "documark: #{input_path} is already a container — unpack first"
      end

      layout   = sections['layout'] ? Parser.parse_layout_section(sections['layout']) : nil
      base_dir = File.dirname(File.expand_path(input_path))
      relpaths = discover_assets(sections, layout, base_dir)

      warn "documark: no assets discovered in #{input_path}; writing empty container" if relpaths.empty?

      encoded = encode_assets(relpaths, base_dir)
      body    = content.end_with?("\n") ? content : "#{content}\n"

      File.write(output_path, "#{body}!! assets\n#{encoded}!! end\n")
    end

    # Read a container, write its document (without the assets section) and
    # unpack its asset tree into dest_dir. Refuses a non-container.
    def unpack_file(input_path, dest_dir)
      content  = File.read(input_path)
      sections = Parser.split_documark_sections(content)

      if sections['assets'].nil?
        raise StandardError, "documark: #{input_path} has no !! assets section — not a container"
      end

      FileUtils.mkdir_p(dest_dir)

      # Reconstruct the document: everything up to the `!! assets` line.
      lines       = content.lines
      assets_line = lines.find_index do |line|
        header = Parser.parse_header(line)
        header && header['context'] == 'assets'
      end
      document = lines[0...assets_line].join

      type    = sections['header_directive'] && sections['header_directive']['type']
      ext     = type == 'layout' ? '.dml' : '.dm'
      outname = File.basename(input_path, File.extname(input_path)) + ext
      decode_assets(sections['assets'], dest_dir)
      write_extracted_file(File.realpath(dest_dir), outname, document)
    end
  end
end
