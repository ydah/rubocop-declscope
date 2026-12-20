# rubocop-declscope

Report [declscope](https://github.com/ydah/declscope) namespace boundary and
directive findings in RuboCop. Requires Ruby 3.3 or later and RuboCop 1.72 or later.

## Installation

Add the plugin to your Gemfile and run `bundle install`.

```ruby
group :development do
  gem "rubocop-declscope", require: false
end
```

Enable the plugin in `.rubocop.yml`.

```yaml
plugins:
  - rubocop-declscope
```

## Usage

Run `bundle exec rubocop --only Declscope/Scope` from your project root.
The cop uses declscope's project configuration and baseline to check saved files
once per worker. Changes to Ruby files, templates, configuration, baselines,
the lockfile and runtime evidence in `tmp/declscope/` invalidate RuboCop's
cached results. Files with unsaved edits or changes from
other autocorrections are skipped until the next run.

Use `bundle exec rubocop -a --only Declscope/Scope` to insert or remove
directives. A boundary fix inserts the narrowest scope that admits every use,
such as `# declscope:shared(descendants)`. Use `bundle exec declscope --fix --diff` to preview renames and
`bundle exec declscope --fix` to apply them.

## Development

Run `bundle install`, then `bundle exec rake`. Build the plugin with
`gem build rubocop-declscope.gemspec`.

The release workflow checks the `vX.Y.Z` tag against the gemspec and runs the
tests before publishing. Configure RubyGems trusted publishing for this repository,
workflow `release.yml` and environment `rubygems`.

[MIT license](LICENSE.txt).
