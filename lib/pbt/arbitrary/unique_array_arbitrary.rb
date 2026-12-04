# frozen_string_literal: true

module Pbt
  module Arbitrary
    # Generates arrays of unique elements (optionally keyed via `by:` or a block),
    # preserving uniqueness and minimum length across both generation and shrinking.
    class UniqueArrayArbitrary < Arbitrary
      DEFAULT_MAX_SIZE = 10
      DEFAULT_MAX_ATTEMPTS = 100
      private_constant :DEFAULT_MAX_SIZE, :DEFAULT_MAX_ATTEMPTS

      # @param value_arb [Arbitrary] Arbitrary to generate elements.
      # @param min [Integer] Minimum array length. Default is `0`.
      # @param max [Integer] Maximum array length. Default is `10`.
      # @param empty [Boolean] Whether empty arrays are allowed when `min` is `0`. Default is `true`.
      # @param by [Symbol, #call, nil] Optional key extractor for uniqueness (mutually exclusive with block).
      # @param max_attempts [Integer] Maximum retry attempts per element slot on duplicate draws. Default is `100`.
      def initialize(value_arb, min: 0, max: DEFAULT_MAX_SIZE, empty: true, by: nil, max_attempts: DEFAULT_MAX_ATTEMPTS, &block)
        unless value_arb.respond_to?(:generate) && value_arb.respond_to?(:shrink)
          raise ArgumentError, "unique_array expects an arbitrary responding to generate and shrink, got #{value_arb.class}"
        end
        raise ArgumentError, "min must be zero or positive number, got #{min.inspect}" unless min.is_a?(Integer) && min >= 0
        raise ArgumentError, "max must be a non-negative Integer, got #{max.inspect}" unless max.is_a?(Integer) && max >= 0
        raise ArgumentError, "max_attempts must be a positive Integer, got #{max_attempts.inspect}" unless max_attempts.is_a?(Integer) && max_attempts.positive?

        if by && block
          raise ArgumentError, "unique_array accepts either by: or a block, not both"
        end

        @key_fn = resolve_key_fn!(by, block)
        min = 1 if min.zero? && !empty
        @min_length = min
        @max_length = max
        @value_arb = value_arb
        @max_attempts = max_attempts
        @length_arb = IntegerArbitrary.new(@min_length, @max_length)
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        target_length = @length_arb.generate(rng)
        items = []
        seen_keys = {}

        while items.size < target_length
          added = false
          empty_domain_error = nil
          @max_attempts.times do
            val = begin
              @value_arb.generate(rng)
            rescue EmptyDomainError => e
              empty_domain_error = e
              break
            end
            key = extract_key(val)
            next if seen_keys.key?(key)

            seen_keys[key] = true
            items << val
            added = true
            break
          end

          if empty_domain_error
            raise empty_domain_error if items.size < @min_length

            break
          end
          break unless added
        end

        if items.size < @min_length
          raise FilterExhaustedError,
            "unique_array could not generate #{@min_length} unique element(s) " \
            "(found #{items.size} after #{@max_attempts} attempt(s) per slot)"
        end

        items
      end

      # @private
      def contextual?
        Sample.contextual?(@value_arb)
      end

      # @see Arbitrary#sample
      def sample(rng = Random.new)
        target_length = @length_arb.generate(rng)
        samples = []
        seen_keys = {}

        while samples.size < target_length
          added = false
          empty_domain_error = nil
          @max_attempts.times do
            s = begin
              Sample.capture(@value_arb, rng)
            rescue EmptyDomainError => e
              empty_domain_error = e
              break
            end
            key = extract_key(s.value)
            next if seen_keys.key?(key)

            seen_keys[key] = true
            samples << s
            added = true
            break
          end

          if empty_domain_error
            raise empty_domain_error if samples.size < @min_length

            break
          end
          break unless added
        end

        if samples.size < @min_length
          raise FilterExhaustedError,
            "unique_array could not generate #{@min_length} unique element(s) " \
            "(found #{samples.size} after #{@max_attempts} attempt(s) per slot)"
        end

        build_unique_sample(samples)
      end

      # @see Arbitrary#cover?
      def cover?(value)
        return false unless value.is_a?(Array)
        return false if value.size < @min_length || value.size > @max_length

        seen_keys = {}
        unknown = false
        value.each do |item|
          covered = Arbitrary.cover_result(@value_arb, item)
          return false if covered == false

          unknown = true if covered.nil?

          key = begin
            extract_key(item)
          rescue NoMethodError, TypeError
            return false
          end
          return false if seen_keys.key?(key)

          seen_keys[key] = true
        end
        unknown ? nil : true
      end

      # @see Arbitrary#shrink
      def shrink(current)
        return [].each unless current.is_a?(Array)

        Enumerator.new do |y|
          if current.size > @min_length
            emitted_n_minus_1 = false
            @length_arb.shrink(current.size).each do |length|
              emitted_n_minus_1 = true if length == current.size - 1
              if length == 0
                y << []
                next
              end
              current.each_cons(length) { |con| y << con }
            end

            if current.size >= 3
              indices = emitted_n_minus_1 ? (1...(current.size - 1)) : (0...current.size)
              indices.each do |i|
                y << [*current[...i], *current[i + 1..]]
              end
            end
          end

          current.each_with_index do |item, i|
            other_keys = {}
            current.each_with_index do |other, j|
              other_keys[extract_key(other)] = true unless j == i
            end

            @value_arb.shrink(item).each do |val|
              next if other_keys.key?(extract_key(val))

              y << [*current[...i], val, *current[i + 1..]]
            end
          end
        end
      end

      private

      def resolve_key_fn!(by, block)
        return block if block
        return nil if by.nil?
        return by.to_proc if by.is_a?(Symbol)
        return by if by.respond_to?(:call)

        raise ArgumentError, "by must be a Symbol, callable, or nil, got #{by.inspect}"
      end

      def extract_key(value)
        @key_fn ? @key_fn.call(value) : value
      end

      def build_unique_sample(samples)
        Sample.new(samples.map(&:value)) do
          Enumerator.new do |y|
            if samples.size > @min_length
              emitted_n_minus_1 = false
              @length_arb.shrink(samples.size).each do |length|
                emitted_n_minus_1 = true if length == samples.size - 1
                if length.zero?
                  y << build_unique_sample([])
                else
                  samples.each_cons(length) { |items| y << build_unique_sample(items) }
                end
              end

              if samples.size >= 3
                indices = emitted_n_minus_1 ? (1...(samples.size - 1)) : (0...samples.size)
                indices.each do |i|
                  y << build_unique_sample([*samples[...i], *samples[i + 1..]])
                end
              end
            end

            samples.each_with_index do |elem_sample, i|
              other_keys = {}
              samples.each_with_index do |other, j|
                other_keys[extract_key(other.value)] = true unless j == i
              end

              elem_sample.shrink.each do |child|
                next if other_keys.key?(extract_key(child.value))

                next_samples = samples.dup
                next_samples[i] = child
                y << build_unique_sample(next_samples)
              end
            end
          end
        end
      end
    end
  end
end
