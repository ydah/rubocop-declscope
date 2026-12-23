# frozen_string_literal: true

require_relative "lib/rubocop/declscope/version"

Gem::Specification.new do |spec|
  spec.name = "rubocop-declscope"
  spec.version = RuboCop::Declscope::VERSION
  spec.authors = ["Yudai Takada"]
  spec.summary = "Report declscope diagnostics in RuboCop"
  spec.homepage = "https://github.com/ydah/rubocop-declscope"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.files = Dir["lib/**/*.rb", "config/default.yml", "README.md", "CHANGELOG.md", "LICENSE.txt"]
  spec.metadata["default_lint_roller_plugin"] = "RuboCop::Declscope::Plugin"
  spec.add_dependency "declscope", "~> 0.1.0"
  spec.add_dependency "lint_roller", "~> 1.1"
  spec.add_dependency "rubocop", "~> 1.72"
end
