# frozen_string_literal: true

module RuboCop
  module Declscope
    # Analyzes the project before RuboCop forks its workers, so that they share one analysis
    # and an invalid configuration is reported once.
    module Preload
      # RuboCop has no public hook here. Without these private methods each worker analyzes on its own.
      REQUIRED = %i[mobilized_cop_classes cached_run? cached_result].freeze

      # Editors may run one runner again and again with the same options.
      def run(...)
        Run.reset
        super
      end

      private

      def find_target_files(...)
        super.tap { |files| preload_declscope(files) unless skip_preload? }
      end

      def skip_preload? = @options[:stdin] || @options[:list_target_files]

      def preload_declscope(files)
        return unless REQUIRED.all? { |name| respond_to?(name, true) }

        Run.store = cached_run? ? declscope_store : nil
        modes = files.group_by { |file| @config_store.for_file(file) }.flat_map { |config, group| declscope_modes(config, group) }
        modes.uniq.each { |mode| Run.for(@options).analyze(mode:) }
      end

      # What the cops ask for in files that share a configuration, unless RuboCop has their results.
      def declscope_modes(config, files)
        classes = mobilized_cop_classes(config)
        cops = classes.enabled(config).select { |cop| cop <= Cop::Declscope::Reporting }
        return [] if cops.empty?

        # Files share one fingerprint, so two of them stand for all. A run that stopped early or inspected
        # only some files leaves the first or the last one without a result.
        unless @options[:autocorrect] || !cached_run?
          team = Cop::Team.mobilize(classes, config, @options)
          return [] if files.values_at(0, -1).uniq.all? { |file| cached_result(file, team).valid? }
        end
        cops.map { |cop| cop::MODE }
      end

      # RuboCop removes old files at this depth of its cache.
      def declscope_store
        File.join(ResultCache.cache_root(@config_store, @options[:cache_root]), "declscope", "fingerprints")
      end
    end

    Runner.prepend(Preload)
  end
end
