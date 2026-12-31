# frozen_string_literal: true

require 'json'
require 'zip'
require 'tmpdir'
require 'tempfile'
require 'pathname'
require 'fileutils'
require 'digest'
require 'securerandom'

module ProjectMigrator
  # Reads and writes .zip migration packages. A package contains:
  #   manifest.json  - format metadata and file checksums
  #   data.json      - JSON data for projects and related records
  #   files/<sha256> - attachment contents
  #
  # The reader is deliberately tolerant about JSON entry names so it can also
  # consume packages produced by older versions of the plugin.
  class Packager
    MAX_JSON_BYTES = 100 * 1024 * 1024

    attr_reader :manifest, :json_documents, :primary_data, :files_dir, :archive_path

    def self.build_zip(payload:, files: {}, manifest_extra: {})
      tmp = Tempfile.new(['redmine-project-migration-', '.zip'])
      path = tmp.path
      tmp.close

      manifest = {
        'format' => ProjectMigrator::FORMAT_NAME,
        'format_version' => ProjectMigrator::FORMAT_VERSION,
        'plugin_version' => ProjectMigrator::VERSION,
        'exported_at' => Time.now.utc.iso8601,
        'data_file' => 'data.json',
        'files' => files.map do |entry, bytes|
          {
            'entry' => entry,
            'size' => bytes.bytesize,
            'sha256' => Digest::SHA256.hexdigest(bytes)
          }
        end
      }.merge(manifest_extra)

      Zip::OutputStream.open(path) do |zip|
        zip.put_next_entry('manifest.json')
        zip.write(JSON.generate(manifest))

        zip.put_next_entry('data.json')
        zip.write(JSON.generate(payload))

        files.each do |entry, bytes|
          zip.put_next_entry(entry)
          zip.write(bytes)
        end
      end

      path
    ensure
      tmp&.close unless tmp&.closed?
    end

    def initialize(archive_path)
      @archive_path = archive_path
      @temp_dir = Dir.mktmpdir('redmine-migration-unpack-')
      @files_dir = File.join(@temp_dir, 'entries')
      @entry_index = {}
      @basename_index = Hash.new { |h, k| h[k] = [] }
      @json_documents = []
      @manifest = {}
      @primary_data = nil

      extract_archive!
      load_json_documents!
    end

    def cleanup
      FileUtils.remove_entry(@temp_dir) if @temp_dir && File.directory?(@temp_dir)
    rescue StandardError
      nil
    end

    # Returns an absolute path to an extracted file or nil.
    def find_file(descriptor, digest: nil)
      descriptor = {} unless descriptor.is_a?(Hash)
      names = %w[file_entry entry zip_path package_path path storage_path disk_filename filename]
      names.each do |key|
        value = descriptor[key]
        next if value.blank?

        value = value.to_s
        normalized = value.tr('\\', '/').sub(%r{\A\./}, '')
        return @entry_index[normalized] if @entry_index[normalized]

        candidate = File.join('files', normalized)
        return @entry_index[candidate] if @entry_index[candidate]

        matches = @basename_index[File.basename(normalized)]
        return matches.first if matches.present?
      end

      digest = digest.to_s
      if digest.present?
        @entry_index.each do |entry, path|
          base = File.basename(entry)
          return path if base == digest || base.start_with?("#{digest}_") || entry.include?("/#{digest}")
        end
      end

      nil
    end

    private

    def extract_archive!
      FileUtils.mkdir_p(@files_dir)
      Zip::File.open(@archive_path) do |zipfile|
        zipfile.each do |entry|
          name = entry.name.to_s.tr('\\', '/')
          next if name.blank? || name.end_with?('/')

          clean = Pathname.new(name).cleanpath.to_s
          if clean.start_with?('/') || clean.split('/').include?('..') || clean.match?(/\A[A-Za-z]:/)
            raise ProjectMigrator::Error, "迁移包包含非法路径：#{name}"
          end

          destination = File.join(@files_dir, clean)
          FileUtils.mkdir_p(File.dirname(destination))
          FileUtils.rm_f(destination)
          File.open(destination, 'wb') do |out|
            entry.get_input_stream do |input|
              IO.copy_stream(input, out)
            end
          end
          @entry_index[clean] = destination
          @basename_index[File.basename(clean)] << destination
        end
      end
    rescue ProjectMigrator::Error
      raise
    rescue StandardError => e
      raise ProjectMigrator::Error, "无法读取迁移包：#{e.message}"
    end

    def load_json_documents!
      json_files = @entry_index.select { |name, _| name.downcase.end_with?('.json') }
      json_files.each do |name, path|
        next if File.size(path) > MAX_JSON_BYTES

        begin
          doc = JSON.parse(File.read(path, encoding: 'UTF-8'))
        rescue JSON::ParserError => e
          raise ProjectMigrator::Error, "迁移包中的 #{name} 不是有效 JSON：#{e.message}"
        end
        next unless doc.is_a?(Hash)

        doc['__entry_name'] = name
        @json_documents << doc
        @manifest = doc if File.basename(name).downcase == 'manifest.json'
      end

      if @json_documents.empty?
        raise ProjectMigrator::Error, '迁移包中没有 JSON 数据文件'
      end

      score = lambda do |doc|
        next -1 unless doc.is_a?(Hash)

        keys = %w[projects issues project data members versions wiki_pages time_entries]
        (keys.count { |key| doc.key?(key) } * 1000) + doc.keys.size
      end

      manifest_names = %w[manifest.json]
      data_candidates = @json_documents.reject do |doc|
        manifest_names.include?(File.basename(doc['__entry_name'].to_s).downcase)
      end
      @primary_data = (data_candidates.empty? ? @json_documents : data_candidates).max_by { |doc| score.call(doc) }
      @manifest = @json_documents.find { |doc| File.basename(doc['__entry_name'].to_s).downcase == 'manifest.json' } || {}
    end
  end
end