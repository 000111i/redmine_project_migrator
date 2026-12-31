# frozen_string_literal: true

require 'net/http'
require 'uri'
require 'json'
require 'openssl'

module ProjectMigrator
  class RemoteClient
    class Error < StandardError; end

    attr_reader :base_url, :api_key

    def initialize(base_url, api_key)
      @base_url = normalize_base_url(base_url)
      @api_key = api_key.to_s
    end

    def ping!
      uri = endpoint('project_migrations/api/ping')
      request = Net::HTTP::Get.new(uri)
      apply_headers(request)
      response = perform(uri, request, open_timeout: 10, read_timeout: 20)
      data = parse_json(response)
      unless response.is_a?(Net::HTTPSuccess) && data['success']
        raise Error, (data['message'].presence || "目标服务器响应异常（HTTP #{response.code}）")
      end
      data
    rescue Error
      raise
    rescue StandardError => e
      raise Error, "连接目标服务器失败：#{e.message}"
    end

    def push!(package_path, options = {})
      raise Error, '迁移文件不存在' unless package_path.present? && File.file?(package_path)

      uri = endpoint('project_migrations/api/import')
      request = Net::HTTP::Post.new(uri)
      apply_headers(request)

      fields = {
        'identifier_conflict' => (options[:identifier_conflict] || options['identifier_conflict'] || 'rename').to_s,
        'create_missing_users' => truthy(options[:create_missing_users] || options['create_missing_users']) ? '1' : '0',
        'create_missing_config' => truthy(options[:create_missing_config] || options['create_missing_config']) ? '1' : '0',
        'rewrite_issue_refs' => truthy(options[:rewrite_issue_refs] || options['rewrite_issue_refs']) ? '1' : '0'
      }

      file = File.open(package_path, 'rb')
      form = [
        ['package', file, { filename: "redmine-migration-#{Time.now.strftime('%Y%m%d%H%M%S')}.zip",
                            content_type: 'application/zip' }]
      ]
      fields.each { |key, value| form << [key, value] }
      form << ['options', JSON.generate(fields)]
      request.set_form(form, 'multipart/form-data')

      response = perform(uri, request, open_timeout: 15, read_timeout: 600)
      data = parse_json(response)
      unless response.is_a?(Net::HTTPSuccess) && data['success']
        raise Error, (data['message'].presence || "目标服务器导入失败（HTTP #{response.code}）")
      end
      data
    rescue Error
      raise
    rescue StandardError => e
      raise Error, "推送迁移文件失败：#{e.message}"
    ensure
      file&.close
    end

    private

    def normalize_base_url(url)
      value = url.to_s.strip
      raise Error, '目标服务器地址不能为空' if value.blank?

      value = "http://#{value}" unless value.match?(%r{\Ahttps?://}i)
      value = value.sub(%r{/projects/?\z}i, '').sub(%r{/+\z}, '')
      uri = URI.parse(value)
      raise Error, '目标服务器地址格式无效' unless uri.host

      default_port = uri.scheme == 'https' ? 443 : 80
      port_part = uri.port && uri.port != default_port ? ":#{uri.port}" : ''
      "#{uri.scheme}://#{uri.host}#{port_part}"
    rescue URI::InvalidURIError
      raise Error, '目标服务器地址格式无效'
    end

    def endpoint(path)
      URI.join("#{base_url}/", path)
    end

    def apply_headers(request)
      request['X-Redmine-API-Key'] = api_key if api_key.present?
      request['Accept'] = 'application/json'
      request['User-Agent'] = 'Redmine-Project-Migrator'
      # Avoid ngrok free-tier browser interstitial for machine-to-machine requests.
      request['ngrok-skip-browser-warning'] = 'true'
    end

    def perform(uri, request, open_timeout:, read_timeout:)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = open_timeout
      http.read_timeout = read_timeout
      http.write_timeout = 300 if http.respond_to?(:write_timeout=)
      http.start { |conn| conn.request(request) }
    end

    def parse_json(response)
      body = response.body.to_s
      return {} if body.blank?

      JSON.parse(body)
    rescue JSON::ParserError
      raise Error, "目标服务器返回了非 JSON 内容（HTTP #{response.code}）：#{body[0, 200]}"
    end

    def truthy(value)
      [true, 1, '1', 'true', 'on', 'yes', '是'].include?(value)
    end
  end
end