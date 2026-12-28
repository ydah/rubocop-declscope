# frozen_string_literal: true

module RuboCop
  module Declscope
    # The project as one RuboCop run sees it.
    class Run
      # Lists what the analysis reads without parsing it.
      class Inputs < ::Declscope::Project
        def digest(path)
          content = @contents&.[](path)
          return Digest::SHA256.file(path).digest unless content

          # A directive may name a namespace in another directory, which must exist but may hold no files.
          directories = content.b.scan(%r{declscope:namespace[ \t]+([^\s\0]+)/}n).flatten
          Digest::SHA256.digest(content) + directories.map { |name| File.directory?(File.join(File.dirname(path).b, name)) }.join
        end

        private

        def collect = nil
        def read(relative, path, ...) = (@contents ||= {})[path] = super
      end

      # A project whose files can be replaced without reading it again.
      class Project < ::Declscope::Project
        # The same project with other contents by path, without a look at the disk. A file whose content
        # has a syntax error is left out.
        def with(contents)
          sources = self.sources.filter_map do |file|
            contents.key?(file.path) ? file.with_content(contents[file.path]) : file
          rescue ::Declscope::Error
            nil
          end
          dup.tap { |copy| copy.sources = sources }
        end

        protected

        attr_writer :sources
      end

      # The declscope findings for one content of a file, and the uses in it that other files' findings
      # are about. The content is nil when the file was not analyzed.
      State = Data.define(:content, :findings, :uses) do
        def describes?(text) = content.nil? || content.encode(Encoding::UTF_8).gsub("\r\n", "\n") == text
      end

      # One use that a boundary finding rejects, in the shape of a finding about the using file.
      Use = Data.define(:line, :column, :rule, :message, :related, :edits, :finding)

      # What each kind of cop asks declscope for, and the rules that it reports. An ordinary analysis
      # already reports the other rules.
      MODES = { scope: [{ fixes: :directives }, ::Declscope::Rule::ALL],
                overpublic: [{ fixes: false, shrink: :only }, [::Declscope::Rule::OVERPUBLIC, ::Declscope::Rule::UNUSED]],
                unreferenced: [{ fixes: false, dead: true }, [::Declscope::Rule::UNREFERENCED, ::Declscope::Rule::UNUSED]] }.freeze

      # Files by root and analyses by root and mode. Later analyses in the process redo only what changed.
      @parsed = Hash.new { |cache, root| cache[root] = {} }
      @analyses = {}
      @results = {}
      @saved = []
      @warned = Set.new

      class << self
        attr_reader :parsed, :analyses, :results, :warned
        # The directory that keeps fingerprints between processes, or nil without RuboCop's cache.
        attr_accessor :store
        # The project on disk as last read, after what identifies it.
        attr_accessor :saved

        # The code that a stored fingerprint depends on. Unreferenced also reads the standard library.
        def code
          @code ||= begin
            files = $LOADED_FEATURES.grep(/declscope.*\.rb\z/).select { |path| File.file?(path) }.sort
            Digest::SHA256.hexdigest(RUBY_DESCRIPTION + files.map { |path| Digest::SHA256.file(path).hexdigest }.join)
          end
        end

        # RuboCop shares the options object across files but creates fresh cops.
        def for(options)
          return @current if @options.equal?(options)

          @current = new
          @options = options
          @current
        end

        # Lets the next run look at the disk again.
        def reset = @options = nil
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
          (inputs.paths.sort + extra + neighbors).each_with_object(Digest::SHA256.new) do |path, digest|
            digest << path << "\0" << inputs.digest(path)
          end.update(inputs.skipped.values.inspect).hexdigest
        end
      end

      # Identifies the findings of the whole project. RuboCop keeps its cached results while it stays
      # the same, so an edit that changes no finding costs only the edited file.
      def fingerprint(mode: :scope)
        @fingerprints ||= {}
        @fingerprints[mode] ||= begin
          path = Run.store && File.join(Run.store, Digest::SHA256.hexdigest("#{Run.code} #{checksum} #{mode}"))
          recall(path) || digest(analyze(mode:)).tap { |value| remember(path, value) }
        end
      end

      # The state of a file whose text is the given one.
      # Without unsaved, a file whose text differs from the disk was corrected by this run.
      def state(file, text, mode: :scope, uses: false, unsaved: false)
        none = State.new(text, [], [])
        # Plugins such as rubocop-erb inspect the Ruby in templates, which declscope reports nothing about.
        return none if ::Declscope::Project::TEMPLATES.include?(File.extname(file))
        return none unless (path = relative(file))

        unless unsaved
          saved = analyze(mode:).fetch(path) { return none }
          return saved if saved.describes?(text)
          # Other corrections rarely add a finding, and the next run reports it.
          return none if uses ? saved.uses.empty? : settled?(saved, text)

          fixed = corrected(mode)[path]
          if fixed&.describes?(text)
            return fixed unless uses
            return fixed.with(uses: moved(saved, fixed.content.b)) if saved.findings.any? { |finding| finding.edits.any? }
          end
        end

        analyze(mode:, contents: { path => encode(text) }, unsaved:).fetch(path, none)
      end

      # The state of each file by project-relative path. Contents replace those of the files on disk.
      def analyze(mode: :scope, contents: {}, unsaved: false)
        key = [@root, checksum, contents]
        slot = [mode, contents.empty?]
        return Run.results[slot].last if Run.results[slot]&.first == key

        result = guard { build(mode, contents, unsaved ? read(contents) : project.with(contents)) }
        Run.results[slot] = [key, result]
        result
      end

      private

      # The code of gems that the lockfile takes from directories outside the project, as deep as Bundler
      # looks for them. That of other gems changes only with their versions.
      def neighbors
        lockfiles = %w[Gemfile.lock gems.locked].map { |name| File.join(@root, name) }.select { |path| File.file?(path) }
        remotes = lockfiles.flat_map { |path| File.binread(path).scan(/^PATH\r?\n  remote: ([^\r\n]+)/n).flatten }
        directories = remotes.map { |remote| File.expand_path(remote, @root.b) }
                             .reject { |directory| "#{directory}/".start_with?("#{@root}/".b) }
        directories.flat_map { |directory| Dir[File.join(directory, "{,*/,*/*/}{lib,app}/**/*.rb")] }.uniq.sort
      end

      # The project as this run found it. Parallel workers rewrite files while others analyze, so a
      # correcting run must not read it again.
      def project
        key = [@root, checksum]
        Run.saved = [key, guard { read({}) }] unless Run.saved.first == key
        Run.saved.last
      end

      def read(overlay)
        Project.new(root: @root, cache: Run.parsed[@root], overlay:, allow_errors: true)
      end

      # The states after every edit, which most corrected files match, so one analysis serves them all.
      def corrected(mode)
        @corrected ||= {}
        @corrected[mode] ||= guard do
          changes = ::Declscope::Fix.changes(analyze(mode:).each_value.flat_map(&:findings))
          contents = changes.transform_keys(&:path)
          build(mode, contents, project.with(contents))
        end
      end

      # The uses in a file after its own edits. Uses of other files' declarations stay, because parallel
      # workers cannot tell whether those files will be corrected.
      def moved(state, text)
        lines = state.content.b.lines
        edits = state.findings.flat_map(&:edits).uniq
        left = state.uses.reject { |use| use.finding.edits.any? && state.findings.any? { |own| own.equal?(use.finding) } }
        left.map do |use|
          offset = lines.first(use.line - 1).sum(&:bytesize) + use.column - 1
          offset += edits.select { |edit| edit.start <= offset }.sum { |edit| edit.text.bytesize - (edit.finish - edit.start) }
          before = text.byteslice(0, offset)
          use.with(line: before.count("\n") + 1, column: offset - (before.rindex("\n") || -1))
        end
      end

      # A stored fingerprint comes with the warnings that its analysis gave.
      def recall(path)
        value, *messages = JSON.parse(File.read(path)) if path && File.file?(path)
        announce(messages) if value
        value
      rescue SystemCallError, JSON::ParserError
        nil
      end

      def remember(path, value)
        return unless path

        FileUtils.mkdir_p(File.dirname(path))
        File.write("#{path}.#{Process.pid}", JSON.generate([value, *warnings(project)]))
        File.rename("#{path}.#{Process.pid}", path)
      rescue SystemCallError, JSON::GeneratorError
        nil
      end

      def announce(messages)
        messages.each { |message| warn "rubocop-declscope: #{message}" if Run.warned.add?(message) }
      end

      def digest(states)
        lines = Hash.new { |cache, path| cache[path] = states[path]&.content&.b&.lines }
        entries = states.sort.flat_map do |path, state|
          state.findings.map do |finding|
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

      def build(mode, contents, project)
        options, rules = MODES.fetch(mode)
        announce(warnings(project))
        # An updated analysis would keep its first answer about unreferenced declarations.
        analysis = Run.analyses[[@root, mode]]&.update(project) unless options[:dead]
        analysis ||= ::Declscope::Analysis.new(project, **options)
        Run.analyses[[@root, mode]] = analysis
        # A directive may name a namespace that only a skipped file defines.
        rules -= [::Declscope::Rule::DIRECTIVE] if project.skipped.any?
        findings = analysis.diagnostics.select { |finding| rules.include?(finding.rule) }
        uses = uses_by_path(findings)
        # Only the files with other contents can be corrected.
        findings = findings.select { |finding| contents.key?(finding.path) } unless contents.empty?
        analysis.verify(findings)

        texts = project.sources.to_h { |file| [file.path, file.content] }
        findings = findings.group_by(&:path)
        (texts.keys | findings.keys).to_h do |path|
          [path, State.new(texts[path], findings.fetch(path, []), uses.fetch(path, []))]
        end
      end

      def uses_by_path(findings)
        findings.each_with_object({}) do |finding, uses|
          finding.related.each do |use|
            (uses[use[:path]] ||= []) << Use.new(use[:line], use[:column], finding.rule,
                                                "#{finding.message}; declared in #{finding.path}", [], [], finding)
          end
        end
      end

      def warnings(project)
        project.skipped.values.map { |message| "left out #{message}" } +
          project.sources.map { |file| ::Declscope::Packs.for(file.config, @root) }.uniq.flat_map(&:warnings)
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
