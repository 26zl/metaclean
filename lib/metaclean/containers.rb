# frozen_string_literal: true

require 'metaclean/containers/png'
require 'metaclean/containers/gif'
require 'metaclean/containers/webp'
require 'metaclean/containers/isobmff'

module Metaclean
  # ExifTool deletes the metadata it knows about but copies unknown PNG chunks, unknown GIF
  # application extensions, unknown WebP chunks and unknown top-level ISO-BMFF boxes through
  # untouched, and its own re-read cannot see them. These filters keep only the blocks that
  # describe how to render or play the file; everything else is dropped or, for ISO-BMFF,
  # overwritten in place so that the absolute chunk offsets in `moov` stay valid.
  module Containers
    PNG_SIGNATURE = "\x89PNG\r\n\x1a\n".b
    REWRITERS = { png: Png, gif: Gif, webp: Webp }.freeze

    module_function

    def kind(path)
      head = File.open(path, 'rb') { |f| f.read(12) }.to_s.b
      return :png if head.start_with?(PNG_SIGNATURE)
      return :gif if head.start_with?('GIF87a', 'GIF89a')
      return :webp if head.start_with?('RIFF') && head.byteslice(8, 4) == 'WEBP'
      return :bmff if head.bytesize >= 12 && head.byteslice(4, 4) == 'ftyp'

      nil
    rescue SystemCallError
      nil
    end

    # Returns :unsupported for other formats, :unchanged or :scrubbed otherwise.
    def scrub!(path)
      format = kind(path)
      return :unsupported unless format

      source = FileOps.regular_stat!(path)
      if format == :bmff
        changed = Isobmff.scrub(path)
        Ffmpeg.ensure_no_attached_pictures!(path) unless Isobmff.still_image?(path)
      else
        changed = rewrite!(path, source, REWRITERS.fetch(format))
      end
      changed ? :scrubbed : :unchanged
    end

    def rewrite!(path, source, rewriter)
      changed = false
      FileOps.with_private_workspace(path, 'containers') do |workspace|
        out = File.join(workspace, 'output')
        changed = rewriter.rewrite(path, out)
        next unless changed

        FileOps.validate_output!(out)
        FileOps.ensure_same_file!(path, source)
        FileOps.restore_metadata(out, source)
        File.rename(out, path)
      end
      changed
    end

    def read_exact(io, count, what)
      data = io.read(count)
      raise Error, "truncated #{what}" if count.positive? && (data.nil? || data.bytesize < count)

      data.to_s
    end

    def copy_exact(input, out, count, what)
      copied = IO.copy_stream(input, out, count)
      raise Error, "truncated #{what}" unless copied == count
    end

    def skip_exact(input, count, what)
      target = input.pos + count
      raise Error, "truncated #{what}" if target > input.size

      input.seek(target)
    end
  end
end
