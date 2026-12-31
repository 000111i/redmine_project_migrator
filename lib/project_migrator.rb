# frozen_string_literal: true

module RedmineProjectMigrator
  VERSION = '1.1.3'
  FORMAT_NAME = 'redmine-project-migration'
  FORMAT_VERSION = 1
end

module ProjectMigrator
  VERSION = RedmineProjectMigrator::VERSION
  FORMAT_NAME = RedmineProjectMigrator::FORMAT_NAME
  FORMAT_VERSION = RedmineProjectMigrator::FORMAT_VERSION

  # User-visible configuration that belongs to the migrated Redmine setup.
  # Environment-specific values (host_name, protocol, mail, authentication
  # secrets, ...) are intentionally excluded so importing never rewrites the
  # receiving server's connectivity or credentials.
  MIGRATABLE_SETTING_KEYS = %w[
    app_title
    welcome_text
    activity_days_default
    issue_list_default_columns
    issue_list_default_totals
    project_list_defaults
    project_list_display_type
    related_issues_default_columns
    per_page_options
    default_projects_modules
    default_projects_public
    default_projects_tracker_ids
    default_issue_query
    default_project_query
    default_issue_start_date_to_creation_date
    default_issue_due_date_offset
    display_subprojects_issues
    display_related_issues_table_headers
    parent_issue_dates
    parent_issue_done_ratio
    parent_issue_priority
    cross_project_issue_relations
    cross_project_subtasks
    issue_done_ratio
    issue_done_ratio_interval
    issue_group_assignment
    gantt_items_limit
    gantt_months_limit
    non_working_week_days
    start_of_week
    date_format
    time_format
    timespan_format
    default_notification_option
    gravatar_enabled
    thumbnails_enabled
    thumbnails_size
    text_formatting
    wiki_tablesort_enabled
    ui_theme
    search_results_per_page
    issues_export_limit
    link_copied_issue
    close_duplicate_issues
    copy_attachments_on_issue_copy
    assignee_dropdown_display_format
  ].freeze

  class Error < StandardError; end
end