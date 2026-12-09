# frozen_string_literal: true

module Pbt
  module Arbitrary
    # A `Random` subclass whose `#inspect` renders as copy-pasteable `Random.new(<seed>)`
    # and whose `#eql?`/`#hash` match `Random#==` for shrink deduplication.
    class SeededRandom < ::Random
      def initialize(seed = Random.new_seed)
        RngArbitrary.mark_used!
        super
      end

      def inspect
        "Random.new(#{seed})"
      end

      def eql?(other)
        other.instance_of?(self.class) && self == other
      end

      def hash
        [self.class, Marshal.dump(self)].hash
      end
    end

    # A `Sample` that returns a freshly rewound `SeededRandom` on every `#value` access so
    # sibling shrinks in composite arbitraries (tuples, arrays, hashes) never observe an
    # already-advanced PRNG state.
    class RngSample < Sample
      def initialize(seed)
        RngArbitrary.mark_used!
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
      @used = false

      # @api private
      def self.mark_used!
        return if defined?(::Ractor) && ::Ractor.current != ::Ractor.main

        @used = true
      end

      # Return a copy of `obj` with any nested `SeededRandom` instances rewound to their original seed,
      # preserving container metadata, cycles, and object identity for shared references while leaving
      # values without `SeededRandom` untouched with zero allocations.
      #
      # @api private
      def self.rewind(obj)
        return obj unless @used
        return SeededRandom.new(obj.seed) if obj.is_a?(SeededRandom)
        return obj unless contains_seeded_random?(obj)

        ValueGraph.transform(
          obj,
          preserve_frozen: true,
          copy_frozen_containers: true,
          descend_data: true,
          skip_container: ->(container) { !contains_seeded_random?(container) }
        ) do |node, cache|
          if node.is_a?(SeededRandom)
            cache[node] = SeededRandom.new(node.seed)
          else
            ValueGraph::CONTINUE
          end
        end
      end

      def self.contains_seeded_random?(obj)
        ValueGraph.any?(obj) { |node| node.is_a?(SeededRandom) }
      end
      private_class_method :contains_seeded_random?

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
