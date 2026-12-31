# frozen_string_literal: true

RedmineApp::Application.routes.draw do
  get 'project_migrations', to: 'project_migrations#index'
  get 'project_migrations/export', to: 'project_migrations#export'
  post 'project_migrations/export', to: 'project_migrations#export'
  post 'project_migrations/import', to: 'project_migrations#import'
  get 'project_migrations/api/ping', to: 'project_migrations_api#ping'
  post 'project_migrations/api/import', to: 'project_migrations_api#import'
end