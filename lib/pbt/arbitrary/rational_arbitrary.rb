# frozen_string_literal: true

module Pbt
  module Arbitrary
    # Generates exact `Rational` values within optional `Integer` / `Rational` bounds and a maximum denominator.
    class RationalArbitrary < Arbitrary
      DEFAULT_MIN = Rational(-1_000_000, 1)
      DEFAULT_MAX = Rational(1_000_000, 1)
      DEFAULT_SPAN = Rational(1_000_000, 1)
      EDGE_CASE_BIAS_DENOMINATOR = 5
      MAX_DEN_SEARCH_ATTEMPTS = 64
      private_constant :DEFAULT_MIN, :DEFAULT_MAX, :DEFAULT_SPAN, :EDGE_CASE_BIAS_DENOMINATOR, :MAX_DEN_SEARCH_ATTEMPTS

      # @param min [Integer, Rational, nil] Inclusive lower bound (Float rejected).
      # @param max [Integer, Rational, nil] Inclusive upper bound (Float rejected).
      # @param max_denominator [Integer] Positive maximum denominator. Default is `1_000`.
      def initialize(min: nil, max: nil, max_denominator: 1_000)
        unless max_denominator.is_a?(Integer) && max_denominator.positive?
          raise ArgumentError, "max_denominator must be a positive Integer, got #{max_denominator.inspect}"
        end

        @min = parse_bound!(:min, min)
        @max = parse_bound!(:max, max)
        @max_denominator = max_denominator
        @empty = empty_domain?
        @gen_min, @gen_max = compute_generation_bounds unless @empty
        @den_arb = @empty ? nil : IntegerArbitrary.new(1, @max_denominator)
        @edge_cases = @empty ? [].freeze : compute_edge_cases
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        if @empty
          raise EmptyDomainError,
            "no representable Rational with denominator <= #{@max_denominator} in range #{@min.inspect}..#{@max.inspect}"
        end

        if !@edge_cases.empty? && rng.rand(EDGE_CASE_BIAS_DENOMINATOR).zero?
          return @edge_cases[rng.rand(@edge_cases.size)]
        end

        MAX_DEN_SEARCH_ATTEMPTS.times do
          den = @den_arb.generate(rng)
          lo_n = (@gen_min * den).ceil
          hi_n = (@gen_max * den).floor
          next if lo_n > hi_n

          num = IntegerArbitrary.new(lo_n, hi_n).generate(rng)
          return Rational(num, den)
        end

        # Fallback for very narrow ranges where only specific denominators have a valid numerator
        simplest = simplest_rational_in(@gen_min, @gen_max)
        raise EmptyDomainError, "no representable Rational in range #{@min.inspect}..#{@max.inspect}" unless simplest

        valid_den = simplest.denominator
        lo_n = (@gen_min * valid_den).ceil
        hi_n = (@gen_max * valid_den).floor
        Rational(rng.rand(lo_n..hi_n), valid_den)
      end

      # @see Arbitrary#cover?
      def cover?(value)
        return false unless value.is_a?(Rational)
        return false if @empty
        return false if value.denominator > @max_denominator
        return false if @min && value < @min
        return false if @max && value > @max

        true
      end

      # @see Arbitrary#shrink
      def shrink(current)
        return [].each if @empty || !current.is_a?(Rational)

        target = compute_target(current)
        return [].each if current == target

        current_complexity = current.numerator.abs + current.denominator

        Enumerator.new do |y|
          seen = {current => true}

          emit = lambda do |cand, allow_equal_complexity: false|
            return unless cand.is_a?(Rational)
            return if cand.denominator > @max_denominator
            return if @min && cand < @min
            return if @max && cand > @max
            return if seen.key?(cand)

            cand_complexity = cand.numerator.abs + cand.denominator
            return if !allow_equal_complexity && cand != target && cand_complexity >= current_complexity

            seen[cand] = true
            y << cand
          end

          emit.call(target, allow_equal_complexity: true)

          truncated = Rational(current.truncate, 1)
          emit.call(truncated)

          # Shrink numerator while keeping denominator fixed
          den = current.denominator
          lo_n = @min ? (@min * den).ceil : [current.numerator, -current.numerator.abs].min
          hi_n = @max ? (@max * den).floor : [current.numerator, current.numerator.abs].max
          if lo_n <= hi_n
            target_n = (target * den).round.clamp(lo_n, hi_n)
            IntegerArbitrary.new(lo_n, hi_n).shrink(current.numerator, target: target_n).each do |n|
              emit.call(Rational(n, den))
            end
          end

          # Shrink denominator toward 1
          if den > 1
            IntegerArbitrary.new(1, den).shrink(den, target: 1).each do |d|
              approx = (current * d)
              [approx.truncate, approx.floor, approx.ceil].uniq.each do |n|
                emit.call(Rational(n, d))
              end
            end
          end
        end
      end

      private

      def parse_bound!(name, value)
        return nil if value.nil?

        if value.is_a?(Float)
          raise ArgumentError, "#{name} does not accept Float; pass Integer or Rational"
        end

        case value
        when Integer
          Rational(value, 1)
        when Rational
          value
        else
          raise ArgumentError, "#{name} must be Integer, Rational, or nil, got #{value.inspect}"
        end
      end

      def empty_domain?
        return false unless @min && @max
        return true if @min > @max
        return false if (@max - @min) >= Rational(1, @max_denominator)

        simplest_rational_in(@min, @max).nil?
      end

      # Find the simplest (smallest-denominator) rational in the closed interval `[lo, hi]` in O(log(max_denominator))
      # using `Rational#rationalize`, returning `nil` if even the simplest rational exceeds `@max_denominator`.
      def simplest_rational_in(lo, hi)
        return nil if lo > hi
        return (lo.denominator <= @max_denominator) ? lo : nil if lo == hi

        mid = (lo + hi) / 2
        eps = (hi - lo) / 2
        cand = mid.rationalize(eps)
        return cand if cand.between?(lo, hi) && cand.denominator <= @max_denominator

        nil
      end

      def compute_generation_bounds
        if @min && @max
          [@min, @max]
        elsif @min
          span = [DEFAULT_SPAN, @min.abs].max
          [@min, [@min + span, DEFAULT_MAX].max]
        elsif @max
          span = [DEFAULT_SPAN, @max.abs].max
          [[@max - span, DEFAULT_MIN].min, @max]
        else
          [DEFAULT_MIN, DEFAULT_MAX]
        end
      end

      def compute_edge_cases
        candidates = [Rational(0, 1), Rational(1, 1), Rational(-1, 1), Rational(1, 2), Rational(-1, 2)]
        candidates << @min if @min && @min.denominator <= @max_denominator
        candidates << @max if @max && @max.denominator <= @max_denominator
        candidates.uniq.select { |v| cover?(v) }.freeze
      end

      def compute_target(current)
        return Rational(0, 1) if cover?(Rational(0, 1))

        if @min && @min > 0 && cover?(@min)
          @min
        elsif @max && @max < 0 && cover?(@max)
          @max
        else
          lo = @min || @gen_min
          hi = @max || @gen_max
          simplest_rational_in(lo, hi) || current
        end
      end
    end
  end
end
