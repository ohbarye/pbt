# frozen_string_literal: true

module Pbt
  module Check
    SUPPORTED_WORKERS = [:none, :ractor].freeze

    # Shared configuration hash validator used by both `ConfigurationMethods` and `RunnerMethods`.
    #
    # @private
    def self.validate_config!(config)
      num_runs = config[:num_runs]
      unless num_runs.is_a?(Integer) && num_runs.positive?
        raise Pbt::InvalidConfiguration, "num_runs must be a positive Integer, got #{num_runs.inspect}"
      end

      worker = config[:worker]
      unless SUPPORTED_WORKERS.include?(worker)
        raise Pbt::InvalidConfiguration, "worker must be one of #{SUPPORTED_WORKERS.inspect}, got #{worker.inspect}"
      end

      seed = config[:seed]
      unless seed.is_a?(Integer)
        raise Pbt::InvalidConfiguration, "seed must be an Integer, got #{seed.inspect}"
      end

      max_skips = config[:max_skips]
      if !max_skips.nil? && !(max_skips.is_a?(Integer) && max_skips >= 0)
        raise Pbt::InvalidConfiguration, "max_skips must be a non-negative Integer or nil"
      end

      max_shrinks = config[:max_shrinks]
      if !max_shrinks.nil? && !(max_shrinks.is_a?(Integer) && max_shrinks >= 0)
        raise Pbt::InvalidConfiguration, "max_shrinks must be a non-negative Integer or nil, got #{max_shrinks.inspect}"
      end

      timeout = config[:timeout]
      if !timeout.nil? && !(timeout.is_a?(Numeric) && !timeout.is_a?(Complex) && timeout.to_f.finite? && timeout > 0)
        raise Pbt::InvalidConfiguration, "timeout must be a positive finite Numeric or nil, got #{timeout.inspect}"
      end

      no_shrink = config[:no_shrink]
      unless no_shrink == true || no_shrink == false
        raise Pbt::InvalidConfiguration, "no_shrink must be a Boolean, got #{no_shrink.inspect}"
      end

      verbose = config[:verbose]
      unless verbose == true || verbose == false
        raise Pbt::InvalidConfiguration, "verbose must be a Boolean, got #{verbose.inspect}"
      end

      thread_report = config[:thread_report_on_exception]
      unless thread_report == true || thread_report == false
        raise Pbt::InvalidConfiguration, "thread_report_on_exception must be a Boolean, got #{thread_report.inspect}"
      end
    end

    # Configuration for Pbt.
    Configuration = Struct.new(
      :verbose,
      :worker,
      :num_runs,
      :seed,
      :thread_report_on_exception,
      :max_skips,
      :max_shrinks,
      :timeout,
      :no_shrink
    ) do
      # @param verbose [Boolean] Whether to print verbose output. Default is `false`.
      # @param worker [Symbol] The concurrency method to use. `:ractor` and `:none` are supported. Default is `:none`.
      # @param num_runs [Integer] The number of runs to perform. Default is `100`.
      # @param seed [Integer] The seed to use for random number generation. Initialized once per process by default; override via `Pbt.assert(seed: ...)` / `Pbt.check(seed: ...)` to vary or reproduce a specific failure.
      # @param thread_report_on_exception [Boolean] Whether to report exceptions in threads. It's useful to suppress error logs on Ractor that reports many errors. Default is `false`.
      # @param max_skips [Integer, nil] Maximum number of skipped cases allowed via `Pbt.assume`. Defaults to `num_runs * 10` when `nil`.
      # @param max_shrinks [Integer, nil] Maximum number of shrink candidate evaluations after a failure. `nil` uses the default safety cap.
      # @param timeout [Numeric, nil] Wall-clock time budget in seconds for a property check (checked cooperatively between cases). `nil` disables timeout.
      # @param no_shrink [Boolean] When `true`, skip shrinking after the first failure. Default is `false`.
      def initialize(
        verbose: false,
        worker: :none,
        num_runs: 100,
        seed: Random.new_seed,
        thread_report_on_exception: false,
        max_skips: nil,
        max_shrinks: nil,
        timeout: nil,
        no_shrink: false
      )
        super
      end
    end

    module ConfigurationMethods
      DEFAULT_PROFILE_OPTIONS = Configuration.new(seed: 0).to_h.except(:seed).freeze
      private_constant :DEFAULT_PROFILE_OPTIONS

      BUILTIN_PROFILES = {
        default: {}.freeze,
        ci: {num_runs: 1_000}.freeze,
        quick: {num_runs: 20}.freeze
      }.freeze
      private_constant :BUILTIN_PROFILES

      # Return the current configuration.
      # If you modify the configuration, it will affect all future property-based tests.
      #
      # @example
      #   config = Pbt.configuration
      #   config.num_runs = 20
      #
      # @return [Configuration]
      def configuration
        @configuration ||= Configuration.new
      end

      # Return the current configuration.
      # If you modify the configuration, it will affect all future property-based tests.
      #
      # @example
      #   Pbt.configure do |config|
      #     config.num_runs = 20
      #   end
      #
      # @yield [configuration] The current configuration.
      # @yieldparam configuration [Configuration]
      def configure
        yield(configuration)
      end

      # Register a named configuration profile (e.g. `:ci`, `:nightly`, `:quick`).
      #
      # @param name [Symbol, String] Profile name.
      # @param options [Hash] Configuration options matching `Configuration` members.
      # @return [Hash] Frozen profile options hash.
      def register_profile(name, **options)
        profile_key = normalize_profile_name!(name)
        validate_profile_options!(options)
        registered_profiles[profile_key] = options.dup.freeze
      end

      # Load a registered or built-in configuration profile into `Pbt.configuration`.
      # Resets options to built-in defaults before applying the profile (preserving `seed` unless set by the profile).
      #
      # @param name [Symbol, String] Profile name.
      # @return [Configuration]
      def load_profile(name)
        profile_key = normalize_profile_name!(name)
        profile = lookup_profile!(profile_key)
        apply_profile_to_config!(configuration, profile)
        configuration
      end

      # Opt-in helper to apply `PBT_*` environment variables atomically to `Pbt.configuration`.
      # Supported variables: `PBT_PROFILE`, `PBT_NUM_RUNS`, `PBT_SEED`, `PBT_WORKER`,
      # `PBT_VERBOSE`, `PBT_MAX_SKIPS`, `PBT_MAX_SHRINKS`, `PBT_TIMEOUT`, `PBT_NO_SHRINK`.
      # Empty values (`""`) are treated as unset. If any variable is invalid, `Pbt.configuration` is left unchanged.
      #
      # @param env [#[]] Environment mapping (defaults to `ENV`).
      # @return [Configuration]
      def configure_from_env(env = ENV)
        staged = configuration.dup
        apply_env_to_config!(staged, env)
        Check.validate_config!(staged.to_h)
        staged.to_h.each { |key, val| configuration[key] = val }
        configuration
      end

      private

      def registered_profiles
        @registered_profiles ||= {}
      end

      def normalize_profile_name!(name)
        valid = (name.is_a?(Symbol) || name.is_a?(String)) && !name.to_s.empty?
        unless valid
          raise Pbt::InvalidConfiguration, "profile name must be a non-empty Symbol or String, got #{name.inspect}"
        end

        name.to_sym
      end

      def lookup_profile!(profile_key)
        return registered_profiles[profile_key] if registered_profiles.key?(profile_key)
        return BUILTIN_PROFILES[profile_key] if BUILTIN_PROFILES.key?(profile_key)

        available = (BUILTIN_PROFILES.keys | registered_profiles.keys).map(&:inspect).join(", ")
        raise Pbt::InvalidConfiguration, "unknown profile: #{profile_key.inspect} (available: #{available})"
      end

      def validate_profile_options!(options)
        unknown = options.keys - Configuration.members
        unless unknown.empty?
          raise Pbt::InvalidConfiguration, "unknown profile option(s): #{unknown.map(&:inspect).join(", ")}"
        end

        merged = DEFAULT_PROFILE_OPTIONS.merge(seed: 0).merge(options)
        Check.validate_config!(merged)
      end

      def apply_profile_to_config!(cfg, profile)
        DEFAULT_PROFILE_OPTIONS.each do |key, val|
          cfg[key] = val
        end
        profile.each do |key, val|
          cfg[key] = val
        end
      end

      def apply_env_to_config!(cfg, env)
        profile_name = env_value(env, "PBT_PROFILE")
        if profile_name
          profile = lookup_profile!(normalize_profile_name!(profile_name))
          apply_profile_to_config!(cfg, profile)
        end

        if (raw = env_value(env, "PBT_NUM_RUNS"))
          cfg.num_runs = parse_env_positive_integer!("PBT_NUM_RUNS", raw)
        end
        if (raw = env_value(env, "PBT_SEED"))
          cfg.seed = parse_env_integer!("PBT_SEED", raw)
        end
        if (raw = env_value(env, "PBT_WORKER"))
          cfg.worker = parse_env_worker!("PBT_WORKER", raw)
        end
        if (raw = env_value(env, "PBT_VERBOSE"))
          cfg.verbose = parse_env_boolean!("PBT_VERBOSE", raw)
        end
        if (raw = env_value(env, "PBT_MAX_SKIPS"))
          cfg.max_skips = parse_env_non_negative_integer!("PBT_MAX_SKIPS", raw)
        end
        if (raw = env_value(env, "PBT_MAX_SHRINKS"))
          cfg.max_shrinks = parse_env_non_negative_integer!("PBT_MAX_SHRINKS", raw)
        end
        if (raw = env_value(env, "PBT_TIMEOUT"))
          cfg.timeout = parse_env_positive_float!("PBT_TIMEOUT", raw)
        end
        if (raw = env_value(env, "PBT_NO_SHRINK"))
          cfg.no_shrink = parse_env_boolean!("PBT_NO_SHRINK", raw)
        end
      end

      def env_value(env, key)
        val = env[key]
        return nil if val.nil? || val == ""

        val
      end

      def parse_env_integer!(var_name, raw)
        Integer(raw, 10)
      rescue ArgumentError, TypeError
        raise Pbt::InvalidConfiguration, "#{var_name} must be an Integer, got #{raw.inspect}"
      end

      def parse_env_positive_integer!(var_name, raw)
        val = parse_env_integer!(var_name, raw)
        raise Pbt::InvalidConfiguration, "#{var_name} must be a positive Integer, got #{raw.inspect}" unless val.positive?

        val
      end

      def parse_env_non_negative_integer!(var_name, raw)
        val = parse_env_integer!(var_name, raw)
        raise Pbt::InvalidConfiguration, "#{var_name} must be a non-negative Integer, got #{raw.inspect}" unless val >= 0

        val
      end

      def parse_env_positive_float!(var_name, raw)
        val = Float(raw)
        unless val.finite? && val > 0
          raise Pbt::InvalidConfiguration, "#{var_name} must be a positive finite number, got #{raw.inspect}"
        end

        val
      rescue ArgumentError, TypeError
        raise Pbt::InvalidConfiguration, "#{var_name} must be a positive finite number, got #{raw.inspect}"
      end

      def parse_env_worker!(var_name, raw)
        sym = raw.to_sym
        unless SUPPORTED_WORKERS.include?(sym)
          raise Pbt::InvalidConfiguration, "#{var_name} must be one of #{SUPPORTED_WORKERS.inspect}, got #{raw.inspect}"
        end

        sym
      end

      def parse_env_boolean!(var_name, raw)
        case raw.downcase
        when "1", "true", "yes"
          true
        when "0", "false", "no"
          false
        else
          raise Pbt::InvalidConfiguration, "#{var_name} must be a boolean (true/false/1/0), got #{raw.inspect}"
        end
      end
    end
  end
end
