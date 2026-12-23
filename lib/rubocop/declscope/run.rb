# frozen_string_literal: true

module RuboCop
  module Declscope
    # The project as one RuboCop run sees it.
    class Run
      # Lists what the analysis reads without parsing it.
      class Inputs < ::Declscope::Project
        def digest(path)
          content = @contents&.[](path)
          content ? Digest::SHA256.digest(content) : Digest::SHA256.file(path).digest
        end

        private

        def collect = nil
        def read(relative, path) = (@contents ||= {})[path] = super
      end

      # Also finds unsaved files that are not on disk yet.
      class Project < ::Declscope::Project
        private

        def each_source_path(dir, ...)
          super
          @overlay.each_key do |relative|
            path = File.join(root, relative)
            yield path, false if File.dirname(path) == dir && !File.exist?(path) && RUBY_FILES.include?(File.extname(path))
          end
        end
      end

      # The declscope findings for one content of a file, and the uses in it that other files' findings
      # are about. The content is nil when the file was not analyzed.
      State = Data.define(:content, :findings, :uses) do
        def describes?(text) = content.nil? || content.encode(Encoding::UTF_8).gsub("\r\n", "\n") == text
      end

      # One use that a boundary finding rejects, in the shape of a finding about the using file.
      Use = Data.define(:line, :column, :rule, :message, :related, :edits)

      # Parsed files by root, reused by later runs of a long-lived process such as a language server.
      @parsed = Hash.new { |cache, root| cache[root] = {} }
      @results = {}
      @warned = Set.new

      class << self
        attr_reader :parsed, :results, :warned
        # The directory that keeps fingerprints between processes, or nil without RuboCop's cache.
        attr_accessor :store

        # The code that a stored fingerprint depends on.
        def code
          @code ||= begin
            files = $LOADED_FEATURES.grep(/declscope.*\.rb\z/).select { |path| File.file?(path) }.sort
            Digest::SHA256.hexdigest(files.map { |path| Digest::SHA256.file(path).hexdigest }.join)
          end
        end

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
          inputs = Inputs.new(root: @root, cache: Run.parsed[@root])
          (inputs.paths.sort + extra).each_with_object(Digest::SHA256.new) do |path, digest|
            digest << path << "\0" << inputs.digest(path)
          end.hexdigest
        end
      end

      # Identifies the findings of the whole project. RuboCop keeps its cached results while it stays
      # the same, so an edit that changes no finding costs only the edited file.
      def fingerprint(shrink: false)
        @fingerprints ||= {}
        @fingerprints[shrink] ||= begin
          path = Run.store && File.join(Run.store, Digest::SHA256.hexdigest("#{Run.code} #{checksum} #{shrink}"))
          recall(path) || digest(analyze(shrink:)).tap { |value| remember(path, value) }
        end
      end

      # The state of a file whose text is the given one.
      # Without unsaved, a file whose text differs from the disk was corrected by this run.
      def state(file, text, shrink: false, uses: false, unsaved: false)
        none = State.new(text, [], [])
        return none unless (path = relative(file))

        unless unsaved
          saved, corrected = analyze(shrink:).fetch(path) { return none }
          return saved if saved.describes?(text)
          # Edits that became possible only now are not verified yet.
          return corrected if corrected&.describes?(text) && corrected.findings.none? { |finding| finding.edits.any? }
          return none if uses ? saved.uses.empty? : settled?(saved, text)
        end

        analyze(shrink:, overlay: { path => encode(text) }).fetch(path, [none]).first
      end

      # The states of each file by project-relative path: as analyzed, then with every edit applied.
      def analyze(shrink: false, overlay: {})
        key = [@root, checksum, overlay]
        slot = [shrink, overlay.empty?]
        return Run.results[slot].last if Run.results[slot]&.first == key

        result = guard { build(shrink, overlay) }
        Run.results[slot] = [key, result]
        result
      end

      private

      def recall(path)
        value = File.read(path) if path && File.file?(path)
        value if value&.match?(/\A\h{64}\z/)
      rescue SystemCallError
        nil
      end

      # A warning is repeated only by an analysis, so a project with warnings is analyzed every time.
      def remember(path, value)
        return if path.nil? || Run.warned.any?

        FileUtils.mkdir_p(File.dirname(path))
        File.write("#{path}.#{Process.pid}", value)
        File.rename("#{path}.#{Process.pid}", path)
      rescue SystemCallError
        nil
      end

      def digest(states)
        lines = Hash.new { |cache, path| cache[path] = states[path]&.first&.content&.b&.lines }
        entries = states.sort.flat_map do |path, (saved)|
          saved.findings.map do |finding|
            uses = finding.related.map { |use| [use[:path], anchor(lines[use[:path]], use[:line], use[:column])] }
            [path, anchor(lines[path], finding.line, finding.column), finding.rule, finding.message, uses,
             finding.edits.map(&:text)]
          end
        end
        Digest::SHA256.hexdigest(entries.inspect)
      end

      # Locates a finding or a use by the text of its line, because RuboCop inspects a file again when
      # its own lines move. The count tells equal lines apart.
      def anchor(lines, line, column)
        return [line, column] unless lines

        text = lines[line - 1]
        [text, lines.first(line - 1).count(text), column]
      end

      def build(shrink, overlay)
        project = Project.new(root: @root, cache: Run.parsed[@root], overlay:, allow_errors: true)
        warnings(project).each { |message| warn "rubocop-declscope: #{message}" if Run.warned.add?(message) }
        analysis = ::Declscope::Analysis.new(project, fixes: !shrink && :directives, shrink: shrink && :only)
        found = analysis.diagnostics
        uses = uses_by_path(found)
        # Only the unsaved file can be corrected, and verifying edits analyzes the project once more.
        found = found.select { |finding| overlay.key?(finding.path) } unless overlay.empty?
        corrected = verify(analysis, found)
        corrected << uses_by_path(corrected.last) if corrected
        [[analysis.sources, found, uses], corrected].compact.each_with_object({}) do |(sources, findings, uses), states|
          contents = sources.to_h { |file| [file.path, file.content] }
          findings = reported(findings, project, shrink).group_by(&:path)
          (contents.keys | findings.keys).each do |path|
            (states[path] ||= []) << State.new(contents[path], findings.fetch(path, []), uses.fetch(path, []))
          end
        end
      end

      def uses_by_path(findings)
        findings.each_with_object({}) do |finding, uses|
          finding.related.each do |use|
            (uses[use[:path]] ||= []) << Use.new(use[:line], use[:column], finding.rule,
                                                "#{finding.message}; declared in #{finding.path}", [], [])
          end
        end
      end

      def warnings(project)
        project.failures.values.map { |message| "skipped a package with a syntax error: #{message}" } +
          project.sources.map { |file| ::Declscope::Packs.for(file.config, @root) }.uniq.flat_map(&:warnings)
      end

      # Analysis#verify withdraws every edit when one of them causes a new finding. RuboCop corrects
      # files one by one, so withdraw only the edits of the files that got new findings.
      # Returns the sources and findings after the remaining edits, or nil without edits.
      def verify(analysis, findings)
        loop do
          selected = findings.select { |finding| finding.edits.any? }
          return if selected.empty?

          after = apply(analysis, selected)
          paths = regressions(analysis, selected, after).map(&:path)
          return [after.sources, after.diagnostics] if paths.empty?

          culprits = selected.select { |finding| paths.include?(finding.path) }
          (culprits.empty? ? selected : culprits).each { |finding| finding.edits = [] }
        end
      rescue ::Declscope::Error
        findings.each { |finding| finding.edits = [] }
        nil
      end

      def apply(analysis, selected)
        changes = ::Declscope::Fix.changes(selected)
        sources = analysis.sources.map { |file| changes.key?(file) ? file.with_content(changes[file]) : file }
        evidence = analysis.evidence
        evidence &&= ::Declscope::Evidence.new(evidence.snapshot, evidence.trace).bind(sources)
        ::Declscope::Analysis.new(analysis.project, sources:, fixes: :directives, evidence:)
      end

      def regressions(analysis, selected, after)
        expected = (analysis.diagnostics - selected).map(&:signature).tally
        after.diagnostics.select do |finding|
          (expected[finding.signature] = expected.fetch(finding.signature, 0) - 1).negative?
        end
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
      def settled?(state, text)
        edits = state.findings.map { |finding| finding.edits.first }
        return true if edits.empty?
        return false if edits.include?(nil)

        added = edits.sum { |edit| edit.text.empty? ? -1 : 1 }
        text.scan("declscope:").size == state.content.b.scan("declscope:").size + added
      end

      def relative(file)
        path = File.join(File.realpath(File.dirname(file)), File.basename(file))
        path.delete_prefix(File.join(@root, "")) if path.start_with?(File.join(@root, ""))
      rescue SystemCallError
        nil
      end

      def encode(text)
        text.encode(Parser::Source::Buffer.recognize_encoding(text.b) || Encoding::UTF_8).b
      end
    end
  end
end
