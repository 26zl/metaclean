# frozen_string_literal: true

module Metaclean
  module Containers
    module Webp
      KEEP = ['VP8 ', 'VP8L', 'VP8X', 'ALPH', 'ANIM', 'ANMF', 'ICCP', 'EXIF'].freeze
      FRAME_KEEP = ['ALPH', 'VP8 ', 'VP8L'].freeze
      XMP_FLAG = 0x04
      MAX_BYTES = 512 * 1024 * 1024

      module_function

      def rewrite(path, dest)
        raise Error, 'WebP is too large to check' if File.size(path) > MAX_BYTES

        data = File.binread(path)
        riff_end = data.byteslice(4, 4).unpack1('V') + 8
        raise Error, 'WebP RIFF size exceeds the file' if riff_end > data.bytesize
        raise Error, 'WebP RIFF size is too small' if riff_end < 12

        kept, dropped = filter_webp_chunks(data.byteslice(12, riff_end - 12), KEEP)
        changed = !dropped.empty? || riff_end < data.bytesize
        return changed unless changed

        kept = kept.map { |fourcc, payload| [fourcc, clear_webp_xmp_flag(fourcc, payload)] } if dropped.include?('XMP ')
        body = 'WEBP'.b + kept.map { |fourcc, payload| webp_chunk(fourcc, payload) }.join
        File.binwrite(dest, 'RIFF'.b + [body.bytesize].pack('V') + body)
        changed
      end

      # Returns the kept [fourcc, payload] pairs and the dropped fourccs.
      def filter_webp_chunks(bytes, keep)
        kept = []
        dropped = []
        pos = 0
        while pos < bytes.bytesize
          raise Error, 'truncated WebP chunk' if pos + 8 > bytes.bytesize

          fourcc = bytes.byteslice(pos, 4)
          size = bytes.byteslice(pos + 4, 4).unpack1('V')
          raise Error, 'truncated WebP chunk' if pos + 8 + size > bytes.bytesize

          payload = bytes.byteslice(pos + 8, size)
          pos += 8 + size + (size % 2)
          if !keep.include?(fourcc)
            dropped << fourcc
          elsif fourcc == 'ANMF'
            inner, inner_dropped = filter_webp_chunks(payload.byteslice(16..).to_s, FRAME_KEEP)
            dropped.concat(inner_dropped)
            kept << [fourcc, payload.byteslice(0, 16) + inner.map { |name, chunk| webp_chunk(name, chunk) }.join]
          else
            kept << [fourcc, payload]
          end
        end
        [kept, dropped]
      end

      def clear_webp_xmp_flag(fourcc, payload)
        return payload unless fourcc == 'VP8X' && payload.bytesize.positive?

        (payload.getbyte(0) & ~XMP_FLAG).chr + payload.byteslice(1..)
      end

      def webp_chunk(fourcc, payload)
        fourcc.b + [payload.bytesize].pack('V') + payload.b + (payload.bytesize.odd? ? "\0" : '')
      end
    end
  end
end
