# frozen_string_literal: true

module ProjectMigrator
  # Converts migration packages produced by older versions of the plugin
  # (the "reference/projects + old_id" format) into the current package schema.
  class LegacyAdapter
    def self.legacy?(raw)
      return false unless raw.is_a?(Hash)
      return true if raw['reference'].is_a?(Hash)

      projects = raw['projects']
      projects.is_a?(Array) && projects.any? { |p| p.is_a?(Hash) && (p.key?('old_id') || p['issues'].is_a?(Array)) }
    end

    def initialize(raw)
      @raw = raw.is_a?(Hash) ? raw : {}
      @ref = @raw['reference'].is_a?(Hash) ? @raw['reference'] : {}
      @old_projects = array(@raw['projects'])
      @output = base_output
      @seen_attachments = {}
      @seen_relations = {}
      @project_identifiers = {}
      @trackers_by_old_id = {}
      @statuses_by_old_id = {}
      @priorities_by_old_id = {}
      @activities_by_old_id = {}
      @document_categories_by_old_id = {}
      @roles_by_old_id = {}
      @role_key_to_name = {}
      @principals_by_old_id = {}
      @custom_fields_by_old_id = {}

      @old_projects.each do |project|
        next unless project.is_a?(Hash)

        old_id = project['old_id']
        ident = project_identifier(project)
        @project_identifiers[old_id.to_s] = ident if old_id.present? && ident.present?
      end
    end

    def convert
      convert_roles!
      convert_statuses!
      convert_trackers!
      convert_enumerations!
      convert_custom_fields!
      convert_principals!
      convert_workflows!
      convert_projects!
      @output
    end

    private

    def base_output
      {
        'format' => @raw['format'].presence || 'redmine-project-migration',
        'format_version' => @raw['format_version'] || 1,
        'plugin_version' => @raw['plugin_version'],
        'exported_at' => @raw['exported_at'],
        'source_redmine_version' => @raw.dig('source', 'redmine_version') || @raw['source_redmine_version'],
        'source' => @raw['source'].is_a?(Hash) ? @raw['source'] : {},
        'projects' => [],
        'users' => [],
        'groups' => [],
        'roles' => [],
        'trackers' => [],
        'issue_statuses' => [],
        'enumerations' => [],
        'custom_fields' => [],
        'workflows' => [],
        'members' => [],
        'issue_categories' => [],
        'versions' => [],
        'issues' => [],
        'issue_relations' => [],
        'wiki_pages' => [],
        'wiki_redirects' => [],
        'documents' => [],
        'news' => [],
        'boards' => [],
        'time_entries' => [],
        'queries' => [],
        'attachments' => []
      }
    end

    def array(value)
      value.is_a?(Array) ? value : []
    end

    def hget(hash, *keys)
      return nil unless hash.is_a?(Hash)

      keys.each do |key|
        return hash[key] if hash.key?(key) && !hash[key].nil?
      end
      nil
    end

    def truthy(value)
      [true, 1, '1', 'true', 'on', 'yes', '是'].include?(value)
    end

    def project_identifier(project)
      return nil unless project.is_a?(Hash)

      hget(project, 'identifier', 'project_identifier', 'slug', 'name')&.to_s
    end

    # ---------- reference data ----------

    def convert_roles!
      array(@ref['roles']).each do |role|
        next unless role.is_a?(Hash)

        old_id = role['old_id']
        name = hget(role, 'name', 'key')
        next if old_id.blank? || name.blank?

        builtin = role['builtin'].to_i
        new_role = {
          'id' => old_id,
          'name' => name,
          'position' => role['position'].to_i,
          'assignable' => role.key?('assignable') ? truthy(role['assignable']) : true,
          'builtin' => builtin,
          'permissions' => array(role['permissions']).map(&:to_s),
          'issues_visibility' => role['issues_visibility'].presence || 'default',
          'users_visibility' => role['users_visibility'].presence || 'members_of_visible_projects',
          'time_entries_visibility' => role['time_entries_visibility'].presence || 'all',
          'all_roles_managed' => role.key?('all_roles_managed') ? truthy(role['all_roles_managed']) : true,
          'settings' => role['settings'].is_a?(Hash) ? role['settings'] : {},
          'managed_roles' => array(role['managed_roles_json'] || role['managed_roles']),
          'default_time_entry_activity' => role['default_time_entry_activity']
        }
        @output['roles'] << new_role
        @roles_by_old_id[old_id.to_s] = new_role
        @role_key_to_name[old_id.to_s] = name
        key = role['key'].presence
        @role_key_to_name[key.to_s] = name if key.present?

        if builtin > 0
          @role_key_to_name["builtin:#{builtin}"] = name
          @role_key_to_name["builtin-#{builtin}"] = name
        end
      end
    end

    def role_name(ref)
      return nil if ref.blank?

      if ref.is_a?(Hash)
        hget(ref, 'name', 'key')&.to_s
      else
        key = ref.to_s
        @role_key_to_name[key] || @roles_by_old_id[key]&.dig('name') || key
      end
    end

    def convert_statuses!
      array(@ref['issue_statuses']).each do |status|
        next unless status.is_a?(Hash)

        old_id = status['old_id'].presence || status['id']
        name = hget(status, 'name')
        next if name.blank?

        new_status = {
          'id' => old_id,
          'name' => name,
          'is_closed' => status.key?('is_closed') ? truthy(status['is_closed']) : false,
          'position' => status['position'].to_i,
          'default_done_ratio' => status['default_done_ratio'],
          'description' => status['description']
        }
        @output['issue_statuses'] << new_status
        @statuses_by_old_id[old_id.to_s] = new_status if old_id.present?
      end
    end

    def convert_trackers!
      array(@ref['trackers']).each do |tracker|
        next unless tracker.is_a?(Hash)

        old_id = tracker['old_id'].presence || tracker['id']
        name = hget(tracker, 'name')
        next if name.blank?

        default_status_id = tracker['default_status_old_id'].presence
        default_status = default_status_id ? @statuses_by_old_id[default_status_id.to_s]&.dig('name') : nil
        new_tracker = {
          'id' => old_id,
          'name' => name,
          'position' => tracker['position'].to_i,
          'is_in_roadmap' => tracker.key?('is_in_roadmap') ? truthy(tracker['is_in_roadmap']) : true,
          'fields_bits' => tracker['fields_bits'].to_i,
          'default_status' => default_status,
          'description' => tracker['description'],
          'private_by_default' => tracker.key?('private_by_default') ? truthy(tracker['private_by_default']) : false
        }
        @output['trackers'] << new_tracker
        @trackers_by_old_id[old_id.to_s] = new_tracker if old_id.present?
      end
    end

    def convert_enumerations!
      array(@ref['issue_priorities']).each do |priority|
        next unless priority.is_a?(Hash)

        old_id = priority['old_id'].presence || priority['id']
        name = hget(priority, 'name')
        next if name.blank?

        @output['enumerations'] << {
          'id' => old_id,
          'type' => 'IssuePriority',
          'name' => name,
          'position' => priority['position'].to_i,
          'is_default' => truthy(priority['is_default']),
          'active' => priority.key?('active') ? truthy(priority['active']) : true,
          'project' => nil,
          'parent_id' => priority['parent_old_id'] || priority['parent_id']
        }
        @priorities_by_old_id[old_id.to_s] = name if old_id.present?
      end

      array(@ref['time_entry_activities']).each do |activity|
        next unless activity.is_a?(Hash)

        old_id = activity['old_id'].presence || activity['id']
        name = hget(activity, 'name')
        next if name.blank?

        project_old_id = activity['project_old_id'].presence || activity['project_id'].presence
        project_ident = project_old_id ? @project_identifiers[project_old_id.to_s] : nil
        @output['enumerations'] << {
          'id' => old_id,
          'type' => 'TimeEntryActivity',
          'name' => name,
          'position' => activity['position'].to_i,
          'is_default' => truthy(activity['is_default']),
          'active' => activity.key?('active') ? truthy(activity['active']) : true,
          'project' => project_ident,
          'parent_id' => activity['parent_old_id'] || activity['parent_id']
        }
        @activities_by_old_id[old_id.to_s] = name if old_id.present?
      end

      array(@ref['document_categories']).each do |category|
        next unless category.is_a?(Hash)

        old_id = category['old_id'].presence || category['id']
        name = hget(category, 'name')
        next if name.blank?

        @output['enumerations'] << {
          'id' => old_id,
          'type' => 'DocumentCategory',
          'name' => name,
          'position' => category['position'].to_i,
          'is_default' => truthy(category['is_default']),
          'active' => category.key?('active') ? truthy(category['active']) : true,
          'project' => nil,
          'parent_id' => category['parent_old_id'] || category['parent_id']
        }
        @document_categories_by_old_id[old_id.to_s] = name if old_id.present?
      end
    end

    def convert_custom_fields!
      array(@ref['custom_fields']).each do |cf|
        next unless cf.is_a?(Hash)

        old_id = cf['old_id'].presence || cf['id']
        name = hget(cf, 'name')
        next if name.blank?

        trackers = array(cf['tracker_old_ids']).filter_map { |old_tracker_id| @trackers_by_old_id[old_tracker_id.to_s]&.dig('name') }
        projects = array(cf['project_old_ids']).filter_map { |old_project_id| @project_identifiers[old_project_id.to_s] }
        roles = array(cf['role_keys']).filter_map { |key| role_name(key) }

        new_cf = {
          'id' => old_id,
          'type' => cf['type'],
          'name' => name,
          'field_format' => cf['field_format'].presence || 'string',
          'possible_values' => array(cf['possible_values']),
          'regexp' => cf['regexp'],
          'min_length' => cf['min_length'],
          'max_length' => cf['max_length'],
          'is_required' => truthy(cf['is_required']),
          'is_for_all' => cf.key?('is_for_all') ? truthy(cf['is_for_all']) : projects.empty?,
          'is_filter' => truthy(cf['is_filter']),
          'position' => cf['position'],
          'searchable' => truthy(cf['searchable']),
          'default_value' => cf['default_value'],
          'editable' => cf.key?('editable') ? truthy(cf['editable']) : true,
          'visible' => cf.key?('visible') ? truthy(cf['visible']) : true,
          'multiple' => truthy(cf['multiple']),
          'format_store' => cf['format_store'].is_a?(Hash) ? cf['format_store'] : {},
          'description' => cf['description'],
          'roles' => roles,
          'trackers' => trackers,
          'projects' => projects
        }
        @output['custom_fields'] << new_cf
        @custom_fields_by_old_id[old_id.to_s] = cf.merge('__new' => new_cf) if old_id.present?
      end
    end

    def convert_principals!
      array(@ref['principals']).each do |principal|
        next unless principal.is_a?(Hash)

        old_id = principal['old_id'].presence || principal['id']
        builtin_type = principal['builtin_type'].to_s
        type = principal['type'].to_s
        next if old_id.blank?
        next if builtin_type.present? || %w[AnonymousUser GroupAnonymous GroupNonMember].include?(type)
        next if principal['login'].blank? && type != 'Group'

        @principals_by_old_id[old_id.to_s] = principal
        if type == 'Group'
          name = hget(principal, 'name', 'lastname') || "group-#{old_id}"
          @output['groups'] << {
            'id' => old_id,
            'type' => 'Group',
            'name' => name,
            'lastname' => principal['lastname'].presence || name,
            'status' => principal['status'].presence || 1,
            'language' => principal['language'],
            'created_on' => principal['created_on'],
            'updated_on' => principal['updated_on'],
            'user_logins' => array(principal['group_user_logins'] || principal['user_logins']).compact,
            'custom_values' => []
          }
        else
          login = principal['login'].to_s
          @output['users'] << {
            'id' => old_id,
            'type' => 'User',
            'login' => login,
            'firstname' => principal['firstname'].presence || login,
            'lastname' => principal['lastname'].presence || 'Migrated',
            'mail' => principal['mail'],
            'admin' => false,
            'status' => principal['status'].presence || 1,
            'language' => principal['language'],
            'mail_notification' => principal['mail_notification'].presence || 'only_assigned',
            'created_on' => principal['created_on'],
            'updated_on' => principal['updated_on'],
            'custom_values' => []
          }
        end
      end
    end

    def principal_ref(old_id)
      return nil if old_id.blank?

      principal = @principals_by_old_id[old_id.to_s]
      return nil unless principal

      if principal['type'].to_s == 'Group'
        {
          'type' => 'Group',
          'name' => hget(principal, 'name', 'lastname') || "group-#{old_id}",
          'id' => old_id.to_i
        }
      else
        login = principal['login'].to_s
        {
          'type' => 'User',
          'login' => login,
          'name' => [principal['firstname'], principal['lastname']].compact.join(' ').strip.presence || login,
          'id' => old_id.to_i
        }
      end
    end

    def principal_type(old_id)
      @principals_by_old_id[old_id.to_s]&.dig('type').to_s == 'Group' ? 'Group' : 'User'
    end

    def convert_workflows!
      array(@ref['workflows']).each do |workflow|
        next unless workflow.is_a?(Hash)

        type = workflow['type'].presence || 'WorkflowTransition'
        tracker = @trackers_by_old_id[workflow['tracker_old_id'].to_s]&.dig('name')
        role = @roles_by_old_id[workflow['role_old_id'].to_s]&.dig('name')
        old_status = workflow['old_status_old_id'].present? ? @statuses_by_old_id[workflow['old_status_old_id'].to_s]&.dig('name') : nil
        new_status = workflow['new_status_old_id'].present? ? @statuses_by_old_id[workflow['new_status_old_id'].to_s]&.dig('name') : nil
        next if tracker.blank? || role.blank?

        @output['workflows'] << {
          'type' => type,
          'tracker' => tracker,
          'role' => role,
          'old_status' => old_status,
          'new_status' => new_status,
          'assignee' => truthy(workflow['assignee']),
          'author' => truthy(workflow['author']),
          'field_name' => workflow['field_name'],
          'rule' => workflow['rule']
        }
      end
    end

    def convert_custom_values(values)
      grouped = {}
      array(values).each do |entry|
        next unless entry.is_a?(Hash)

        cf_old_id = hget(entry, 'custom_field_old_id', 'custom_field_id', 'field_id', 'id')
        cf = @custom_fields_by_old_id[cf_old_id.to_s]
        name = cf ? cf['name'] : hget(entry, 'field', 'name')
        type = cf ? cf['type'] : hget(entry, 'type')
        next if name.blank?

        key = [type.to_s, name.to_s]
        (grouped[key] ||= []) << entry['value']
      end

      grouped.map do |(type, name), values|
        values = values.compact
        {
          'field' => name,
          'type' => type,
          'value' => values.length > 1 ? values : values.first
        }
      end
    end

    def convert_projects!
      @old_projects.each do |old_project|
        next unless old_project.is_a?(Hash)

        ident = project_identifier(old_project)
        next if ident.blank?

        old_project_id = old_project['old_id']
        old_issue_cfs = array(@ref['custom_fields']).select do |cf|
          next false unless cf.is_a?(Hash) && cf['type'].to_s == 'IssueCustomField'

          project_ids = array(cf['project_old_ids']).map(&:to_s)
          cf_is_for_all = cf.key?('is_for_all') ? truthy(cf['is_for_all']) : project_ids.empty?
          cf_is_for_all || project_ids.include?(old_project_id.to_s)
        end

        tracker_names = array(old_project['tracker_names']).map(&:to_s).reject(&:blank?)
        issue_tracker_names = array(old_project['issues']).filter_map do |issue|
          next unless issue.is_a?(Hash)

          issue['tracker_name'].presence || @trackers_by_old_id[issue['tracker_old_id'].to_s]&.dig('name')
        end
        tracker_names = (tracker_names + issue_tracker_names).uniq

        version_name_by_old_id = {}
        array(old_project['versions']).each do |version|
          version_name_by_old_id[version['old_id'].to_s] = version['name'] if version.is_a?(Hash) && version['old_id'].present?
        end

        default_version_name = old_project['default_version_old_id'].present? ? version_name_by_old_id[old_project['default_version_old_id'].to_s] : nil
        wiki = old_project['wiki'].is_a?(Hash) ? old_project['wiki'] : {}
        wiki_start_page = old_project['wiki_start_page'].presence || wiki['start_page']

        @output['projects'] << {
          'id' => old_project_id,
          'identifier' => ident,
          'name' => hget(old_project, 'name').presence || ident,
          'description' => old_project['description'],
          'homepage' => old_project['homepage'],
          'is_public' => old_project.key?('is_public') ? truthy(old_project['is_public']) : true,
          'status' => old_project['status'].presence || 1,
          'parent_identifier' => old_project['parent_old_id'].present? ? @project_identifiers[old_project['parent_old_id'].to_s] : old_project['parent_identifier'].presence,
          'inherit_members' => old_project.key?('inherit_members') ? truthy(old_project['inherit_members']) : false,
          'created_on' => old_project['created_on'],
          'updated_on' => old_project['updated_on'],
          'enabled_modules' => array(old_project['enabled_modules']).map(&:to_s).reject(&:blank?),
          'trackers' => tracker_names,
          'issue_custom_fields' => old_issue_cfs.map { |cf| { 'id' => cf['old_id'], 'name' => cf['name'], 'type' => 'IssueCustomField' } },
          'default_assigned_to' => principal_ref(old_project['default_assigned_to_old_id']),
          'default_version' => default_version_name,
          'default_issue_query_id' => old_project['default_issue_query_old_id'],
          'custom_values' => convert_custom_values(old_project['custom_values']),
          'wiki_start_page' => wiki_start_page
        }

        convert_members!(old_project, ident)
        category_names = convert_issue_categories!(old_project, ident)
        convert_versions!(old_project, ident)
        convert_issues!(old_project, ident, category_names, version_name_by_old_id)
        convert_wiki!(old_project, ident, wiki)
        convert_documents!(old_project, ident)
        convert_news!(old_project, ident)
        convert_boards!(old_project, ident)
        convert_time_entries!(old_project, ident)
        convert_queries!(old_project, ident)

        array(old_project['files']).each do |attachment|
          add_attachment(attachment, 'Project', { 'project' => ident })
        end
      end
    end

    def convert_members!(old_project, ident)
      array(old_project['members']).each do |member|
        next unless member.is_a?(Hash)

        principal_old_id = member['principal_old_id']
        all_roles = array(member['roles']).filter_map { |key| role_name(key) }
        direct_roles =
          if member.key?('direct_roles')
            array(member['direct_roles']).filter_map { |key| role_name(key) }
          else
            all_roles
          end
        @output['members'] << {
          'project' => ident,
          'principal' => principal_ref(principal_old_id),
          'principal_type' => principal_type(principal_old_id),
          'roles' => direct_roles,
          'direct_roles' => direct_roles,
          'all_roles' => (all_roles + direct_roles).uniq,
          'created_on' => member['created_on'],
          'mail_notification' => member.key?('mail_notification') ? truthy(member['mail_notification']) : true
        }
      end
    end

    def convert_issue_categories!(old_project, ident)
      names = {}
      array(old_project['issue_categories']).each do |category|
        next unless category.is_a?(Hash)

        old_id = category['old_id'].presence || category['id']
        names[old_id.to_s] = category['name'] if old_id.present?
        @output['issue_categories'] << {
          'id' => old_id,
          'project' => ident,
          'name' => category['name'],
          'assigned_to' => principal_ref(category['assigned_to_old_id'])
        }
      end
      names
    end

    def convert_versions!(old_project, ident)
      array(old_project['versions']).each do |version|
        next unless version.is_a?(Hash)

        @output['versions'] << {
          'id' => version['old_id'].presence || version['id'],
          'project' => ident,
          'name' => version['name'],
          'description' => version['description'],
          'effective_date' => version['effective_date'],
          'wiki_page_title' => version['wiki_page_title'],
          'status' => version['status'],
          'sharing' => version['sharing'],
          'created_on' => version['created_on'],
          'updated_on' => version['updated_on'],
          'custom_values' => convert_custom_values(version['custom_values'])
        }
        array(version['attachments']).each do |attachment|
          add_attachment(attachment, 'Version', { 'project' => ident, 'version' => version['name'] })
        end
      end
    end

    def convert_issues!(old_project, ident, category_names, version_name_by_old_id)
      array(old_project['issues']).each do |issue|
        next unless issue.is_a?(Hash)

        old_issue_id = issue['old_id'].presence || issue['id']
        tracker_name = issue['tracker_name'].presence || @trackers_by_old_id[issue['tracker_old_id'].to_s]&.dig('name')
        status_name = @statuses_by_old_id[issue['status_old_id'].to_s]&.dig('name')
        priority_name = @priorities_by_old_id[issue['priority_old_id'].to_s]

        journals = array(issue['journals']).map do |journal|
          next unless journal.is_a?(Hash)

          {
            'user' => principal_ref(journal['user_old_id']),
            'updated_by' => principal_ref(journal['updated_by_old_id']),
            'notes' => journal['notes'],
            'private_notes' => truthy(journal['private_notes']),
            'created_on' => journal['created_on'],
            'updated_on' => journal['updated_on'],
            'details' => array(journal['details']).map do |detail|
              next unless detail.is_a?(Hash)

              {
                'property' => detail['property'],
                'prop_key' => detail['prop_key'],
                'old_value' => detail['old_value'],
                'new_value' => detail['value']
              }
            end.compact
          }
        end.compact

        watchers = array(issue['watchers']).filter_map do |watcher|
          watcher.is_a?(Hash) ? principal_ref(watcher['principal_old_id'] || watcher['old_id']) : principal_ref(watcher)
        end

        @output['issues'] << {
          'id' => old_issue_id,
          'project' => ident,
          'tracker' => tracker_name,
          'status' => status_name,
          'priority' => priority_name,
          'author' => principal_ref(issue['author_old_id']),
          'assigned_to' => principal_ref(issue['assigned_to_old_id']),
          'category' => category_names[issue['category_old_id'].to_s],
          'fixed_version' => version_name_by_old_id[issue['fixed_version_old_id'].to_s],
          'parent_id' => issue['parent_old_id'],
          'subject' => issue['subject'],
          'description' => issue['description'],
          'start_date' => issue['start_date'],
          'due_date' => issue['due_date'],
          'done_ratio' => issue['done_ratio'],
          'estimated_hours' => issue['estimated_hours'],
          'is_private' => truthy(issue['is_private']),
          'lock_version' => issue['lock_version'],
          'created_on' => issue['created_on'],
          'updated_on' => issue['updated_on'],
          'closed_on' => issue['closed_on'],
          'watchers' => watchers,
          'custom_values' => convert_custom_values(issue['custom_values']),
          'journals' => journals
        }

        array(issue['attachments']).each do |attachment|
          add_attachment(attachment, 'Issue', { 'project' => ident, 'issue_id' => old_issue_id })
        end

        array(issue['relations']).each do |relation|
          next unless relation.is_a?(Hash)

          from_id = relation['issue_from_old_id'].presence || old_issue_id
          to_id = relation['issue_to_old_id']
          next if from_id.blank? || to_id.blank?

          key = [from_id.to_s, to_id.to_s, relation['relation_type'].to_s, relation['delay'].to_s]
          next if @seen_relations[key]

          @seen_relations[key] = true
          @output['issue_relations'] << {
            'id' => relation['old_id'].presence || relation['id'],
            'issue_from_id' => from_id,
            'issue_to_id' => to_id,
            'relation_type' => relation['relation_type'],
            'delay' => relation['delay']
          }
        end
      end
    end

    def convert_wiki!(old_project, ident, wiki)
      pages = array(wiki['pages'])
      title_by_old_id = {}
      pages.each do |page|
        next unless page.is_a?(Hash)

        title_by_old_id[page['old_id'].to_s] = page['title'] if page['old_id'].present?
      end

      pages.each do |page|
        next unless page.is_a?(Hash)

        content = page['content'].is_a?(Hash) ? page['content'] : {}
        versions = array(page['versions']).map do |version|
          next unless version.is_a?(Hash)

          {
            'version' => version['version'],
            'author' => principal_ref(version['author_old_id']),
            'text' => version['text'],
            'comments' => version['comments'],
            'updated_on' => version['updated_on']
          }
        end.compact

        if versions.empty? && content.present?
          versions << {
            'version' => content['version'].presence || 1,
            'author' => principal_ref(content['author_old_id']),
            'text' => content['text'],
            'comments' => content['comments'],
            'updated_on' => content['updated_on']
          }
        end

        latest = versions.max_by { |version| version['version'].to_i } || {}
        content_text = content['text'].presence || latest['text']
        content_author = principal_ref(content['author_old_id']) || latest['author']
        content_updated_on = content['updated_on'].presence || latest['updated_on']
        content_comments = content['comments'].presence || latest['comments']
        content_version = content['version'].presence || latest['version']

        @output['wiki_pages'] << {
          'id' => page['old_id'].presence || page['id'],
          'project' => ident,
          'title' => page['title'],
          'parent' => page['parent_old_id'].present? ? title_by_old_id[page['parent_old_id'].to_s] : page['parent'].presence,
          'protected' => truthy(page['protected']),
          'created_on' => page['created_on'],
          'versions' => versions,
          'content' => content_text,
          'author' => content_author,
          'updated_on' => content_updated_on,
          'comments' => content_comments,
          'version' => content_version,
          'attachments' => nil
        }

        array(page['attachments']).each do |attachment|
          add_attachment(attachment, 'WikiPage', { 'project' => ident, 'wiki_page' => page['title'] })
        end
      end

      array(wiki['redirects']).each do |redirect|
        next unless redirect.is_a?(Hash)

        @output['wiki_redirects'] << {
          'project' => ident,
          'title' => redirect['title'],
          'redirects_to' => redirect['redirects_to'],
          'created_on' => redirect['created_on'],
          'same_wiki' => true
        }
      end
    end

    def convert_documents!(old_project, ident)
      array(old_project['documents']).each do |document|
        next unless document.is_a?(Hash)

        category = @document_categories_by_old_id[document['category_old_id'].to_s] || document['category']
        @output['documents'] << {
          'id' => document['old_id'].presence || document['id'],
          'project' => ident,
          'title' => document['title'],
          'description' => document['description'],
          'category' => category,
          'created_on' => document['created_on'],
          'custom_values' => convert_custom_values(document['custom_values'])
        }
        array(document['attachments']).each do |attachment|
          add_attachment(attachment, 'Document', { 'project' => ident, 'document' => document['title'] })
        end
      end
    end

    def convert_news!(old_project, ident)
      array(old_project['news']).each do |news|
        next unless news.is_a?(Hash)

        comments = array(news['comments']).map do |comment|
          next unless comment.is_a?(Hash)

          {
            'id' => comment['old_id'].presence || comment['id'],
            'author' => principal_ref(comment['author_old_id']),
            'content' => comment['content'],
            'created_on' => comment['created_on'],
            'updated_on' => comment['updated_on']
          }
        end.compact

        @output['news'] << {
          'id' => news['old_id'].presence || news['id'],
          'project' => ident,
          'title' => news['title'],
          'summary' => news['summary'],
          'description' => news['description'],
          'author' => principal_ref(news['author_old_id']),
          'created_on' => news['created_on'],
          'comments_count' => news['comments_count'].presence || comments.length,
          'comments' => comments
        }
        array(news['attachments']).each do |attachment|
          add_attachment(attachment, 'News', { 'project' => ident, 'news_id' => news['old_id'] })
        end
      end
    end

    def convert_boards!(old_project, ident)
      array(old_project['boards']).each do |board|
        next unless board.is_a?(Hash)

        board_id = board['old_id'].presence || board['id']
        messages = array(board['messages']).map do |message|
          next unless message.is_a?(Hash)

          message_id = message['old_id'].presence || message['id']
          array(message['attachments']).each do |attachment|
            add_attachment(attachment, 'Message', { 'project' => ident, 'board' => board['name'], 'message_id' => message_id })
          end

          {
            'id' => message_id,
            'board_id' => board_id,
            'parent_id' => message['parent_old_id'],
            'subject' => message['subject'],
            'content' => message['content'],
            'author' => principal_ref(message['author_old_id']),
            'created_on' => message['created_on'],
            'updated_on' => message['updated_on'],
            'locked' => truthy(message['locked']),
            'sticky' => message['sticky'].to_i
          }
        end.compact

        @output['boards'] << {
          'id' => board_id,
          'project' => ident,
          'name' => board['name'],
          'description' => board['description'],
          'position' => board['position'].to_i,
          'parent_id' => board['parent_old_id'],
          'messages' => messages
        }
      end
    end

    def convert_time_entries!(old_project, ident)
      array(old_project['time_entries']).each do |entry|
        next unless entry.is_a?(Hash)

        user = principal_ref(entry['user_old_id']) || principal_ref(entry['author_old_id'])
        author = principal_ref(entry['author_old_id']) || user
        @output['time_entries'] << {
          'id' => entry['old_id'].presence || entry['id'],
          'project' => ident,
          'user' => user,
          'author' => author,
          'issue_id' => entry['issue_old_id'],
          'hours' => entry['hours'],
          'comments' => entry['comments'],
          'activity' => @activities_by_old_id[entry['activity_old_id'].to_s] || entry['activity'],
          'spent_on' => entry['spent_on'],
          'tyear' => entry['tyear'],
          'tmonth' => entry['tmonth'],
          'tweek' => entry['tweek'],
          'created_on' => entry['created_on'],
          'updated_on' => entry['updated_on'],
          'custom_values' => convert_custom_values(entry['custom_values'])
        }
      end
    end

    def convert_queries!(old_project, ident)
      array(old_project['queries']).each do |query|
        next unless query.is_a?(Hash)

        @output['queries'] << {
          'id' => query['old_id'].presence || query['id'],
          'project' => ident,
          'name' => query['name'],
          'type' => query['type'].presence || 'IssueQuery',
          'user' => principal_ref(query['user_old_id']),
          'visibility' => query['visibility'],
          'description' => query['description'],
          'filters' => query['filters'].is_a?(Hash) ? query['filters'] : {},
          'column_names' => query['column_names'],
          'sort_criteria' => query['sort_criteria'],
          'group_by' => query['group_by'],
          'options' => query['options'].is_a?(Hash) ? query['options'] : {},
          'roles' => array(query['role_keys']).filter_map { |key| role_name(key) }
        }
      end
    end

    def add_attachment(attachment, container_type, container_ref)
      return unless attachment.is_a?(Hash)
      return if truthy(attachment['missing']) || attachment['package_path'].blank?

      old_id = attachment['old_id'].presence || attachment['id']
      return if old_id.present? && @seen_attachments[old_id.to_s]

      @seen_attachments[old_id.to_s] = true if old_id.present?
      digest = attachment['digest'].to_s
      digest = nil unless digest.match?(/\A[0-9a-f]{64}\z/i)

      @output['attachments'] << {
        'id' => old_id,
        'container_type' => container_type,
        'container_ref' => container_ref,
        'filename' => attachment['filename'],
        'filesize' => attachment['filesize'],
        'content_type' => attachment['content_type'],
        'digest' => digest,
        'description' => attachment['description'],
        'author' => principal_ref(attachment['author_old_id']),
        'created_on' => attachment['created_on'],
        'downloads' => attachment['downloads'],
        'file_entry' => attachment['package_path'],
        'package_path' => attachment['package_path']
      }
    end
  end
end