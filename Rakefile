# frozen_string_literal: true

require 'bundler/gem_tasks'

begin
  require 'rspec/core/rake_task'
rescue LoadError => e
  # No RSpec: the other tasks still work.
  desc 'Run the specs (needs RSpec: bundle install)'
  task(:spec) { abort "Can't load RSpec (#{e.message}). Run: bundle install, then: bundle exec rake" }
else
  RSpec::Core::RakeTask.new(:spec)
end

begin
  require 'rubocop/rake_task'
rescue LoadError
  # No RuboCop (it needs Ruby 2.7 or later): the other tasks still work.
  desc 'Check the style (needs RuboCop, on Ruby 2.7 or later: bundle install)'
  task(:rubocop) { abort "Can't load RuboCop. On Ruby 2.7 or later, run: bundle install" }
else
  RuboCop::RakeTask.new
end

namespace :ci do
  desc "Show the latest CI run for the current branch, with the failed jobs' logs if it failed (needs gh)"
  task :status do
    require_relative 'script/latest_ci_status'
    abort unless LatestCiStatus.new.call
  end
end

desc 'Show the latest CI run for the current branch (same as ci:status)'
task ci: 'ci:status'

namespace :release do
  desc 'Bump VERSION to the next patch .pre and add an (unreleased) heading to RELEASE_NOTES.md'
  task :start_next do
    require_relative 'script/release_start_next'
    abort unless ReleaseStartNext.new.call
  end
end

# Not RuboCop: it can't run on Ruby 2.6, which CI also tests. CI runs it
# separately.
task default: :spec
