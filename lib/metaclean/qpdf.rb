# frozen_string_literal: true

require 'json'

module Metaclean
  module Qpdf
    # Keys that carry per-object metadata, a page thumbnail or application-private data.
    PRIVATE_KEYS = %w[/PieceInfo /Metadata /Thumb].freeze

    module_function

    def available?
      return @available if defined?(@available)

      out, _err, status = Metaclean.capture3(
        'qpdf', '--version',
        timeout: Metaclean::PROBE_TIMEOUT,
        max_output: Metaclean::PROBE_MAX_OUTPUT_BYTES
      )
      @available = status.success?
      @version = @available ? out.lines.first.to_s.strip.split.last : nil
      @available
    rescue Errno::ENOENT, Error
      @version = nil
      @available = false
    end

    def version
      available? ? @version : nil
    end

    def rebuild!(path)
      raise Error, 'qpdf not available' unless available?

      source = FileOps.regular_stat!(path)
      ensure_no_attachments!(path)
      FileOps.with_private_workspace(path, 'qpdf') do |workspace|
        tmp = File.join(workspace, 'output.pdf')
        input = remove_private_objects(path, File.join(workspace, 'stripped.pdf')) || path
        _out, err, status = Metaclean.capture3(
          'qpdf', '--linearize', '--object-streams=generate',
          '--remove-unreferenced-resources=yes',
          Metaclean.safe_path(input), Metaclean.safe_path(tmp)
        )

        success = status.success? || status.exitstatus == 3
        raise Error, "qpdf failed: #{err.strip}" unless success && File.exist?(tmp)

        FileOps.validate_output!(tmp)
        validate_pdf!(tmp)
        FileOps.ensure_same_file!(path, source)
        FileOps.restore_metadata(tmp, source)
        File.rename(tmp, path)
        true
      end
    end

    # Drops /PieceInfo, /Metadata and /Thumb from every object. ExifTool only rewrites the
    # document-level Info and XMP, so these survive and it cannot read most of them back.
    # Returns the rewritten file, or nil when no object carries any of the keys.
    def remove_private_objects(path, dest)
      out, err, status = Metaclean.capture3('qpdf', '--json=2', '--json-key=qpdf', Metaclean.safe_path(path))
      success = status.success? || status.exitstatus == 3
      raise Error, "qpdf could not list PDF objects: #{err.strip}" unless success

      objects = JSON.parse(out).fetch('qpdf')[1]
      raise Error, 'Unexpected qpdf object listing' unless objects.is_a?(Hash)

      changed = {}
      objects.each do |name, entry|
        next unless name.start_with?('obj:')

        holder = entry['stream'] ? entry['stream']['dict'] : entry['value']
        next unless private_key?(holder)

        strip_private_keys!(holder)
        changed[name] = entry
      end
      return nil if changed.empty?

      update = File.join(File.dirname(dest), 'update.json')
      File.write(update, JSON.generate('version' => 2, 'qpdf' => [{ 'jsonversion' => 2 }, changed]))
      _out, err, status = Metaclean.capture3(
        'qpdf', "--update-from-json=#{update}", Metaclean.safe_path(path), Metaclean.safe_path(dest)
      )
      written = (status.success? || status.exitstatus == 3) && File.exist?(dest)
      raise Error, "qpdf could not drop private PDF objects: #{err.strip}" unless written

      dest
    rescue JSON::ParserError, KeyError, NoMethodError => e
      raise Error, "Could not parse qpdf object listing: #{e.message}"
    end

    def private_key?(node)
      case node
      when Hash then node.any? { |key, value| PRIVATE_KEYS.include?(key) || private_key?(value) }
      when Array then node.any? { |value| private_key?(value) }
      else false
      end
    end

    def strip_private_keys!(node)
      case node
      when Hash
        node.delete_if { |key, _| PRIVATE_KEYS.include?(key) }
        node.each_value { |value| strip_private_keys!(value) }
      when Array then node.each { |value| strip_private_keys!(value) }
      end
    end

    def ensure_no_attachments!(path)
      out, err, status = Metaclean.capture3(
        'qpdf', '--json', '--json-key=attachments', Metaclean.safe_path(path)
      )
      success = status.success? || status.exitstatus == 3
      raise Error, "qpdf could not inspect PDF attachments: #{err.strip}" unless success

      attachments = JSON.parse(out).fetch('attachments')
      raise Error, 'Unexpected qpdf attachment inventory' unless attachments.is_a?(Hash)
      return if attachments.empty?

      raise Error, 'PDF contains embedded attachments whose nested metadata cannot be verified'
    rescue JSON::ParserError, KeyError => e
      raise Error, "Could not parse qpdf attachment inventory: #{e.message}"
    end

    def validate_pdf!(path)
      _out, err, status = Metaclean.capture3(
        'qpdf', '--check', Metaclean.safe_path(path)
      )
      return true if status.success? || status.exitstatus == 3

      raise Error, "qpdf produced an invalid PDF: #{err.strip}"
    end
  end
end
