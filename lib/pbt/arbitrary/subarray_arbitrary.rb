# frozen_string_literal: true

module Pbt
  module Arbitrary
    # Generates subarrays (order-preserving subsequences by default, or arbitrary permutations when `ordered: false`)
    # drawn from a fixed source array without reusing the same source index.
    class SubarrayArbitrary < Arbitrary
      # @param elements [Array] Source array of elements.
      # @param min [Integer] Minimum subarray length. Default is `0`.
      # @param max [Integer, nil] Maximum subarray length. Defaults to `elements.size`.
      # @param empty [Boolean] Whether empty subarrays are allowed when `min` is `0`. Default is `true`.
      # @param ordered [Boolean] Whether to preserve source element ordering. Default is `true`.
      def initialize(elements, min: 0, max: nil, empty: true, ordered: true)
        raise ArgumentError, "subarray expects an Array of elements, got #{elements.class}" unless elements.is_a?(Array)
        raise ArgumentError, "min must be a non-negative Integer, got #{min.inspect}" unless min.is_a?(Integer) && min >= 0

        @elements = elements.dup.freeze
        resolved_max = max.nil? ? @elements.size : max
        raise ArgumentError, "max must be a non-negative Integer, got #{resolved_max.inspect}" unless resolved_max.is_a?(Integer) && resolved_max >= 0
        if resolved_max > @elements.size
          raise ArgumentError, "max (#{resolved_max}) cannot exceed elements size (#{@elements.size})"
        end

        min = 1 if min.zero? && !empty
        @min_length = min
        @max_length = resolved_max
        @ordered = !!ordered
        @empty = @min_length > @max_length || @min_length > @elements.size
        @length_arb = @empty ? nil : IntegerArbitrary.new(@min_length, @max_length)
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        indices = generate_indices(rng)
        indices.map { |i| @elements[i] }
      end

      # @private
      def contextual?
        true
      end

      # @see Arbitrary#sample
      def sample(rng = Random.new)
        indices = generate_indices(rng)
        build_index_sample(indices)
      end

      # @see Arbitrary#cover?
      def cover?(value)
        return false unless value.is_a?(Array)
        return false if @empty
        return false if value.size < @min_length || value.size > @max_length

        if @ordered
          subsequence?(value)
        else
          multiset_subset?(value)
        end
      end

      # @see Arbitrary#shrink
      def shrink(current)
        return [].each if @empty || !current.is_a?(Array)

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
        end
      end

      private

      def generate_indices(rng)
        if @empty
          raise EmptyDomainError,
            "cannot select #{@min_length}..#{@max_length} element(s) from array of size #{@elements.size}"
        end

        k = @length_arb.generate(rng)
        return [] if k.zero?

        chosen = (0...@elements.size).to_a.sample(k, random: rng)
        chosen.sort! if @ordered
        chosen
      end

      def build_index_sample(indices)
        Sample.new(indices.map { |i| @elements[i] }) do
          Enumerator.new do |y|
            if indices.size > @min_length
              emitted_n_minus_1 = false
              @length_arb.shrink(indices.size).each do |length|
                emitted_n_minus_1 = true if length == indices.size - 1
                if length.zero?
                  y << build_index_sample([])
                else
                  indices.each_cons(length) { |slice| y << build_index_sample(slice) }
                end
              end

              if indices.size >= 3
                del_positions = emitted_n_minus_1 ? (1...(indices.size - 1)) : (0...indices.size)
                del_positions.each do |pos|
                  y << build_index_sample([*indices[...pos], *indices[pos + 1..]])
                end
              end
            end

            if !@ordered && indices.size >= 2
              sorted = indices.sort
              y << build_index_sample(sorted) if sorted != indices
            end

            # Shift indices toward lower positions (canonical prefix)
            occupied = indices.each_with_object({}) { |idx, h| h[idx] = true }
            indices.each_with_index do |idx, pos|
              min_allowed = (@ordered && pos > 0) ? (indices[pos - 1] + 1) : 0
              next if idx <= min_allowed

              candidate_idx = min_allowed
              while candidate_idx < idx
                unless occupied.key?(candidate_idx)
                  next_indices = indices.dup
                  next_indices[pos] = candidate_idx
                  y << build_index_sample(next_indices)
                  break
                end
                candidate_idx += 1
              end
            end
          end
        end
      end

      NAN_KEY = Object.new.freeze
      private_constant :NAN_KEY

      def same_element?(a, b)
        return true if a.equal?(b) || a.eql?(b)

        a.is_a?(Float) && b.is_a?(Float) && a.nan? && b.nan?
      end

      def canonical_tally_key(el)
        (el.is_a?(Float) && el.nan?) ? NAN_KEY : el
      end

      def subsequence?(candidate)
        pos = 0
        @elements.each do |el|
          break if pos == candidate.size

          pos += 1 if same_element?(el, candidate[pos])
        end
        pos == candidate.size
      end

      def multiset_subset?(candidate)
        available = Hash.new(0)
        @elements.each { |el| available[canonical_tally_key(el)] += 1 }
        candidate.each do |el|
          key = canonical_tally_key(el)
          remaining = available[key]
          return false if remaining <= 0

          available[key] = remaining - 1
        end
        true
      end
    end
  end
end
