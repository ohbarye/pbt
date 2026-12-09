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
      STRUCT_MEMBERS_METHOD = ::Struct.instance_method(:members)
      STRUCT_VALUES_METHOD = ::Struct.instance_method(:values)
      STRUCT_AREF_METHOD = ::Struct.instance_method(:[])
      STRUCT_ASET_METHOD = ::Struct.instance_method(:[]=)
      DATA_TO_H_METHOD = ::Data.instance_method(:to_h)
      DATA_WITH_METHOD = ::Data.instance_method(:with)
      private_constant :STRUCT_MEMBERS_METHOD, :STRUCT_VALUES_METHOD, :STRUCT_AREF_METHOD, :STRUCT_ASET_METHOD,
        :DATA_TO_H_METHOD, :DATA_WITH_METHOD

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

        cache = {}.compare_by_identity
        pending_data = {}.compare_by_identity
        rewind_copy(obj, cache, pending_data)
      end

      def self.contains_seeded_random?(obj, visited = nil)
        case obj
        when SeededRandom
          true
        when Array
          return false if obj.empty?

          visited ||= {}.compare_by_identity
          return false if visited.key?(obj)

          visited[obj] = true
          obj.any? { |el| contains_seeded_random?(el, visited) }
        when Hash
          return false if obj.empty?

          visited ||= {}.compare_by_identity
          return false if visited.key?(obj)

          visited[obj] = true
          obj.any? { |k, v| contains_seeded_random?(k, visited) || contains_seeded_random?(v, visited) }
        when Set
          return false if obj.empty?

          visited ||= {}.compare_by_identity
          return false if visited.key?(obj)

          visited[obj] = true
          obj.any? { |el| contains_seeded_random?(el, visited) }
        when Struct
          visited ||= {}.compare_by_identity
          return false if visited.key?(obj)

          visited[obj] = true
          STRUCT_VALUES_METHOD.bind_call(obj).any? { |v| contains_seeded_random?(v, visited) }
        when Data
          visited ||= {}.compare_by_identity
          return false if visited.key?(obj)

          visited[obj] = true
          DATA_TO_H_METHOD.bind_call(obj).each_value.any? { |v| contains_seeded_random?(v, visited) }
        else
          false
        end
      end
      private_class_method :contains_seeded_random?

      def self.rewind_copy(obj, cache, pending_data)
        return cache[obj] if cache.key?(obj)

        case obj
        when SeededRandom
          cache[obj] = SeededRandom.new(obj.seed)
        when Array
          return obj unless contains_seeded_random?(obj)

          copy = obj.dup
          copy.clear
          cache[obj] = copy
          obj.each_with_index do |el, idx|
            rewound = rewind_copy(el, cache, pending_data)
            copy << rewound
            if pending_data.key?(rewound)
              pending_data[rewound] << ->(resolved) { copy[idx] = resolved }
            end
          end
          copy.freeze if obj.frozen? && pending_data.empty?
          copy
        when Hash
          return obj unless contains_seeded_random?(obj)

          copy = obj.dup
          copy.clear
          cache[obj] = copy
          obj.each do |k, v|
            rk = rewind_copy(k, cache, pending_data)
            rv = rewind_copy(v, cache, pending_data)
            copy[rk] = rv
            if pending_data.key?(rk) || pending_data.key?(rv)
              pending_data[rk]&.push(->(resolved) {
                val = copy.delete(rk)
                copy[resolved] = val
              })
              pending_data[rv]&.push(->(resolved) { copy[rk] = resolved })
            end
          end
          copy.freeze if obj.frozen? && pending_data.empty?
          copy
        when Set
          return obj unless contains_seeded_random?(obj)

          copy = obj.dup
          copy.clear
          cache[obj] = copy
          obj.each do |el|
            rewound = rewind_copy(el, cache, pending_data)
            copy << rewound
            if pending_data.key?(rewound)
              pending_data[rewound] << ->(resolved) {
                copy.delete(rewound)
                copy << resolved
              }
            end
          end
          copy.freeze if obj.frozen? && pending_data.empty?
          copy
        when Struct
          return obj unless contains_seeded_random?(obj)

          copy = obj.dup
          cache[obj] = copy
          STRUCT_MEMBERS_METHOD.bind_call(obj).each do |m|
            v = STRUCT_AREF_METHOD.bind_call(obj, m)
            rv = rewind_copy(v, cache, pending_data)
            STRUCT_ASET_METHOD.bind_call(copy, m, rv)
            if pending_data.key?(rv)
              pending_data[rv] << ->(resolved) { STRUCT_ASET_METHOD.bind_call(copy, m, resolved) }
            end
          end
          copy.freeze if obj.frozen? && pending_data.empty?
          copy
        when Data
          return obj unless contains_seeded_random?(obj)

          sentinel = Object.new
          cache[obj] = sentinel
          callbacks = []
          pending_data[sentinel] = callbacks
          h = DATA_TO_H_METHOD.bind_call(obj)
          new_h = {}
          h.each do |k, v|
            new_h[k] = rewind_copy(v, cache, pending_data)
          end
          resolved = new_h.empty? ? obj : DATA_WITH_METHOD.bind_call(obj, **new_h)
          cache[obj] = resolved
          pending_data.delete(sentinel)
          callbacks.each { |cb| cb.call(resolved) }
          resolved
        else
          obj
        end
      end
      private_class_method :rewind_copy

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
