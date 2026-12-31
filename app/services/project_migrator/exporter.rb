# frozen_string_literal: true

require 'digest'
require 'securerandom'

module ProjectMigrator
  class Exporter
    def initialize(project:, include_subprojects: true, include_wiki_docs: true)
      @root_project = project
      @include_subprojects = include_subprojects
      @include_wiki_docs = include_wiki_docs

      @projects = [project]
      if include_subprojects
        @projects += project.descendants.order(:lft, :id).to_a
      end
      @projects = @projects.uniq.sort_by { |p| [p.lft.to_i, p.id.to_i] }
      @project_ids = @projects.map(&:id)

      @users = {}
      @groups = {}
      @roles = {}
      @trackers = {}
      @statuses = {}
      @enumerations = {}
      @custom_fields = {}
      @attachments = []
      @attachment_ids = {}
      @files = {}
      @issues = []
      @issue_relations = []
      @members = []
      @categories = []
      @versions = []
      @wiki_pages = []
      @wiki_redirects = []
      @documents = []
      @news = []
      @boards = []
      @time_entries = []
      @queries = []
      @workflows = []
    end

    # Returns [payload_hash, files_hash] where files_hash is entry_name => binary bytes.
    def export
      serialize_projects!
      serialize_all_users!
      serialize_config!
      serialize_wiki_and_content! if @include_wiki_docs
      serialize_time_entries_and_queries! if @include_wiki_docs
      serialize_queries! unless @include_wiki_docs
      serialize_workflows!

      payload = {
        'format' => ProjectMigrator::FORMAT_NAME,
        'format_version' => ProjectMigrator::FORMAT_VERSION,
        'plugin_version' => ProjectMigrator::VERSION,
        'exported_at' => Time.now.utc.iso8601,
        'source_redmine_version' => Redmine::VERSION.to_s,
        'root_project_identifier' => @root_project.identifier,
        'include_subprojects' => @include_subprojects ? true : false,
        'include_wiki_docs' => @include_wiki_docs ? true : false,
        # Lightweight index of every source project. It lets the importer map
        # journal references (for example project_id changes) that point to a
        # project outside the exported subtree, without exporting its data.
        'project_index' => Project.order(:id).pluck(:id, :identifier, :name).map do |id, identifier, name|
          { 'id' => id, 'identifier' => identifier, 'name' => name }
        end,
        'projects' => serialize_projects,
        'users' => @users.values,
        'groups' => @groups.values,
        'roles' => @roles.values,
        'trackers' => @trackers.values,
        'issue_statuses' => @statuses.values,
        'enumerations' => @enumerations.values,
        'custom_fields' => @custom_fields.values,
        'workflows' => @workflows,
        'settings' => export_settings,
        'members' => @members,
        'issue_categories' => @categories,
        'versions' => @versions,
        'issues' => @issues,
        'issue_relations' => @issue_relations,
        'wiki_pages' => @wiki_pages,
        'wiki_redirects' => @wiki_redirects,
        'documents' => @documents,
        'news' => @news,
        'boards' => @boards,
        'time_entries' => @time_entries,
        'queries' => @queries,
        'attachments' => @attachments
      }

      [payload, @files]
    end

    private

    def serialize_projects
      @projects.map do |project|
        {
          'id' => project.id,
          'identifier' => project.identifier,
          'name' => project.name,
          'description' => project.description,
          'homepage' => project.homepage,
          'is_public' => project.is_public,
          'status' => project.status,
          'parent_identifier' => project.parent && @project_ids.include?(project.parent_id) ? project.parent.identifier : nil,
          'inherit_members' => project.inherit_members,
          'created_on' => time_str(project.created_on),
          'updated_on' => time_str(project.updated_on),
          'enabled_modules' => project.enabled_modules.map(&:name),
          'trackers' => project.trackers.map(&:name),
          'issue_custom_fields' => project.issue_custom_fields.map { |cf| custom_field_ref(cf) },
          'default_assigned_to' => principal_ref(project.default_assigned_to),
          'default_version' => project.default_version&.name,
          'default_issue_query_id' => project.default_issue_query_id,
          'custom_values' => custom_values_for(project),
          'wiki_start_page' => project.wiki&.start_page
        }
      end
    end

    # Kept for callers that want the project array before #export is called.
    def collect_projects!
      serialize_projects.each { |p| p }
    end

    def serialize_projects!
      @projects.each do |project|
        project.trackers.each { |tracker| add_tracker(tracker) }
        project.issue_custom_fields.each { |cf| add_custom_field(cf) }
        add_custom_values_cfs(project)
        add_principal(project.default_assigned_to)

        Member.where(project_id: project.id).order(:id).each do |member|
          principal = member.principal
          add_principal(principal)
          direct_roles = member.member_roles.select { |mr| mr.inherited_from.nil? }.map { |mr| mr.role&.name }.compact.uniq
          @members << {
            'project' => project.identifier,
            'principal' => principal_ref(principal),
            'principal_type' => principal.is_a?(Group) ? 'Group' : 'User',
            'roles' => direct_roles,
            'direct_roles' => direct_roles,
            'all_roles' => member.roles.map(&:name).uniq,
            'created_on' => time_str(member.created_on),
            'mail_notification' => member.mail_notification
          }
        end

        project.issue_categories.includes(:assigned_to).each do |category|
          add_principal(category.assigned_to)
          @categories << {
            'id' => category.id,
            'project' => project.identifier,
            'name' => category.name,
            'assigned_to' => principal_ref(category.assigned_to)
          }
        end

        project.versions.includes(:custom_values).each do |version|
          add_custom_values_cfs(version)
          @versions << {
            'id' => version.id,
            'project' => project.identifier,
            'name' => version.name,
            'description' => version.description,
            'effective_date' => version.effective_date&.iso8601,
            'wiki_page_title' => version.wiki_page_title,
            'status' => version.status,
            'sharing' => version.sharing,
            'created_on' => time_str(version.created_on),
            'updated_on' => time_str(version.updated_on),
            'custom_values' => custom_values_for(version)
          }
          collect_attachments(version, 'Version', { 'project' => project.identifier, 'version' => version.name })
        end

        collect_attachments(project, 'Project', { 'project' => project.identifier })

        project.issues.includes(:tracker, :status, :priority, :author, :assigned_to, :category, :fixed_version,
                                :watcher_users, :custom_values, :journals, :attachments).find_each do |issue|
          serialize_issue!(project, issue)
        end

        @issues.select { |i| i['project'] == project.identifier }.each do |issue_data|
          issue = project.issues.find_by(id: issue_data['id'])
          next unless issue

          issue.relations_from.includes(:issue_to).each do |relation|
            next unless @issues.any? { |i| i['id'] == relation.issue_to_id }

            @issue_relations << {
              'id' => relation.id,
              'issue_from_id' => relation.issue_from_id,
              'issue_to_id' => relation.issue_to_id,
              'relation_type' => relation.relation_type,
              'delay' => relation.delay
            }
          end
        end
      end
    end

    def serialize_issue!(project, issue)
      add_principal(issue.author)
      add_principal(issue.assigned_to)
      add_tracker(issue.tracker)
      add_status(issue.status)
      add_enumeration(issue.priority) if issue.priority
      issue.watcher_users.each { |u| add_principal(u) }
      add_custom_values_cfs(issue)

      journals = issue.journals.includes(:user, :updated_by, :details).order(:id).map do |journal|
        add_principal(journal.user)
        add_principal(journal.updated_by)
        {
          'id' => journal.id,
          'user' => principal_ref(journal.user),
          'updated_by' => principal_ref(journal.updated_by),
          'notes' => journal.notes,
          'private_notes' => journal.private_notes,
          'created_on' => time_str(journal.created_on),
          'updated_on' => time_str(journal.updated_on),
          'details' => journal.details.map do |detail|
            {
              'id' => detail.id,
              'property' => detail.property,
              'prop_key' => detail.prop_key,
              'old_value' => detail.old_value,
              'new_value' => detail.value
            }
          end
        }
      end

      @issues << {
        'id' => issue.id,
        'project' => project.identifier,
        'tracker' => issue.tracker&.name,
        'status' => issue.status&.name,
        'priority' => issue.priority&.name,
        'subject' => issue.subject,
        'description' => issue.description,
        'author' => principal_ref(issue.author),
        'assigned_to' => principal_ref(issue.assigned_to),
        'category' => issue.category&.name,
        'fixed_version' => issue.fixed_version&.name,
        'parent_id' => issue.parent_id,
        'lft' => issue.lft,
        'rgt' => issue.rgt,
        'start_date' => issue.start_date&.iso8601,
        'due_date' => issue.due_date&.iso8601,
        'done_ratio' => issue.done_ratio,
        'estimated_hours' => issue.estimated_hours,
        'is_private' => issue.is_private,
        'lock_version' => issue.lock_version,
        'created_on' => time_str(issue.created_on),
        'updated_on' => time_str(issue.updated_on),
        'closed_on' => time_str(issue.closed_on),
        'watchers' => issue.watcher_users.map { |u| principal_ref(u) },
        'custom_values' => custom_values_for(issue),
        'journals' => journals
      }

      collect_attachments(issue, 'Issue', { 'project' => project.identifier, 'issue_id' => issue.id })
    end

    def serialize_wiki_and_content!
      @projects.each do |project|
        project.issuable? if false
        project.boards.includes(:messages).order(:position, :id).each do |board|
          board_data = {
            'id' => board.id,
            'project' => project.identifier,
            'name' => board.name,
            'description' => board.description,
            'position' => board.position,
            'parent_id' => board.parent_id
          }
          board.messages.order(:created_on, :id).each do |message|
            add_principal(message.author)
            message_data = {
              'id' => message.id,
              'board_id' => board.id,
              'parent_id' => message.parent_id,
              'subject' => message.subject,
              'content' => message.content,
              'author' => principal_ref(message.author),
              'created_on' => time_str(message.created_on),
              'updated_on' => time_str(message.updated_on),
              'locked' => message.locked,
              'sticky' => message.sticky
            }
            (board_data['messages'] ||= []) << message_data
            collect_attachments(message, 'Message',
                                { 'project' => project.identifier, 'board' => board.name, 'message_id' => message.id })
          end
          @boards << board_data
        end

        project.documents.includes(:category, :custom_values, :attachments).each do |document|
          add_enumeration(document.category) if document.category
          add_custom_values_cfs(document)
          @documents << {
            'id' => document.id,
            'project' => project.identifier,
            'title' => document.title,
            'description' => document.description,
            'category' => document.category&.name,
            'created_on' => time_str(document.created_on),
            'custom_values' => custom_values_for(document)
          }
          collect_attachments(document, 'Document', { 'project' => project.identifier, 'document' => document.title })
        end

        project.news.includes(:author, :comments, :attachments).each do |news|
          add_principal(news.author)
          news_data = {
            'id' => news.id,
            'project' => project.identifier,
            'title' => news.title,
            'summary' => news.summary,
            'description' => news.description,
            'author' => principal_ref(news.author),
            'created_on' => time_str(news.created_on),
            'comments_count' => news.comments_count,
            'comments' => news.comments.order(:created_on, :id).map do |comment|
              add_principal(comment.author)
              {
                'id' => comment.id,
                'author' => principal_ref(comment.author),
                'content' => comment.content,
                'created_on' => time_str(comment.created_on),
                'updated_on' => time_str(comment.updated_on)
              }
            end
          }
          @news << news_data
          collect_attachments(news, 'News', { 'project' => project.identifier, 'news_id' => news.id })
        end

        if project.wiki
          if project.wiki.start_page.present?
            p = serialize_projects.find { |entry| entry['identifier'] == project.identifier }
            p['wiki_start_page'] = project.wiki.start_page if p
          end

          wiki = project.wiki
          pages = wiki.pages.includes(:content, :parent).order(:id).to_a
          pages_by_id = pages.index_by(&:id)
          pages.each do |page|
            parent_title = page.parent && pages_by_id[page.parent_id] ? page.parent.title : nil
            content = page.content
            versions = content ? content.versions.order(:version).to_a : []
            versions = [content].compact if versions.empty? && content
            versions_data = versions.map do |v|
              author = v.respond_to?(:author) ? v.author : content.author
              add_principal(author)
              {
                'version' => v.version,
                'author' => principal_ref(author),
                'text' => v.text,
                'comments' => v.comments,
                'updated_on' => time_str(v.updated_on)
              }
            end
            latest = versions_data.max_by { |v| v['version'].to_i }
            @wiki_pages << {
              'id' => page.id,
              'project' => project.identifier,
              'title' => page.title,
              'parent' => parent_title,
              'protected' => page.protected,
              'created_on' => time_str(page.created_on),
              'versions' => versions_data,
              'content' => latest&.dig('text'),
              'author' => latest&.dig('author'),
              'updated_on' => latest&.dig('updated_on'),
              'comments' => latest&.dig('comments'),
              'version' => latest&.dig('version'),
              'attachments' => nil
            }
            collect_attachments(page, 'WikiPage', { 'project' => project.identifier, 'wiki_page' => page.title })
          end

          wiki.redirects.each do |redirect|
            @wiki_redirects << {
              'project' => project.identifier,
              'title' => redirect.title,
              'redirects_to' => redirect.redirects_to,
              'created_on' => time_str(redirect.created_on),
              'same_wiki' => redirect.redirects_to_wiki_id == wiki.id
            }
          end
        end
      end
    end

    def serialize_time_entries_and_queries!
      @projects.each do |project|
        project.time_entries.includes(:user, :author, :activity, :issue, :custom_values).find_each do |entry|
          add_principal(entry.user)
          add_principal(entry.author)
          add_enumeration(entry.activity) if entry.activity
          add_custom_values_cfs(entry)
          @time_entries << {
            'id' => entry.id,
            'project' => project.identifier,
            'user' => principal_ref(entry.user),
            'author' => principal_ref(entry.author),
            'issue_id' => entry.issue_id,
            'hours' => entry.hours.to_f,
            'comments' => entry.comments,
            'activity' => entry.activity&.name,
            'spent_on' => entry.spent_on&.iso8601,
            'tyear' => entry.tyear,
            'tmonth' => entry.tmonth,
            'tweek' => entry.tweek,
            'created_on' => time_str(entry.created_on),
            'updated_on' => time_str(entry.updated_on),
            'custom_values' => custom_values_for(entry)
          }
        end
      end
      serialize_queries!
    end

    def serialize_queries!
      # Export both project-scoped queries and global queries (project_id is
      # nil). The global queries include user-saved queries such as "项目目标"
      # and the built-in global queries shown in the custom-query sidebar.
      scope = Query.where('queries.project_id IS NULL OR queries.project_id IN (?)', @project_ids)
      scope.includes(:project, :user, :roles).order(:id).each do |query|
        add_principal(query.user)
        query.roles.each { |role| @roles[role.id] = role_data(role) }
        @queries << {
          'id' => query.id,
          'project' => query.project&.identifier,
          'name' => query.name,
          'type' => query.class.name,
          'user_id' => query.user_id,
          'user' => principal_ref(query.user),
          'visibility' => query.visibility,
          'description' => query.description,
          'filters' => json_safe(query.filters),
          'column_names' => json_safe(query.column_names),
          'sort_criteria' => json_safe(query.sort_criteria),
          'group_by' => query.group_by,
          'options' => json_safe(query.options),
          'roles' => query.roles.map(&:name)
        }
      end
    end

    def serialize_workflows!
      tracker_ids = @trackers.keys
      role_ids = @roles.keys
      @workflows = WorkflowRule.where(tracker_id: tracker_ids, role_id: role_ids).order(:id).map do |rule|
        {
          'type' => rule.class.name,
          'tracker' => rule.tracker&.name,
          'role' => rule.role&.name,
          'old_status' => rule.old_status&.name,
          'new_status' => rule.new_status&.name,
          'assignee' => rule.assignee,
          'author' => rule.author,
          'field_name' => rule.field_name,
          'rule' => rule.rule
        }
      end
    end

    def export_settings
      role = nil
      if Setting.new_project_user_role_id.present?
        role = Role.find_by(id: Setting.new_project_user_role_id.to_i)
      end
      data = {
        'default_language' => Setting.default_language,
        'new_project_user_role_id' => Setting.new_project_user_role_id.to_s,
        'new_project_user_role' => role&.name
      }
      ProjectMigrator::MIGRATABLE_SETTING_KEYS.each do |name|
        begin
          data[name] = json_safe(Setting[name])
        rescue StandardError
          # A setting introduced/removed between Redmine versions must not
          # break the whole export.
        end
      end
      data
    end

    def serialize_config!
      @roles = Role.order(:builtin, :position, :id).each_with_object({}) { |role, h| h[role.id] = role_data(role) }

      @statuses = IssueStatus.order(:position, :id).each_with_object({}) do |status, h|
        h[status.id] = {
          'id' => status.id,
          'name' => status.name,
          'is_closed' => status.is_closed,
          'position' => status.position,
          'default_done_ratio' => status.default_done_ratio,
          'description' => status.description
        }
      end

      # Export every tracker and custom field definition, not only the ones
      # referenced by the selected projects. A project migration package must
      # also carry unused global configuration (e.g. roles/trackers that only
      # participate in workflows) so the target ends up with the same setup.
      Tracker.order(:position, :id).each do |tracker|
        @trackers[tracker.id] = tracker_data(tracker)
        add_status(tracker.default_status) if tracker.default_status
      end

      CustomField.order(:id).each { |cf| add_custom_field(cf) }

      @trackers.each_key do |id|
        tracker = Tracker.find_by(id: id)
        next unless tracker

        @trackers[id] = tracker_data(tracker)
      end

      # Export all global enumerations of the standard types plus project-local
      # time entry activities for the selected projects.
      enum_records = []
      ['IssuePriority', 'DocumentCategory', 'TimeEntryActivity'].each do |klass_name|
        klass = klass_name.safe_constantize
        next unless klass

        scope = klass.all
        if klass_name == 'TimeEntryActivity'
          scope = scope.where('project_id IS NULL OR project_id IN (?)', @project_ids)
        end
        enum_records.concat(scope.to_a)
      end
      enum_records.uniq(&:id).each { |enum| add_enumeration(enum) }
    end

    def serialize_issue_categories_and_versions!
      # Intentionally empty: categories and versions are gathered in serialize_projects!.
    end

    # ---------- helper serializers ----------

    def role_data(role)
      {
        'id' => role.id,
        'name' => role.name,
        'position' => role.position,
        'assignable' => role.assignable,
        'builtin' => role.builtin,
        'permissions' => Array(role.permissions).map(&:to_s),
        'issues_visibility' => role.issues_visibility,
        'users_visibility' => role.users_visibility,
        'time_entries_visibility' => role.time_entries_visibility,
        'all_roles_managed' => role.all_roles_managed,
        'settings' => json_safe(role.settings),
        'managed_roles' => role.managed_roles.map(&:name),
        'default_time_entry_activity' => role.default_time_entry_activity&.name
      }
    end

    def tracker_data(tracker)
      {
        'id' => tracker.id,
        'name' => tracker.name,
        'position' => tracker.position,
        'is_in_roadmap' => tracker.is_in_roadmap,
        'fields_bits' => tracker.fields_bits,
        'default_status' => tracker.default_status&.name,
        'description' => tracker.description,
        'private_by_default' => tracker.private_by_default
      }
    end

    def add_tracker(tracker)
      return if tracker.nil? || @trackers.key?(tracker.id)

      @trackers[tracker.id] = tracker_data(tracker)
      add_status(tracker.default_status) if tracker.default_status
    end

    def add_status(status)
      return if status.nil? || @statuses.key?(status.id)

      @statuses[status.id] = {
        'id' => status.id,
        'name' => status.name,
        'is_closed' => status.is_closed,
        'position' => status.position,
        'default_done_ratio' => status.default_done_ratio,
        'description' => status.description
      }
    end

    def add_enumeration(enum)
      return if enum.nil? || @enumerations.key?(enum.id)

      @enumerations[enum.id] = {
        'id' => enum.id,
        'type' => enum.class.name,
        'name' => enum.name,
        'position' => enum.position,
        'is_default' => enum.is_default,
        'active' => enum.active,
        'project' => enum.respond_to?(:project) && enum.project ? enum.project.identifier : nil,
        'parent_id' => enum.respond_to?(:parent_id) ? enum.parent_id : nil
      }
    end

    def principal_ref(principal)
      return nil if principal.nil?

      if principal.is_a?(Group)
        add_group(principal)
        { 'type' => 'Group', 'name' => principal.name, 'id' => principal.id }
      else
        add_user(principal)
        { 'type' => 'User', 'login' => principal.login, 'name' => principal.name, 'id' => principal.id }
      end
    end

    def add_principal(principal)
      return if principal.nil?

      if principal.is_a?(Group)
        add_group(principal)
      elsif principal.is_a?(User)
        add_user(principal)
      end
    end

    def serialize_all_users!
      User.where.not(login: [nil, '']).order(:id).find_each do |user|
        add_user(user)
      end
    end

    def add_user(user)
      return if user.nil? || user.login.blank? || (user.respond_to?(:anonymous?) && user.anonymous?) || @users.key?(user.id)

      @users[user.id] = {
        'id' => user.id,
        'type' => user.class.name,
        'login' => user.login,
        'firstname' => user.firstname,
        'lastname' => user.lastname,
        'mail' => user.mail,
        'admin' => user.admin,
        'status' => user.status,
        'language' => user.language,
        'mail_notification' => user.mail_notification,
        'hashed_password' => user.hashed_password,
        'salt' => user.salt,
        'must_change_passwd' => user.must_change_passwd,
        'passwd_changed_on' => time_str(user.passwd_changed_on),
        'created_on' => time_str(user.created_on),
        'updated_on' => time_str(user.updated_on),
        'custom_values' => persisted_custom_values_for(user)
      }
    end

    def add_group(group)
      return if group.nil? || @groups.key?(group.id)

      members = group.users.order(:id).to_a
      members.each { |u| add_user(u) }
      @groups[group.id] = {
        'id' => group.id,
        'type' => 'Group',
        'name' => group.name,
        'lastname' => group.lastname,
        'status' => group.status,
        'language' => group.language,
        'created_on' => time_str(group.created_on),
        'updated_on' => time_str(group.updated_on),
        'user_logins' => members.map(&:login),
        'custom_values' => custom_values_for(group)
      }
    end

    def add_custom_field(cf)
      return if cf.nil? || @custom_fields.key?(cf.id)

      data = {
        'id' => cf.id,
        'type' => cf.class.name,
        'name' => cf.name,
        'field_format' => cf.field_format,
        'possible_values' => cf.respond_to?(:read_attribute) ? cf.read_attribute(:possible_values) : cf.possible_values,
        'regexp' => cf.regexp,
        'min_length' => cf.min_length,
        'max_length' => cf.max_length,
        'is_required' => cf.is_required,
        'is_for_all' => cf.is_for_all,
        'is_filter' => cf.is_filter,
        'position' => cf.position,
        'searchable' => cf.searchable,
        'default_value' => cf.default_value,
        'editable' => cf.respond_to?(:editable) ? cf.editable : nil,
        'visible' => cf.respond_to?(:visible) ? cf.visible : nil,
        'multiple' => cf.respond_to?(:multiple) ? cf.multiple : nil,
        'format_store' => json_safe(cf.respond_to?(:format_store) ? cf.format_store : nil),
        'description' => cf.respond_to?(:description) ? cf.description : nil,
        'roles' => cf.respond_to?(:roles) ? cf.roles.map(&:name) : [],
        'trackers' => [],
        'projects' => []
      }
      if cf.respond_to?(:trackers)
        data['trackers'] = cf.trackers.map(&:name)
        cf.trackers.each { |tracker| add_tracker(tracker) }
      end
      if cf.respond_to?(:projects)
        data['projects'] = cf.projects.where(id: @project_ids).map(&:identifier)
      end
      @custom_fields[cf.id] = data
    end

    def add_custom_values_cfs(record)
      return unless record.respond_to?(:custom_field_values)

      record.custom_field_values.each do |custom_value|
        next if custom_value.value.blank?

        add_custom_field(custom_value.custom_field)
      end
    end

    # Export existing custom_values rows verbatim, including explicitly saved
    # empty values. custom_field_values only returns synthesized values and
    # drops blank persisted rows, which makes a migrated user look different
    # from the source database even though the UI renders the same form.
    def persisted_custom_values_for(record)
      return [] unless record.respond_to?(:custom_values)

      record.custom_values.includes(:custom_field).order(:id).filter_map do |custom_value|
        cf = custom_value.custom_field
        next if cf.nil?

        add_custom_field(cf)
        {
          'field' => cf.name,
          'type' => cf.class.name,
          'value' => json_safe(custom_value.value.to_s)
        }
      end
    end

    def custom_values_for(record)
      return [] unless record.respond_to?(:custom_field_values)

      record.custom_field_values.filter_map do |custom_value|
        value = custom_value.value
        next if value.blank?

        cf = custom_value.custom_field
        add_custom_field(cf)
        {
          'field' => cf.name,
          'type' => cf.class.name,
          'value' => json_safe(value)
        }
      end
    end

    def custom_field_ref(cf)
      add_custom_field(cf)
      { 'id' => cf.id, 'name' => cf.name, 'type' => cf.class.name }
    end

    def collect_attachments(container, container_type, container_ref)
      return unless container.respond_to?(:attachments)

      container.attachments.each do |attachment|
        next if @attachment_ids[attachment.id]

        @attachment_ids[attachment.id] = true
        add_principal(attachment.author)
        digest = attachment.digest.presence || Digest::SHA256.file(attachment.diskfile).hexdigest
        entry = "files/#{digest}"
        unless @files.key?(entry)
          path = attachment.diskfile
          unless path.present? && File.file?(path)
            raise ProjectMigrator::Error, "找不到附件文件：#{attachment.filename} (#{attachment.disk_filename})"
          end

          bytes = File.binread(path)
          actual_digest = Digest::SHA256.hexdigest(bytes)
          # Keep the real content digest; it is also the entry name in the zip.
          if digest != actual_digest
            digest = actual_digest
            entry = "files/#{digest}"
          end
          @files[entry] = bytes
        end

        @attachments << {
          'id' => attachment.id,
          'container_type' => container_type,
          'container_ref' => container_ref,
          'filename' => attachment.filename,
          'disk_filename' => attachment.disk_filename,
          'filesize' => attachment.filesize,
          'content_type' => attachment.content_type,
          'digest' => digest,
          'description' => attachment.description,
          'author' => principal_ref(attachment.author),
          'created_on' => time_str(attachment.created_on),
          'downloads' => attachment.downloads,
          'file_entry' => entry
        }
      end
    end

    def json_safe(value)
      case value
      when Hash
        value.each_with_object({}) { |(k, v), h| h[k.to_s] = json_safe(v) }
      when Array
        value.map { |v| json_safe(v) }
      when Symbol
        value.to_s
      when Time, ActiveSupport::TimeWithZone, Date, DateTime
        value.respond_to?(:utc) ? value.utc.iso8601 : value.iso8601
      else
        value
      end
    end

    def time_str(time)
      time&.utc&.iso8601
    end
  end
end