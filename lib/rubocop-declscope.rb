# frozen_string_literal: true

require "declscope/workspace"
require "fileutils"
require "json"
require "lint_roller"
require "rubocop"
require_relative "rubocop/declscope/version"
require_relative "rubocop/declscope/run"
require_relative "rubocop/declscope/preload"
require_relative "rubocop/cop/declscope"

module RuboCop
  module Declscope
    class Plugin < LintRoller::Plugin
      def about
        LintRoller::About.new(name: "rubocop-declscope", version: VERSION,
                              homepage: "https://github.com/ydah/rubocop-declscope",
                              description: "Report declscope diagnostics in RuboCop")
      end

      def supported?(context) = context.engine == :rubocop

      def rules(_context)
        LintRoller::Rules.new(type: :path, config_format: :rubocop,
                              value: Pathname.new(__dir__).join("../config/default.yml"))
      end
    end
  end
end
