# frozen_string_literal: true

require 'tempfile'
require 'base64'
require 'fileutils'

class ProjectMigrationsApiController < ApplicationController
  skip_before_action :verify_authenticity_token, raise: false
  skip_before_action :check_if_login_required, raise: false
  skip_before_action :session_expiration, raise: false
  skip_before_action :check_password_change, raise: false
  skip_before_action :check_twofa_activation, raise: false

  before_action :authenticate_api_user!

  def ping
    render json: {
      ok: true,
      success: true,
      message: 'pong',
      plugin: 'redmine_project_migrator',
      host: request.host,
      version: RedmineProjectMigrator::VERSION,
      format: RedmineProjectMigrator::FORMAT_NAME,
      format_version: RedmineProjectMigrator::FORMAT_VERSION,
      redmine_version: Redmine::VERSION.to_s
    }
  end

  def import
    uploaded = params[:package] || params[:file] || params[:archive] || params.dig(:import, :package)
    temp_path = nil
    archive_path = nil

    if uploaded.present?
      archive_path = uploaded.respond_to?(:tempfile) ? uploaded.tempfile.path : uploaded.path
    end

    if archive_path.blank?
      raw = request.raw_post.to_s
      if raw.start_with?("PK\x03\x04".b) || request.media_type.to_s.include?('zip')
        temp = Tempfile.new(['redmine-migration-api-', '.zip'])
        temp.binmode
        temp.write(raw)
        temp.close
        temp_path = temp.path
        archive_path = temp.path
      end
    end

    if archive_path.blank? || !File.file?(archive_path)
      render json: { success: false, message: '未提供迁移文件' }, status: :unprocessable_entity
      return
    end

    options = api_options
    result = ProjectMigrator::Importer.new(
      archive_path: archive_path,
      identifier_conflict: options[:identifier_conflict],
      create_missing_users: options[:create_missing_users],
      create_missing_config: options[:create_missing_config],
      rewrite_issue_refs: options[:rewrite_issue_refs]
    ).run

    result = result.merge(
      'ok' => true,
      'host' => request.host,
      'target_url' => request.base_url,
      'project_url' => result['projects'].first.present? ? "#{request.base_url}/projects/#{result['projects'].first['identifier']}" : nil
    )
    result['projects'].each do |project|
      project['project_url'] = "#{request.base_url}/projects/#{project['identifier']}"
    end
    render json: result, status: :ok
  rescue ProjectMigrator::Error => e
    render json: { ok: false, success: false, message: e.message, warnings: [], errors: [e.message] }, status: :unprocessable_entity
  rescue StandardError => e
    logger.error("Project Migrator API import failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(10)&.join("\n")}") if logger
    render json: { ok: false, success: false, message: "导入失败：#{e.message}", warnings: [], errors: ["导入失败：#{e.message}"] }, status: :internal_server_error
  ensure
    if temp_path.present? && File.exist?(temp_path)
      FileUtils.rm_f(temp_path)
    end
  end

  private

  def authenticate_api_user!
    key = request.headers['X-Redmine-API-Key'].presence || params[:key].presence || params[:api_key].presence
    if key.blank? && request.authorization.to_s.match?(/\ABasic /i)
      credentials = Base64.decode64(request.authorization.to_s.sub(/\ABasic\s+/i, '')).split(':', 2)
      key = credentials.first.presence
    end

    user = key.present? ? User.find_by_api_key(key) : nil
    if user.nil? || !user.admin? || !user.active?
      render json: { ok: false, success: false, message: 'API 密钥无效或未提供', warnings: [], errors: ['API 密钥无效或未提供'] }, status: :unauthorized
      return
    end

    @api_user = user
    User.current = user
  end

  def api_options
    raw = params[:options]
    options = case raw
              when ActionController::Parameters then raw.to_unsafe_h
              when Hash then raw
              when String then JSON.parse(raw) rescue {}
              else {}
              end
    options = {} unless options.is_a?(Hash)

    header_options = begin
      JSON.parse(request.headers['X-Migrator-Options'].to_s)
    rescue StandardError
      {}
    end
    header_options = {} unless header_options.is_a?(Hash)
    options = header_options.merge(options)

    scope = params[:import].respond_to?(:to_unsafe_h) ? params[:import].to_unsafe_h : {}
    options = scope.merge(options) if scope.is_a?(Hash)

    {
      identifier_conflict: (params[:identifier_conflict].presence || options['identifier_conflict'].presence ||
                            options['conflict_action'].presence || 'rename').to_s == 'fail' ? 'fail' : 'rename',
      create_missing_users: bool_value(value_from(params, options, 'create_missing_users'), true),
      create_missing_config: bool_value(value_from(params, options, 'create_missing_config'), true),
      rewrite_issue_refs: bool_value(value_from(params, options, 'rewrite_issue_refs'), false)
    }
  end

  def value_from(params_hash, options, key)
    return params_hash[key] if params_hash.key?(key)
    return options[key] if options.key?(key)
    return options[key.to_sym] if options.key?(key.to_sym)

    nil
  end

  def bool_value(value, default)
    return default if value.nil?

    [true, 1, '1', 'true', 'on', 'yes', '是'].include?(value)
  end
end