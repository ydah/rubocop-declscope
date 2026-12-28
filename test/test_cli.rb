# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "timeout"
require "tmpdir"
require "fileutils"

# Runs the rubocop executable, because caching, workers and error reports are RuboCop's own.
class CLITest < Minitest::Test
  # Logs the process that runs each analysis.
  PROBE = <<~RUBY
    require "declscope"
    Declscope::Analysis.prepend(Module.new do
      def initialize(...)
        File.write(ENV.fetch("ANALYSIS_LOG"), "\#{Process.pid}\\n", mode: "a")
        super
      end
    end)
  RUBY

  def setup
    @directory = File.realpath(Dir.mktmpdir)
    write("Gemfile", "")
    configure
    write("base.rb", "class Base\n  private def token = 1\nend\n")
    write("child.rb", "class Child < Base\n  def call = token\nend\n")
  end

  def teardown = FileUtils.remove_entry(@directory)

  def write(path, text)
    path = File.join(@directory, path)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, text)
  end

  def read(path) = File.read(File.join(@directory, path))

  def configure(extra = "")
    write(".rubocop.yml", <<~YAML + extra)
      plugins: rubocop-declscope
      AllCops:
        DisabledByDefault: true
        SuggestExtensions: false
        TargetRubyVersion: 3.3
      Declscope/Scope:
        Enabled: true
    YAML
  end

  # Yields a function that opens or changes a file in the editor and returns the cop and line of each diagnostic.
  def language_server
    Open3.popen2("rubocop", "--lsp", chdir: @directory, err: File::NULL) do |input, output|
      send = lambda do |message|
        body = JSON.generate({ jsonrpc: "2.0" }.merge(message))
        input.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
        input.flush
      end
      receive = lambda do
        length = Timeout.timeout(60) { output.gets("\r\n\r\n") }[/Content-Length: (\d+)/i, 1]
        JSON.parse(output.read(Integer(length)))
      end
      send.call(id: 1, method: "initialize", params: { processId: nil, rootUri: "file://#{@directory}", capabilities: {} })
      nil until receive.call["id"] == 1
      yield(lambda do |path, text|
        document = { uri: "file://#{File.join(@directory, path)}", languageId: "ruby", version: 1, text: }
        send.call(method: "textDocument/didOpen", params: { textDocument: document })
        loop do
          message = receive.call
          next unless message["method"] == "textDocument/publishDiagnostics" && message["params"]["uri"] == document[:uri]

          break message["params"]["diagnostics"].map { |found| [found["code"], found["range"]["start"]["line"] + 1] }
        end
      end)
      send.call(id: 2, method: "shutdown", params: nil)
      send.call(method: "exit")
    end
  end

  def rubocop(*arguments, stdin: "", chdir: @directory, env: {})
    env = { "RUBOCOP_CACHE_ROOT" => File.join(@directory, "tmp/cache"), "PARALLEL_PROCESSOR_COUNT" => "2" }.merge(env)
    output, status = Open3.capture2e(env, "rubocop", *arguments, stdin_data: stdin, chdir:)
    [output, status.exitstatus]
  end

  def test_reports_where_a_declaration_is_used
    (1..4).each { |i| write("use#{i}.rb", "class Use#{i} < Base\n  def call = token\nend\n") }
    output, status = rubocop
    assert_equal 1, status
    assert_includes output, "used in child.rb, use1.rb, use2.rb and 2 more"
    assert_includes output, "  private def token = 1\n              ^^^^^\n"
  end

  def test_findings_about_one_declaration_are_all_reported
    write(".declscope.yaml", "rules: { naming: { qualify: always } }")
    write("other.rb", "class Base\n  private def helper = 1\nend\n")
    write("child.rb", "class Child < Base\n  def call = helper\nend\n")
    output, = rubocop("other.rb")
    assert_match(/\[boundary\].*\[qualify\]/, output)
  end

  def test_autocorrection_keeps_reporting_what_it_cannot_correct
    configure("Style/StringLiterals:\n  Enabled: true\n")
    write("base.rb", "class Base\n  def run; end; \\\n  private def token = 1\n  NAME = \"a\"\nend\n")
    output, status = rubocop("-a")
    assert_includes read("base.rb"), "NAME = 'a'"
    assert_includes output, "[boundary]"
    assert_equal 1, status
  end

  def test_autocorrection_does_not_read_files_that_other_workers_rewrite
    configure("Style/StringLiterals:\n  Enabled: true\n")
    write("base.rb", "class Base\n  def run; end; \\\n  private def token = 1\n  NAME = \"a\"\nend\n")
    write("tmp/probe.rb", <<~RUBY)
      require "rubocop"
      RuboCop::Cop::Style::StringLiterals.prepend(Module.new do
        def on_new_investigation
          super
          File.write("child.rb", "class Child < Base; end")
        end
      end)
    RUBY
    output, status = rubocop("-a", "base.rb", env: { "RUBYOPT" => "#{ENV['RUBYOPT']} -r#{File.join(@directory, 'tmp/probe.rb')}" })
    assert_includes read("base.rb"), "NAME = 'a'"
    assert_includes output, "[boundary]"
    assert_equal 1, status
  end

  def test_autocorrection_converges
    assert_equal 0, rubocop("-a").last
    assert_equal "class Base\n  # declscope:shared(descendants)\n  private def token = 1\nend\n", read("base.rb")
    assert_equal 0, rubocop.last
  end

  def test_an_edit_that_causes_a_new_finding_does_not_withhold_other_files_edits
    write("wide.rb", "# declscope:shared\nclass Wide\n  private def one = 1\n  private def two = 2\nend\n")
    write("wide_user.rb", "class WideUser < Wide\n  def call = one\nend\n")
    wide = read("wide.rb")
    output, = rubocop("-a")
    assert_includes read("base.rb"), "# declscope:shared(descendants)"
    assert_equal wide, read("wide.rb")
    assert_includes output, "wide.rb"
  end

  def test_outside_use_reports_the_using_file
    assert_equal 0, rubocop("child.rb").last
    configure("Declscope/OutsideUse:\n  Enabled: true\nLayout/EmptyLines:\n  Enabled: true\n")
    output, = rubocop("child.rb")
    assert_match(/child\.rb:2:14: C: Declscope\/OutsideUse: \[boundary\] .*; declared in base\.rb$/, output)
    assert_includes output, "  def call = token\n             ^^^^^\n"
    output, = rubocop("--stdin", "child.rb", stdin: "# Unsaved\nclass Child < Base\n  def call = token\nend\n")
    assert_includes output, "child.rb:3:14"
    write("child.rb", "class Child < Base\n\n\n  def call = token\nend\n")
    output, status = rubocop("-a", "child.rb")
    assert_includes output, "child.rb:3:14: C: Declscope/OutsideUse"
    assert_equal 1, status
    write("base.rb", "class Base\n  def token = 1\nend\n")
    assert_equal 0, rubocop("child.rb").last
  end

  def test_unsaved_source_is_analyzed
    unsaved = "# Unsaved\nclass Base\n  private def token = 1\nend\n"
    output, = rubocop("--stdin", "base.rb", stdin: unsaved)
    assert_includes output, "base.rb:3:15"
    output, = rubocop("-a", "--stdin", "base.rb", stdin: unsaved)
    assert output.end_with?("# Unsaved\nclass Base\n  # declscope:shared(descendants)\n  private def token = 1\nend\n"), output
    assert_equal 0, rubocop("--stdin", "child.rb", stdin: "class Child < Base\nend\n").last
  end

  def test_the_language_server_follows_edits_and_saves
    configure("Declscope/OutsideUse:\n  Enabled: true\n")
    base = read("base.rb")
    child = read("child.rb")
    write("child.rb", "class Child < Base\nend\n")
    language_server do |lines|
      assert_empty lines.call("base.rb", base)
      assert_equal [["Declscope/OutsideUse", 2]], lines.call("child.rb", child)
      assert_equal [["Declscope/OutsideUse", 3]], lines.call("child.rb", "# Moved\n#{child}")
      write("child.rb", child)
      assert_equal [["Declscope/Scope", 2]], lines.call("base.rb", base)
      assert_empty lines.call("base.rb", base.sub("  private", "  # declscope:shared(descendants)\n  private"))
    end
  end

  # Ruby LSP keeps one runner and changes its options in place.
  def test_a_runner_that_runs_again_sees_saved_files
    write("tmp/editor.rb", <<~RUBY)
      require "rubocop"
      runner = Class.new(RuboCop::Runner) do
        attr_reader :offenses

        def file_finished(_file, offenses) = @offenses = offenses
      end
      options = { stdin: File.read("base.rb"), formatters: [["quiet", File::NULL]] }
      runner = runner.new(options, RuboCop::ConfigStore.new)
      count = lambda do
        runner.run(["base.rb"])
        runner.offenses.size
      end
      before = count.call
      File.write("child.rb", "class Child < Base; end")
      options[:stdin] = File.read("base.rb")
      puts [before, count.call].inspect
    RUBY
    output, = Open3.capture3("ruby", "tmp/editor.rb", chdir: @directory)
    assert_equal "[1, 0]\n", output
  end

  def test_a_new_unsaved_file_is_analyzed
    configure("Declscope/OutsideUse:\n  Enabled: true\n")
    source = "class Other < Base\n  def call = token\nend\n"
    assert_includes rubocop("--stdin", "other.rb", stdin: source).first, "other.rb:2:14"
    assert_equal 0, rubocop("--stdin", "vendor/other.rb", stdin: source).last
    assert_equal 0, rubocop("--stdin", "other.txt", stdin: source).last
  end

  def test_an_unsaved_template_needs_no_analysis
    write("tmp/probe.rb", PROBE)
    log = File.join(@directory, "tmp/analyses")
    env = { "ANALYSIS_LOG" => log, "RUBYOPT" => "#{ENV['RUBYOPT']} -r#{File.join(@directory, 'tmp/probe.rb')}" }
    assert_equal 0, rubocop("--stdin", "index.html.erb", stdin: "token\n", env:).last
    refute_path_exists log
    assert_equal 1, rubocop("--stdin", "base.rb", stdin: read("base.rb"), env:).last
    assert_path_exists log
  end

  def test_files_reached_through_a_symlink_are_reported
    link = "#{@directory}-link"
    File.symlink(@directory, link)
    assert_includes rubocop(File.join(link, "base.rb"), chdir: link).first, "[boundary]"
  ensure
    File.delete(link)
  end

  def test_a_syntax_error_affects_only_its_file
    write("base.rb", "class Base\n  # declscope:shared(pkg/user)\n  private def token = 1\n  private def other = 1\nend\n")
    write("child.rb", "class Child < Base\n  def call = other\nend\n")
    write("pkg/user.rb", "class User < Base\n  def call = token\nend\n")
    write("pkg/broken.rb", "class X; def\n")
    output, = rubocop
    assert_includes output, "left out pkg/broken.rb:1:"
    assert_includes output, "Base#other"
    refute_includes output, "does not exist"
    assert_includes output, "Lint/Syntax"
  end

  def test_a_directory_that_cannot_be_read_is_left_out
    write("locked/a.rb", "class A; end\n")
    locked = File.join(@directory, "locked")
    File.chmod(0, locked)
    output, = rubocop("base.rb")
    assert_includes output, "rubocop-declscope: left out locked: no permission"
    assert_includes output, "[boundary]"
  ensure
    File.chmod(0o755, locked)
  end

  def test_cached_results_follow_the_directory_of_a_namespace
    write("named.rb", "# declscope:namespace billing/tax\n\nclass Named; end\n")
    assert_includes rubocop("named.rb").first, "does not exist"
    billing = File.join(@directory, "billing")
    Dir.mkdir(billing)
    assert_equal 0, rubocop("named.rb").last
    Dir.rmdir(billing)
    assert_includes rubocop("named.rb").first, "does not exist"
    write("named.rb", "# declscope:namespace ~nobody/tax\n\nclass Named; end\n")
    assert_includes rubocop("named.rb").first, "is not a valid"
  end

  def test_an_edit_of_a_gem_beside_the_project_is_analyzed
    write("tmp/probe.rb", PROBE)
    log = File.join(@directory, "tmp/analyses")
    env = { "ANALYSIS_LOG" => log, "RUBYOPT" => "#{ENV['RUBYOPT']} -r#{File.join(@directory, 'tmp/probe.rb')}" }
    write("app/Gemfile", "")
    write("app/Gemfile.lock", "PATH\n  remote: ../engine\n  specs:\n    engine (0.1.0)\n")
    write("app/order.rb", "class Order; end\n")
    write("engine/lib/engine.rb", "module Engine; end\n")
    analyzed = lambda do
      FileUtils.rm_f(log)
      rubocop(chdir: File.join(@directory, "app"), env:)
      File.exist?(log)
    end
    assert analyzed.call
    refute analyzed.call
    write("engine/lib/engine.rb", "class Order; end\n")
    assert analyzed.call
    refute analyzed.call
  end

  def test_a_file_that_cannot_be_read_is_left_out_with_cached_results
    rubocop("base.rb")
    write("secret.rb", "class Secret; end\n")
    File.chmod(0, File.join(@directory, "secret.rb"))
    output, = rubocop("base.rb")
    assert_includes output, "rubocop-declscope: left out secret.rb: no permission"
    assert_includes output, "[boundary]"
  end

  def test_an_operator_is_highlighted
    write("base.rb", "class Base\n  private def <=>(other) = 1\n  private def []=(key, value); end\nend\n")
    write("child.rb", "class Child < Base\n  def call = self <=> 1\n  def set = self[1] = 2\nend\n")
    output, = rubocop("base.rb")
    assert_includes output, "  private def <=>(other) = 1\n              ^^^\n"
    assert_includes output, "  private def []=(key, value); end\n              ^^^\n"
  end

  def test_a_gem_version_that_a_pack_does_not_cover_is_reported_once
    write("Gemfile.lock", "GEM\n  specs:\n    rails (3.0.0)\n")
    output, status = rubocop
    assert_equal 1, output.scan("pack rails expects rails").size
    assert_equal 1, status
  end

  def test_an_invalid_configuration_is_reported_once
    write(".declscope.yaml", "rulez: 1")
    [[], ["--cache", "false"]].each do |arguments|
      output, status = rubocop(*arguments)
      assert_equal 2, status
      assert_equal 1, output.scan("unknown key rulez").size
      refute_includes output, "bugs"
    end
  end

  def test_filter_findings_are_reported
    write("sub/s.rb", "class S; end\n")
    write(".declscope.yaml", "filter: { only: [sub/none.rb] }")
    write("sub/.declscope.yaml", "filter: { only: [s.rb] }")
    assert_includes rubocop.first, "[filter]"
  end

  def test_files_in_other_encodings_are_reported_but_not_rewritten
    source = "# encoding: euc-jp\n# \xC6\xFC\nclass Base\n  private def token = 1\nend\n".b
    write("base.rb", source)
    output, = rubocop("-a")
    assert_includes output, "[boundary]"
    assert_equal source, File.binread(File.join(@directory, "base.rb"))
  end

  def test_overpublic_is_opt_in
    write("base.rb", "# declscope:shared(nowhere)\nclass Base\n  def run = helper\n  def helper = 1\nend\n")
    write("child.rb", "Base.new.run\n")
    refute_includes rubocop.first, "Overpublic"
    configure("Declscope/Overpublic:\n  Enabled: true\n")
    output, = rubocop
    assert_match(/Declscope\/Overpublic: \[overpublic\] method Base#helper/, output)
    assert_equal 1, output.scan("does not exist").size
  end

  def test_outside_uses_move_with_the_edits_of_their_file
    configure("Declscope/OutsideUse:\n  Enabled: true\n")
    child = "class Child < Base\n  private def own = 1\n  def call = token\nend\n"
    write("child.rb", child)
    write("grandchild.rb", "class Grandchild < Child\n  def other = own\nend\n")
    output, status = rubocop("-a", "child.rb")
    assert_includes read("child.rb"), "# declscope:"
    assert_match(/^child\.rb:4:14: C: Declscope\/OutsideUse: .*; declared in base\.rb$/, output)
    assert_equal 1, status

    write("child.rb", child)
    output, = rubocop("-a", "base.rb", "child.rb")
    assert_match(/^child\.rb:4:14: C: Declscope\/OutsideUse/, output)
    assert_equal 0, rubocop("base.rb", "child.rb").last
  end

  def test_unreferenced_is_opt_in
    write("base.rb", "class Base\n  private def token = 1\n  private def forgotten_helper = 2\nend\n")
    refute_includes rubocop.first, "Unreferenced"
    configure("Declscope/Unreferenced:\n  Enabled: true\n")
    output, = rubocop
    assert_equal ["base.rb:3:15: C: Declscope/Unreferenced: [unreferenced] nothing refers to private method Base#forgotten_helper"],
                 output.lines(chomp: true).grep(/Unreferenced/)
  end

  def test_only_an_edit_that_changes_findings_invalidates_the_cached_results_of_other_files
    loaded = -> { rubocop("--debug").first.scan(/^Loading cache from (.+)$/).flatten.uniq }
    rubocop
    before = loaded.call
    assert_equal 3, before.size
    write("child.rb", "# Edited\nclass Child < Base\n  def call = token\nend\n")
    assert_equal 2, (loaded.call & before).size
    write("child.rb", "class Child < Base\nend\n")
    assert_empty loaded.call & before
    assert_equal 0, rubocop.last
  end

  def test_a_skipped_file_is_reported_by_every_run
    write("pkg/broken.rb", "class X; def\n")
    write("tmp/probe.rb", PROBE)
    log = File.join(@directory, "tmp/analyses")
    env = { "ANALYSIS_LOG" => log, "RUBYOPT" => "#{ENV['RUBYOPT']} -r#{File.join(@directory, 'tmp/probe.rb')}" }
    assert_equal 1, rubocop(env:).first.scan("left out pkg/broken.rb").size
    File.delete(log)
    assert_equal 1, rubocop(env:).first.scan("left out pkg/broken.rb").size
    refute_path_exists log
    File.delete(File.join(@directory, "pkg/broken.rb"))
    refute_includes rubocop.first, "left out"
  end

  def test_workers_share_analyses_whatever_the_first_file_is
    write("tmp/probe.rb", PROBE)
    log = File.join(@directory, "tmp/analyses")
    env = { "ANALYSIS_LOG" => log, "RUBYOPT" => "#{ENV['RUBYOPT']} -r#{File.join(@directory, 'tmp/probe.rb')}" }
    processes = lambda do |*arguments|
      FileUtils.rm_f(log)
      rubocop(*arguments, env:)
      File.readlines(log).uniq.size
    end
    (1..6).each { |i| write("sub/s#{i}.rb", "class S#{i}; end\n") }
    processes.call("Gemfile")
    assert_equal 1, processes.call, "after a run that inspected only the first file"
    write("sub/.rubocop.yml", "inherit_from: ../.rubocop.yml\nDeclscope/Overpublic:\n  Enabled: true\n")
    assert_equal 1, processes.call, "with a cop that only a subdirectory enables"
    write("a/.rubocop.yml", "inherit_from: ../.rubocop.yml\nDeclscope/Scope:\n  Enabled: false\n")
    write("a/a.rb", "class A; end\n")
    assert_equal 1, processes.call("a", "sub"), "with a first file that the cops do not inspect"
  end

  def test_workers_share_one_analysis_and_cached_runs_need_none
    write("tmp/probe.rb", PROBE)
    log = File.join(@directory, "tmp/analyses")
    env = { "ANALYSIS_LOG" => log, "RUBYOPT" => "#{ENV['RUBYOPT']} -r#{File.join(@directory, 'tmp/probe.rb')}" }
    first, = rubocop(env:)
    assert_equal 1, File.readlines(log).uniq.size
    # The oldest supported RuboCop also asks disabled cops for their cache keys.
    assert_equal 1, File.readlines(log).size unless Gem.loaded_specs["rubocop"].version == Gem::Version.new("1.72.0")
    File.delete(log)
    second, = rubocop(env:)
    refute_path_exists log
    assert_equal first.lines.last, second.lines.last
  end
end
