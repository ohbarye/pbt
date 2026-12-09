# frozen_string_literal: true

require "pbt/arbitrary/sample"

module Pbt
  module Arbitrary
    # Abstract class for generating random values on type `T`.
    #
    # @abstract
    class Arbitrary
      # Generate a value of type `T`, based on the provided random number generator.
      #
      # @abstract
      # @param rng [Random] Random number generator. Defaults to a new Random instance.
      # @return [Object] Random value of type `T`.
      def generate(rng = Random.new)
        raise NotImplementedError
      end

      # Shrink a value of type `T`.
      # Must never be called with possibly invalid values.
      #
      # @abstract
      # @param current [Object]
      # @return [Enumerator<Object>]
      def shrink(current)
        raise NotImplementedError
      end

      # Normalize an arbitrary's 3-valued `cover?` result to `true`, `false`, or `nil`.
      #
      # @private
      def self.cover_result(arbitrary, value)
        return nil unless arbitrary.respond_to?(:cover?)

        result = arbitrary.cover?(value)
        (result == true || result == false) ? result : nil
      end

      # Evaluate 3-valued union membership across an enumerable of arbitraries.
      #
      # @private
      def self.any_cover?(arbitraries, value)
        unknown = false
        arbitraries.each do |arb|
          covered = cover_result(arb, value)
          return true if covered == true

          unknown = true if covered.nil?
        end
        unknown ? nil : false
      end

      # Check whether `value` belongs to this arbitrary's domain.
      # Returns `true` if confirmed inside, `false` if confirmed outside,
      # or `nil` if membership cannot be determined reliably (e.g. custom arbitraries).
      #
      # @param _value [Object]
      # @return [Boolean, nil]
      def cover?(_value)
        nil
      end

      # Generate a value together with lazy shrinking provenance.
      # @return [Sample]
      def sample(rng = Random.new)
        Sample.from_value(self, generate(rng))
      end

      # Whether property execution must retain a per-value shrink tree.
      # @private
      def contextual?
        false
      end
    end
  end
end
