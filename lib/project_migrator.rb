# frozen_string_literal: true

module RedmineProjectMigrator
  VERSION = '1.0.0'
  FORMAT_NAME = 'redmine-project-migration'
  FORMAT_VERSION = 1
end

module ProjectMigrator
  VERSION = RedmineProjectMigrator::VERSION
  FORMAT_NAME = RedmineProjectMigrator::FORMAT_NAME
  FORMAT_VERSION = RedmineProjectMigrator::FORMAT_VERSION

  class Error < StandardError; end
end