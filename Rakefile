# frozen_string_literal: true

desc 'Run all tests'
task :test do
  sh 'ruby test/run_tests.rb'
end

desc 'Run tests and open HTML coverage report'
task :coverage do
  sh 'ruby test/run_tests.rb'
  sh 'open coverage/index.html 2>/dev/null || xdg-open coverage/index.html'
end

desc 'Run RuboCop'
task :lint do
  sh 'bundle exec rubocop'
end

desc 'Sync the run store, build the analysis site and serve it on http://localhost:8080'
task :site do
  ruby 'site.rb', '--serve'
end

namespace :site do
  desc 'Like `rake site`, keeping test questions'
  task :tests do
    ruby 'site.rb', '--serve', '--include-tests'
  end

  desc 'Build the analysis site into tmp/site without serving it'
  task :build do
    ruby 'site.rb'
  end
end

task default: :test
