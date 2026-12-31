# frozen_string_literal: true

require File.expand_path('lib/project_migrator', __dir__)

Redmine::Plugin.register :redmine_project_migrator do
  name '项目一键迁移 (Project Migrator)'
  author 'Redmine Project Migrator'
  description '导出 Redmine 项目（含子项目、问题、历史、附件、成员角色、Wiki、文档、新闻、讨论区、时间记录、查询、自定义字段、工作流和用户/组）为迁移包，并可一键推送到另一台安装了同插件的 Redmine。'
  version RedmineProjectMigrator::VERSION
  url 'https://www.redmine.org/plugins/redmine_project_migrator'
  author_url 'https://www.redmine.org/'
  requires_redmine version_or_higher: '6.0.0'

  settings default: {
    'target_url' => '',
    'target_api_key' => ''
  }, partial: 'settings/project_migrator'

  menu :admin_menu,
       :project_migrator,
       { controller: 'project_migrations', action: 'index' },
       caption: :label_project_migrator,
       icon: 'list',
       html: { class: 'icon icon-list' },
       after: :projects
end