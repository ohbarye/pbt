# frozen_string_literal: true

module Pbt
  module Arbitrary
    # Generates either `nil` or a value from the wrapped arbitrary, shrinking non-nil values toward `nil` first.
    class NilableArbitrary < Arbitrary
      # @param arb [Arbitrary] Wrapped arbitrary for non-nil values.
      # @param nil_weight [Integer] Positive integer weight for `nil`. Default is `1`.
      # @param value_weight [Integer] Positive integer weight for `arb`. Default is `4`.
      def initialize(arb, nil_weight: 1, value_weight: 4)
        unless arb.respond_to?(:generate) && arb.respond_to?(:shrink)
          raise ArgumentError, "nilable expects an arbitrary responding to generate and shrink, got #{arb.class}"
        end
        unless nil_weight.is_a?(Integer) && nil_weight.positive?
          raise ArgumentError, "nil_weight must be a positive Integer, got #{nil_weight.inspect}"
        end
        unless value_weight.is_a?(Integer) && value_weight.positive?
          raise ArgumentError, "value_weight must be a positive Integer, got #{value_weight.inspect}"
        end

        @arb = arb
        @nil_weight = nil_weight
        @total_weight = nil_weight + value_weight
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        (rng.rand(@total_weight) < @nil_weight) ? nil : @arb.generate(rng)
      end

      # @private
      def contextual?
        Sample.contextual?(@arb)
      end

      # @see Arbitrary#sample
      def sample(rng = Random.new)
        if rng.rand(@total_weight) < @nil_weight
          nil_sample
        else
          wrap_non_nil_sample(Sample.capture(@arb, rng))
        end
      end

      # @see Arbitrary#shrink
      def shrink(current)
        return [].each if current.nil?

        Enumerator.new do |y|
          y << nil
          @arb.shrink(current).each do |candidate|
            y << candidate unless candidate.nil?
          end
        end
      end

      # @see Arbitrary#cover?
      def cover?(value)
        return true if value.nil?

        Arbitrary.cover_result(@arb, value)
      end

      private

      def nil_sample
        Sample.new(nil) { [].each }
      end

      def wrap_non_nil_sample(inner_sample)
        return nil_sample if inner_sample.value.nil?

        Sample.new(inner_sample.value) do
          Enumerator.new do |y|
            y << nil_sample
            inner_sample.shrink.each do |child|
              next if child.value.nil?

              y << wrap_non_nil_sample(child)
            end
          end
        end
      end
    end
  end
end
