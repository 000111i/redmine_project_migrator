# frozen_string_literal: true

require 'digest'
require 'securerandom'
require 'time'
require 'date'
require 'set'
require 'zlib'
require 'fileutils'

module ProjectMigrator
  class Importer
    def initialize(archive_path:, identifier_conflict: 'rename', create_missing_users: true,
                   create_missing_config: true, rewrite_issue_refs: false,
                   preserve_issue_ids: true)
      @archive_path = archive_path
      @identifier_conflict = identifier_conflict.to_s == 'fail' ? 'fail' : 'rename'
      @create_missing_users = truthy?(create_missing_users)
      @create_missing_config = truthy?(create_missing_config)
      @rewrite_issue_refs = truthy?(rewrite_issue_refs)
      @preserve_issue_ids = truthy?(preserve_issue_ids)

      @stats = Hash.new(0)
      @created_files = []
      @renamed_projects = []
      @imported_projects = []
      @source_project_identifiers = {}
      @project_by_identifier = {}
      @project_by_source_id = {}
      @project_by_source_identifier = {}
      @source_project_index = {}
      @user_by_source_id = {}
      @user_by_login = {}
      @group_by_source_id = {}
      @group_by_name = {}
      @principal_by_source_id = {}
      @role_by_source_id = {}
      @role_by_name = {}
      @tracker_by_source_id = {}
      @tracker_by_name = {}
      @status_by_source_id = {}
      @status_by_name = {}
      @enumeration_by_source_id = {}
      @enumeration_by_type_name = {}
      @cf_by_source_id = {}
      @cf_by_type_name = {}
      @cf_by_name = {}
      @issue_by_source_id = {}
      @issue_category_by_key = {}
      @version_by_key = {}
      @wiki_page_by_key = {}
      @board_by_source_id = {}
      @board_by_key = {}
      @message_by_source_id = {}
      @news_by_source_id = {}
      @document_by_key = {}
      @query_by_source_id = {}
      @query_by_key = {}
      @pending_journals = []
      @issue_tree_sort_keys = {}
      @created_users = []
      @created_reference = Hash.new { |h, k| h[k] = [] }
      @cf_project_links = Hash.new { |h, k| h[k] = [] }
      @admin_user = User.where(admin: true).order(:id).first || User.first
    end

    def run
      packager = nil
      begin
        packager = Packager.new(@archive_path)
        @current_packager = packager
        @data = normalize_data(packager)
        validate_package!

        ActiveRecord::Base.transaction do
          import_all!
        end

        build_result
      rescue ProjectMigrator::Error
        cleanup_created_files
        raise
      rescue ActiveRecord::RecordInvalid => e
        cleanup_created_files
        message = e.record&.errors&.full_messages&.join('；').presence || e.message
        raise ProjectMigrator::Error, "导入失败：#{message}"
      rescue StandardError => e
        cleanup_created_files
        raise ProjectMigrator::Error, "导入失败：#{e.class}: #{e.message}"
      ensure
        @current_packager = nil
        packager&.cleanup
      end
    end

    private

    def truthy?(value)
      [true, 1, '1', 'true', 'on', 'yes', '是'].include?(value)
    end

    # ---------- package normalization ----------

    def normalize_data(packager)
      primary = deep_stringify(packager.primary_data || {})
      manifest = deep_stringify(packager.manifest || {})

      if primary['data'].is_a?(Hash) && !primary.key?('projects') && !primary.key?('issues')
        inner = primary['data']
        metadata = primary.except('data', '__entry_name')
        primary = inner.merge(metadata)
      elsif primary['package'].is_a?(Hash) && !primary.key?('projects')
        inner = primary['package']
        primary = inner.merge(primary.except('package', '__entry_name'))
      end

      manifest.each do |key, value|
        primary[key] = value if primary[key].blank? && key != 'files'
      end
      primary.delete('__entry_name')

      if ProjectMigrator::LegacyAdapter.legacy?(primary)
        primary = ProjectMigrator::LegacyAdapter.new(primary).convert
      end

      # Merge additional JSON documents if a producer split metadata and payload.
      packager.json_documents.each do |doc|
        doc = deep_stringify(doc)
        next if doc.equal?(packager.primary_data) || doc.equal?(packager.manifest)

        next unless doc['data'].is_a?(Hash) || doc['projects'].is_a?(Array) || doc['project'].is_a?(Hash)

        candidate = doc['data'].is_a?(Hash) ? doc['data'].merge(doc.except('data', '__entry_name')) : doc
        candidate.each do |key, value|
          primary[key] = value if primary[key].blank?
        end
      end

      # Single-project producers may use "project" instead of "projects".
      if !primary['projects'].is_a?(Array) || primary['projects'].empty?
        single = primary['project']
        if single.is_a?(Hash)
          primary['projects'] = [single]
        elsif single.present?
          primary['projects'] = []
        end
      end
      primary['projects'] = [] unless primary['projects'].is_a?(Array)

      normalize_projects_nested!(primary)
      normalize_principals!(primary)
      normalize_custom_fields_aliases!(primary)
      normalize_issues_nested!(primary)
      normalize_attachments_nested!(primary)
      primary
    end

    def normalize_projects_nested!(root)
      project_keys = %w[members issue_categories versions wiki_pages documents news boards time_entries queries issues]
      root['projects'].each do |project|
        next unless project.is_a?(Hash)

        identifier = hget(project, 'identifier', 'project_identifier', 'slug')
        project['identifier'] ||= identifier if identifier.present?
        project_keys.each do |key|
          nested = project[key]
          next unless nested.is_a?(Array) && nested.any?
          next if root[key].is_a?(Array) && root[key].any?

          root[key] = nested.map do |entry|
            next entry unless entry.is_a?(Hash)

            entry = entry.dup
            if key == 'issues' || key == 'members' || key == 'issue_categories' ||
               key == 'versions' || key == 'wiki_pages' || key == 'documents' ||
               key == 'news' || key == 'boards' || key == 'time_entries' || key == 'queries'
              entry['project'] ||= identifier
            end
            entry
          end
        end
      end
    end

    def normalize_principals!(root)
      principals = root['principals']
      return unless principals.is_a?(Array)

      users = root['users'].is_a?(Array) ? root['users'] : []
      groups = root['groups'].is_a?(Array) ? root['groups'] : []
      principals.each do |p|
        next unless p.is_a?(Hash)

        if p['type'].to_s == 'Group'
          groups << p
        else
          users << p
        end
      end
      root['users'] = users
      root['groups'] = groups
    end

    def normalize_custom_fields_aliases!(root)
      %w[issue_statuses statuses issue_priorities priorities].each do |key|
        root[key] = [] unless root[key].is_a?(Array)
      end
      if root['statuses'].empty? && root['issue_statuses'].any?
        root['statuses'] = root['issue_statuses']
      end
      if root['issue_statuses'].empty? && root['statuses'].any?
        root['issue_statuses'] = root['statuses']
      end
      %w[trackers roles custom_fields users groups issues issue_relations issues_relations wiki_pages wiki_redirects documents news boards time_entries queries attachments enumerations members issue_categories versions workflows].each do |key|
        root[key] = [] unless root[key].is_a?(Array)
      end
    end

    def normalize_issues_nested!(root)
      root['issues'] ||= []
      root['issues'].each_with_index do |issue, index|
        next unless issue.is_a?(Hash)

        issue['__index'] ||= index
        issue['id'] ||= "idx-#{index}" if issue['id'].blank?
        issue['journals'] = [] unless issue['journals'].is_a?(Array)
      end
    end

    def normalize_attachments_nested!(root)
      attachments = root['attachments'].is_a?(Array) ? root['attachments'] : []
      existing_keys = {}
      attachments.each { |a| existing_keys[attachment_identity(a)] = true if a.is_a?(Hash) }

      add_if_missing = lambda do |descriptor, ctype, cref|
        return unless descriptor.is_a?(Hash)

        descriptor = descriptor.dup
        descriptor['container_type'] ||= ctype
        descriptor['container_ref'] ||= cref
        key = attachment_identity(descriptor)
        return if existing_keys[key]

        existing_keys[key] = true
        attachments << descriptor
      end

      root['issues'].each do |issue|
        next unless issue.is_a?(Hash) && issue['attachments'].is_a?(Array)

        cref = { 'project' => issue['project'], 'issue_id' => issue['id'] }
        issue['attachments'].each { |a| add_if_missing.call(a, 'Issue', cref) }
      end
      root['versions'].each do |version|
        next unless version.is_a?(Hash) && version['attachments'].is_a?(Array)

        cref = { 'project' => version['project'], 'version' => hget(version, 'name', 'version') }
        version['attachments'].each { |a| add_if_missing.call(a, 'Version', cref) }
      end
      root['wiki_pages'].each do |page|
        next unless page.is_a?(Hash) && page['attachments'].is_a?(Array)

        cref = { 'project' => page['project'], 'wiki_page' => page['title'] }
        page['attachments'].each { |a| add_if_missing.call(a, 'WikiPage', cref) }
      end
      root['documents'].each do |doc|
        next unless doc.is_a?(Hash) && doc['attachments'].is_a?(Array)

        cref = { 'project' => doc['project'], 'document' => doc['title'] }
        doc['attachments'].each { |a| add_if_missing.call(a, 'Document', cref) }
      end
      root['news'].each do |news|
        next unless news.is_a?(Hash) && news['attachments'].is_a?(Array)

        cref = { 'project' => news['project'], 'news_id' => news['id'] }
        news['attachments'].each { |a| add_if_missing.call(a, 'News', cref) }
      end
      root['projects'].each do |project|
        next unless project.is_a?(Hash) && project['attachments'].is_a?(Array)

        cref = { 'project' => project['identifier'] || project['id'] }
        project['attachments'].each { |a| add_if_missing.call(a, 'Project', cref) }
      end
      root['boards'].each do |board|
        next unless board.is_a?(Hash)

        messages = board['messages'].is_a?(Array) ? board['messages'] : []
        messages.each do |message|
          next unless message.is_a?(Hash) && message['attachments'].is_a?(Array)

          cref = { 'project' => board['project'], 'board' => board['name'], 'message_id' => message['id'] }
          message['attachments'].each { |a| add_if_missing.call(a, 'Message', cref) }
        end
      end

      root['attachments'] = attachments
    end

    def attachment_identity(descriptor)
      descriptor = descriptor.dup
      descriptor.delete('file_entry')
      descriptor.delete('entry')
      descriptor.delete('zip_path')
      descriptor.delete('path')
      [descriptor['id'], descriptor['filename'], descriptor['container_type'], descriptor['container_ref']].inspect
    end

    def deep_stringify(value)
      case value
      when Hash
        value.each_with_object({}) { |(k, v), h| h[k.to_s] = deep_stringify(v) }
      when Array
        value.map { |v| deep_stringify(v) }
      else
        value
      end
    end

    def validate_package!
      format = @data['format'].presence || @data.dig('manifest', 'format')
      if format.present? && format.to_s != ProjectMigrator::FORMAT_NAME
        raise ProjectMigrator::Error, "不支持的迁移文件格式：#{format}"
      end
      version = (@data['format_version'] || @data.dig('manifest', 'format_version')).to_i
      if version.positive? && version > ProjectMigrator::FORMAT_VERSION
        raise ProjectMigrator::Error, "不支持的迁移文件版本：#{version}"
      end
      if @data['projects'].empty?
        raise ProjectMigrator::Error, '迁移包中没有项目数据'
      end
    end

    # ---------- import pipeline ----------

    def import_all!
      build_source_project_index!
      import_statuses!
      import_trackers!
      import_enumerations!
      import_roles!
      import_settings!
      import_workflows!
      import_custom_fields!
      import_users_and_groups!
      import_projects!
      apply_custom_field_project_links!
      import_members!
      import_issue_categories!
      import_versions!
      import_wiki!
      import_documents!
      import_news!
      import_boards_and_messages!
      import_issues!
      import_issue_relations!
      import_time_entries!
      import_queries!
      import_attachments!
      finalize_project_defaults!
      normalize_unresolved_journal_project_refs!
      @stats['projects'] = @imported_projects.size
    end

    def build_source_project_index!
      @source_project_index = list('project_index').each_with_object({}) do |raw, map|
        next unless raw.is_a?(Hash)

        id = raw['id'].to_s
        identifier = raw['identifier'].to_s
        next if id.blank? || identifier.blank?

        map[id] = identifier
      end
    end

    # Journal details may point at a source project outside the exported
    # subtree (for example an issue that was moved from another project).
    # If that project is migrated later, rewrite the still-unresolved source
    # id once its target project exists. Skip when the numeric id already
    # belongs to a target project to avoid clobbering a valid reference.
    def normalize_unresolved_journal_project_refs!
      return unless defined?(JournalDetail)

      @project_by_source_id.each do |source_id, target_project|
        next unless source_id.to_s.match?(/\A\d+\z/)
        next if source_id.to_s == target_project.id.to_s
        next if Project.where(id: source_id.to_i).exists?

        JournalDetail.where(prop_key: 'project_id')
                     .where('old_value = :sid OR value = :sid', sid: source_id.to_s)
                     .find_each do |detail|
          updates = {}
          updates[:old_value] = target_project.id.to_s if detail.old_value == source_id.to_s
          updates[:value] = target_project.id.to_s if detail.value == source_id.to_s
          detail.update_columns(updates) if updates.any?
        end
      end
    end

    def import_statuses!
      list('issue_statuses').each do |raw|
        next unless raw.is_a?(Hash)

        name = hget(raw, 'name')
        next if name.blank?

        status = IssueStatus.find_by(name: name)
        if status.nil? && @create_missing_config
          status = IssueStatus.create!(
            name: name,
            is_closed: bool_attr(raw, 'is_closed', false),
            position: raw['position'].to_i,
            default_done_ratio: raw['default_done_ratio'].presence&.to_i,
            description: raw['description']
          )
          @stats['issue_statuses_created'] += 1
            @created_reference['issue_statuses'] << status.name
        end
        next unless status

        map_source_id(@status_by_source_id, raw['id'], status)
        @status_by_name[name.downcase] = status
      end
    end

    def import_trackers!
      list('trackers').each do |raw|
        next unless raw.is_a?(Hash)

        name = hget(raw, 'name')
        next if name.blank?

        default_status = resolve_status(hget(raw, 'default_status', 'default_status_name'))
        attrs = {
          position: raw['position'].to_i,
          is_in_roadmap: bool_attr(raw, 'is_in_roadmap', true),
          fields_bits: raw['fields_bits'].to_i,
          default_status: default_status,
          description: raw['description'],
          private_by_default: bool_attr(raw, 'private_by_default', false)
        }
        tracker = Tracker.find_by(name: name)
        if tracker.nil? && @create_missing_config
          tracker = Tracker.new(attrs.merge(name: name))
          tracker.save!
          @stats['trackers_created'] += 1
          @created_reference['trackers'] << tracker.name
        elsif tracker && @create_missing_config
          # Existing trackers must also follow the source setup (position,
          # description, default status, flags), not just be created once.
          tracker.assign_attributes(attrs)
          tracker.save! if tracker.changed?
        end
        next unless tracker

        map_source_id(@tracker_by_source_id, raw['id'], tracker)
        @tracker_by_name[name.downcase] = tracker
      end
    end

    def import_enumerations!
      all = list('enumerations')
      if all.empty?
        all = list('issue_priorities') + list('priorities')
      end
      all.each do |raw|
        next unless raw.is_a?(Hash)

        type = hget(raw, 'type', 'class', 'sti_type').presence || 'IssuePriority'
        klass = type.safe_constantize
        next unless klass && klass <= Enumeration

        name = hget(raw, 'name')
        next if name.blank?

        project = nil
        if raw['project'].present? && klass == TimeEntryActivity
          project = resolve_project(raw['project'])
        end
        scope = klass.where(name: name)
        scope = project ? scope.where(project_id: [project.id, nil]) : scope.where(project_id: nil)
        enum = scope.order(Arel.sql('project_id IS NULL')).first

        if enum.nil? && @create_missing_config
          enum = klass.new(
            name: name,
            position: raw['position'].to_i,
            is_default: bool_attr(raw, 'is_default', false),
            active: bool_attr(raw, 'active', true),
            project_id: (klass == TimeEntryActivity && project ? project.id : nil)
          )
          enum.save!(validate: false)
          # Active/position may be mass-assignment protected on Enumeration in some versions.
          enum.update_columns(
            position: raw['position'].to_i,
            is_default: bool_attr(raw, 'is_default', false),
            active: bool_attr(raw, 'active', true),
            project_id: (klass == TimeEntryActivity && project ? project.id : nil)
          )
          @stats['enumerations_created'] += 1
          key = case klass.name
                when 'IssuePriority' then 'issue_priorities'
                when 'TimeEntryActivity' then 'time_entry_activities'
                when 'DocumentCategory' then 'document_categories'
                else 'enumerations'
                end
          @created_reference[key] << enum.name
        end
        next unless enum

        map_source_id(@enumeration_by_source_id, raw['id'], enum)
        @enumeration_by_type_name["#{klass.name}:#{name.downcase}"] = enum
        @enumeration_by_type_name["#{klass.name}:#{name.downcase}:#{project&.id}"] = enum if project
      end
    end

    def import_roles!
      list('roles').each do |raw|
        next unless raw.is_a?(Hash)

        name = hget(raw, 'name')
        next if name.blank?

        builtin = raw['builtin'].to_i
        role = Role.find_by(name: name)
        role ||= Role.where(builtin: builtin).first if builtin.positive?

        attrs = {
          position: raw['position'].to_i,
          assignable: bool_attr(raw, 'assignable', false),
          permissions: Array(raw['permissions']).map(&:to_sym),
          issues_visibility: raw['issues_visibility'].presence || 'default',
          users_visibility: raw['users_visibility'].presence || 'members_of_visible_projects',
          time_entries_visibility: raw['time_entries_visibility'].presence || 'all',
          all_roles_managed: bool_attr(raw, 'all_roles_managed', true)
        }
        attrs[:settings] = raw['settings'] if raw.key?('settings')

        if role.nil? && @create_missing_config
          role = Role.new(attrs.merge(name: name, builtin: builtin))
          role.save!
          @stats['roles_created'] += 1
          @created_reference['roles'] << role.name
        elsif role && @create_missing_config
          # Built-in roles (Non member / Anonymous) and roles that already
          # existed on the target need their permissions synchronised too.
          before = role.attributes.slice('permissions', 'issues_visibility', 'users_visibility',
                                         'time_entries_visibility', 'all_roles_managed', 'position',
                                         'assignable', 'settings')
          role.assign_attributes(attrs)
          if role.changed?
            role.save!
            @stats['roles_updated'] += 1
          end
        end
        next unless role

        map_source_id(@role_by_source_id, raw['id'], role)
        @role_by_name[name.downcase] = role
      end
    end

    def import_settings!
      settings = @data['settings']
      return unless settings.is_a?(Hash) && @create_missing_config

      if settings['default_language'].present? &&
         Setting.default_language.to_s != settings['default_language'].to_s
        Setting.default_language = settings['default_language'].to_s
        @stats['settings_updated'] += 1
      end

      role = nil
      if settings['new_project_user_role'].present?
        role = resolve_role(settings['new_project_user_role'])
      end
      if role.nil? && settings['new_project_user_role_id'].present?
        role = Role.find_by(id: settings['new_project_user_role_id'].to_i)
      end
      if role && Setting.new_project_user_role_id.to_s != role.id.to_s
        Setting.new_project_user_role_id = role.id.to_s
        @stats['settings_updated'] += 1
      end

      ProjectMigrator::MIGRATABLE_SETTING_KEYS.each do |name|
        next unless settings.key?(name)

        value = settings[name]
        value = value.deep_symbolize_keys if value.is_a?(Hash)
        current = begin
          Setting[name]
        rescue StandardError
          nil
        end
        next if current == value

        begin
          Setting[name] = value
          @stats['settings_updated'] += 1
        rescue StandardError => e
          raise ProjectMigrator::Error, "导入设置 #{name} 失败：#{e.message}"
        end
      end
    end

    def import_workflows!
      # The package contains every workflow rule of the source roles/trackers.
      # Rebuild these combinations so stale target rules are not left behind.
      package_tracker_ids = list('trackers').filter_map { |raw| resolve_tracker(raw)&.id }.uniq
      package_role_ids = list('roles').filter_map { |raw| resolve_role(raw)&.id }.uniq
      if package_tracker_ids.any? && package_role_ids.any?
        WorkflowTransition.where(tracker_id: package_tracker_ids, role_id: package_role_ids).delete_all
        WorkflowPermission.where(tracker_id: package_tracker_ids, role_id: package_role_ids).delete_all
      end

      list('workflows').each do |raw|
        next unless raw.is_a?(Hash)

        tracker = resolve_tracker(raw['tracker'])
        role = resolve_role(raw['role'])
        old_status = resolve_status(raw['old_status'])
        new_status = resolve_status(raw['new_status'])

        if raw['type'].to_s == 'WorkflowPermission'
          field_name = raw['field_name'].to_s
          next if tracker.nil? || role.nil? || old_status.nil? || field_name.blank?

          attrs = {
            tracker_id: tracker.id,
            role_id: role.id,
            old_status_id: old_status.id,
            field_name: field_name
          }
          permission = WorkflowPermission.find_or_initialize_by(attrs)
          permission.rule = (raw['rule'].presence || 'readonly').to_s
          begin
            permission.save!
          rescue ActiveRecord::RecordInvalid
            permission.update_columns(rule: permission.rule)
          end
        else
          next unless tracker && role && old_status && new_status

          attrs = {
            tracker_id: tracker.id,
            role_id: role.id,
            old_status_id: old_status.id,
            new_status_id: new_status.id
          }
          transition = WorkflowTransition.find_or_initialize_by(attrs)
          transition.author = bool_attr(raw, 'author', false)
          transition.assignee = bool_attr(raw, 'assignee', false)
          begin
            transition.save!
          rescue ActiveRecord::RecordInvalid
            transition.update_columns(author: transition.author, assignee: transition.assignee)
          end
        end
        @stats['workflows'] += 1
      end
    end

    def import_custom_fields!
      list('custom_fields').each do |raw|
        next unless raw.is_a?(Hash)

        name = hget(raw, 'name')
        type_name = normalize_cf_type(hget(raw, 'type', 'class_name', 'klass'))
        klass = type_name&.safe_constantize
        next unless name.present? && klass && klass <= CustomField

        cf = @cf_by_type_name["#{klass.name}:#{name.downcase}"] || klass.find_by(name: name)
        if cf.nil? && @create_missing_config
          cf = klass.new
          cf.name = name
          cf.field_format = hget(raw, 'field_format', 'format').presence || 'string'
          if cf.respond_to?(:possible_values=)
            desired_values = raw['possible_values'].nil? ? nil : Array(raw['possible_values'])
            cf.write_attribute(:possible_values, desired_values)
          end
          %w[regexp min_length max_length is_required is_for_all is_filter position searchable default_value].each do |attr|
            cf.send("#{attr}=", raw[attr]) if cf.respond_to?("#{attr}=") && raw.key?(attr)
          end
          %w[editable visible multiple description].each do |attr|
            cf.send("#{attr}=", raw[attr]) if cf.respond_to?("#{attr}=") && raw.key?(attr)
          end
          if raw['format_store'].is_a?(Hash) && cf.respond_to?(:format_store=)
            cf.format_store = cf.format_store.merge(raw['format_store'])
          end
          cf.save!
          @stats['custom_fields_created'] += 1
          @created_reference['custom_fields'] << cf.name
        end
        next unless cf

        if raw.key?('possible_values') && cf.respond_to?(:possible_values=)
          desired_values = raw['possible_values'].nil? ? nil : Array(raw['possible_values'])
          if cf.read_attribute(:possible_values) != desired_values
            cf.write_attribute(:possible_values, desired_values)
            cf.save!
          end
        end

        map_source_id(@cf_by_source_id, raw['id'], cf)
        @cf_by_type_name["#{klass.name}:#{name.downcase}"] = cf
        @cf_by_name[name.downcase] = cf

        roles = Array(raw['roles']).filter_map { |r| resolve_role(r) }
        if cf.respond_to?(:roles) && roles.any?
          cf.roles = (cf.roles.to_a + roles).uniq
        end

        trackers = Array(raw['trackers']).filter_map { |t| resolve_tracker(t) }
        if cf.respond_to?(:trackers) && trackers.any?
          cf.trackers = (cf.trackers.to_a + trackers).uniq
        end

        Array(raw['projects']).each do |project_ref|
          ident = ref_project_identifier(project_ref)
          @cf_project_links[cf.id] << ident if ident.present?
        end
      end
    end

    def apply_custom_field_project_links!
      @cf_project_links.each do |cf_id, identifiers|
        cf = CustomField.find_by(id: cf_id)
        next unless cf && cf.respond_to?(:projects)

        projects = identifiers.uniq.filter_map { |ident| resolve_project(ident) }
        next if projects.empty?

        cf.projects = (cf.projects.to_a + projects).uniq
      end
    end

    def import_users_and_groups!
      users = list('users').dup
      groups = list('groups').dup
      list('principals').each do |p|
        next unless p.is_a?(Hash)

        p['type'].to_s == 'Group' ? groups << p : users << p
      end

      users.each do |raw|
        next unless raw.is_a?(Hash)

        login = hget(raw, 'login', 'username', 'name')
        next if login.blank?

        user = User.find_by(login: login)
        if user.nil?
          if @create_missing_users
            password = "Aa1!#{SecureRandom.hex(8)}"
            user = User.new(
              login: login,
              firstname: hget(raw, 'firstname', 'first_name').presence || login,
              lastname: hget(raw, 'lastname', 'last_name').presence || 'Migrated',
              mail: raw['mail'],
              language: raw['language'],
              status: raw['status'].presence&.to_i || User::STATUS_ACTIVE,
              admin: bool_attr(raw, 'admin', false),
              mail_notification: raw['mail_notification'].presence || 'only_assigned'
            )
            user.password = password
            user.password_confirmation = password
            user.must_change_passwd = true
            begin
              user.save!
            rescue ActiveRecord::RecordInvalid
              # Existing mail/login edge cases: keep the account usable without admin rights.
              user.mail = nil if user.errors[:mail].present?
              user.must_change_passwd = true
              user.save!
            end
            user.update_columns(
              created_on: parse_time(raw['created_on']) || user.created_on,
              updated_on: parse_time(raw['updated_on']) || user.updated_on
            )
            @stats['users_created'] += 1
            @created_users << { 'login' => user.login, 'name' => user.name, 'type' => 'User' }
          else
            next
          end
        elsif bool_attr(raw, 'admin', false) && !user.admin?
          # Keep source administrator privileges in sync for existing users
          # without ever demoting target administrators.
          user.update_column(:admin, true)
          @stats['users_promoted'] += 1
        end

        imported_password_hash = raw['hashed_password'].to_s
        imported_salt = raw['salt'].to_s
        if imported_password_hash.present? && imported_salt.present?
          credential_attrs = {
            hashed_password: imported_password_hash,
            salt: imported_salt,
            must_change_passwd: bool_attr(raw, 'must_change_passwd', false)
          }
          credential_attrs[:passwd_changed_on] = parse_time(raw['passwd_changed_on']) if raw.key?('passwd_changed_on')
          credentials_differ =
            user.hashed_password != credential_attrs[:hashed_password] ||
            user.salt != credential_attrs[:salt] ||
            (raw.key?('must_change_passwd') && user.must_change_passwd != credential_attrs[:must_change_passwd]) ||
            (raw.key?('passwd_changed_on') && user.passwd_changed_on != credential_attrs[:passwd_changed_on])
          if credentials_differ
            user.update_columns(credential_attrs)
            @stats['passwords_synced'] = @stats['passwords_synced'].to_i + 1
          end
        end

        map_source_id(@user_by_source_id, raw['id'], user)
        map_source_id(@principal_by_source_id, raw['id'], user)
        @user_by_login[login.downcase] = user
        apply_custom_values(user, raw['custom_values'])
      end

      groups.each do |raw|
        next unless raw.is_a?(Hash)

        name = hget(raw, 'name', 'lastname', 'login')
        next if name.blank?

        group = Group.find_by(lastname: name) || Group.find_by("LOWER(lastname) = ?", name.downcase)
        if group.nil?
          if @create_missing_users
            group = Group.new
            group.lastname = name
            group.status = raw['status'].presence&.to_i || Principal::STATUS_ACTIVE
            group.save!
            group.update_columns(
              created_on: parse_time(raw['created_on']) || group.created_on,
              updated_on: parse_time(raw['updated_on']) || group.updated_on
            )
            @stats['groups_created'] += 1
            @created_users << { 'login' => group.name, 'name' => group.name, 'type' => 'Group' }
          else
            next
          end
        end

        map_source_id(@group_by_source_id, raw['id'], group)
        map_source_id(@principal_by_source_id, raw['id'], group)
        @group_by_name[name.downcase] = group

        member_logins = Array(raw['user_logins']) + Array(raw['users']).map { |u| ref_login(u) }
        member_logins.compact.uniq.each do |login|
          user = @user_by_login[login.to_s.downcase] || User.find_by(login: login)
          next unless user

          begin
            group.users << user unless group.users.include?(user)
          rescue StandardError
            nil
          end
        end
        apply_custom_values(group, raw['custom_values'])
      end

      # Second pass for groups: users may have been created in any order.
      groups.each do |raw|
        next unless raw.is_a?(Hash) && raw['id'].present?

        group = @group_by_source_id[raw['id'].to_s]
        next unless group

        member_logins = Array(raw['user_logins']) + Array(raw['users']).map { |u| ref_login(u) }
        member_logins.compact.uniq.each do |login|
          user = @user_by_login[login.to_s.downcase] || User.find_by(login: login)
          next unless user

          begin
            group.users << user unless group.users.include?(user)
          rescue StandardError
            nil
          end
        end
      end
    end

    def import_projects!
      raw_projects = list('projects')
      remaining = raw_projects.each_with_index.to_a
      processed = 0
      total = remaining.size
      loop do
        break if remaining.empty?

        progressed = false
        remaining.dup.each do |raw, index|
          parent_ident = project_parent_identifier(raw)
          if parent_ident.present? && !resolve_project(parent_ident) &&
             raw_projects.any? { |p| project_identifier(p).to_s == parent_ident.to_s }
            next
          end

          begin
            import_project!(raw, index)
          rescue ProjectMigrator::Error
            raise
          rescue StandardError => e
            raise ProjectMigrator::Error, "导入项目 #{project_identifier(raw)} 失败：#{e.message}"
          end
          remaining.delete([raw, index])
          processed += 1
          progressed = true
        end
        unless progressed
          raise ProjectMigrator::Error, "项目层级关系无法解析：#{remaining.map { |r, _| project_identifier(r) }.join(', ')}"
        end
      end
    end

    def import_project!(raw, index)
      source_ident = project_identifier(raw).presence || "project-#{index + 1}"
      source_ident = source_ident.to_s.downcase.gsub(/[^a-z0-9\-_]/, '-')
      existing = Project.find_by(identifier: source_ident)

      target_ident = source_ident
      if existing
        if @identifier_conflict == 'fail'
          raise ProjectMigrator::Error, "目标服务器已存在项目标识：#{source_ident}"
        end
        target_ident = unique_identifier(source_ident)
        @renamed_projects << { 'from' => source_ident, 'to' => target_ident }
      end

      parent_ident = project_parent_identifier(raw)
      parent = parent_ident.present? ? resolve_project(parent_ident) : nil
      created_on = parse_time(raw['created_on'])
      updated_on = parse_time(raw['updated_on'])

      project = Project.new
      project.name = hget(raw, 'name').presence || target_ident
      project.identifier = target_ident
      project.description = raw['description']
      project.homepage = raw['homepage']
      project.is_public = bool_attr(raw, 'is_public', true)
      project.status = raw['status'].presence&.to_i || Project::STATUS_ACTIVE
      project.inherit_members = bool_attr(raw, 'inherit_members', false)
      project.parent = parent if parent
      project.created_on = created_on if created_on
      project.save!

      project.update_columns(
        created_on: created_on || project.created_on,
        updated_on: updated_on || project.updated_on
      )

      modules = Array(raw['enabled_modules']).map(&:to_s).reject(&:blank?)
      if modules.any?
        begin
          project.enabled_module_names = modules
        rescue StandardError
          modules.each do |name|
            EnabledModule.find_or_create_by!(project_id: project.id, name: name)
          end
        end
      end

      trackers = Array(raw['trackers']).filter_map { |t| resolve_tracker(t) }
      project.trackers = trackers if trackers.any?

      cfs = Array(raw['issue_custom_fields']).filter_map { |ref| resolve_custom_field_ref(ref, default_type: 'IssueCustomField') }
      project.issue_custom_fields = cfs if cfs.any?

      assigned = resolve_principal(hget(raw, 'default_assigned_to'))
      project.default_assigned_to = assigned if assigned
      project.custom_field_values = {}
      apply_custom_values(project, raw['custom_values'])
      project.save! if project.changed? || project.custom_values.any?(&:changed?)

      @project_by_source_id[raw['id'].to_s] = project if raw['id'].present?
      @project_by_source_identifier[source_ident] = project
      @project_by_identifier[project.identifier] = project
      @source_project_identifiers[source_ident] = project
      @imported_projects << project
      @stats['projects_created'] += 1
    end

    def unique_identifier(base)
      candidate = base
      counter = 2
      while Project.find_by(identifier: candidate)
        suffix = "_#{counter}"
        candidate = "#{base[0, [100 - suffix.length, 1].max]}#{suffix}"
        counter += 1
      end
      candidate
    end

    def import_members!
      list('members').each do |raw|
        next unless raw.is_a?(Hash)

        project = resolve_project(hget(raw, 'project', 'project_identifier'))
        principal = resolve_principal(hget(raw, 'principal', 'user', 'assignee'))
        next unless project && principal

        # Only direct roles belong to this membership. Inherited roles are
        # recreated by Redmine when the group / parent-project membership is
        # inserted (MemberRole#add_role_to_group_users / add_role_to_subprojects).
        # Older packages put all roles into 'roles'; new packages also carry
        # 'direct_roles'.
        role_names =
          if raw.key?('direct_roles')
            Array(raw['direct_roles'])
          elsif raw.key?('roles')
            Array(raw['roles'])
          else
            Array(raw['all_roles'])
          end
        resolved_roles = role_names.filter_map { |role_name| resolve_role(role_name) }.uniq
        resolved_roles = resolved_roles.select { |role| role.builtin.to_i.zero? }
        next if resolved_roles.empty?

        member = Member.find_or_initialize_by(project_id: project.id, user_id: principal.id)
        if raw['created_on'].present? && member.new_record?
          member.created_on = parse_time(raw['created_on'])
        end
        member.mail_notification = bool_attr(raw, 'mail_notification', true) if raw.key?('mail_notification')

        if member.new_record?
          resolved_roles.each { |role| member.roles << role }
          member.save!
        else
          member.save! if member.changed?
          resolved_roles.each do |role|
            next if MemberRole.where(member_id: member.id, role_id: role.id, inherited_from: nil).exists?

            MemberRole.create!(member: member, role: role)
          end
        end
        @stats['members'] += 1
      rescue ActiveRecord::RecordInvalid => e
        raise ProjectMigrator::Error, "导入成员失败：#{e.message}"
      end
    end

    def import_issue_categories!
      list('issue_categories').each do |raw|
        next unless raw.is_a?(Hash)

        project = resolve_project(hget(raw, 'project', 'project_identifier'))
        name = hget(raw, 'name')
        next unless project && name.present?

        category = IssueCategory.find_or_initialize_by(project_id: project.id, name: name)
        category.assigned_to = resolve_principal(hget(raw, 'assigned_to', 'assignee')) if raw.key?('assigned_to')
        begin
          category.save!
        rescue ActiveRecord::RecordInvalid => e
          raise ProjectMigrator::Error, "导入问题分类 #{name} 失败：#{e.message}"
        end
        map_source_id(@issue_category_by_key, raw['id'], category)
        @issue_category_by_key[[project.id, name.downcase]] = category
        @stats['issue_categories'] += 1
      end
    end

    def import_versions!
      list('versions').each do |raw|
        next unless raw.is_a?(Hash)

        project = resolve_project(hget(raw, 'project', 'project_identifier'))
        name = hget(raw, 'name', 'version')
        next unless project && name.present?

        version = Version.find_or_initialize_by(project_id: project.id, name: name)
        version.description = raw['description'] if raw.key?('description')
        version.effective_date = parse_date(raw['effective_date']) if raw['effective_date'].present?
        version.wiki_page_title = raw['wiki_page_title'] if raw.key?('wiki_page_title')
        version.status = raw['status'].presence || 'open'
        version.sharing = raw['sharing'].presence || 'none'
        if version.new_record?
          version.created_on = parse_time(raw['created_on']) if raw['created_on'].present?
        end
        version.save!
        version.update_columns(
          created_on: parse_time(raw['created_on']) || version.created_on,
          updated_on: parse_time(raw['updated_on']) || version.updated_on
        )
        apply_custom_values(version, raw['custom_values'])
        map_source_id(@version_by_key, raw['id'], version)
        @version_by_key[[project.id, name.downcase]] = version
        @stats['versions'] += 1
      end
    end

    def import_wiki!
      projects_with_wiki = []
      list('projects').each do |raw|
        project = resolve_project_by_raw_project(raw)
        next unless project

        if raw['wiki_start_page'].present? || @data['wiki_pages'].any? { |p| project_ref_matches?(p['project'], project) }
          projects_with_wiki << [project, raw['wiki_start_page']]
        end
      end
      projects_with_wiki.uniq! { |p, _| p.id }

      pages_by_project = list('wiki_pages').group_by { |p| resolve_project(hget(p, 'project', 'project_identifier'))&.id }

      pages_by_project.each do |project_id, pages|
        project = Project.find_by(id: project_id)
        next unless project

        wiki = project.wiki || Wiki.create!(project: project, start_page: 'Wiki')
        start_page = projects_with_wiki.find { |p, _| p.id == project.id }&.last
        wiki.update_column(:start_page, start_page) if start_page.present?
        remaining = pages.dup
        loop do
          break if remaining.empty?

          progressed = false
          remaining.dup.each do |raw|
            parent_title = hget(raw, 'parent', 'parent_title')
            parent_key = wiki_parent_key(project.id, parent_title)
            if parent_title.present? && @wiki_page_by_key[parent_key].nil? &&
               pages.any? { |p| wiki_title_matches?(hget(p, 'title'), parent_title) }
              next
            end

            import_wiki_page!(project, wiki, raw)
            remaining.delete(raw)
            progressed = true
          end
          unless progressed
            raw = remaining.shift
            import_wiki_page!(project, wiki, raw)
          end
        end
      end

      # Redirects are created after all pages so destinations are resolvable.
      list('wiki_redirects').each do |raw|
        project = resolve_project(hget(raw, 'project', 'project_identifier'))
        next unless project && raw['title'].present? && raw['redirects_to'].present?

        wiki = project.wiki || Wiki.create!(project: project, start_page: 'Wiki')
        redirect = WikiRedirect.find_or_initialize_by(wiki_id: wiki.id, title: raw['title'].to_s)
        redirect.redirects_to = raw['redirects_to'].to_s
        redirect.redirects_to_wiki_id = wiki.id
        redirect.created_on = parse_time(raw['created_on']) if raw['created_on'].present?
        redirect.save!
        @stats['wiki_redirects'] += 1
      end
    end

    def wiki_parent_key(project_id, title)
      [project_id, wiki_title_matches_key(title)]
    end

    def wiki_title_matches_key(title)
      WikiPage.pretty_title(title.to_s).downcase
    end

    def wiki_title_matches?(a, b)
      wiki_title_matches_key(a) == wiki_title_matches_key(b)
    end

    def import_wiki_page!(project, wiki, raw)
      title = hget(raw, 'title')
      if title.blank?
        title = hget(raw, 'name')
      end
      raise ProjectMigrator::Error, 'Wiki 页面缺少标题' if title.blank?

      parent_title = hget(raw, 'parent', 'parent_title')
      parent = parent_title.present? ? @wiki_page_by_key[wiki_parent_key(project.id, parent_title)] : nil

      existing = WikiPage.where(wiki_id: wiki.id).detect { |p| wiki_title_matches?(p.title, title) }
      if existing
        @wiki_page_by_key[[project.id, wiki_title_matches_key(title)]] = existing
        map_source_id(@wiki_page_by_key, raw['id'], existing)
        return
      end

      versions = raw['versions'].is_a?(Array) ? raw['versions'].select { |v| v.is_a?(Hash) } : []
      if versions.empty?
        content_text = hget(raw, 'content', 'text')
        versions = [{
          'version' => raw['version'].presence || 1,
          'author' => hget(raw, 'author'),
          'text' => content_text.to_s,
          'comments' => raw['comments'],
          'updated_on' => raw['updated_on']
        }] if content_text.present?
      end
      versions = versions.sort_by { |v| v['version'].to_i }
      latest = versions.last || {}
      latest_author = resolve_user(hget(latest, 'author')) || @admin_user
      latest_text = hget(latest, 'text', 'content').to_s
      latest_version = latest['version'].to_i
      latest_version = versions.size if latest_version <= 0
      latest_version = 1 if latest_version <= 0
      latest_updated = parse_time(latest['updated_on']) || parse_time(raw['updated_on']) || Time.now.utc
      created_on = parse_time(raw['created_on']) || latest_updated
      raise ProjectMigrator::Error, "Wiki 页面 #{title} 没有正文" if latest_text.blank?

      page = WikiPage.new
      page.wiki = wiki
      page.title = title.to_s
      page.parent = parent if parent
      page.protected = bool_attr(raw, 'protected', false)
      page.created_on = created_on
      content = WikiContent.new
      content.page = page
      content.author = latest_author
      content.text = latest_text
      content.comments = latest['comments']
      content.updated_on = latest_updated
      content.version = latest_version
      page.content = content
      page.save!

      # Rebuild the complete history explicitly so version numbers/timestamps/authors survive.
      content = page.reload.content
      content.versions.delete_all
      versions.each do |v|
        v_author = resolve_user(hget(v, 'author')) || @admin_user
        v_text = hget(v, 'text', 'content').to_s
        next if v_text.blank? && versions.size > 1

        record = WikiContentVersion.new
        record.wiki_content_id = content.id
        record.page_id = page.id
        record.author = v_author
        record.text = v_text
        record.comments = v['comments']
        record.version = v['version'].to_i.positive? ? v['version'].to_i : 1
        record.updated_on = parse_time(v['updated_on']) || latest_updated
        record.save!(validate: false)
      end
      content.update_columns(
        author_id: latest_author&.id,
        text: latest_text,
        comments: latest['comments'],
        version: latest_version,
        updated_on: latest_updated
      )
      page.update_columns(created_on: created_on)

      @wiki_page_by_key[[project.id, wiki_title_matches_key(title)]] = page
      @wiki_page_by_key[[project.id, wiki_title_matches_key(page.title)]] = page
      map_source_id(@wiki_page_by_key, raw['id'], page)
      @stats['wiki_pages'] += 1
    end

    def import_documents!
      list('documents').each do |raw|
        next unless raw.is_a?(Hash)

        project = resolve_project(hget(raw, 'project', 'project_identifier'))
        title = hget(raw, 'title', 'name')
        next unless project && title.present?

        category = resolve_enumeration('DocumentCategory', hget(raw, 'category', 'category_name'))
        if category.nil? && @create_missing_config
          name = hget(raw, 'category', 'category_name').presence || 'Default'
          category = DocumentCategory.find_or_create_by!(name: name)
        end
        doc = Document.find_or_initialize_by(project_id: project.id, title: title)
        doc.description = raw['description']
        doc.category = category if category
        doc.created_on = parse_time(raw['created_on']) if raw['created_on'].present?
        doc.save!
        doc.update_columns(created_on: parse_time(raw['created_on']) || doc.created_on)
        apply_custom_values(doc, raw['custom_values'])
        @document_by_key[[project.id, title.downcase]] = doc
        map_source_id(@document_by_key, raw['id'], doc)
        @stats['documents'] += 1
      end
    end

    def import_news!
      list('news').each do |raw|
        next unless raw.is_a?(Hash)

        project = resolve_project(hget(raw, 'project', 'project_identifier'))
        title = hget(raw, 'title')
        next unless project && title.present?

        author = resolve_user(hget(raw, 'author')) || @admin_user
        news = News.find_or_initialize_by(project_id: project.id, title: title)
        news.summary = raw['summary']
        news.description = raw['description'].to_s
        news.author = author
        news.created_on = parse_time(raw['created_on']) if raw['created_on'].present?
        news.save!
        news.update_columns(created_on: parse_time(raw['created_on']) || news.created_on)
        map_source_id(@news_by_source_id, raw['id'], news)

        comments = raw['comments'].is_a?(Array) ? raw['comments'] : []
        comments.each do |comment_raw|
          next unless comment_raw.is_a?(Hash)

          content = hget(comment_raw, 'content', 'text')
          next if content.blank?

          comment_author = resolve_user(hget(comment_raw, 'author')) || @admin_user
          Comment.create!(
            commented: news,
            author: comment_author,
            content: content.to_s,
            created_on: parse_time(comment_raw['created_on']) || Time.now.utc,
            updated_on: parse_time(comment_raw['updated_on']) || parse_time(comment_raw['created_on']) || Time.now.utc
          )
          @stats['news_comments'] += 1
        end
        news.update_columns(comments_count: raw['comments_count'].to_i) if raw.key?('comments_count')
        @stats['news'] += 1
      end
    end

    def import_boards_and_messages!
      top_messages = list('messages')
      list('boards').each do |raw|
        next unless raw.is_a?(Hash)

        project = resolve_project(hget(raw, 'project', 'project_identifier'))
        name = hget(raw, 'name')
        next unless project && name.present?

        board = Board.find_or_initialize_by(project_id: project.id, name: name)
        board.description = raw['description'].to_s
        board.position = raw['position'].to_i if raw.key?('position')
        if raw['parent_id'].present?
          parent = @board_by_source_id[raw['parent_id'].to_s]
          board.parent = parent if parent
        end
        board.save!
        map_source_id(@board_by_source_id, raw['id'], board)
        @board_by_key[[project.id, name.downcase]] = board

        messages = raw['messages'].is_a?(Array) ? raw['messages'] : []
        messages = messages + top_messages.select { |m| m.is_a?(Hash) && m['board_id'].to_s == raw['id'].to_s }
        import_board_messages!(project, board, messages)
        @stats['boards'] += 1
      end
    end

    def import_board_messages!(project, board, messages)
      remaining = messages.select { |m| m.is_a?(Hash) }.dup
      loop do
        break if remaining.empty?

        progressed = false
        remaining.dup.each do |raw|
          parent_id = raw['parent_id']
          if parent_id.present? && @message_by_source_id[parent_id.to_s].nil? &&
             messages.any? { |m| m.is_a?(Hash) && m['id'].to_s == parent_id.to_s }
            next
          end

          subject = hget(raw, 'subject').presence || '(无标题)'
          author = resolve_user(hget(raw, 'author')) || @admin_user
          parent = parent_id.present? ? @message_by_source_id[parent_id.to_s] : nil
          message = Message.new
          message.board = board
          message.parent = parent if parent
          message.subject = subject
          message.content = raw['content'].to_s
          message.author = author
          message.created_on = parse_time(raw['created_on']) if raw['created_on'].present?
          message.updated_on = parse_time(raw['updated_on']) if raw['updated_on'].present?
          message.locked = bool_attr(raw, 'locked', false)
          message.sticky = raw['sticky'].to_i
          message.save!
          message.update_columns(
            created_on: parse_time(raw['created_on']) || message.created_on,
            updated_on: parse_time(raw['updated_on']) || message.updated_on
          )
          map_source_id(@message_by_source_id, raw['id'], message)
          remaining.delete(raw)
          progressed = true
          @stats['messages'] += 1
        end
        unless progressed
          raw = remaining.shift
          subject = hget(raw, 'subject').presence || '(无标题)'
          author = resolve_user(hget(raw, 'author')) || @admin_user
          message = Message.new(board: board, subject: subject, content: raw['content'].to_s, author: author)
          message.save!
          map_source_id(@message_by_source_id, raw['id'], message)
        end
      end

      all_messages = board.messages.order(:created_on, :id).to_a
      all_messages.each do |message|
        replies = all_messages.select { |m| m.parent_id == message.id }
        message.update_columns(
          replies_count: replies.size,
          last_reply_id: replies.max_by { |m| [m.created_on || Time.at(0), m.id] }&.id
        )
      end
      board.update_columns(
        topics_count: all_messages.count { |m| m.parent_id.nil? },
        messages_count: all_messages.size,
        last_message_id: all_messages.max_by { |m| [m.created_on || Time.at(0), m.id] }&.id
      )
    end

    def import_issues!
      raw_issues = list('issues').select { |i| i.is_a?(Hash) }.dup
      source_ids = raw_issues.map { |i| issue_source_key(i) }.compact.to_set
      remaining = raw_issues.dup
      loop do
        break if remaining.empty?

        progressed = false
        remaining.dup.each do |raw|
          parent_key = issue_parent_key(raw)
          if parent_key.present? && source_ids.include?(parent_key) && @issue_by_source_id[parent_key].nil?
            next
          end

          import_issue!(raw)
          remaining.delete(raw)
          progressed = true
        end
        unless progressed
          raw = remaining.shift
          import_issue!(raw, ignore_missing_parent: true)
        end
      end
      rebuild_imported_issue_tree!
      import_pending_journals!
      restore_issue_attributes_after_import!
      rewrite_issue_references_after_import!
      reset_imported_sequences! if @preserve_issue_ids
    end

    # Keep source issue/journal numbers when the target database has no row
    # occupying that primary key yet. This makes issue URLs and the numbers
    # shown in issue lists/Gantt views line up between source and target after
    # a clean re-migration, while still falling back to a generated id on a
    # non-empty target to avoid collisions.
    def preserved_primary_key_for(klass, raw)
      return nil unless @preserve_issue_ids

      sid = raw['id'].to_s
      return nil unless sid.match?(/\A\d+\z/)

      value = sid.to_i
      return nil if value <= 0 || klass.where(id: value).exists?

      value
    end

    def reset_imported_sequences!
      connection = ActiveRecord::Base.connection
      %w[issues journals].each do |table|
        begin
          connection.reset_pk_sequence!(table) if connection.respond_to?(:reset_pk_sequence!)
        rescue StandardError
          nil
        end
      end
    end

    # Inserting through Issue#save! triggers Redmine callbacks that rewrite
    # parent issues, add admin watchers and append child_id journals. Issues
    # are therefore inserted directly and the nested set columns are rebuilt
    # afterwards without callbacks.
    def rebuild_imported_issue_tree!
      issues = Issue.where(id: @issue_by_source_id.values.map(&:id).uniq).order(:id).to_a
      return if issues.empty?

      by_id = issues.index_by(&:id)
      children = Hash.new { |h, k| h[k] = [] }
      roots = []
      issues.each do |issue|
        if issue.parent_id.present? && by_id.key?(issue.parent_id)
          children[issue.parent_id] << issue.id
        else
          roots << issue.id
        end
      end

      sort_key = lambda do |issue_id|
        @issue_tree_sort_keys[issue_id] || [Float::INFINITY, Float::INFINITY, 0, issue_id]
      end
      children.each_key { |parent_id| children[parent_id].sort_by!(&sort_key) }
      roots.sort_by!(&sort_key)

      visit = nil
      visit = lambda do |issue_id, root_id, counter|
        counter[0] += 1
        lft = counter[0]
        children[issue_id].each { |child_id| visit.call(child_id, root_id, counter) }
        counter[0] += 1
        rgt = counter[0]
        Issue.where(id: issue_id).update_all(root_id: root_id, lft: lft, rgt: rgt)
      end
      roots.each do |root_id|
        visit.call(root_id, root_id, [0])
      end

      # Refresh cached objects so later steps (attachments, journals, rewrite
      # references) see the persisted rows with nested set values.
      @issue_by_source_id.each_key do |key|
        cached = @issue_by_source_id[key]
        fresh = by_id[cached.id]
        next unless fresh

        fresh.reload
        @issue_by_source_id[key] = fresh
      end
    end

    # 子问题保存时 Redmine 会按 installation 的派生设置重算父问题的优先级/日期/完成率，
    # 这会覆盖迁移包中源问题的原始值。这里在所有问题及日志导入后按源数据恢复。
    def restore_issue_attributes_after_import!
      (@issue_expected_attributes || {}).each do |issue_id, attrs|
        issue = Issue.find_by(id: issue_id)
        next unless issue

        updates = {}
        attrs.each do |col, val|
          updates[col] = val if issue.read_attribute(col) != val
        end
        issue.update_columns(updates) if updates.any?
      end
    end

    def rewrite_issue_references_after_import!
      return unless @rewrite_issue_refs

      @issue_by_source_id.values.uniq.each do |issue|
        issue.reload
        new_subject = rewrite_refs(issue.subject)
        new_description = rewrite_refs(issue.description)
        next if new_subject == issue.subject && new_description == issue.description

        issue.update_columns(subject: new_subject, description: new_description)
        issue.subject = new_subject
        issue.description = new_description
      end
    end

    def import_pending_journals!
      pending = @pending_journals.dup
      @pending_journals.clear
      pending.each do |issue, journal_raw, project|
        import_issue_journal!(issue, journal_raw, project)
      end
    end

    def issue_source_key(raw)
      key = raw['id']
      key.present? ? key.to_s : nil
    end

    def issue_parent_key(raw)
      parent = hget(raw, 'parent_id', 'parent')
      if parent.is_a?(Hash)
        parent['id']&.to_s
      elsif parent.present?
        parent.to_s
      end
    end

    def import_issue!(raw, ignore_missing_parent: false)
      project = resolve_project(hget(raw, 'project', 'project_identifier'))
      raise ProjectMigrator::Error, "问题缺少有效项目：#{raw['subject']}" unless project

      tracker = resolve_tracker(hget(raw, 'tracker', 'tracker_name'))
      tracker ||= project.trackers.first
      raise ProjectMigrator::Error, "问题 #{raw['subject']} 缺少跟踪器" unless tracker
      unless project.trackers.include?(tracker)
        project.trackers << tracker
      end

      status = resolve_status(hget(raw, 'status', 'status_name'))
      status ||= tracker.default_status || IssueStatus.first
      priority = resolve_priority(hget(raw, 'priority', 'priority_name')) || IssuePriority.default || IssuePriority.first
      author = resolve_user(hget(raw, 'author')) || @admin_user
      assigned = resolve_principal(hget(raw, 'assigned_to', 'assignee'))
      category = resolve_category(project, hget(raw, 'category', 'category_name'))
      version = resolve_version(project, hget(raw, 'fixed_version', 'version', 'version_name'))
      parent_key = issue_parent_key(raw)
      parent_issue = parent_key.present? && !ignore_missing_parent ? @issue_by_source_id[parent_key] : nil

      created_on = parse_time(raw['created_on']) || Time.now.utc
      updated_on = parse_time(raw['updated_on']) || created_on
      closed_on = parse_time(raw['closed_on'])

      subject = hget(raw, 'subject').to_s
      description = raw['description']
      if @rewrite_issue_refs
        subject = rewrite_refs(subject)
        description = rewrite_refs(description)
      end

      attrs = {
        project_id: project.id,
        tracker_id: tracker.id,
        status_id: status.id,
        priority_id: priority.id,
        subject: subject,
        description: description,
        author_id: author.id,
        assigned_to_id: assigned&.id,
        category_id: category&.id,
        fixed_version_id: version&.id,
        parent_id: parent_issue&.id,
        start_date: raw['start_date'].present? ? parse_date(raw['start_date']) : nil,
        due_date: raw['due_date'].present? ? parse_date(raw['due_date']) : nil,
        done_ratio: raw.key?('done_ratio') ? raw['done_ratio'].to_i : 0,
        estimated_hours: raw['estimated_hours'].present? ? raw['estimated_hours'].to_f : nil,
        is_private: bool_attr(raw, 'is_private', false),
        created_on: created_on,
        updated_on: updated_on,
        closed_on: closed_on,
        lock_version: raw['lock_version'].to_i
      }
      preserved_issue_id = preserved_primary_key_for(Issue, raw)
      attrs[:id] = preserved_issue_id if preserved_issue_id
      result = Issue.insert_all!([attrs], returning: %w[id])
      issue_id = result.rows.first.first
      issue = Issue.find(issue_id)

      (@issue_expected_attributes ||= {})[issue.id] = {
        priority_id: priority.id,
        start_date: attrs[:start_date],
        due_date: attrs[:due_date],
        done_ratio: attrs[:done_ratio],
        lock_version: attrs[:lock_version]
      }
      @issue_expected_attributes[issue.id][:estimated_hours] = attrs[:estimated_hours] if raw.key?('estimated_hours')
      ensure_custom_values!(issue, raw['custom_values'])

      key = issue_source_key(raw)
      if key
        @issue_by_source_id[key] = issue
        @issue_tree_sort_keys[issue.id] = [
          raw['lft'].present? ? raw['lft'].to_i : 0,
          raw['rgt'].present? ? raw['rgt'].to_i : 0,
          key.to_i,
          @stats['issues']
        ]
      else
        @issue_tree_sort_keys[issue.id] = [0, 0, 0, @stats['issues']]
      end

      Array(raw['watchers']).each do |watcher_ref|
        watcher = resolve_principal(watcher_ref)
        next unless watcher

        Watcher.find_or_create_by(watchable_type: 'Issue', watchable_id: issue.id, user_id: watcher.id)
      end

      Array(raw['journals']).each do |journal_raw|
        @pending_journals << [issue, journal_raw, project]
      end
      @stats['issues'] += 1
    end

    def set_issue_custom_values(issue, raw_values)
      hash = custom_values_hash(raw_values, default_type: 'IssueCustomField')
      issue.custom_field_values = hash if hash.any?
    rescue StandardError
      nil
    end

    def ensure_custom_values!(record, raw_values)
      entries = custom_value_entries(raw_values, default_type: custom_field_default_type(record))
      entries.each do |entry|
        cf = resolve_custom_field_for_value(entry)
        next unless cf

        value = entry['value']
        next if value.nil?

        values = value.is_a?(Array) ? value : [value]
        next if values.empty?
        existing = record.custom_values.where(custom_field_id: cf.id).order(:id).to_a
        values.each_with_index do |v, idx|
          if existing[idx]
            existing[idx].update_columns(value: v.to_s) if existing[idx].value != v.to_s
          else
            CustomValue.create!(customized: record, custom_field: cf, value: v.to_s)
          end
        end
      end
    rescue StandardError
      nil
    end

    def import_issue_journal!(issue, raw, project)
      return unless raw.is_a?(Hash)

      user = resolve_user(hget(raw, 'user', 'author')) || issue.author || @admin_user
      updated_by = resolve_user(raw['updated_by'])
      notes = raw['notes'].to_s
      notes = rewrite_refs(notes) if @rewrite_issue_refs && notes.present?
      created_on = parse_time(raw['created_on']) || Time.now.utc
      updated_on = parse_time(raw['updated_on']) || created_on
      # Journal#save! triggers Redmine's after-create notification callback,
      # which would enqueue issue_edit emails for historical imported data.
      # Insert the journal and its details directly so the migration stays
      # silent and does not touch mail delivery.
      journal_attrs = {
        journalized_id: issue.id,
        journalized_type: 'Issue',
        user_id: user.id,
        updated_by_id: updated_by&.id,
        notes: notes,
        private_notes: bool_attr(raw, 'private_notes', false),
        created_on: created_on,
        updated_on: updated_on
      }
      preserved_journal_id = preserved_primary_key_for(Journal, raw)
      journal_attrs[:id] = preserved_journal_id if preserved_journal_id
      journal_id = Journal.insert_all!([journal_attrs], returning: %w[id]).rows.first.first

      detail_rows = []
      details = raw['details'].is_a?(Array) ? raw['details'] : []
      details.each do |detail_raw|
        next unless detail_raw.is_a?(Hash)

        prop_key = detail_raw['prop_key'].to_s
        old_value = map_journal_detail_value(prop_key, detail_raw['old_value'], project)
        new_value = map_journal_detail_value(prop_key, hget(detail_raw, 'new_value', 'value'), project)
        detail_rows << {
          journal_id: journal_id,
          property: detail_raw['property'].to_s,
          prop_key: prop_key,
          old_value: old_value,
          value: new_value
        }
      end
      JournalDetail.insert_all!(detail_rows) if detail_rows.any?
      @stats['journals'] += 1
    end

    def import_issue_relations!
      list('issue_relations').each do |raw|
        next unless raw.is_a?(Hash)

        from = @issue_by_source_id[hget(raw, 'issue_from_id', 'issue_from').to_s] ||
               @issue_by_source_id[hget(raw, 'from_issue_id', 'from').to_s]
        to = @issue_by_source_id[hget(raw, 'issue_to_id', 'issue_to').to_s] ||
             @issue_by_source_id[hget(raw, 'to_issue_id', 'to').to_s]
        next unless from && to
        next if from.id == to.id

        relation_type = raw['relation_type'].presence || raw['type'].presence || 'relates'
        relation = IssueRelation.find_or_initialize_by(
          issue_from_id: from.id,
          issue_to_id: to.id,
          relation_type: relation_type
        )
        relation.delay = raw['delay'] if raw.key?('delay') && raw['delay'].present?
        relation.save!
        @stats['issue_relations'] += 1
      rescue ActiveRecord::RecordInvalid
        # Duplicate or inverse relation created by an earlier row is harmless.
      end
    end

    def import_time_entries!
      list('time_entries').each do |raw|
        next unless raw.is_a?(Hash)

        project = resolve_project(hget(raw, 'project', 'project_identifier'))
        next unless project

        user = resolve_user(hget(raw, 'user')) || @admin_user
        author = resolve_user(hget(raw, 'author')) || user
        activity = resolve_activity(hget(raw, 'activity', 'activity_name'), project)
        activity ||= TimeEntryActivity.active.first || TimeEntryActivity.first
        issue_key = raw['issue_id']
        issue = issue_key.present? ? @issue_by_source_id[issue_key.to_s] : nil
        spent_on = parse_date(raw['spent_on']) || Date.today

        entry = TimeEntry.new
        entry.project = project
        entry.user = user
        entry.author = author
        entry.issue = issue if issue
        entry.hours = parse_hours(raw['hours'])
        entry.comments = raw['comments']
        entry.activity = activity if activity
        entry.spent_on = spent_on
        entry.tyear = raw['tyear'].presence&.to_i || spent_on.year
        entry.tmonth = raw['tmonth'].presence&.to_i || spent_on.month
        entry.tweek = raw['tweek'].presence&.to_i || spent_on.cweek
        entry.created_on = parse_time(raw['created_on']) if raw['created_on'].present?
        entry.updated_on = parse_time(raw['updated_on']) if raw['updated_on'].present?
        set_record_custom_values(entry, raw['custom_values'], 'TimeEntryCustomField')
        entry.save!
        entry.update_columns(
          created_on: parse_time(raw['created_on']) || entry.created_on,
          updated_on: parse_time(raw['updated_on']) || entry.updated_on
        )
        ensure_custom_values!(entry, raw['custom_values'])
        @stats['time_entries'] += 1
      end
    end

    def import_queries!
      list('queries').each do |raw|
        next unless raw.is_a?(Hash)

        name = hget(raw, 'name')
        next if name.blank?

        project = nil
        if raw['project'].present? || raw['project_identifier'].present?
          project = resolve_project(hget(raw, 'project', 'project_identifier'))
          next unless project
        end

        klass = query_class(raw['type'])
        query = klass.where(project_id: project&.id, name: name).first_or_initialize
        source_user_id = raw['user_id']
        if source_user_id.to_s == '0'
          # Redmine's built-in global queries are stored with user_id == 0.
          # They need a real user while passing validations, then the original
          # owner id is restored directly.
          query.user = @admin_user
        else
          query.user = resolve_user(raw['user']) || @admin_user
        end
        query.visibility = raw['visibility'].presence&.to_i || Query::VISIBILITY_PRIVATE
        query.description = raw['description']
        query.filters = normalize_query_filters(raw['filters']) if raw.key?('filters')
        query.column_names = raw['column_names'] if raw.key?('column_names')
        query.sort_criteria = raw['sort_criteria'] if raw.key?('sort_criteria')
        query.group_by = raw['group_by'] if raw.key?('group_by')
        query.options = normalize_query_options(raw['options']) if raw.key?('options') && raw['options'].is_a?(Hash)
        query.save!
        query.update_column(:user_id, 0) if source_user_id.to_s == '0'

        roles = Array(raw['roles']).filter_map { |r| resolve_role(r) }
        if roles.any? && query.respond_to?(:roles=)
          query.roles = roles
        end
        map_source_id(@query_by_source_id, raw['id'], query)
        @query_by_key[[project&.id, name.downcase]] = query
        @stats['queries'] += 1
      rescue ActiveRecord::RecordInvalid => e
        raise ProjectMigrator::Error, "导入查询 #{raw['name']} 失败：#{e.message}"
      end
    end

    def normalize_query_filters(raw)
      return raw unless raw.is_a?(Hash)

      raw.each_with_object({}) do |(key, value), result|
        result[key.to_s] = if value.is_a?(Hash)
                             value.each_with_object({}) { |(k, v), inner| inner[k.to_sym] = v }
                           else
                             value
                           end
      end
    end

    def normalize_query_options(raw)
      return raw unless raw.is_a?(Hash)

      raw.each_with_object({}) do |(key, value), result|
        sym = key.to_sym
        result[sym] = if sym == :totalable_names && value.is_a?(Array)
                        value.map { |v| v.is_a?(String) ? v.to_sym : v }
                      else
                        value
                      end
      end
    end

    def import_attachments!
      list('attachments').each do |raw|
        next unless raw.is_a?(Hash)

        container = resolve_attachment_container(raw)
        unless container
          raise ProjectMigrator::Error, "无法确定附件 #{raw['filename']} 的所属记录"
        end

        digest = raw['digest'].to_s.presence
        path = @current_packager&.find_file(raw, digest: digest)
        unless path && File.file?(path)
          raise ProjectMigrator::Error, "迁移包缺少附件文件：#{raw['filename']}"
        end

        bytes = File.binread(path)
        actual_digest = Digest::SHA256.hexdigest(bytes)
        if digest.present? && digest.downcase != actual_digest
          raise ProjectMigrator::Error, "附件校验失败：#{raw['filename']}（SHA256 不一致）"
        end
        if raw['filesize'].present? && raw['filesize'].to_i != bytes.bytesize
          raise ProjectMigrator::Error, "附件大小不一致：#{raw['filename']}"
        end

        filename = hget(raw, 'filename').presence || File.basename(path)
        author = resolve_user(hget(raw, 'author')) || @admin_user
        created_on = parse_time(raw['created_on']) || Time.now.utc
        disk_directory = created_on.utc.strftime('%Y/%m')
        disk_filename = nil
        Attachment.create_diskfile(filename, disk_directory) do |file|
          disk_filename = File.basename(file.path)
          file.write(bytes)
        end
        raise ProjectMigrator::Error, "无法写入附件：#{filename}" if disk_filename.blank?

        attachment = Attachment.new
        attachment.container = container
        attachment.author = author
        attachment.filename = filename
        attachment.description = raw['description'].to_s[0, 255]
        attachment.disk_filename = disk_filename
        attachment.disk_directory = disk_directory
        attachment.filesize = bytes.bytesize
        attachment.content_type = raw['content_type'].presence || Redmine::MimeType.of(filename)
        attachment.content_type = attachment.content_type.to_s[0, 255].presence
        attachment.digest = actual_digest
        attachment.downloads = raw['downloads'].to_i
        attachment.created_on = created_on
        attachment.save!(validate: false)
        @created_files << attachment.diskfile
        @stats['attachments'] += 1
      end
    end

    def finalize_project_defaults!
      list('projects').each do |raw|
        project = resolve_project_by_raw_project(raw)
        next unless project

        dirty = false
        version_name = hget(raw, 'default_version', 'default_version_name')
        if version_name.present?
          version = resolve_version(project, version_name)
          if version
            project.default_version = version
            dirty = true
          end
        end

        if raw['default_issue_query_id'].present?
          query = @query_by_source_id[raw['default_issue_query_id'].to_s]
          if query
            project.default_issue_query = query
            dirty = true
          end
        elsif raw['default_issue_query'].present?
          query = @query_by_key[[project.id, hget(raw, 'default_issue_query', 'default_issue_query_name').to_s.downcase]]
          if query
            project.default_issue_query = query
            dirty = true
          end
        end
        project.save! if dirty
      end
    end

    # ---------- reference resolution ----------

    def map_source_id(map, source_id, record)
      map[source_id.to_s] = record if source_id.present?
    end

    def resolve_project(ref)
      key = ref.is_a?(Hash) ? hget(ref, 'identifier', 'project_identifier', 'name', 'id') : ref
      return nil if key.blank?

      key = key.to_s
      @project_by_source_identifier[key] ||
        @project_by_identifier[key] ||
        @project_by_source_id[key] ||
        Project.find_by(identifier: key) ||
        Project.find_by(name: key)
    end

    def ref_project_identifier(ref)
      return nil if ref.blank?

      ref.is_a?(Hash) ? hget(ref, 'identifier', 'project_identifier', 'name', 'id') : ref
    end

    def resolve_project_by_raw_project(raw)
      return nil unless raw.is_a?(Hash)

      ident = project_identifier(raw)
      resolve_project(ident) || (raw['id'].present? ? @project_by_source_id[raw['id'].to_s] : nil)
    end

    def resolve_user(ref)
      return nil if ref.blank?

      if ref.is_a?(Hash)
        login = hget(ref, 'login', 'username', 'name')
        id = ref['id']
      else
        login = ref.to_s
        id = ref.to_s
      end
      @user_by_login[login.to_s.downcase] ||
        @user_by_source_id[id.to_s] ||
        @principal_by_source_id[id.to_s].then { |p| p.is_a?(User) ? p : nil } ||
        User.find_by(login: login.to_s)
    end

    def resolve_principal(ref)
      return nil if ref.blank?

      if ref.is_a?(Hash)
        type = ref['type'].to_s
        return resolve_group(ref) if type == 'Group'

        user = resolve_user(ref)
        return user if user

        return resolve_group(ref)
      end

      key = ref.to_s
      @principal_by_source_id[key] ||
        @user_by_source_id[key] ||
        @user_by_login[key.downcase] ||
        @group_by_source_id[key] ||
        @group_by_name[key.downcase] ||
        User.find_by(login: key) ||
        Group.find_by(lastname: key)
    end

    def resolve_group(ref)
      return nil if ref.blank?

      if ref.is_a?(Hash)
        name = hget(ref, 'name', 'lastname', 'login')
        id = ref['id']
      else
        name = ref.to_s
        id = ref.to_s
      end
      @group_by_source_id[id.to_s] ||
        @group_by_name[name.to_s.downcase] ||
        Group.find_by("LOWER(lastname) = ?", name.to_s.downcase)
    end

    def ref_login(ref)
      return nil if ref.blank?

      ref.is_a?(Hash) ? hget(ref, 'login', 'username', 'name') : ref
    end

    def resolve_role(ref)
      return nil if ref.blank?

      name = ref.is_a?(Hash) ? hget(ref, 'name', 'role') : ref
      id = ref.is_a?(Hash) ? ref['id'] : nil
      @role_by_name[name.to_s.downcase] ||
        (id.present? ? @role_by_source_id[id.to_s] : nil) ||
        Role.find_by(name: name.to_s)
    end

    def resolve_tracker(ref)
      return nil if ref.blank?

      name = ref.is_a?(Hash) ? hget(ref, 'name', 'tracker') : ref
      id = ref.is_a?(Hash) ? ref['id'] : nil
      @tracker_by_name[name.to_s.downcase] ||
        (id.present? ? @tracker_by_source_id[id.to_s] : nil) ||
        Tracker.find_by(name: name.to_s)
    end

    def resolve_status(ref)
      return nil if ref.blank?

      name = ref.is_a?(Hash) ? hget(ref, 'name', 'status') : ref
      id = ref.is_a?(Hash) ? ref['id'] : nil
      @status_by_name[name.to_s.downcase] ||
        (id.present? ? @status_by_source_id[id.to_s] : nil) ||
        IssueStatus.find_by(name: name.to_s)
    end

    def resolve_priority(ref)
      return nil if ref.blank?

      name = ref.is_a?(Hash) ? hget(ref, 'name', 'priority') : ref
      id = ref.is_a?(Hash) ? ref['id'] : nil
      @enumeration_by_type_name["IssuePriority:#{name.to_s.downcase}"] ||
        (id.present? ? @enumeration_by_source_id[id.to_s] : nil) ||
        IssuePriority.find_by(name: name.to_s)
    end

    def resolve_activity(ref, project = nil)
      return nil if ref.blank?

      name = ref.is_a?(Hash) ? hget(ref, 'name', 'activity') : ref
      id = ref.is_a?(Hash) ? ref['id'] : nil
      if project
        found = @enumeration_by_type_name["TimeEntryActivity:#{name.to_s.downcase}:#{project.id}"] ||
                TimeEntryActivity.find_by(project_id: project.id, name: name.to_s)
        return found if found
      end
      @enumeration_by_type_name["TimeEntryActivity:#{name.to_s.downcase}"] ||
        (id.present? ? @enumeration_by_source_id[id.to_s] : nil) ||
        TimeEntryActivity.find_by(project_id: nil, name: name.to_s) ||
        TimeEntryActivity.find_by(name: name.to_s)
    end

    def resolve_enumeration(type_name, ref)
      return nil if ref.blank?

      name = ref.is_a?(Hash) ? hget(ref, 'name') : ref
      @enumeration_by_type_name["#{type_name}:#{name.to_s.downcase}"] ||
        type_name.safe_constantize&.find_by(name: name.to_s)
    end

    def resolve_category(project, ref)
      return nil if ref.blank?

      name = ref.is_a?(Hash) ? hget(ref, 'name', 'category') : ref
      id = ref.is_a?(Hash) ? ref['id'] : nil
      (id.present? ? @issue_category_by_key[id.to_s] : nil) ||
        @issue_category_by_key[[project.id, name.to_s.downcase]] ||
        IssueCategory.find_by(project_id: project.id, name: name.to_s)
    end

    def resolve_version(project, ref)
      return nil if ref.blank?

      name = ref.is_a?(Hash) ? hget(ref, 'name', 'version') : ref
      id = ref.is_a?(Hash) ? ref['id'] : nil
      (id.present? ? @version_by_key[id.to_s] : nil) ||
        @version_by_key[[project.id, name.to_s.downcase]] ||
        Version.find_by(project_id: project.id, name: name.to_s)
    end

    def resolve_custom_field_ref(ref, default_type: 'IssueCustomField')
      return nil if ref.blank?

      name, type_name, id = cf_ref_parts(ref, default_type: default_type)
      resolve_custom_field_by_parts(name, type_name, id)
    end

    def cf_ref_parts(ref, default_type: 'IssueCustomField')
      if ref.is_a?(Hash)
        name = hget(ref, 'name', 'field')
        type_name = normalize_cf_type(hget(ref, 'type', 'class', 'class_name') || default_type)
        id = ref['id']
      else
        name = ref.to_s
        type_name = default_type
        id = nil
      end
      [name, type_name, id]
    end

    def resolve_custom_field_by_parts(name, type_name, source_id = nil)
      if source_id.present? && @cf_by_source_id[source_id.to_s]
        return @cf_by_source_id[source_id.to_s]
      end
      if name.present?
        if type_name.present?
          cf = @cf_by_type_name["#{type_name}:#{name.to_s.downcase}"] ||
               CustomField.where(name: name.to_s).detect { |c| c.class.name == type_name } ||
               CustomField.where(name: name.to_s).first
          return cf if cf
        end
        return @cf_by_name[name.to_s.downcase]
      end
      nil
    end

    def normalize_cf_type(type_name)
      value = type_name.to_s
      return 'IssueCustomField' if value.blank?

      return value if value.end_with?('CustomField')

      mapping = {
        'issue' => 'IssueCustomField', 'project' => 'ProjectCustomField',
        'version' => 'VersionCustomField', 'user' => 'UserCustomField',
        'group' => 'GroupCustomField', 'time_entry' => 'TimeEntryCustomField',
        'document' => 'DocumentCustomField'
      }
      mapping[value.downcase] || value
    end

    def custom_field_default_type(record)
      case record
      when Issue then 'IssueCustomField'
      when Project then 'ProjectCustomField'
      when Version then 'VersionCustomField'
      when TimeEntry then 'TimeEntryCustomField'
      when Document then 'DocumentCustomField'
      when User then 'UserCustomField'
      when Group then 'GroupCustomField'
      else 'IssueCustomField'
      end
    end

    def custom_value_entries(raw, default_type: 'IssueCustomField')
      return [] if raw.blank?

      if raw.is_a?(Hash)
        raw.map do |field, value|
          name = field.to_s
          if value.is_a?(Hash) && value.key?('value')
            { 'field' => value['field'] || name, 'type' => value['type'] || default_type, 'value' => value['value'],
              'id' => value['id'] }
          else
            { 'field' => name, 'type' => default_type, 'value' => value }
          end
        end
      elsif raw.is_a?(Array)
        raw.filter_map do |entry|
          if entry.is_a?(Hash)
            value = entry['value']
            if value.is_a?(Hash) && value.key?('value')
              { 'field' => entry['field'] || value['field'] || entry['name'],
                'type' => entry['type'] || value['type'] || default_type,
                'value' => value['value'], 'id' => entry['id'] || value['id'] }
            else
              entry.merge('type' => entry['type'] || default_type)
            end
          end
        end
      else
        []
      end
    end

    def resolve_custom_field_for_value(entry)
      name = hget(entry, 'field', 'name')
      type_name = normalize_cf_type(entry['type'] || 'IssueCustomField')
      source_id = entry['id']
      resolve_custom_field_by_parts(name, type_name, source_id)
    end

    def custom_values_hash(raw, default_type: 'IssueCustomField')
      hash = {}
      custom_value_entries(raw, default_type: default_type).each do |entry|
        cf = resolve_custom_field_for_value(entry)
        next unless cf

        value = entry['value']
        next if value.nil? || (value.respond_to?(:empty?) && value.empty?)

        hash[cf.id.to_s] = value
      end
      hash
    end

    def apply_custom_values(record, raw)
      return if raw.blank?

      hash = custom_values_hash(raw, default_type: custom_field_default_type(record))
      if hash.any?
        begin
          record.custom_field_values = hash
          record.save! if record.persisted?
        rescue StandardError
          nil
        end
      end
      ensure_custom_values!(record, raw)
    end

    def parse_hours(value)
      return 0.0 if value.blank?

      text = value.to_s.strip
      if text.include?('/')
        Rational(text).to_f
      else
        text.to_f
      end
    rescue StandardError
      value.to_f
    end

    def set_record_custom_values(record, raw, default_type)
      hash = custom_values_hash(raw, default_type: default_type)
      record.custom_field_values = hash if hash.any?
    rescue StandardError
      nil
    end

    def query_class(type_name)
      klass = type_name.to_s.safe_constantize
      return IssueQuery unless klass && klass <= Query && klass.name.end_with?('Query')

      klass
    end

    def resolve_attachment_container(raw)
      ctype = hget(raw, 'container_type', 'owner_type', 'container').to_s
      cref = raw['container_ref']
      cref = {} unless cref.is_a?(Hash)

      if ctype.blank?
        if cref['issue_id'].present? || raw['issue_id'].present?
          ctype = 'Issue'
        elsif cref['wiki_page'].present? || raw['wiki_page'].present?
          ctype = 'WikiPage'
        elsif cref['document'].present? || raw['document'].present?
          ctype = 'Document'
        elsif cref['news_id'].present? || raw['news_id'].present?
          ctype = 'News'
        elsif cref['message_id'].present? || raw['message_id'].present?
          ctype = 'Message'
        elsif cref['version'].present? || raw['version'].present?
          ctype = 'Version'
        else
          ctype = 'Project'
        end
      end

      project_ref = cref['project'] || raw['project'] || raw['project_identifier']
      project = resolve_project(project_ref)

      case ctype.downcase
      when 'issue'
        key = cref['issue_id'] || raw['issue_id'] || raw['id']
        @issue_by_source_id[key.to_s] ||
          (project ? project.issues.find_by(id: key) : nil) ||
          (project ? project.issues.find_by(subject: raw['issue_subject']) : nil)
      when 'project'
        project
      when 'version'
        resolve_version(project, cref['version'] || raw['version'] || raw['version_name'])
      when 'wikipage', 'wiki_page'
        title = cref['wiki_page'] || raw['wiki_page'] || raw['page']
        project ? @wiki_page_by_key[[project.id, wiki_title_matches_key(title)]] ||
                  WikiPage.joins(:wiki).find_by(wikis: { project_id: project.id }, title: title.to_s) : nil
      when 'document'
        title = cref['document'] || raw['document'] || raw['title']
        project ? (@document_by_key[[project.id, title.to_s.downcase]] ||
                  Document.find_by(project_id: project.id, title: title.to_s)) : nil
      when 'news'
        key = cref['news_id'] || raw['news_id']
        @news_by_source_id[key.to_s] || (project ? project.news.find_by(title: raw['news_title']) : nil)
      when 'message'
        key = cref['message_id'] || raw['message_id']
        @message_by_source_id[key.to_s] ||
          (project && cref['board'] ? @board_by_key[[project.id, cref['board'].to_s.downcase]]&.messages&.find_by(subject: raw['message_subject']) : nil)
      else
        project
      end
    rescue StandardError
      project
    end

    # ---------- journal/reference rewriting ----------

    def map_journal_detail_value(prop_key, value, project)
      return value if value.nil? || value.blank?

      key = prop_key.to_s
      raw = value.to_s
      source_id = raw.to_i if raw.match?(/\A\d+\z/)

      case key
      when 'status_id'
        target = (source_id && @status_by_source_id[raw]) || @status_by_name[raw.downcase] || IssueStatus.find_by(name: raw)
        target ? target.id.to_s : raw
      when 'tracker_id'
        target = (source_id && @tracker_by_source_id[raw]) || @tracker_by_name[raw.downcase] || Tracker.find_by(name: raw)
        target ? target.id.to_s : raw
      when 'priority_id'
        target = (source_id && @enumeration_by_source_id[raw]) || @enumeration_by_type_name["IssuePriority:#{raw.downcase}"] || IssuePriority.find_by(name: raw)
        target ? target.id.to_s : raw
      when 'assigned_to_id'
        target = (source_id && @principal_by_source_id[raw]) || resolve_principal(raw)
        target ? target.id.to_s : raw
      when 'category_id'
        target = (source_id && @issue_category_by_key[raw]) || resolve_category(project, raw)
        target ? target.id.to_s : raw
      when 'fixed_version_id'
        target = (source_id && @version_by_key[raw]) || resolve_version(project, raw)
        target ? target.id.to_s : raw
      when 'project_id'
        target = (source_id && @project_by_source_id[raw])
        if target.nil? && source_id && (identifier = @source_project_index[raw])
          target = Project.find_by(identifier: identifier)
        end
        target ||= resolve_project(raw) if source_id
        target ? target.id.to_s : raw
      when 'parent_id', 'root_id', 'child_id'
        target = (source_id && @issue_by_source_id[raw]) || @issue_by_source_id[raw]
        target ? target.id.to_s : raw
      else
        if source_id && (cf = @cf_by_source_id[raw])
          cf.id.to_s
        else
          raw
        end
      end
    end

    def rewrite_refs(text)
      return text if text.blank? || @issue_by_source_id.empty?

      result = text.to_s
      @issue_by_source_id.each do |old_id, issue|
        next unless old_id.to_s.match?(/\A\d+\z/)

        result = result.gsub(/(?<![0-9A-Za-z])##{Regexp.escape(old_id)}(?![0-9])/, "##{issue.id}")
      end
      result != text.to_s ? result : text
    end

    # ---------- helpers ----------

    def list(key)
      @data[key].is_a?(Array) ? @data[key] : []
    end

    def hget(hash, *keys)
      return nil unless hash.is_a?(Hash)

      keys.each do |key|
        return hash[key] if hash.key?(key) && !hash[key].nil?
      end
      nil
    end

    def bool_attr(hash, key, default)
      return default unless hash.is_a?(Hash) && hash.key?(key) && !hash[key].nil?

      truthy?(hash[key])
    end

    def parse_time(value)
      return nil if value.blank?
      return value.to_time.utc if value.is_a?(Time)
      return value.utc if value.respond_to?(:utc) && value.is_a?(ActiveSupport::TimeWithZone)

      Time.iso8601(value.to_s).utc
    rescue ArgumentError
      begin
        Time.parse(value.to_s).utc
      rescue StandardError
        nil
      end
    end

    def parse_date(value)
      return nil if value.blank?
      return value if value.is_a?(Date)

      Date.iso8601(value.to_s)
    rescue ArgumentError
      begin
        Date.parse(value.to_s)
      rescue StandardError
        nil
      end
    end

    def project_identifier(raw)
      return nil unless raw.is_a?(Hash)

      hget(raw, 'identifier', 'project_identifier', 'slug', 'name')
    end

    def project_parent_identifier(raw)
      return nil unless raw.is_a?(Hash)

      value = hget(raw, 'parent_identifier', 'parent', 'parent_id')
      value = hget(value, 'identifier', 'project_identifier', 'name', 'id') if value.is_a?(Hash)
      value.presence
    end

    def project_ref_matches?(ref, project)
      resolve_project(ref)&.id == project.id
    end

    def cleanup_created_files
      @created_files.uniq.reverse_each do |path|
        FileUtils.rm_f(path) if path.present?
      end
      @created_files.clear
    rescue StandardError
      nil
    end

    def build_result
      counts = @stats.transform_keys(&:to_s)
      counts['comments'] = counts['news_comments'].to_i if counts['news_comments'].to_i > 0
      projects = @imported_projects.map do |project|
        source_identifier = @source_project_identifiers.key(project)
        source_id = @project_by_source_id.key(project)
        {
          'id' => project.id,
          'identifier' => project.identifier,
          'name' => project.name,
          'source_identifier' => source_identifier,
          'source_id' => source_id,
          'renamed' => source_identifier.present? && source_identifier != project.identifier
        }
      end
      {
        'success' => true,
        'message' => '导入成功',
        'projects' => projects,
        'renamed_projects' => @renamed_projects,
        'stats' => counts,
        'counts' => counts,
        'identifier' => projects.first&.dig('identifier'),
        'warnings' => [],
        'errors' => [],
        'created_users' => @created_users,
        'created_reference' => @created_reference.transform_values(&:uniq)
      }
    end
  end
end