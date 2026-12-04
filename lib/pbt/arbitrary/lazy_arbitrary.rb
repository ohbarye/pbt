# frozen_string_literal: true

module Pbt
  module Arbitrary
    # Defers arbitrary construction until first use, enabling mutually recursive grammars.
    class LazyArbitrary < Arbitrary
      # @yieldreturn [Arbitrary] The target arbitrary.
      def initialize(&block)
        raise ArgumentError, "lazy requires a block" unless block

        @block = block
        @resolved = nil
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        resolve.generate(rng)
      end

      # @see Arbitrary#sample
      def sample(rng = Random.new)
        Sample.capture(resolve, rng)
      end

      # Always contextual to avoid recursing into cyclic arbitrary graphs during check setup.
      #
      # @private
      def contextual?
        true
      end

      # @see Arbitrary#shrink
      def shrink(current)
        resolve.shrink(current)
      end

      # Cycle-guarded 3-valued membership check.
      #
      # @see Arbitrary#cover?
      def cover?(value)
        visited = (Thread.current[:__pbt_lazy_cover_visited] ||= {})
        key = [object_id, value.object_id]
        return nil if visited.key?(key)

        visited[key] = true
        added = true
        Arbitrary.cover_result(resolve, value)
      ensure
        if added && visited
          visited.delete(key)
          Thread.current[:__pbt_lazy_cover_visited] = nil if visited.empty?
        end
      end

      private

      def resolve(visited = nil)
        return @resolved unless @resolved.nil?

        resolving = (Thread.current[:__pbt_lazy_resolving] ||= {})
        if resolving.key?(object_id)
          raise ArgumentError, "cyclic lazy arbitrary resolution detected"
        end

        resolving[object_id] = true
        added_resolving = true
        begin
          arb = @block.call
          unless arb.respond_to?(:generate) && arb.respond_to?(:shrink)
            raise ArgumentError, "lazy block must return an arbitrary responding to generate and shrink, got #{arb.class}"
          end

          seen = visited || {object_id => true}
          if seen.key?(arb.object_id)
            raise ArgumentError, "cyclic lazy arbitrary resolution detected"
          end

          if arb.is_a?(LazyArbitrary)
            seen[arb.object_id] = true
            arb = arb.send(:resolve, seen)
          end

          @resolved = arb
        ensure
          if added_resolving && resolving
            resolving.delete(object_id)
            Thread.current[:__pbt_lazy_resolving] = nil if resolving.empty?
          end
        end
      end
    end
  end
end
