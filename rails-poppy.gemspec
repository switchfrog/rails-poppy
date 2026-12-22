# frozen_string_literal: true

require_relative "lib/rails_poppy/version"

Gem::Specification.new do |spec|
  spec.name = "rails-poppy"
  spec.version = RailsPoppy::VERSION
  spec.authors = ["Switchfrog"]
  spec.summary = "Poppy 1.0 discovery for Rails"
  spec.description = "Serves Personal Agent Protocol discovery and OAuth protected resource metadata from Rails or Rack."
  spec.homepage = "https://github.com/switchfrog/rails-poppy"
  spec.license = "MIT"
  spec.metadata = {
    "homepage_uri" => spec.homepage,
    "documentation_uri" => "#{spec.homepage}#readme",
    "changelog_uri" => "#{spec.homepage}/releases",
    "source_code_uri" => "#{spec.homepage}/tree/v#{spec.version}",
    "bug_tracker_uri" => "#{spec.homepage}/issues",
    "rubygems_mfa_required" => "true",
    "keywords" => "rails, rack, poppy, discovery, oauth, metadata"
  }
  spec.files = Dir.glob(["lib/**/*.rb", "README.md", "LICENSE"], base: __dir__)
  spec.required_ruby_version = ">= 3.2"
  spec.add_dependency "railties", ">= 7.2", "< 9"
end
