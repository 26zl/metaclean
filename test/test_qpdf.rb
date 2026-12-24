# frozen_string_literal: true

require_relative 'test_helper'

class QpdfTest < Minitest::Test
  def qpdf_temps(dir)
    Dir.children(dir).grep(/#{Regexp.escape(Metaclean::TMP_MARKER)}/)
  end

  def status(success, code)
    s = Object.new
    s.define_singleton_method(:success?) { success }
    s.define_singleton_method(:exitstatus) { code }
    s
  end

  def test_exit_zero_rebuilds_and_returns_true
    Dir.mktmpdir do |d|
      f = File.join(d, 'doc.pdf')
      File.write(f, 'ORIG')
      writer = lambda do |*args|
        if args.include?('--json=2')
          ['{"qpdf":[{},{}]}', '', status(true, 0)]
        elsif args.include?('--json-key=attachments')
          ['{"attachments":{}}', '', status(true, 0)]
        else
          File.write(args.last, 'REBUILT') unless args.include?('--check')
          ['', '', status(true, 0)]
        end
      end
      Metaclean::Qpdf.stub(:available?, true) do
        Metaclean.stub(:capture3, writer) do
          assert_equal true, Metaclean::Qpdf.rebuild!(f)
        end
      end
      assert_equal 'REBUILT', File.read(f), 'rebuilt temp renamed over source'
      assert_empty qpdf_temps(d), 'temp cleaned up'
    end
  end

  def test_exit_three_is_treated_as_success
    Dir.mktmpdir do |d|
      f = File.join(d, 'doc.pdf')
      File.write(f, 'ORIG')
      writer = lambda do |*args|
        if args.include?('--json=2')
          ['{"qpdf":[{},{}]}', '', status(true, 0)]
        elsif args.include?('--json-key=attachments')
          ['{"attachments":{}}', '', status(true, 0)]
        else
          File.write(args.last, 'REBUILT') unless args.include?('--check')
          ['', 'warning', status(false, 3)]
        end
      end
      Metaclean::Qpdf.stub(:available?, true) do
        Metaclean.stub(:capture3, writer) do
          assert_equal true, Metaclean::Qpdf.rebuild!(f)
        end
      end
      assert_equal 'REBUILT', File.read(f)
    end
  end

  def test_real_failure_raises_and_leaves_no_temp
    Dir.mktmpdir do |d|
      f = File.join(d, 'doc.pdf')
      File.write(f, 'ORIG')
      Metaclean::Qpdf.stub(:available?, true) do
        Metaclean::Qpdf.stub(:ensure_no_attachments!, true) do
          Metaclean.stub(:capture3, ['', 'fatal', status(false, 2)]) do
            assert_raises(Metaclean::Error) { Metaclean::Qpdf.rebuild!(f) }
          end
        end
      end
      assert_equal 'ORIG', File.read(f), 'original untouched on failure'
      assert_empty qpdf_temps(d), 'no temp orphan'
    end
  end

  def test_success_exit_without_output_raises
    Dir.mktmpdir do |d|
      f = File.join(d, 'doc.pdf')
      File.write(f, 'ORIG')
      Metaclean::Qpdf.stub(:available?, true) do
        Metaclean::Qpdf.stub(:ensure_no_attachments!, true) do
          Metaclean.stub(:capture3, ['', '', status(true, 0)]) do
            assert_raises(Metaclean::Error) { Metaclean::Qpdf.rebuild!(f) }
          end
        end
      end
      assert_equal 'ORIG', File.read(f)
    end
  end

  def test_exit_three_without_output_raises
    Dir.mktmpdir do |d|
      f = File.join(d, 'doc.pdf')
      File.write(f, 'ORIG')
      Metaclean::Qpdf.stub(:available?, true) do
        Metaclean::Qpdf.stub(:ensure_no_attachments!, true) do
          Metaclean.stub(:capture3, ['', 'warning', status(false, 3)]) do
            assert_raises(Metaclean::Error) { Metaclean::Qpdf.rebuild!(f) }
          end
        end
      end
      assert_equal 'ORIG', File.read(f), 'original untouched when exit 3 produced no output'
      assert_empty qpdf_temps(d)
    end
  end

  def test_pdf_with_attachments_is_rejected_before_rebuild
    Dir.mktmpdir do |d|
      file = File.join(d, 'doc.pdf')
      File.write(file, 'ORIG')
      response = ['{"attachments":{"private":{}}}', '', status(true, 0)]
      Metaclean::Qpdf.stub(:available?, true) do
        Metaclean.stub(:capture3, response) do
          error = assert_raises(Metaclean::Error) { Metaclean::Qpdf.rebuild!(file) }
          assert_match(/embedded attachments/, error.message)
        end
      end
      assert_equal 'ORIG', File.read(file)
    end
  end

  def test_structurally_invalid_rebuild_is_rejected
    Dir.mktmpdir do |d|
      file = File.join(d, 'doc.pdf')
      File.write(file, 'ORIG')
      writer = lambda do |*args|
        if args.include?('--json=2')
          ['{"qpdf":[{},{}]}', '', status(true, 0)]
        elsif args.include?('--json-key=attachments')
          ['{"attachments":{}}', '', status(true, 0)]
        elsif args.include?('--check')
          ['', 'damaged', status(false, 2)]
        else
          File.write(args.last, 'BROKEN')
          ['', '', status(true, 0)]
        end
      end
      Metaclean::Qpdf.stub(:available?, true) do
        Metaclean.stub(:capture3, writer) do
          error = assert_raises(Metaclean::Error) { Metaclean::Qpdf.rebuild!(file) }
          assert_match(/invalid PDF/, error.message)
        end
      end
      assert_equal 'ORIG', File.read(file)
    end
  end

  PDF_WITH_PRIVATE_KEYS = begin
    objects = [
      '<< /Type /Catalog /Pages 2 0 R >>',
      '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] /Contents 4 0 R /Metadata 5 0 R ' \
      '/PieceInfo << /App << /Private << /Secret (SECRET-PIECE) >> >> >> >>',
      "<< /Length 0 >>\nstream\n\nendstream",
      "<< /Type /Metadata /Subtype /XML /Length 12 >>\nstream\nSECRET-XMP!!\nendstream"
    ]
    body = +"%PDF-1.7\n"
    offsets = objects.each_with_index.map do |object, index|
      body.bytesize.tap { body << "#{index + 1} 0 obj\n#{object}\nendobj\n" }
    end
    xref = body.bytesize
    body << "xref\n0 #{objects.size + 1}\n0000000000 65535 f \n"
    offsets.each { |offset| body << format("%010d 00000 n \n", offset) }
    body << "trailer\n<< /Size #{objects.size + 1} /Root 1 0 R >>\nstartxref\n#{xref}\n%%EOF\n"
  end.freeze

  def test_piece_info_and_object_metadata_are_removed_from_the_rebuilt_pdf
    skip 'qpdf not installed' unless Metaclean::Qpdf.available?

    Dir.mktmpdir do |d|
      file = File.join(d, 'doc.pdf')
      File.binwrite(file, PDF_WITH_PRIVATE_KEYS)
      assert_equal true, Metaclean::Qpdf.rebuild!(file)
      qdf = File.join(d, 'qdf.pdf')
      assert system('qpdf', '--qdf', '--object-streams=disable', file, qdf, out: File::NULL, err: File::NULL)
      text = File.binread(qdf)
      refute_includes text, 'SECRET'
      refute_includes text, '/PieceInfo'
      refute_includes text, '/Metadata'
      assert_includes text, '/MediaBox'
    end
  end
end
