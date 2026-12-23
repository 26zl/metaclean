# frozen_string_literal: true

module Metaclean
  module Containers
    module Gif
      KEEP_APPLICATIONS = %w[NETSCAPE2.0 ANIMEXTS1.0 ICCRGBG1012].freeze
      GRAPHIC_CONTROL = 0xF9
      PLAIN_TEXT = 0x01
      APPLICATION = 0xFF

      module_function

      def rewrite(path, dest)
        changed = false
        File.open(path, 'rb') do |input|
          File.open(dest, 'wb', 0o600) do |out|
            out.write(Containers.read_exact(input, 6, 'GIF header'))
            screen = Containers.read_exact(input, 7, 'GIF screen descriptor')
            out.write(screen)
            copy_color_table(input, out, screen.getbyte(4))
            loop do
              introducer = input.getbyte
              raise Error, 'GIF has no trailer' if introducer.nil?

              case introducer
              when 0x3B
                out.write(introducer.chr)
                changed ||= !input.read(1).nil?
                break
              when 0x2C then copy_gif_image(input, out)
              when 0x21 then changed = true if copy_gif_extension(input, out) == :dropped
              else raise Error, 'GIF has an unknown block'
              end
            end
          end
        end
        changed
      end

      def copy_color_table(input, out, flags)
        return unless flags.anybits?(0x80)

        Containers.copy_exact(input, out, 3 * (2**((flags & 7) + 1)), 'GIF color table')
      end

      def copy_gif_image(input, out)
        out.write("\x2C")
        descriptor = Containers.read_exact(input, 9, 'GIF image descriptor')
        out.write(descriptor)
        copy_color_table(input, out, descriptor.getbyte(8))
        out.write(Containers.read_exact(input, 1, 'GIF image data'))
        copy_sub_blocks(input, out)
      end

      def copy_sub_blocks(input, out)
        loop do
          size = Containers.read_exact(input, 1, 'GIF sub-block').getbyte(0)
          out.write(size.chr)
          break if size.zero?

          Containers.copy_exact(input, out, size, 'GIF sub-block')
        end
      end

      # Returns true when the extension was dropped.
      def copy_gif_extension(input, out)
        label = Containers.read_exact(input, 1, 'GIF extension').getbyte(0)
        blocks = read_sub_blocks(input)
        keep = case label
               when GRAPHIC_CONTROL, PLAIN_TEXT then true
               when APPLICATION then KEEP_APPLICATIONS.include?(blocks.first.to_s.b)
               else false
               end
        return :dropped unless keep

        out.write(['!', label.chr, *blocks.map { |block| block.bytesize.chr + block }, "\0"].join.b)
        :kept
      end

      def read_sub_blocks(input)
        blocks = []
        loop do
          size = Containers.read_exact(input, 1, 'GIF sub-block').getbyte(0)
          return blocks if size.zero?

          blocks << Containers.read_exact(input, size, 'GIF sub-block')
        end
      end
    end
  end
end
