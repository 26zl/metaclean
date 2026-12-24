# frozen_string_literal: true

module Metaclean
  module Containers
    module Isobmff
      KEEP = %w[ftyp moov mdat wide meta styp sidx ssix moof mfra mfro pdin].freeze
      PADDING = %w[free skip].freeze
      STILL_IMAGE_BRANDS = %w[heic heix hevc hevx heim heis mif1 msf1 avif avis].freeze
      ZERO_CHUNK = ("\0" * 65_536).b.freeze

      module_function

      # Overwrites unknown top-level boxes (uuid, XMP_, ...) and the payload of free/skip boxes with
      # zeros in place; returns true when anything changed.
      def scrub(path)
        changed = false
        File.open(path, 'r+b') do |file|
          size = file.size
          pos = 0
          while pos < size
            break if size - pos < 8 && zero_tail?(file, pos)

            header = read_at(file, pos, 8)
            box_size, type = header.unpack('Na4')
            header_len = 8
            if box_size == 1
              box_size = read_at(file, pos + 8, 8).unpack1('Q>')
              header_len = 16
            elsif box_size.zero?
              box_size = size - pos
            end
            raise Error, "invalid #{type.inspect} box at offset #{pos}" if box_size < header_len || pos + box_size > size

            changed = true if scrub_box(file, pos, box_size, header_len, type) == :overwritten
            pos += box_size
          end
        end
        changed
      end

      def scrub_box(file, pos, box_size, header_len, type)
        return :kept if KEEP.include?(type)

        if PADDING.include?(type)
          return :kept if zero_range?(file, pos + header_len, pos + box_size)
        else
          file.seek(pos + 4)
          file.write('free')
        end
        zero_range!(file, pos + header_len, pos + box_size)
        :overwritten
      end

      def still_image?(path)
        STILL_IMAGE_BRANDS.include?(File.open(path, 'rb') { |f| f.read(12) }.to_s.byteslice(8, 4))
      end

      def read_at(file, pos, count)
        file.seek(pos)
        Containers.read_exact(file, count, 'ISO box header')
      end

      def zero_tail?(file, pos)
        zero_range?(file, pos, file.size)
      end

      def zero_range?(file, from, to)
        file.seek(from)
        remaining = to - from
        while remaining.positive?
          chunk = file.read([remaining, ZERO_CHUNK.bytesize].min)
          return false if chunk.nil? || chunk != ZERO_CHUNK.byteslice(0, chunk.bytesize)

          remaining -= chunk.bytesize
        end
        true
      end

      def zero_range!(file, from, to)
        file.seek(from)
        remaining = to - from
        while remaining.positive?
          count = [remaining, ZERO_CHUNK.bytesize].min
          file.write(ZERO_CHUNK.byteslice(0, count))
          remaining -= count
        end
      end
    end
  end
end
