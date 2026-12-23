# frozen_string_literal: true

require_relative 'test_helper'

class ContainersTest < Minitest::Test
  C = Metaclean::Containers

  def png(*extra_before_idat, after_iend: '')
    ihdr = PngChunks.chunk('IHDR', [1, 1, 8, 2, 0, 0, 0].pack('NNCCCCC'))
    idat = PngChunks.chunk('IDAT', Zlib::Deflate.deflate("\0\0\0\0"))
    PngChunks::SIGNATURE + ihdr + extra_before_idat.join + idat + PngChunks.chunk('IEND', '') + after_iend.b
  end

  def scrub(name, bytes)
    Dir.mktmpdir do |dir|
      path = File.join(dir, name)
      File.binwrite(path, bytes)
      result = Metaclean::Ffmpeg.stub(:ensure_no_attached_pictures!, nil) { C.scrub!(path) }
      yield result, File.binread(path)
    end
  end

  def test_png_drops_unknown_and_text_chunks_and_trailing_data
    bytes = png(PngChunks.chunk('prVt', 'SECRET'), PngChunks.chunk('tEXt', "Author\0SECRET"),
                PngChunks.chunk('pHYs', [1, 1, 1].pack('NNC')), after_iend: 'SECRET-TRAILER')
    scrub('a.png', bytes) do |result, out|
      assert_equal :scrubbed, result
      refute_includes out, 'SECRET'
      assert_equal %w[IHDR pHYs IDAT IEND], PngChunks.read_types(out)
    end
  end

  def test_png_with_only_rendering_chunks_is_left_byte_identical
    bytes = png(PngChunks.chunk('gAMA', [45_455].pack('N')), PngChunks.chunk('pHYs', [1, 1, 1].pack('NNC')))
    scrub('a.png', bytes) do |result, out|
      assert_equal :unchanged, result
      assert_equal bytes, out
    end
  end

  def test_png_unknown_critical_chunk_and_truncation_fail_closed
    scrub_error('a.png', png(PngChunks.chunk('ZZZZ', 'x')))
    scrub_error('a.png', png[0, 40])
  end

  def test_format_is_detected_from_content_not_from_the_extension
    scrub('photo.jpg', png(PngChunks.chunk('prVt', 'SECRET'))) do |result, out|
      assert_equal :scrubbed, result
      refute_includes out, 'SECRET'
    end
  end

  def test_other_formats_are_reported_unsupported
    scrub('a.bin', 'plain text') { |result, _| assert_equal :unsupported, result }
  end

  def gif(*extensions, trailing: '')
    header = 'GIF89a'.b + [1, 1, 0x80, 0, 0].pack('vvCCC') + "\0\0\0\xFF\xFF\xFF".b
    image = "\x2C".b + [0, 0, 1, 1, 0].pack('vvvvC') + "\x02\x02\x44\x01\x00".b
    header + extensions.join + image + "\x3B".b + trailing.b
  end

  def gif_extension(label, *blocks)
    ["\x21", label.chr, *blocks.map { |b| b.bytesize.chr + b.b }, "\0"].join.b
  end

  def test_gif_drops_comments_unknown_applications_and_trailing_data
    bytes = gif(gif_extension(0xFE, 'SECRET-COMMENT'), gif_extension(0xFF, 'XMP DataXMP', 'SECRET-XMP'),
                gif_extension(0xFF, 'SECRETAPP01', "\x01\x00\x00".b),
                gif_extension(0xFF, 'NETSCAPE2.0', "\x01\x00\x00".b), gif_extension(0xF9, "\x00\x0A\x00\x00".b),
                trailing: 'SECRET-TRAILER')
    scrub('a.gif', bytes) do |result, out|
      assert_equal :scrubbed, result
      refute_includes out, 'SECRET'
      assert_includes out, 'NETSCAPE2.0'
      assert out.end_with?("\x3B".b)
    end
  end

  def test_gif_without_trailer_fails_closed
    scrub_error('a.gif', gif[0..-2])
  end

  def webp_chunk(fourcc, payload)
    C::Webp.webp_chunk(fourcc, payload.b)
  end

  def webp(*chunks)
    body = 'WEBP'.b + chunks.join
    'RIFF'.b + [body.bytesize].pack('V') + body
  end

  def test_webp_drops_xmp_exif_unknown_chunks_and_clears_the_xmp_flag
    bytes = webp(webp_chunk('VP8X', "\x0C\0\0\0\0\0\0\0\0\0".b), webp_chunk('VP8L', "\x2F\0\0\0\0".b),
                 webp_chunk('XMP ', 'SECRET-XMP'), webp_chunk('SECR', 'SECRET'), webp_chunk('EXIF', 'Exif'))
    scrub('a.webp', bytes) do |result, out|
      assert_equal :scrubbed, result
      refute_includes out, 'SECRET'
      assert_equal %w[VP8X VP8L EXIF], webp_types(out)
      assert_equal 0x08, out.getbyte(20)
      assert_equal out.bytesize - 8, out.byteslice(4, 4).unpack1('V')
    end
  end

  def test_webp_animation_frames_are_filtered
    frame = ("\0" * 16).b + webp_chunk('VP8L', "\x2F\0\0\0\0".b) + webp_chunk('SECR', 'SECRET')
    scrub('a.webp', webp(webp_chunk('VP8X', "\x02\0\0\0\0\0\0\0\0\0".b), webp_chunk('ANMF', frame))) do |result, out|
      assert_equal :scrubbed, result
      refute_includes out, 'SECRET'
    end
  end

  def test_webp_with_an_impossible_riff_size_fails_closed
    ["\0\0\0\0", "\x02\0\0\0", "\xFF\0\0\0"].each { |size| scrub_error('a.webp', "RIFF#{size}WEBPVP8L".b) }
  end

  def bmff_box(type, payload, usertype: '')
    [8 + usertype.bytesize + payload.bytesize].pack('N') + type.b + usertype.b + payload.b
  end

  def test_iso_boxes_unknown_to_the_player_are_overwritten_in_place
    ftyp = bmff_box('ftyp', "qt  \0\0\0\0qt  ")
    mdat = bmff_box('mdat', 'video')
    boxes = ftyp + mdat + bmff_box('free', 'SECRET-FREE') + bmff_box('uuid', 'SECRET-UUID', usertype: '1' * 16) +
            bmff_box('XMP_', 'SECRET-XMP') + bmff_box('skip', "\0" * 4)
    scrub('a.mov', boxes) do |result, out|
      assert_equal :scrubbed, result
      assert_equal boxes.bytesize, out.bytesize
      refute_includes out, 'SECRET'
      assert out.start_with?(ftyp + mdat)
      assert_equal %w[free free free skip], out.byteslice((ftyp + mdat).bytesize..).scan(/free|skip/)
    end
  end

  def test_iso_file_with_only_known_boxes_is_unchanged_and_garbage_fails_closed
    boxes = bmff_box('ftyp', "isom\0\0\0\0isom") + bmff_box('moov', 'm') + bmff_box('mdat', 'd')
    scrub('a.mp4', boxes) { |result, out| assert_equal [:unchanged, boxes], [result, out] }
    scrub_error('a.mp4', "#{boxes}\xFF\xFF\xFF\xFFgarbage")
  end

  private

  def webp_types(bytes)
    types = []
    pos = 12
    while pos + 8 <= bytes.bytesize
      fourcc, size = bytes.byteslice(pos, 8).unpack('a4V')
      types << fourcc
      pos += 8 + size + (size % 2)
    end
    types
  end

  def scrub_error(name, bytes)
    Dir.mktmpdir do |dir|
      path = File.join(dir, name)
      File.binwrite(path, bytes)
      Metaclean::Ffmpeg.stub(:ensure_no_attached_pictures!, nil) do
        assert_raises(Metaclean::Error) { C.scrub!(path) }
      end
      assert_equal bytes.b, File.binread(path), 'a failed scrub must not change the file'
    end
  end
end
