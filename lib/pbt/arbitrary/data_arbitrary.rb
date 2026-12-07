# frozen_string_literal: true

module Pbt
  module Arbitrary
    # Generates instances of Ruby `Data.define` or `Struct` classes from per-field arbitraries.
    class DataArbitrary < Arbitrary
      DATA_TO_H_METHOD = ::Data.instance_method(:to_h)
      STRUCT_AREF_METHOD = ::Struct.instance_method(:[])
      private_constant :DATA_TO_H_METHOD, :STRUCT_AREF_METHOD

      # @param klass [Class] Subclass of `Data` or `Struct`.
      # @param field_arbs [Hash<Symbol, Arbitrary>] Arbitraries matching `klass.members` exactly.
      def initialize(klass, **field_arbs)
        valid_class = klass.is_a?(Class) && (klass < ::Data || klass < ::Struct) && klass.respond_to?(:members)
        unless valid_class
          raise ArgumentError, "data expects a Data or Struct subclass, got #{klass.inspect}"
        end

        @klass = klass
        @members = klass.members.freeze
        validate_fields!(field_arbs)

        @tuple_arb = TupleArbitrary.new(*@members.map { |m| field_arbs.fetch(m) })
        @use_keywords = (klass < ::Data) || (klass.respond_to?(:keyword_init?) && !!klass.keyword_init?)
        init_owner = @klass.instance_method(:initialize).owner
        @custom_initialize = !(init_owner == ::Data || init_owner == ::Struct)
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        instantiate(@tuple_arb.generate(rng))
      end

      # Always contextual so shrinking walks the field tuple's `Sample` tree rather than feeding
      # coerced/normalized instance fields back into field arbitraries.
      #
      # @private
      def contextual?
        true
      end

      # @see Arbitrary#sample
      def sample(rng = Random.new)
        @tuple_arb.sample(rng).map { |values| instantiate(values) }
      end

      # @see Arbitrary#shrink
      def shrink(current)
        return [].each unless current.instance_of?(@klass)

        values = extract_values(current)
        return [].each if @tuple_arb.cover?(values) == false

        Enumerator.new do |y|
          @tuple_arb.shrink(values).each do |cand_values|
            candidate = instantiate(cand_values)
            next if candidate == current

            y << candidate
          end
        end
      end

      # @see Arbitrary#cover?
      def cover?(value)
        return false unless value.instance_of?(@klass)

        covered = @tuple_arb.cover?(extract_values(value))
        (@custom_initialize && covered == false) ? nil : covered
      end

      private

      def validate_fields!(field_arbs)
        missing = @members - field_arbs.keys
        extra = field_arbs.keys - @members
        unless missing.empty? && extra.empty?
          parts = []
          parts << "missing field(s): #{missing.inspect}" unless missing.empty?
          parts << "unknown field(s): #{extra.inspect}" unless extra.empty?
          raise ArgumentError, "data field arbitraries for #{@klass} must match members #{@members.inspect} (#{parts.join(", ")})"
        end

        field_arbs.each do |name, arb|
          unless arb.respond_to?(:generate) && arb.respond_to?(:shrink)
            raise ArgumentError, "field arbitrary for #{name.inspect} must respond to generate and shrink, got #{arb.class}"
          end
        end
      end

      def instantiate(values)
        if @use_keywords
          @klass.new(**@members.zip(values).to_h)
        else
          @klass.new(*values)
        end
      end

      def extract_values(instance)
        if @klass < ::Data
          h = DATA_TO_H_METHOD.bind_call(instance)
          @members.map { |m| h[m] }
        else
          @members.map { |m| STRUCT_AREF_METHOD.bind_call(instance, m) }
        end
      end
    end
  end
end
