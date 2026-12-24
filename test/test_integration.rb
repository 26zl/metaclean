# frozen_string_literal: true

require_relative 'test_helper'
require 'json'
require 'digest'
require 'open3'

class IntegrationTest < Minitest::Test
  TINY_JPEG = '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAAQABABAREA/8QAFQABAQAAAAAAAAAAAAAAAAAAAAn/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/9oACAEBAAA/AKpgP//Z'
  PNG_XMP = '<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?><x:xmpmeta xmlns:x="adobe:ns:meta/">' \
            '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" ' \
            'xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:creator><rdf:Seq><rdf:li>Jane Doe</rdf:li></rdf:Seq>' \
            '</dc:creator></rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end="w"?>'

  def test_exiftool_read_returns_a_hash
    skip 'exiftool not installed' unless Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      f = File.join(d, 'sample.txt')
      File.write(f, 'hello')
      assert_kind_of Hash, Metaclean::Exiftool.read(f)
    end
  end

  def test_real_clean_removes_privacy_metadata_end_to_end
    skip 'exiftool not installed' unless Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      f = File.join(d, 'photo.jpg')
      File.binwrite(f, TINY_JPEG.unpack1('m0'))
      system('exiftool', '-q', '-overwrite_original',
             '-Artist=Jane Doe', '-Make=Apple',
             '-GPSLatitude=59.9139', '-GPSLatitudeRef=N',
             '-GPSLongitude=10.7522', '-GPSLongitudeRef=E', f, exception: false)

      before = Metaclean::Strategy.privacy_residual(Metaclean::Exiftool.read(f))
      refute_empty before, 'precondition: the GPS/author tags are present and flagged'

      result = nil
      capture_io { result = Metaclean::Runner.new({}).send(:clean_one, f, index: 1, total: 1) }
      assert_equal :cleaned, result[:status], 'a real clean of a tagged JPEG must be verified'

      cleaned = File.join(d, 'photo_clean.jpg')
      assert File.exist?(cleaned), 'a _clean file is written'
      assert_empty Metaclean::Strategy.privacy_residual(Metaclean::Exiftool.read(cleaned)),
                   'no privacy tag survives a real end-to-end clean'
    end
  end

  def test_jpeg_preserves_orientation_while_removing_identity
    skip 'exiftool not installed' unless Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      file = File.join(d, 'oriented.jpg')
      File.binwrite(file, TINY_JPEG.unpack1('m0'))
      system('exiftool', '-q', '-overwrite_original', '-Orientation#=6', '-Artist=Jane', file, exception: true)

      result = nil
      capture_io { result = Metaclean::Runner.new({}).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :cleaned, result[:status]

      after = Metaclean::Exiftool.read(File.join(d, 'oriented_clean.jpg'))
      assert_equal 6, after['IFD0:Orientation']
      refute after.key?('IFD0:Artist')
    end
  end

  def test_jpeg_standard_icc_profile_is_cleaned_by_default
    skip 'exiftool not installed' unless Metaclean::Exiftool.available?

    profile = Dir[
      '/System/Library/ColorSync/Profiles/sRGB Profile.icc',
      '/usr/share/color/icc/**/sRGB*.icc',
      '/usr/share/color/icc/**/*sRGB*.icc'
    ].first
    skip 'no standard sRGB ICC profile fixture available' unless profile

    Dir.mktmpdir do |d|
      file = File.join(d, 'profiled.jpg')
      File.binwrite(file, TINY_JPEG.unpack1('m0'))
      system('exiftool', '-q', '-overwrite_original', "-ICC_Profile<=#{profile}", '-Artist=Jane', file, exception: true)

      result = nil
      capture_io { result = Metaclean::Runner.new({}).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :cleaned, result[:status], 'a standard sRGB profile is not identifying and must not block a clean'

      after = Metaclean::Exiftool.read(File.join(d, 'profiled_clean.jpg'))
      assert(after.keys.any? { |key| key.start_with?('ICC') }, 'the color profile is retained')
      refute after.key?('IFD0:Artist'), 'identifying EXIF is still removed'
    end
  end

  def test_png_clean_removes_every_metadata_chunk_and_keeps_the_rest_byte_for_byte
    skip 'exiftool not installed' unless Metaclean::Exiftool.available?

    %i[palette gray16 rgba].each do |kind|
      Dir.mktmpdir do |d|
        file = File.join(d, "#{kind}.png")
        File.binwrite(file, png_sample(kind))
        before = PngChunks.read(file)
        refute_empty Metaclean::Strategy.privacy_residual(Metaclean::Exiftool.read(file)), "#{kind}: precondition"
        pixels = decoded_video_hash(file) if Metaclean::Ffmpeg.available?

        result = nil
        capture_io { result = Metaclean::Runner.new({}).send(:clean_one, file, index: 1, total: 1) }
        assert_equal :cleaned, result[:status], kind

        cleaned = File.join(d, "#{kind}_clean.png")
        after = PngChunks.read(cleaned)
        assert_empty after.map(&:first) & PngChunks::METADATA_TYPES, "#{kind}: a metadata chunk survived"
        kept = before.reject { |type, _| PngChunks::METADATA_TYPES.include?(type) }
        assert_equal PngChunks.fingerprint(kept).sort, PngChunks.fingerprint(after).sort,
                     "#{kind}: every non-metadata chunk must survive byte for byte"
        assert PngChunks.ordered?(after), "#{kind}: chunk order violates the PNG specification: #{after.map(&:first)}"
        assert_equal pixels, decoded_video_hash(cleaned), "#{kind}: pixels changed" if pixels
        embedded = Metaclean::Exiftool.read(cleaned).keys.select { |key| Metaclean::Display.embedded_key?(key) }
        assert_empty embedded.grep(/Author|Artist|Creator|Comment|Title|Software|Description|ModifyDate/),
                     "#{kind}: metadata tags survived"
      end
    end
  end

  def test_blocks_exiftool_does_not_know_are_removed_end_to_end
    skip 'exiftool not installed' unless Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      png = File.join(d, 'private.png')
      File.binwrite(png, PngChunks::SIGNATURE +
        PngChunks.chunk('IHDR', [1, 1, 8, 2, 0, 0, 0].pack('NNCCCCC')) + PngChunks.chunk('prVt', 'SECRET-CHUNK') +
        PngChunks.chunk('IDAT', Zlib::Deflate.deflate("\0\0\0\0")) + PngChunks.chunk('IEND', ''))
      gif = File.join(d, 'private.gif')
      File.binwrite(gif, ['GIF89a', [1, 1, 0x80, 0, 0].pack('vvCCC'), "\0\0\0\xFF\xFF\xFF",
                          "\x21\xFF\x0BSECRET-APP1\x01\x01\x00", "\x2C", [0, 0, 1, 1, 0].pack('vvvvC'),
                          "\x02\x02\x44\x01\x00", "\x3B"].map(&:b).join)
      [png, gif].each do |file|
        result = nil
        capture_io { result = Metaclean::Runner.new({}).send(:clean_one, file, index: 1, total: 1) }
        assert_equal :cleaned, result[:status], file
        refute_includes File.binread(file.sub(/\.(\w+)\z/, '_clean.\\1')), 'SECRET', file
      end
    end
  end

  def test_mp4_with_a_cover_picture_fails_closed_instead_of_keeping_its_exif
    skip 'ffmpeg/exiftool/mat2 not installed' unless all_tools_available?

    Dir.mktmpdir do |d|
      cover = File.join(d, 'cover.jpg')
      File.binwrite(cover, TINY_JPEG.unpack1('m0'))
      system('exiftool', '-q', '-overwrite_original', '-Artist=SECRET-COVER', cover, exception: true)
      file = File.join(d, 'cover.mp4')
      ok = system('ffmpeg', '-v', 'error', '-nostdin', '-f', 'lavfi', '-i', 'testsrc=size=64x64:d=1:r=5', '-i', cover,
                  '-map', '0', '-map', '1', '-c:v:0', 'mpeg4', '-c:v:1', 'copy', '-disposition:v:1', 'attached_pic',
                  file, out: File::NULL, err: File::NULL)
      skip 'ffmpeg could not generate an mp4 with cover art' unless ok && File.exist?(file)

      result = nil
      capture_io { result = Metaclean::Runner.new({}).send(:clean_one, file, index: 1, total: 1) }
      refute_equal :cleaned, result[:status]
      refute File.exist?(File.join(d, 'cover_clean.mp4'))
    end
  end

  def test_png_keeps_orientation_and_a_standard_icc_profile_while_removing_identity
    skip 'exiftool not installed' unless Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      file = File.join(d, 'oriented.png')
      File.binwrite(file, png_sample(:oriented))
      profile = standard_srgb_profile
      system('exiftool', '-q', '-overwrite_original', "-ICC_Profile<=#{profile}", file, exception: true) if profile
      icc_before = PngChunks.read(file).assoc('iCCP')

      result = nil
      capture_io { result = Metaclean::Runner.new({}).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :cleaned, result[:status], 'orientation and a standard colour profile must not block a PNG clean'

      cleaned = File.join(d, 'oriented_clean.png')
      after = Metaclean::Exiftool.read(cleaned)
      assert_equal 6, after['IFD0:Orientation']
      refute after.key?('IFD0:Artist')
      refute after.key?('PNG:Author')
      if profile
        assert_equal icc_before, PngChunks.read(cleaned).assoc('iCCP'), 'the iCCP chunk is kept byte for byte'
        assert after.key?('PNG:ProfileName'), 'the profile name stays with its profile'
      end
    end
  end

  def test_dng_identifiers_do_not_survive_a_cleaned_report
    skip 'ffmpeg/exiftool not installed' unless Metaclean::Ffmpeg.available? && Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      tiff = File.join(d, 'raw.tiff')
      dng = File.join(d, 'raw.dng')
      system('ffmpeg', '-y', '-v', 'error', '-f', 'lavfi', '-i', 'color=c=gray:s=32x32',
             '-frames:v', '1', tiff, exception: true)
      File.rename(tiff, dng)
      system(
        'exiftool', '-q', '-overwrite_original',
        '-DNGVersion=1.4.0.0', '-DNGBackwardVersion=1.1.0.0',
        '-UniqueCameraModel=JanePrivateCamera', '-CameraSerialNumber=SECRET123',
        '-OriginalRawFileName=Jane_secret.dng',
        '-RawDataUniqueID=00112233445566778899aabbccddeeff', dng,
        exception: true
      )
      pixels_before = decoded_video_hash(dng)

      result = nil
      capture_io { result = Metaclean::Runner.new({}).send(:clean_one, dng, index: 1, total: 1) }
      assert_equal :cleaned, result[:status]
      after = Metaclean::Exiftool.read(File.join(d, 'raw_clean.dng'))
      sensitive = /UniqueCameraModel|CameraSerialNumber|OriginalRawFileName|RawDataUniqueID/
      assert_empty(after.select { |key, _| key.match?(sensitive) })
      assert_equal pixels_before, decoded_video_hash(File.join(d, 'raw_clean.dng'))
    end
  end

  def test_real_clean_strips_matroska_via_ffmpeg
    skip 'ffmpeg/exiftool not installed' unless Metaclean::Ffmpeg.available? && Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      f = File.join(d, 'clip.mkv')
      ok = system('ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc=d=1:s=64x64:r=5',
                  '-metadata', 'title=Secret Title', '-metadata', 'artist=Jane', f, exception: false)
      skip 'ffmpeg could not generate a sample mkv' unless ok && File.exist?(f)

      assert Metaclean::Exiftool.read(f).values.any? { |v| v.to_s.include?('Secret Title') },
             'precondition: the title metadata is present'

      result = nil
      capture_io { result = Metaclean::Runner.new(in_place: true).send(:clean_one, f, index: 1, total: 1) }
      assert_equal :cleaned, result[:status], 'a real mkv clean via ffmpeg must succeed and be written'

      after = Metaclean::Exiftool.read(f).values.map(&:to_s)
      refute(after.any? { |v| v.include?('Secret Title') || v.include?('Jane') },
             'no title/artist survives the ffmpeg remux')
    end
  end

  def test_matroska_with_attachments_fails_closed
    skip 'ffmpeg/exiftool not installed' unless Metaclean::Ffmpeg.available? && Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      metadata = File.join(d, 'chapters.txt')
      attachment = File.join(d, 'Jane-private.ttf')
      file = File.join(d, 'structured.mkv')
      File.write(metadata, <<~META)
        ;FFMETADATA1
        title=Private
        [CHAPTER]
        TIMEBASE=1/1000
        START=0
        END=1000
        title=Secret Chapter
      META
      File.write(attachment, 'fontdata')
      system(
        'ffmpeg', '-y', '-v', 'error',
        '-f', 'lavfi', '-i', 'color=c=black:s=32x32:d=1',
        '-f', 'ffmetadata', '-i', metadata,
        '-map', '0:v', '-map_metadata', '1', '-map_chapters', '1',
        '-metadata:s:v:0', 'language=eng', '-metadata:s:v:0', 'title=Jane Track',
        '-c:v', 'ffv1', '-attach', attachment,
        '-metadata:s:t', 'mimetype=application/x-truetype-font',
        '-metadata:s:t', 'filename=Jane-private.ttf',
        '-metadata:s:t', 'title=Private Font', file,
        exception: true
      )
      original = File.binread(file)

      result = nil
      capture_io { result = Metaclean::Runner.new(in_place: true).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :failed, result[:status]
      assert_equal original, File.binread(file)
      refute File.exist?("#{file}.bak")
    end
  end

  def test_matroska_with_metadata_bearing_image_attachment_fails_closed
    skip 'ffmpeg/exiftool not installed' unless Metaclean::Ffmpeg.available? && Metaclean::Exiftool.available?

    Dir.mktmpdir do |dir|
      attachment = File.join(dir, 'cover.jpg')
      file = File.join(dir, 'cover.mkv')
      File.binwrite(attachment, TINY_JPEG.unpack1('m0'))
      system('exiftool', '-q', '-overwrite_original', '-Artist=Jane',
             '-GPSLatitude=59.9', '-GPSLatitudeRef=N',
             '-GPSLongitude=10.7', '-GPSLongitudeRef=E', attachment, exception: true)
      system('ffmpeg', '-y', '-v', 'error', '-f', 'lavfi',
             '-i', 'color=c=black:s=32x32:d=1', '-c:v', 'ffv1',
             '-attach', attachment, '-metadata:s:t', 'mimetype=image/jpeg',
             '-metadata:s:t', 'filename=cover.jpg', file, exception: true)
      original = File.binread(file)

      result = nil
      capture_io { result = Metaclean::Runner.new(in_place: true).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :failed, result[:status]
      assert_equal original, File.binread(file)
      refute File.exist?("#{file}.bak")
    end
  end

  def test_pdf_with_metadata_bearing_attachment_fails_closed
    required = Metaclean::Qpdf.available? && Metaclean::Exiftool.available? && system('which', 'gs', out: File::NULL)
    skip 'qpdf/exiftool/ghostscript not installed' unless required

    Dir.mktmpdir do |dir|
      base = File.join(dir, 'base.pdf')
      attachment = File.join(dir, 'secret.jpg')
      file = File.join(dir, 'attached.pdf')
      system('gs', '-q', '-dNOPAUSE', '-dBATCH', '-sDEVICE=pdfwrite',
             "-sOutputFile=#{base}", '-c', 'showpage', exception: true)
      File.binwrite(attachment, TINY_JPEG.unpack1('m0'))
      system('exiftool', '-q', '-overwrite_original', '-Artist=Jane',
             '-GPSLatitude=59.9', '-GPSLatitudeRef=N',
             '-GPSLongitude=10.7', '-GPSLongitudeRef=E', attachment, exception: true)
      # Ubuntu's qpdf AppArmor profile only opens .pdf, .json and .qdf files.
      readable_attachment = File.join(dir, 'secret.json')
      File.rename(attachment, readable_attachment)
      system('qpdf', base, '--add-attachment', readable_attachment, '--key=private',
             '--filename=secret.jpg', '--', file, exception: true)
      original = File.binread(file)

      result = nil
      capture_io { result = Metaclean::Runner.new(in_place: true).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :unverified, result[:status]
      assert_equal original, File.binread(file)
      refute File.exist?("#{file}.bak")
    end
  end

  def test_in_place_drops_download_origin_but_keeps_other_attributes_on_macos
    skip 'macOS xattr test' unless RUBY_PLATFORM.include?('darwin') && File.executable?('/usr/bin/xattr')

    Dir.mktmpdir do |dir|
      file = File.join(dir, 'tagged.jpg')
      File.binwrite(file, TINY_JPEG.unpack1('m0'))
      system('exiftool', '-q', '-overwrite_original', '-Artist=Jane', file, exception: true)
      system('/usr/bin/xattr', '-w', 'com.metaclean.test', 'preserve-me', file, exception: true)
      system('/usr/bin/xattr', '-w', 'com.apple.metadata:kMDItemWhereFroms', 'origin', file, exception: true)
      system('/usr/bin/xattr', '-w', 'user.note', 'private', file, exception: true)
      system('chmod', '+a', 'everyone deny execute', file, exception: true)
      acl_before = IO.popen(['ls', '-le', file], &:read).lines.drop(1).map(&:strip)

      result = nil
      _out, err = capture_io do
        result = Metaclean::Runner.new(in_place: true).send(:clean_one, file, index: 1, total: 1)
      end
      assert_equal :cleaned, result[:status]
      assert_includes err, "Backup with original metadata: #{file}.bak"
      value = IO.popen(['/usr/bin/xattr', '-p', 'com.metaclean.test', file], &:read).strip
      assert_equal 'preserve-me', value
      remaining = IO.popen(['/usr/bin/xattr', file], &:read).lines.map(&:strip)
      refute_includes remaining, 'com.apple.metadata:kMDItemWhereFroms'
      refute_includes remaining, 'user.note'
      assert_equal acl_before, IO.popen(['ls', '-le', file], &:read).lines.drop(1).map(&:strip)
    end
  end

  def test_in_place_drops_user_attributes_but_keeps_the_acl_on_linux
    needed = %w[setfattr getfattr setfacl getfacl]
    skip 'Linux attr/acl tools not installed' unless RUBY_PLATFORM.include?('linux') && needed.all? { |tool| executable?(tool) }

    Dir.mktmpdir do |dir|
      file = File.join(dir, 'tagged.jpg')
      File.binwrite(file, TINY_JPEG.unpack1('m0'))
      system('exiftool', '-q', '-overwrite_original', '-Artist=Jane', file, exception: true)
      system('setfattr', '-n', 'user.metaclean.test', '-v', 'preserve-me', file, exception: true)
      system('setfacl', '-m', "u:#{Process.uid}:rw", file, exception: true)
      acl_before = IO.popen(['getfacl', '-cp', file], &:read)

      result = nil
      capture_io { result = Metaclean::Runner.new(in_place: true).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :cleaned, result[:status]
      attributes = IO.popen(['getfattr', '--absolute-names', '-d', file], &:read)
      refute_includes attributes, 'user.metaclean.test'
      assert_equal acl_before, IO.popen(['getfacl', '-cp', file], &:read)
    end
  end

  def test_html_is_cleaned_by_mat2_instead_of_succeeding_as_unsupported
    skip 'mat2/exiftool not installed' unless Metaclean::Mat2.available? && Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      file = File.join(d, 'private.html')
      File.write(file, '<html><head><title>Secret</title>' \
                       '<meta name="author" content="Jane" /></head><body>Hello</body></html>')
      result = nil
      capture_io { result = Metaclean::Runner.new({}).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :cleaned, result[:status]
      cleaned = File.read(File.join(d, 'private_clean.html'))
      refute_match(/Secret|Jane|author/, cleaned)
    end
  end

  def test_css_author_comment_is_removed
    skip 'mat2/exiftool not installed' unless Metaclean::Mat2.available? && Metaclean::Exiftool.available?

    Dir.mktmpdir do |dir|
      file = File.join(dir, 'private.css')
      File.write(file, "/* Author: Jane Secret */\nbody { color: red; }\n")
      result = nil
      capture_io { result = Metaclean::Runner.new({}).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :cleaned, result[:status]
      cleaned = File.read(File.join(dir, 'private_clean.css'))
      refute_match(/Jane|Author/, cleaned)
      assert_match(/color: red/, cleaned)
    end
  end

  def test_real_clean_strips_wmv_via_mat2
    unless Metaclean::Mat2.available? && Metaclean::Exiftool.available? && Metaclean::Ffmpeg.available?
      skip 'mat2/exiftool/ffmpeg not installed'
    end

    Dir.mktmpdir do |d|
      f = File.join(d, 'clip.wmv')
      ok = system('ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc=d=1:s=64x64:r=5',
                  '-c:v', 'wmv2', '-metadata', 'title=Secret WMV', '-metadata', 'author=Jane', f, exception: false)
      skip 'ffmpeg could not generate a sample wmv' unless ok && File.exist?(f)

      assert Metaclean::Exiftool.read(f).values.any? { |v| v.to_s.include?('Secret WMV') },
             'precondition: the title metadata is present'

      result = nil
      capture_io { result = Metaclean::Runner.new(in_place: true).send(:clean_one, f, index: 1, total: 1) }
      assert_equal :cleaned, result[:status], 'a real wmv clean via mat2 must succeed (zeroed ASF date is not a leak)'

      after = Metaclean::Exiftool.read(f).values.map(&:to_s)
      refute(after.any? { |v| v.include?('Secret WMV') || v.include?('Jane') },
             'no title/author survives the mat2 strip')
    end
  end

  def test_tool_error_naming_a_non_ascii_path_is_reported_not_raised
    skip 'exiftool not installed' unless Metaclean::Exiftool.available?

    Dir.mktmpdir do |d|
      dir = File.join(d, 'Zürich')
      Dir.mkdir(dir)
      file = File.join(dir, 'mislabeled.png')
      File.binwrite(file, TINY_JPEG.unpack1('m0')) # JPEG bytes behind a .png name: exiftool refuses to write it

      result = nil
      _out, err = capture_io { result = Metaclean::Runner.new({}).send(:clean_one, file, index: 1, total: 1) }
      assert_equal :failed, result[:status]
      assert_match(/✗ \w+: .*— continuing/, err, 'a tool error that quotes the path is reported, not raised')
      refute File.exist?(File.join(dir, 'mislabeled_clean.png'))
    end
  end

  def test_cli_handles_non_ascii_file_names_under_a_posix_locale
    skip 'exiftool/mat2/qpdf/ffmpeg not installed' unless all_tools_available?

    Dir.mktmpdir do |d|
      file = File.join(d, 'café.jpg')
      File.binwrite(file, TINY_JPEG.unpack1('m0'))
      system('exiftool', '-q', '-overwrite_original', '-Artist=José', file, exception: true)
      env = { 'LC_ALL' => 'C', 'LANG' => 'C', 'LANGUAGE' => nil }
      bin = File.expand_path('../bin/metaclean', __dir__)

      out, err, status = Open3.capture3(env, RbConfig.ruby, bin, '--inspect', file)
      assert status.success?, err
      assert_match(/Artist/, out)

      out, err, status = Open3.capture3(env, RbConfig.ruby, bin, '--dry-run', d)
      assert status.success?, err
      assert_match(/dry-run/, out)
      assert_match(/Cleaned: 1 file/, out)
    end
  end

  private

  def all_tools_available?
    [Metaclean::Exiftool, Metaclean::Mat2, Metaclean::Qpdf, Metaclean::Ffmpeg].all?(&:available?)
  end

  def decoded_video_hash(path)
    output = IO.popen(
      ['ffmpeg', '-v', 'error', '-i', path, '-map', '0:v:0', '-f', 'framemd5', '-'],
      'rb', err: File::NULL, &:read
    )
    raise "ffmpeg could not decode #{path}" if output.empty?

    Digest::SHA256.hexdigest(output.lines.reject { |line| line.start_with?('#') }.join)
  end

  def standard_srgb_profile
    Dir[
      '/System/Library/ColorSync/Profiles/sRGB Profile.icc',
      '/usr/share/color/icc/**/sRGB*.icc',
      '/usr/share/color/icc/**/*sRGB*.icc'
    ].first
  end

  # Hand-built PNGs with a controlled chunk set: rendering chunks that must survive, and
  # tEXt/zTXt/iTXt (including XMP), tIME and eXIf metadata both before and after IDAT.
  def png_sample(kind)
    PngChunks::SIGNATURE + send(:"png_#{kind}_parts").join + PngChunks.chunk('IEND', '')
  end

  def png_palette_parts
    rows = (0..3).map { |y| [(y << 4) | ((y + 1) % 4), (((y + 2) % 4) << 4) | ((y + 3) % 4)].pack('C*') }
    [png_header(4, 3), png_gama, png_phys, *png_metadata,
     PngChunks.chunk('PLTE', [255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 0].pack('C*')),
     PngChunks.chunk('tRNS', [255, 128, 64, 0].pack('C*')), PngChunks.chunk('bKGD', [1].pack('C')),
     png_image_data(rows), *png_trailing_metadata]
  end

  def png_gray16_parts
    rows = (0..3).map { |y| (0..3).map { |x| ((y * 4) + x) * 4369 }.pack('n*') }
    [png_header(16, 0), png_gama, png_chrm, PngChunks.chunk('sBIT', [16].pack('C')),
     PngChunks.chunk('bKGD', [0].pack('n')), *png_metadata, png_image_data(rows), *png_trailing_metadata]
  end

  def png_rgba_parts
    rows = (0..3).map { |y| (0..3).flat_map { |x| [x * 80, y * 80, 255 - (x * 60), 255 - (y * 40)] }.pack('C*') }
    [png_header(8, 6), PngChunks.chunk('sRGB', [0].pack('C')), png_gama, png_chrm, png_phys,
     PngChunks.chunk('bKGD', [0, 0, 0].pack('n3')), *png_metadata, png_image_data(rows), *png_trailing_metadata]
  end

  def png_oriented_parts
    rows = (0..3).map { |y| (0..3).flat_map { |x| [x * 80, y * 80, 128] }.pack('C*') }
    [png_header(8, 2), png_gama, png_exif_chunk('Jane Doe', orientation: 6),
     PngChunks.chunk('tEXt', "Author\0Jane Doe"), png_image_data(rows)]
  end

  def png_header(depth, colour_type)
    PngChunks.chunk('IHDR', [4, 4, depth, colour_type, 0, 0, 0].pack('NNCCCCC'))
  end

  def png_gama = PngChunks.chunk('gAMA', [45_455].pack('N'))
  def png_phys = PngChunks.chunk('pHYs', [2835, 2835, 1].pack('NNC'))

  def png_chrm
    PngChunks.chunk('cHRM', [31_270, 32_900, 64_000, 33_000, 30_000, 60_000, 15_000, 6_000].pack('N8'))
  end

  def png_image_data(rows)
    PngChunks.chunk('IDAT', Zlib::Deflate.deflate(rows.map { |row| "\x00".b + row }.join))
  end

  def png_metadata
    [PngChunks.chunk('tEXt', "Author\0Jane Doe"),
     PngChunks.chunk('zTXt', "Comment\0\0#{Zlib::Deflate.deflate('secret note')}"),
     PngChunks.chunk('iTXt', "Title\0\0\0en\0\0Private title"),
     PngChunks.chunk('iTXt', "XML:com.adobe.xmp\0\0\0\0\0#{PNG_XMP}"),
     PngChunks.chunk('tIME', [2026, 10, 31, 12, 34, 56].pack('nCCCCC')),
     png_exif_chunk('Jane Doe')]
  end

  def png_trailing_metadata
    [PngChunks.chunk('tEXt', "Software\0PrivateTool 1.0"),
     PngChunks.chunk('zTXt', "Description\0\0#{Zlib::Deflate.deflate('after IDAT')}")]
  end

  # A minimal little-endian EXIF block: IFD0 with Artist and, optionally, Orientation.
  def png_exif_chunk(artist, orientation: nil)
    entries = orientation ? 2 : 1
    data_offset = 8 + 2 + (12 * entries) + 4
    ifd = [entries].pack('v')
    ifd << [0x0112, 3, 1].pack('vvV') << [orientation].pack('v') << "\0\0".b if orientation
    artist = "#{artist}\0".b
    ifd << [0x013B, 2, artist.bytesize, data_offset].pack('vvVV') << [0].pack('V')
    PngChunks.chunk('eXIf', "II*\0".b + [8].pack('V') + ifd + artist)
  end

  def executable?(name)
    ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).any? do |directory|
      !directory.empty? && File.executable?(File.join(directory, name))
    end
  end
end
