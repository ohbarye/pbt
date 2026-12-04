# frozen_string_literal: true

module Pbt
  module Check
    # Represents a property to be tested.
    # This class holds an arbitrary to generate values and a predicate to test them.
    class Property
      # @param arb [Arbitrary]
      # @param keyword_args [Boolean] Whether generated Hash values should be splatted as keyword arguments.
      # @param splat_args [Boolean] Whether generated tuple values should be splatted as positional arguments.
      # @param positional_arity [Integer, nil] Number of positional arbitraries when `splat_args` is true.
      # @param keyword_keys [Array<Symbol>, nil] Expected keyword keys when `keyword_args` is true.
      # @param predicate [Proc] Predicate proc to test the generated values. Library users write this.
      def initialize(
        arb,
        keyword_args: false,
        splat_args: false,
        positional_arity: nil,
        keyword_keys: nil,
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
        @predicate = predicate
      end

      # Validate the structural shape of a pinned `examples:` entry against this property.
      #
      # @private
      def validate_example!(example, index:)
        if @keyword_args
          unless example.is_a?(Hash)
            raise Pbt::InvalidConfiguration,
              "example at index #{index} must be a Hash for keyword property, got #{example.class}"
          end

          if @keyword_keys
            missing = @keyword_keys - example.keys
            extra = example.keys - @keyword_keys
            unless missing.empty? && extra.empty?
              parts = []
              parts << "missing keys: #{missing.inspect}" unless missing.empty?
              parts << "unexpected keys: #{extra.inspect}" unless extra.empty?
              raise Pbt::InvalidConfiguration,
                "example at index #{index} has mismatched keyword keys (#{parts.join(", ")})"
            end
          end
        elsif @splat_args
          unless example.is_a?(Array)
            raise Pbt::InvalidConfiguration,
              "example at index #{index} must be an Array for multi-arbitrary property, got #{example.class}"
          end

          if @positional_arity && example.size != @positional_arity
            raise Pbt::InvalidConfiguration,
              "example at index #{index} must have #{@positional_arity} element(s), got #{example.size}"
          end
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
        if @keyword_args
          @predicate.call(**val)
        elsif @splat_args
          @predicate.call(*val)
        else
          @predicate.call(val)
        end
      end

      # Run the predicate with the generated `val` in a Ractor.
      # This is used only for parallel testing with Ractors.
      #
      # @param val [Object]
      # @return [Ractor]
      def run_in_ractor(val)
        if @splat_args
          Ractor.new(*val, &@predicate)
        else
          Ractor.new(val, &@predicate)
        end
      end
    end
  end
end
