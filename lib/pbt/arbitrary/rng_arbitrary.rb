# frozen_string_literal: true

module Pbt
  module Arbitrary
    # A `Random` subclass whose `#inspect` renders as copy-pasteable `Random.new(<seed>)`.
    class SeededRandom < ::Random
      def inspect
        "Random.new(#{seed})"
      end
    end

    # A `Sample` that returns a freshly rewound `SeededRandom` on every `#value` access so
    # sibling shrinks in composite arbitraries (tuples, arrays, hashes) never observe an
    # already-advanced PRNG state.
    class RngSample < Sample
      def initialize(seed)
        @seed = seed
        super(nil) { [].each }
      end

      def value
        SeededRandom.new(@seed)
      end
    end

    # Supplies a deterministic, per-case `Random` instance for bridging external generators
    # (such as FactoryBot or Faker) without sacrificing seed reproducibility.
    class RngArbitrary < Arbitrary
      # Return a copy of `obj` with any nested `SeededRandom` instances rewound to their original seed,
      # preserving object identity for shared references and leaving unrelated objects untouched.
      #
      # @api private
      def self.rewind(obj, cache = {}.compare_by_identity)
        return cache[obj] if cache.key?(obj)

        case obj
        when SeededRandom
          cache[obj] = SeededRandom.new(obj.seed)
        when Array
          cache[obj] = obj
          changed = false
          items = obj.map do |el|
            rewound = rewind(el, cache)
            changed = true unless rewound.equal?(el)
            rewound
          end
          cache[obj] = changed ? items : obj
        when Hash
          cache[obj] = obj
          changed = false
          result = {}
          obj.each do |k, v|
            rk = rewind(k, cache)
            rv = rewind(v, cache)
            changed = true if !rk.equal?(k) || !rv.equal?(v)
            result[rk] = rv
          end
          cache[obj] = changed ? result : obj
        when Struct
          cache[obj] = obj
          changed = false
          values = obj.members.map do |m|
            v = obj[m]
            rv = rewind(v, cache)
            changed = true unless rv.equal?(v)
            rv
          end
          if changed
            copy = obj.dup
            obj.members.each_with_index { |m, i| copy[m] = values[i] }
            cache[obj] = copy
          else
            cache[obj] = obj
          end
        when Data
          h = obj.to_h
          changed = false
          new_h = {}
          h.each do |k, v|
            rv = rewind(v, cache)
            changed = true unless rv.equal?(v)
            new_h[k] = rv
          end
          cache[obj] = (changed && !new_h.empty?) ? obj.with(**new_h) : obj
        else
          obj
        end
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        SeededRandom.new(rng.rand(1 << 64))
      end

      # @private
      def contextual?
        true
      end

      # @see Arbitrary#sample
      def sample(rng = Random.new)
        RngSample.new(rng.rand(1 << 64))
      end

      # Seeds have no monotonic relation to simpler outputs, so `rng` does not shrink.
      #
      # @see Arbitrary#shrink
      def shrink(_current)
        [].each
      end

      # @see Arbitrary#cover?
      def cover?(value)
        value.is_a?(::Random)
      end
    end
  end
end
