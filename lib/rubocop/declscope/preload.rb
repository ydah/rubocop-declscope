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
        super.tap { |files| preload_declscope(files.first) if files.any? && !skip_preload? }
      end

      def skip_preload? = @options[:stdin] || @options[:list_target_files]

      def preload_declscope(file)
        return unless REQUIRED.all? { |name| respond_to?(name, true) }

        config = @config_store.for_file(file)
        classes = mobilized_cop_classes(config)
        cops = classes.enabled(config).select { |cop| cop <= Cop::Declscope::Reporting }
        return if cops.empty?

        Run.store = cached_run? ? declscope_store : nil
        # Every file's cached result depends on the same fingerprint, so the first one stands for all.
        unless @options[:autocorrect] || !cached_run?
          return if cached_result(file, Cop::Team.mobilize(classes, config, @options)).valid?
        end
        cops.each { |cop| Run.for(@options).analyze(mode: cop::MODE) }
      end

      # RuboCop removes old files at this depth of its cache.
      def declscope_store
        File.join(ResultCache.cache_root(@config_store, @options[:cache_root]), "declscope", "fingerprints")
      end
    end

    Runner.prepend(Preload)
  end
end
