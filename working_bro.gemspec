# frozen_string_literal: true

require_relative "lib/working_bro/version"

Gem::Specification.new do |spec|
  spec.name = "working_bro"
  spec.version = WorkingBro::VERSION
  spec.authors = ["Ruby Dev SRL"]
  spec.summary = "A crash-recoverable Redis job runner for Rails"
  spec.description = "A Rails-first, at-least-once background job system with atomic reservations, worker heartbeats, and orphan recovery."
  spec.homepage = "https://github.com/working-bro/working_bro"
  spec.license = "MIT"
  spec.metadata = {
    "source_code_uri" => spec.homepage,
    "changelog_uri" => "#{spec.homepage}/blob/main/CHANGELOG.md",
    "rubygems_mfa_required" => "true"
  }
  spec.required_ruby_version = ">= 3.2"

  spec.files = Dir["lib/**/*", "exe/*", "README.md", "CHANGELOG.md", "LICENSE.txt"]
  spec.bindir = "exe"
  spec.executables = ["working_bro"]
  spec.require_paths = ["lib"]

  spec.add_dependency "redis", ">= 5.0", "< 7"
  spec.add_dependency "logger", ">= 1.6"
  spec.add_dependency "rack", ">= 2.2", "< 4"
  spec.add_development_dependency "activejob", ">= 7.1"
  spec.add_development_dependency "activerecord", ">= 7.1"
  spec.add_development_dependency "minitest", ">= 5.20"
  spec.add_development_dependency "pg", ">= 1.5"
  spec.add_development_dependency "rake", ">= 13.0"
  spec.add_development_dependency "sqlite3", ">= 2.0"
end
