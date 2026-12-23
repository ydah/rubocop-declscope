# frozen_string_literal: true

module RuboCop
  module Declscope
    # The project as one RuboCop run sees it.
    class Run
      # Lists what the analysis reads without parsing it.
      class Inputs < ::Declscope::Project
        private

        def collect = nil
      end

      # sources: analyzed contents by project-relative path. findings: declscope findings by the same path.
      Result = Data.define(:sources, :findings)

      # Parsed files by root, reused by later runs of a long-lived process such as a language server.
      @parsed = Hash.new { |cache, root| cache[root] = {} }
      @results = {}
      @warned = Set.new

      class << self
        attr_reader :parsed, :results, :warned

        # RuboCop shares the options object across files but creates fresh cops.
        def for(options)
          return @current if @options.equal?(options)

          @current = new
          @options = options
          @current
        end
      end

      def initialize(root: ::Declscope::Project.root)
        @root = File.realpath(root)
      end

      def checksum
        @checksum ||= guard do
          # Lockfiles choose knowledge packs, and evidence files refine the index.
          extra = ["Gemfile.lock", "gems.locked", ::Declscope::Evidence::SNAPSHOT, ::Declscope::Evidence::TRACE]
                  .map { |name| File.join(@root, name) }.select { |path| File.file?(path) }
          inputs = Inputs.new(root: @root, cache: Run.parsed[@root]).paths.sort + extra
          inputs.each_with_object(Digest::SHA256.new) do |path, digest|
            digest << path << "\0" << Digest::SHA256.file(path).digest
          end.hexdigest
        end
      end

      # The findings for a file whose text is the given one, and the content their offsets refer to.
      # Without unsaved, a file whose text differs from the disk was corrected by this run.
      def findings(file, text, shrink: false, unsaved: false)
        path = relative(file)
        return [[], text] unless path

        unless unsaved
          saved = analyze(shrink:)
          content, found = saved.sources[path], saved.findings.fetch(path, [])
          return [found, content || text] if content.nil? || normalize(content) == text
          return [[], text] if settled?(content, found, text)
        end

        result = analyze(shrink:, overlay: { path => encode(text) })
        [result.findings.fetch(path, []), result.sources.fetch(path, text)]
      end

      def analyze(shrink: false, overlay: {})
        key = [@root, checksum, overlay]
        slot = [shrink, overlay.empty?]
        return Run.results[slot].last if Run.results[slot]&.first == key

        result = guard { build(shrink, overlay) }
        Run.results[slot] = [key, result]
        result
      end

      private

      def build(shrink, overlay)
        project = ::Declscope::Project.new(root: @root, cache: Run.parsed[@root], overlay:, allow_errors: true)
        project.failures.each_value do |message|
          warn "rubocop-declscope: skipped a package with a syntax error: #{message}" if Run.warned.add?(message)
        end
        analysis = ::Declscope::Analysis.new(project, fixes: !shrink && :directives, shrink: shrink && :only)
        found = analysis.diagnostics
        # Only the unsaved file can be corrected, and verifying edits analyzes the project once more.
        found = found.select { |finding| overlay.key?(finding.path) } unless overlay.empty?
        analysis.verify(found)
        Result.new(project.sources.to_h { |file| [file.path, file.content] },
                   reported(found, project, shrink).group_by(&:path))
      end

      def reported(findings, project, shrink)
        rule = ::Declscope::Rule
        # An ordinary analysis already reports the other rules.
        return findings.select { |finding| [rule::OVERPUBLIC, rule::UNUSED].include?(finding.rule) } if shrink
        return findings if project.failures.empty?

        # A directive may name a namespace that only a skipped package defines.
        findings.reject { |finding| finding.rule == rule::DIRECTIVE }
      end

      # An invalid configuration fails every file alike, so it is raised once and kept.
      def guard
        raise @error if @error

        yield
      rescue ::Declscope::Error, ArgumentError, SystemCallError => e
        raise @error = RuboCop::Error.new("declscope: #{e.message}")
      end

      # Verified edits leave nothing to report, so analyzing the corrected text again is needed only
      # when some finding has no edit or some edit was not applied.
      def settled?(content, findings, text)
        edits = findings.map { |finding| finding.edits.first }
        return true if edits.empty?
        return false if edits.include?(nil)

        added = edits.sum { |edit| edit.text.empty? ? -1 : 1 }
        text.scan("declscope:").size == content.b.scan("declscope:").size + added
      end

      def relative(file)
        path = File.join(File.realpath(File.dirname(file)), File.basename(file))
        path.delete_prefix(File.join(@root, "")) if path.start_with?(File.join(@root, ""))
      rescue SystemCallError
        nil
      end

      def normalize(content) = content.encode(Encoding::UTF_8).gsub("\r\n", "\n")

      def encode(text)
        text.encode(Parser::Source::Buffer.recognize_encoding(text.b) || Encoding::UTF_8).b
      end
    end
  end
end
