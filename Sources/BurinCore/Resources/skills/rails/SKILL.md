---
name: rails
description: Ruby on Rails application with PostgreSQL. Full MVC framework with generators, migrations, and a development server.
when-to-use: User wants to scaffold a Ruby on Rails MVC web application with PostgreSQL.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Web
icon: tram.fill
estimated-minutes: 3
tags: [rails, ruby, web, fullstack, orm]
suggested-open-file: config/routes.rb
prerequisites:
  - name: Ruby
    check-command: ruby --version
    version-regex: ruby (\d+\.\d+\.\d+)
    min-version: 3.1.0
    install-hint: "brew install ruby or use rbenv: rbenv install 3.3.0"
    install-command: brew install ruby
    docs-url: https://www.ruby-lang.org
    optional: false
  - name: rbenv
    check-command: rbenv --version
    version-regex: rbenv (\d+\.\d+\.\d+)
    install-hint: "rbenv is recommended for managing Ruby versions. Install with: brew install rbenv"
    install-command: brew install rbenv
    docs-url: https://github.com/rbenv/rbenv
    optional: true
  - name: Bundler
    check-command: bundle --version
    version-regex: Bundler version (\d+\.\d+\.\d+)
    min-version: 2.0.0
    install-hint: gem install bundler
    install-command: gem install bundler
    docs-url: https://bundler.io
    optional: false
version-check:
  package: rails
  registry: gem
  last-known-version: 8.0.2
  last-updated: 2026-03-21
---

# Ruby on Rails project scaffolder

Scaffold a new Ruby on Rails application with PostgreSQL as the database. Steps:

1. Ensure the `rails` gem is installed (install if not present).
2. Run `rails new` with `--database=postgresql` to create the project.
3. The generated project includes:
   - `config/routes.rb` for URL routing
   - `app/` directory with models, views, controllers
   - `db/` directory for migrations and schema
   - `Gemfile` with all dependencies
   - `bin/rails` and `bin/rake` executables

After scaffolding:

- Run `bundle install` if not already done by `rails new`.
- Create the database with `bin/rails db:create` (this requires PostgreSQL running).
- The dev server starts with `bin/rails server` on port 3000.

Note: If PostgreSQL is not running, the app will still scaffold correctly — database setup can happen later. Consider adding a root route to `config/routes.rb` so the app has a landing page.

## Agent notes

`rails new` automatically runs `bundle install` and `git init`. The `--database=postgresql` flag configures `config/database.yml` for PostgreSQL instead of SQLite. If PostgreSQL is not running, scaffolding still succeeds but `db:create` will fail — this is fine, the user can set up the database later. Rails 8.0 includes Solid Queue, Solid Cache, and Kamal for deployment by default. Ruby version should be 3.1+ for Rails 8 compatibility.

## Setup

Run `scripts/setup.sh "$PROJECT_NAME" "$PARENT_DIR"` to scaffold the project, then `scripts/post-setup.sh "$PROJECT_PATH"` for post-setup steps (optional).
