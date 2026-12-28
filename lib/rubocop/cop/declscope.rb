# frozen_string_literal: true

module RuboCop
  module Cop
    module Declscope
      # Turns the declscope findings for a file into offenses.
      module Reporting
        USERS = 3

        def external_dependency_checksum = run.fingerprint(mode: self.class::MODE)

        def on_new_investigation
          text = processed_source.buffer.source
          state = run.state(processed_source.file_path, text,
                            mode: self.class::MODE, uses: self.class::USES, unsaved: !@options[:stdin].nil?)
          content = state.content || text
          findings = self.class::USES ? state.uses : state.findings
          # RuboCop keeps one offense per range, so findings about the same place share one.
          findings.group_by { |finding| [finding.line, finding.column] }.each_value do |group|
            report(group, content)
          end
        end

        private

        def run = RuboCop::Declscope::Run.for(@options)

        def report(group, content)
          range = highlight(group.first, content)
          message = group.map { |finding| describe(finding) }.join(" ")
          # RuboCop writes corrected files in UTF-8, which would corrupt any other encoding.
          edit = group.flat_map(&:edits).first if [Encoding::UTF_8, Encoding::US_ASCII].include?(content.encoding)
          return add_offense(range, message:) unless edit

          add_offense(range, message:) do |corrector|
            corrector.replace(range_at(position(content, edit.start), position(content, edit.finish)),
                              edit.text.gsub("\r\n", "\n"))
          end
        end

        def describe(finding)
          # Line numbers would change the message, and so the cached results, with every edit of a user.
          paths = finding.related.map { |use| use[:path] }.uniq
          users = paths.first(USERS).join(", ")
          users += " and #{paths.size - USERS} more" if paths.size > USERS
          "[#{finding.rule}] #{finding.message}#{"; used in #{users}" unless paths.empty?}"
        end

        # The declared name or the directive at the finding.
        def highlight(finding, content)
          line = processed_source.buffer.line_range(finding.line)
          column = content.lines.fetch(finding.line - 1, "").byteslice(0, finding.column - 1).length
          name = line.source[column..].to_s[%r{\A(?:#.*\S|[@$]*[[:word:]]+[!?]?|\[\]?=?|[-+*/%&|^<>=~!]+@?)}]
          start = line.begin_pos + column
          range_at(start, [start + (name || " ").length, line.end_pos].min)
        end

        def position(content, offset) = content.byteslice(0, offset).gsub("\r\n", "\n").length

        def range_at(first, last) = Parser::Source::Range.new(processed_source.buffer, first, last)
      end

      # Checks namespace boundaries, names and directives.
      class Scope < Base
        extend AutoCorrector
        include Reporting

        MODE = :scope
        USES = false
      end

      # Suggests private visibility for public methods without visible callers outside their owner.
      class Overpublic < Base
        include Reporting

        MODE = :overpublic
        USES = false
      end

      # Reports private methods and constants that nothing refers to.
      class Unreferenced < Base
        include Reporting

        MODE = :unreferenced
        USES = false
      end

      # Reports the uses that Scope reports at the declaration, for runs that inspect only some files.
      class OutsideUse < Base
        include Reporting

        MODE = :scope
        USES = true
      end
    end
  end
end
