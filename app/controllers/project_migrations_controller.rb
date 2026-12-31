# frozen_string_literal: true

require 'fileutils'

class ProjectMigrationsController < ApplicationController
  before_action :require_admin

  def index
    @projects = Project.order(:lft, :id).to_a
    @settings = plugin_settings
    @default_target_url = @settings['target_url'].to_s
    @default_target_api_key = @settings['target_api_key'].to_s
  end

  def export
    project = Project.find_by(id: params[:project_id]) || Project.find_by(identifier: params[:project_identifier])
    raise ProjectMigrator::Error, l(:error_project_migrator_project_not_found) unless project

    include_subprojects = bool_param(params[:include_subprojects], true)
    include_wiki_docs = bool_param(params[:include_wiki_docs], true)

    exporter = ProjectMigrator::Exporter.new(
      project: project,
      include_subprojects: include_subprojects,
      include_wiki_docs: include_wiki_docs
    )
    payload, files = exporter.export
    zip_path = ProjectMigrator::Packager.build_zip(payload: payload, files: files)

    if push_requested?
      target_url = params[:target_url].presence || plugin_settings['target_url'].presence
      target_api_key = params[:target_api_key].presence || plugin_settings['target_api_key'].presence
      raise ProjectMigrator::Error, '请填写目标服务器地址' if target_url.blank?
      raise ProjectMigrator::Error, '请填写目标服务器管理员 API 密钥' if target_api_key.blank?

      result = ProjectMigrator::RemoteClient.new(target_url, target_api_key).push!(zip_path, import_options)
      @result = result.merge('success' => true)
      @result['message'] ||= l(:notice_project_migrator_pushed)
      @project = project
      render :result
    else
      send_data File.binread(zip_path),
                filename: "redmine-project-#{project.identifier}-#{Time.now.strftime('%Y%m%d%H%M%S')}.zip",
                type: 'application/zip',
                disposition: 'attachment'
    end
  rescue ProjectMigrator::Error => e
    flash.now[:error] = e.message
    @result = { 'success' => false, 'message' => e.message }
    render :result, status: :ok
  ensure
    FileUtils.rm_f(zip_path) if defined?(zip_path) && zip_path.present? && File.exist?(zip_path)
  end

  def import
    uploaded = params[:package] || params[:file] || params[:archive]
    raise ProjectMigrator::Error, l(:error_project_migrator_invalid_package) unless uploaded.present?

    archive_path = uploaded.respond_to?(:tempfile) ? uploaded.tempfile.path : uploaded.path
    raise ProjectMigrator::Error, l(:error_project_migrator_invalid_package) if archive_path.blank? || !File.file?(archive_path)

    @result = ProjectMigrator::Importer.new(
      archive_path: archive_path,
      identifier_conflict: import_options[:identifier_conflict],
      create_missing_users: import_options[:create_missing_users],
      create_missing_config: import_options[:create_missing_config],
      rewrite_issue_refs: import_options[:rewrite_issue_refs]
    ).run
    @result['message'] ||= l(:notice_project_migrator_imported)
    @project = nil
    render :result
  rescue ProjectMigrator::Error => e
    flash.now[:error] = e.message
    @result = { 'success' => false, 'message' => e.message }
    render :result, status: :ok
  end

  private

  def plugin_settings
    Setting.plugin_redmine_project_migrator || {}
  rescue StandardError
    {}
  end

  def bool_param(value, default)
    return default if value.nil?

    [true, 1, '1', 'true', 'on', 'yes', '是'].include?(value)
  end

  def push_requested?
    params[:delivery].to_s == 'push' || params[:commit].to_s == 'push' ||
      params[:commit].to_s == l(:label_project_migrator_push)
  end

  def import_options
    @import_options ||= begin
      raw = params[:options]
      options = case raw
                when ActionController::Parameters then raw.to_unsafe_h
                when Hash then raw
                when String then JSON.parse(raw) rescue {}
                else {}
                end
      options = {} unless options.is_a?(Hash)
      scope = params[:import].respond_to?(:to_unsafe_h) ? params[:import].to_unsafe_h : {}
      options = scope.merge(options) if scope.is_a?(Hash)

      {
        identifier_conflict: (params[:identifier_conflict].presence || options['identifier_conflict'].presence ||
                              options['conflict_action'].presence || 'rename').to_s == 'fail' ? 'fail' : 'rename',
        create_missing_users: bool_param(value_from(params, options, 'create_missing_users'), true),
        create_missing_config: bool_param(value_from(params, options, 'create_missing_config'), true),
        rewrite_issue_refs: bool_param(value_from(params, options, 'rewrite_issue_refs'), false)
      }
    end
  end

  def value_from(params_hash, options, key)
    return params_hash[key] if params_hash.key?(key)
    return options[key] if options.key?(key)
    return options[key.to_sym] if options.key?(key.to_sym)

    nil
  end
end