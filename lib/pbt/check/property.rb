# frozen_string_literal: true

module Pbt
  module Check
    # Represents a property to be tested.
    # This class holds an arbitrary to generate values, a predicate to test them,
    # and optional per-iteration lifecycle hooks (`before`, `after`, `around`).
    class Property
      Hooks = Data.define(:before, :after, :around)
      EMPTY_HOOKS = Hooks.new(before: [].freeze, after: [].freeze, around: [].freeze).freeze
      private_constant :Hooks, :EMPTY_HOOKS

      # @private Original property when derived via `.before`/`.after`/`.around`.
      attr_reader :source_property

      # @param arb [Arbitrary]
      # @param keyword_args [Boolean] Whether generated Hash values should be splatted as keyword arguments.
      # @param splat_args [Boolean] Whether generated tuple values should be splatted as positional arguments.
      # @param positional_arity [Integer, nil] Number of positional arbitraries when `splat_args` is true.
      # @param keyword_keys [Array<Symbol>, nil] Expected keyword keys when `keyword_args` is true.
      # @param hooks [Hooks, nil] Per-iteration lifecycle hooks.
      # @param source_property [Property, nil] Original property when derived via `.before`/`.after`/`.around`.
      # @param predicate [Proc] Predicate proc to test the generated values. Library users write this.
      def initialize(
        arb,
        keyword_args: false,
        splat_args: false,
        positional_arity: nil,
        keyword_keys: nil,
        hooks: nil,
        source_property: nil,
        &predicate
      )
        unless arb.respond_to?(:generate) && arb.respond_to?(:shrink)
          raise ArgumentError, "Property arbitrary must respond to generate and shrink, got #{arb.class}"
        end
        raise ArgumentError, "Property requires a predicate block" unless predicate

        @arb = arb
        @keyword_args = keyword_args
        @splat_args = splat_args
        @positional_arity = positional_arity
        @keyword_keys = keyword_keys&.freeze
        @hooks = hooks || EMPTY_HOOKS
        @source_property = source_property
        @predicate = predicate
      end

      # Attach a per-iteration `before` hook, returning a new `Property`.
      # Runs before the predicate on every example, generated trial, shrink candidate, and path replay.
      #
      # @yield Runs before each iteration.
      # @return [Property]
      def before(&block)
        raise ArgumentError, "before requires a block" unless block
        if block.arity > 0 || block.arity < -1 || block.parameters.any? { |kind, _| kind == :keyreq }
          raise ArgumentError, "before block must not accept arguments"
        end

        derive_with_hooks(
          Hooks.new(
            before: (@hooks.before + [block]).freeze,
            after: @hooks.after,
            around: @hooks.around
          ),
          caller_locations(1, 1)&.first
        )
      end

      # Attach a per-iteration `after` hook, returning a new `Property`.
      # Always runs after the predicate (in reverse declaration order) even on failure or `Pbt.assume` skip.
      #
      # @yield Runs after each iteration.
      # @return [Property]
      def after(&block)
        raise ArgumentError, "after requires a block" unless block
        if block.arity > 0 || block.arity < -1 || block.parameters.any? { |kind, _| kind == :keyreq }
          raise ArgumentError, "after block must not accept arguments"
        end

        derive_with_hooks(
          Hooks.new(
            before: @hooks.before,
            after: (@hooks.after + [block]).freeze,
            around: @hooks.around
          ),
          caller_locations(1, 1)&.first
        )
      end

      # Attach a per-iteration `around` hook, returning a new `Property`.
      # Receives a zero-arg callable `run` that must be invoked exactly once per iteration.
      #
      # @yieldparam run [Proc] Executes inner hooks and the predicate.
      # @return [Property]
      def around(&block)
        raise ArgumentError, "around requires a block" unless block

        min_required = (block.arity < 0) ? (-block.arity - 1) : block.arity
        max_allowed = (block.arity < 0) ? Float::INFINITY : block.arity
        if !1.between?(min_required, max_allowed) || block.parameters.any? { |kind, _| kind == :keyreq }
          raise ArgumentError, "around block must accept a run argument"
        end

        derive_with_hooks(
          Hooks.new(
            before: @hooks.before,
            after: @hooks.after,
            around: (@hooks.around + [block]).freeze
          ),
          caller_locations(1, 1)&.first
        )
      end

      # Whether this property has any per-iteration lifecycle hooks attached.
      #
      # @return [Boolean]
      def hooks?
        !@hooks.before.empty? || !@hooks.after.empty? || !@hooks.around.empty?
      end

      # Validate the structural shape of a pinned `examples:` entry against this property.
      #
      # @private
      def validate_example!(example, index:)
        if @keyword_args
          validate_keyword_example!(example, index)
        elsif @splat_args
          validate_positional_example!(example, index)
        end
      end

      # Generate a next value to test.
      #
      # @param rng [Random] Random number generator.
      # @return [Object]
      def generate(rng = Random.new)
        @arb.generate(rng)
      end

      # @private Generate with provenance only when a composite needs it.
      def generate_for_check(rng)
        if Arbitrary::Sample.contextual?(@arb)
          Arbitrary::Sample.capture(@arb, rng)
        else
          generate(rng)
        end
      end

      # Shrink the `val` to a smaller one.
      # This is used to find the smallest failing case after a failure.
      #
      # @param val [Object]
      # @return [Enumerator<Object>]
      def shrink(val)
        @arb.shrink(val)
      end

      # Run the predicate with the generated `val`.
      #
      # @param val [Object]
      # @return [void]
      def run(val)
        return invoke_predicate(val) unless hooks?

        inner = -> { run_before_and_after(val) }
        chain = @hooks.around.reverse_each.reduce(inner) do |next_step, around_hook|
          -> { run_around_hook(around_hook, next_step) }
        end
        chain.call
      end

      # Run the predicate with the generated `val` in a Ractor.
      # This is used only for parallel testing with Ractors.
      #
      # @param val [Object]
      # @return [Ractor]
      def run_in_ractor(val)
        if hooks?
          raise hook_config_error(
            "Lifecycle hooks (before/after/around) do not support worker: :ractor. Use worker: :none instead."
          )
        end

        if @splat_args
          Ractor.new(*val, &@predicate)
        else
          Ractor.new(val, &@predicate)
        end
      end

      private

      def validate_keyword_example!(example, index)
        unless example.is_a?(Hash)
          raise Pbt::InvalidConfiguration,
            "example at index #{index} must be a Hash for keyword property, got #{example.class}"
        end

        validate_keyword_keys!(example, index) if @keyword_keys
      end

      def validate_keyword_keys!(example, index)
        missing = @keyword_keys - example.keys
        extra = example.keys - @keyword_keys
        return if missing.empty? && extra.empty?

        parts = []
        parts << "missing keys: #{missing.inspect}" unless missing.empty?
        parts << "unexpected keys: #{extra.inspect}" unless extra.empty?
        raise Pbt::InvalidConfiguration,
          "example at index #{index} has mismatched keyword keys (#{parts.join(", ")})"
      end

      def validate_positional_example!(example, index)
        unless example.is_a?(Array)
          raise Pbt::InvalidConfiguration,
            "example at index #{index} must be an Array for multi-arbitrary property, got #{example.class}"
        end

        if @positional_arity && example.size != @positional_arity
          raise Pbt::InvalidConfiguration,
            "example at index #{index} must have #{@positional_arity} element(s), got #{example.size}"
        end
      end

      def derive_with_hooks(new_hooks, location)
        derived = self.class.new(
          @arb,
          keyword_args: @keyword_args,
          splat_args: @splat_args,
          positional_arity: @positional_arity,
          keyword_keys: @keyword_keys,
          hooks: new_hooks,
          source_property: self,
          &@predicate
        )
        Check.replace_constructed_property(self, derived, location)
        derived
      end

      def invoke_predicate(val)
        if @keyword_args
          @predicate.call(**val)
        elsif @splat_args
          @predicate.call(*val)
        else
          @predicate.call(val)
        end
      end

      def hook_config_error(message)
        err = Pbt::InvalidConfiguration.new(message)
        err.instance_variable_set(:@__pbt_internal_config_error, true)
        err
      end

      def non_shrinkable_error?(error)
        return false if error.nil?
        return true if FATAL_EXCEPTIONS.any? { |klass| error.is_a?(klass) }
        return true if error.is_a?(Pbt::InvalidConfiguration) && error.instance_variable_get(:@__pbt_internal_config_error)

        defined?(Pbt::Stateful::ModelError) && error.is_a?(Pbt::Stateful::ModelError)
      end

      def run_after_hooks(index, errors)
        return if index < 0

        begin
          @hooks.after[index].call
        rescue Exception => e # standard:disable Lint/RescueException
          if non_shrinkable_error?(e)
            errors[:non_shrinkable] ||= e
          else
            errors[:cleanup] ||= e
          end
        ensure
          run_after_hooks(index - 1, errors)
        end
      end

      def run_before_and_after(val)
        body_error = nil
        non_local_exit = true
        errors = {non_shrinkable: nil, cleanup: nil}

        begin
          @hooks.before.each(&:call)
          invoke_predicate(val)
          non_local_exit = false
        rescue Exception => e # standard:disable Lint/RescueException
          non_local_exit = false
          body_error = e
        ensure
          run_after_hooks(@hooks.after.size - 1, errors)
          raise_non_local_after_errors!(errors) if non_local_exit
        end

        raise_before_and_after_errors!(body_error, errors)
      end

      def raise_non_local_after_errors!(errors)
        raise errors[:non_shrinkable] if errors[:non_shrinkable]
        raise build_cleanup_error(nil, errors[:cleanup]) if errors[:cleanup]
      end

      def raise_before_and_after_errors!(body_error, errors)
        raise body_error if non_shrinkable_error?(body_error)
        raise errors[:non_shrinkable] if errors[:non_shrinkable]

        if errors[:cleanup]
          raise build_cleanup_error(body_error, errors[:cleanup])
        elsif body_error
          raise body_error
        end
      end

      def run_around_hook(around_hook, next_step)
        state = {call_count: 0, completed: false, body_error: nil, active: true, owner_fiber: Fiber.current}
        run = build_around_runner(next_step, state)

        begin
          around_hook.call(run)
        rescue Exception => e # standard:disable Lint/RescueException
          handle_around_exception!(e, state)
        ensure
          state[:active] = false
        end

        validate_around_completion!(state)
      end

      def build_around_runner(next_step, state)
        lambda do
          raise hook_config_error("around hook cannot call run after returning") unless state[:active]
          unless Fiber.current.equal?(state[:owner_fiber])
            raise hook_config_error("around hook must call run synchronously on the same Fiber")
          end

          state[:call_count] += 1
          if state[:call_count] > 1
            raise hook_config_error("around hook must call run exactly once (called #{state[:call_count]} times)")
          end

          begin
            next_step.call
            state[:completed] = true
          rescue Exception => e # standard:disable Lint/RescueException
            state[:body_error] = e
            raise
          end
        end
      end

      def handle_around_exception!(error, state)
        body_error = state[:body_error]
        raise body_error if non_shrinkable_error?(body_error)
        raise error if non_shrinkable_error?(error)
        raise error if body_error && error.equal?(body_error)
        # Error raised in around setup before calling run; treat as a normal case failure.
        raise error if state[:call_count].zero?

        raise build_cleanup_error(body_error, error)
      end

      def validate_around_completion!(state)
        if state[:call_count] != 1
          raise hook_config_error("around hook must call run exactly once (called #{state[:call_count]} times)")
        end

        raise state[:body_error] if state[:body_error]
        raise hook_config_error("around hook must let run complete before returning") unless state[:completed]
      end

      def build_cleanup_error(body_error, cleanup_error)
        if body_error.is_a?(Pbt::CleanupError)
          primary = body_error.primary_error
          first_cleanup = body_error.cleanup_error || cleanup_error
        else
          primary = (body_error && !body_error.is_a?(PreconditionNotMet)) ? body_error : nil
          first_cleanup = cleanup_error
        end
        err = Pbt::CleanupError.new(primary_error: primary, cleanup_error: first_cleanup)
        source_bt = primary ? primary.backtrace : first_cleanup.backtrace
        err.set_backtrace(source_bt) if source_bt
        err
      end
    end
  end
end
