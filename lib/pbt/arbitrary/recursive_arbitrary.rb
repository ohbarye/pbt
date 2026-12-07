# frozen_string_literal: true

module Pbt
  module Arbitrary
    # Generates depth-bounded recursive data structures (JSON, ASTs, trees) with
    # single-step tree-to-leaf shrinking collapse.
    class RecursiveArbitrary < Arbitrary
      # Thin `Arbitrary` wrapper so custom `_Arbitrary` duck types support `#map`/`#flat_map`/`#filter`
      # when passed as `child` into `Pbt.recursive`'s block.
      class DelegatingArbitrary < Arbitrary
        def initialize(target)
          @target = target
        end

        def generate(rng = Random.new)
          @target.generate(rng)
        end

        def sample(rng = Random.new)
          Sample.capture(@target, rng)
        end

        def contextual?
          Sample.contextual?(@target)
        end

        def shrink(current)
          @target.shrink(current)
        end

        def cover?(value)
          Arbitrary.cover_result(@target, value)
        end
      end
      private_constant :DelegatingArbitrary

      # Internal branch arbitrary pairing a base (leaf) arbitrary with a recursive level.
      class BranchArbitrary < Arbitrary
        def initialize(base, composite)
          @base = base
          @composite = composite
        end

        def generate(rng = Random.new)
          if rng.rand(2).zero?
            @base.generate(rng)
          else
            # Match `sample`'s PRNG consumption (which draws a leaf_seed before sampling `@composite`)
            # so `generate(Random.new(seed))` and `sample(Random.new(seed)).value` always agree.
            rng.rand(1 << 64)
            @composite.generate(rng)
          end
        end

        def sample(rng = Random.new)
          if rng.rand(2).zero?
            Sample.capture(@base, rng)
          else
            leaf_seed = rng.rand(1 << 64)
            comp_sample = Sample.capture(@composite, rng)
            wrap_with_leaf_collapse(comp_sample, leaf_seed)
          end
        end

        def contextual?
          true
        end

        def shrink(current)
          base_cov = Arbitrary.cover_result(@base, current)
          if base_cov == true
            @base.shrink(current)
          elsif Arbitrary.cover_result(@composite, current) == true
            Enumerator.new do |y|
              if base_cov == false
                begin
                  leaf = @base.generate(Random.new(0))
                  y << leaf if Arbitrary.cover_result(@base, leaf) == true
                rescue EmptyDomainError, FilterExhaustedError
                  # Ignore leaf collapse candidate if base domain is transiently unavailable
                end
              end
              @composite.shrink(current).each { |cand| y << cand }
            end
          else
            [].each
          end
        end

        def cover?(value)
          base_cov = Arbitrary.cover_result(@base, value)
          return true if base_cov == true

          comp_cov = Arbitrary.cover_result(@composite, value)
          return true if comp_cov == true

          (base_cov == false && comp_cov == false) ? false : nil
        end

        private

        def wrap_with_leaf_collapse(comp_sample, leaf_seed)
          Sample.new(comp_sample.value) do
            Enumerator.new do |y|
              begin
                y << Sample.capture(@base, Random.new(leaf_seed))
              rescue EmptyDomainError, FilterExhaustedError
                # Ignore leaf collapse candidate if base domain is transiently unavailable
              end

              comp_sample.shrink.each do |child|
                y << wrap_with_leaf_collapse(child, leaf_seed)
              end
            end
          end
        end
      end
      private_constant :BranchArbitrary

      # @param base [Arbitrary] Leaf arbitrary used at depth 0 and as base cases.
      # @param max_depth [Integer] Maximum recursion depth (non-negative Integer). Default is `3`.
      # @yieldparam child [Arbitrary] Arbitrary for the next shallower depth level.
      # @yieldreturn [Arbitrary] Composite arbitrary built from `child`.
      def initialize(base, max_depth: 3, &extend_block)
        unless base.respond_to?(:generate) && base.respond_to?(:shrink)
          raise ArgumentError, "recursive base must respond to generate and shrink, got #{base.class}"
        end
        unless max_depth.is_a?(Integer) && max_depth >= 0
          raise ArgumentError, "max_depth must be a non-negative Integer, got #{max_depth.inspect}"
        end
        raise ArgumentError, "recursive requires a block" unless extend_block

        @root = build_levels(base, max_depth, extend_block)
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        @root.generate(rng)
      end

      # @see Arbitrary#sample
      def sample(rng = Random.new)
        Sample.capture(@root, rng)
      end

      # @private
      def contextual?
        true
      end

      # @see Arbitrary#shrink
      def shrink(current)
        @root.shrink(current)
      end

      # @see Arbitrary#cover?
      def cover?(value)
        Arbitrary.cover_result(@root, value)
      end

      private

      def build_levels(base, max_depth, extend_block)
        wrapped_base = base.is_a?(Arbitrary) ? base : DelegatingArbitrary.new(base)
        level = wrapped_base
        max_depth.times do
          composite = extend_block.call(level)
          unless composite.respond_to?(:generate) && composite.respond_to?(:shrink)
            raise ArgumentError, "recursive block must return an arbitrary responding to generate and shrink, got #{composite.class}"
          end
          level = BranchArbitrary.new(wrapped_base, composite)
        end
        level
      end
    end
  end
end
