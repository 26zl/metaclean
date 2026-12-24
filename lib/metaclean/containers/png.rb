# frozen_string_literal: true

module Metaclean
  module Containers
    module Png
      KEEP = %w[
        IHDR PLTE IDAT IEND tRNS gAMA cHRM sRGB iCCP sBIT bKGD hIST pHYs sPLT eXIf
        cICP mDCV cLLI acTL fcTL fdAT oFFs sTER
      ].freeze

      module_function

      def rewrite(path, dest)
        changed = false
        File.open(path, 'rb') do |input|
          File.open(dest, 'wb', 0o600) do |out|
            out.write(Containers.read_exact(input, 8, 'PNG signature'))
            loop do
              header = input.read(8)
              raise Error, 'PNG has no IEND chunk' if header.nil? || header.bytesize < 8

              length, type = header.unpack('Na4')
              raise Error, 'PNG chunk type is invalid' unless type.match?(/\A[A-Za-z]{4}\z/n)

              if KEEP.include?(type)
                out.write(header)
                Containers.copy_exact(input, out, length + 4, "PNG #{type} chunk")
              elsif type.getbyte(0).between?(65, 90)
                raise Error, "PNG has an unknown critical chunk (#{type}) that cannot be checked"
              else
                Containers.skip_exact(input, length + 4, "PNG #{type} chunk")
                changed = true
              end
              next unless type == 'IEND'

              changed ||= !input.read(1).nil?
              break
            end
          end
        end
        changed
      end
    end
  end
end
