# frozen_string_literal: true

require "declscope"
require "lint_roller"
require "rubocop"

module RuboCop
  module Declscope
    class Plugin < LintRoller::Plugin
      def about
        LintRoller::About.new(name: "rubocop-declscope", version: "0.1.0",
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

  module Cop
    module Declscope
      class Scope < Base
        extend AutoCorrector

        # RuboCop shares the options object across files but creates fresh cops.
        def self.analysis(options)
          unless @options.equal?(options)
            @analysis = ::Declscope.analyze
            @options = options
          end
          @analysis
        end

        def external_dependency_checksum = self.class.analysis(@options).checksum

        def on_new_investigation
          analysis = self.class.analysis(@options)
          path = File.expand_path(processed_source.file_path)
          source = analysis.sources[path]
          return unless source && source.gsub("\r\n", "\n") == processed_source.buffer.source

          analysis.findings.fetch(path, []).each do |finding|
            line = processed_source.buffer.line_range(finding.line)
            start = line.begin_pos + line.source.byteslice(0, finding.column - 1).length
            range = Parser::Source::Range.new(processed_source.buffer, start, [start + 1, line.end_pos].min)
            message = "[#{finding.rule}] #{finding.message}"
            edit = finding.edit
            unless edit
              add_offense(range, message:)
              next
            end

            add_offense(range, message:) do |corrector|
              first = source.byteslice(0, edit.start).gsub("\r\n", "\n").length
              last = source.byteslice(0, edit.finish).gsub("\r\n", "\n").length
              corrector.replace(Parser::Source::Range.new(processed_source.buffer, first, last), edit.text.gsub("\r\n", "\n"))
            end
          end
        end
      end
    end
  end
end
