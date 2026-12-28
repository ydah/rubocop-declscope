# rubocop-declscope

Report [declscope](https://github.com/ydah/declscope) namespace boundary and
directive findings in RuboCop. Requires Ruby 3.3 or later and RuboCop 1.72 or later.

## Installation

The plugin and declscope are not on RubyGems yet. Add both to your Gemfile from
GitHub and run `bundle install`.

```ruby
group :development do
  gem "rubocop-declscope", git: "https://github.com/ydah/rubocop-declscope.git", require: false
  gem "declscope", git: "https://github.com/ydah/declscope.git", require: false
end
```

Enable the plugin in `.rubocop.yml`.

```yaml
plugins:
  - rubocop-declscope
```

[Standard](https://github.com/standardrb/standard) takes the same lines in `.standard.yml`.

## Usage

Run `bundle exec rubocop --only Declscope/Scope` from your project root.
The cop uses declscope's project configuration and baseline. An offense names
up to three files that use the declaration.

The project is analyzed at most once per run, before RuboCop starts its workers.
The analysis is skipped when no Ruby file, template, configuration, baseline,
lockfile or runtime evidence in `tmp/declscope/` changed. After an edit, RuboCop
reuses the cached results of the other files unless the project's findings changed.

Editors and `rubocop --stdin` get findings for unsaved text, also in a new file.
Files with a syntax error, and files and directories that cannot be read, are left out with a warning.

Use `bundle exec rubocop -a --only Declscope/Scope` to insert or remove
directives. A boundary fix inserts the narrowest scope that admits every use,
such as `# declscope:shared(descendants)`. Use `bundle exec declscope --fix --diff` to preview renames and
`bundle exec declscope --fix` to apply them. Files that are not encoded in UTF-8
are reported but not corrected.

`Declscope/Scope` reports a boundary finding at the declaration. When you inspect
only some files, such as in an editor or a pre-commit hook, enable
`Declscope/OutsideUse` to report the use as well. It is off by default.
A run with `-a` still lists uses whose declaration it corrected. The next run does not.

`Declscope/Overpublic` suggests private visibility for public methods without
visible callers outside their owner. `Declscope/Unreferenced` reports private
methods and constants that nothing refers to. Both are off by default and never edit code.

```yaml
Declscope/OutsideUse:
  Enabled: true
Declscope/Overpublic:
  Enabled: true
Declscope/Unreferenced:
  Enabled: true
```

## Development

Run `bundle install`, then `bundle exec rake`. Set
`BUNDLE_GEMFILE=gemfiles/rubocop_min.gemfile` to test the oldest supported RuboCop. Build the plugin with
`gem build rubocop-declscope.gemspec`.

The release workflow checks the `vX.Y.Z` tag against the gemspec and runs the
tests before publishing. Configure RubyGems trusted publishing for this repository,
workflow `release.yml` and environment `rubygems`.

[MIT license](LICENSE.txt).
