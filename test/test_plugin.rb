# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/rubocop-declscope"

class PluginTest < Minitest::Test
  COP = RuboCop::Cop::Declscope::Scope

  def setup
    @directory = Dir.mktmpdir
    @cwd = Dir.pwd
    Dir.chdir(@directory)
    File.write("Gemfile", "")
    File.write("base.rb", "# 日本語\nclass Base\n  private def token = 1\nend\n")
    File.write("child.rb", "class Child < Base\n  def call = token\nend\n")
  end

  def teardown
    Dir.chdir(@cwd)
    FileUtils.remove_entry(@directory)
  end

  def investigate(path, options)
    cop = COP.new(RuboCop::Config.new, options)
    source = RuboCop::ProcessedSource.new(File.read(path), 3.3, File.expand_path(path))
    report = RuboCop::Cop::Commissioner.new([cop], [], raise_error: true).investigate(source)
    assert_empty report.errors
    report
  end

  def test_single_file_directive_autocorrection
    options = { autocorrect: true }
    report = investigate("base.rb", options)
    assert_equal 1, report.offenses.length
    assert_equal 3, report.offenses.first.line
    assert_match(/boundary/, report.offenses.first.message)
    corrected = report.correctors.first.rewrite
    assert_equal File.read("base.rb").sub("  private", "  # declscope:shared(descendants)\n  private"), corrected
    assert_empty investigate("child.rb", options).offenses
    File.write("base.rb", corrected)
    assert_empty investigate("base.rb", options).offenses
  end

  def test_directive_can_be_removed_from_crlf_source
    File.binwrite("extra.rb", "# Unicode 文\r\nclass Extra\r\n  # declscope:private\r\n  private def helper = 1\r\nend\r\n")
    report = investigate("extra.rb", { autocorrect: true })
    assert_equal 1, report.offenses.length
    refute_includes report.correctors.first.rewrite, "# declscope:private"
  end

  def test_checksum_covers_the_entire_project
    checksum = RuboCop::Declscope::Run.new.checksum
    { "child.rb" => "class Child; end", ".declscope.yaml" => "rules: { boundary: off }",
      ".declscope-baseline.yaml" => "packages: {}", "page.erb" => "<%= token %>",
      "Gemfile.lock" => "GEM\n  specs:\n    rails (7.0.0)\n",
      "tmp/declscope/trace.json" => '{"version":1,"files":{},"calls":[]}' }.each do |path, text|
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
      updated = RuboCop::Declscope::Run.new.checksum
      refute_equal checksum, updated, path
      checksum = updated
    end
  end

  def test_changing_another_file_updates_findings
    assert_equal 1, investigate("base.rb", {}).offenses.length
    File.write("child.rb", "class Child < Base\nend\n")
    assert_empty investigate("base.rb", {}).offenses
  end

  def test_rename_is_left_to_cli
    File.write(".declscope.yaml", "rules: { naming: { qualify: always, fix: true } }")
    File.write("helper.rb", "class Base\n  private def other = 1\n  def run = other\nend\n")
    report = investigate("helper.rb", { autocorrect: true })
    assert report.offenses.any? { |offense| offense.message.include?("qualify") }
    refute report.offenses.any?(&:correctable?)
  end
end
