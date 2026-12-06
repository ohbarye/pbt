# frozen_string_literal: true

module Pbt
  module Arbitrary
    # Generates exact base-10 `BigDecimal` values with lazy `require "bigdecimal"` so `pbt` keeps zero runtime dependencies.
    class BigDecimalArbitrary < Arbitrary
      DEFAULT_MIN = -1_000_000
      DEFAULT_MAX = 1_000_000
      DEFAULT_SPAN = 1_000_000
      SPECIAL_BIAS_DENOMINATOR = 20
      private_constant :DEFAULT_MIN, :DEFAULT_MAX, :DEFAULT_SPAN, :SPECIAL_BIAS_DENOMINATOR

      # @param min [Integer, String, Rational, BigDecimal, nil] Inclusive finite lower bound (Float rejected).
      # @param max [Integer, String, Rational, BigDecimal, nil] Inclusive finite upper bound (Float rejected).
      # @param scale [Integer] Number of decimal places (non-negative Integer). Default is `2`.
      # @param allow_nan [Boolean] Whether `BigDecimal::NAN` may be generated. Default is `false`.
      # @param allow_infinity [Boolean] Whether `+/-BigDecimal::INFINITY` may be generated when unbounded. Default is `false`.
      def initialize(min: nil, max: nil, scale: 2, allow_nan: false, allow_infinity: false)
        load_bigdecimal!
        unless scale.is_a?(Integer) && scale >= 0
          raise ArgumentError, "scale must be a non-negative Integer, got #{scale.inspect}"
        end

        @scale = scale
        @factor = 10**scale
        @min_rational = parse_bound!(:min, min)
        @max_rational = parse_bound!(:max, max)
        @min = @min_rational ? BigDecimal(@min_rational, 0) : nil
        @max = @max_rational ? BigDecimal(@max_rational, 0) : nil
        @allow_nan = !!allow_nan
        @allow_infinity = !!allow_infinity

        @min_scaled = @min_rational ? (@min_rational * @factor).ceil : nil
        @max_scaled = @max_rational ? (@max_rational * @factor).floor : nil
        @finite_empty = !@min_scaled.nil? && !@max_scaled.nil? && @min_scaled > @max_scaled
        @gen_min_scaled, @gen_max_scaled = compute_generation_scaled_bounds unless @finite_empty
        @unscaled_arb = @finite_empty ? nil : IntegerArbitrary.new(@gen_min_scaled, @gen_max_scaled)
        @special_values = compute_special_values
        @empty = @finite_empty && @special_values.empty?
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        if @empty
          raise EmptyDomainError, "no representable BigDecimal at scale #{@scale} in range #{@min.inspect}..#{@max.inspect}"
        end

        if @finite_empty || (!@special_values.empty? && rng.rand(SPECIAL_BIAS_DENOMINATOR).zero?)
          return @special_values[rng.rand(@special_values.size)]
        end

        unscaled_to_big_decimal(@unscaled_arb.generate(rng))
      end

      # @see Arbitrary#cover?
      def cover?(value)
        return false unless defined?(::BigDecimal) && value.is_a?(::BigDecimal)
        return false if @empty
        return @allow_nan if value.nan?

        if value.infinite?
          return false unless @allow_infinity

          return (value > 0) ? @max_rational.nil? : @min_rational.nil?
        end

        return false if @finite_empty

        val_r = value.to_r
        return false if @min_rational && val_r < @min_rational
        return false if @max_rational && val_r > @max_rational

        (val_r * @factor).denominator == 1
      end

      # @see Arbitrary#shrink
      def shrink(current)
        return [].each if @empty || @finite_empty || !defined?(::BigDecimal) || !current.is_a?(::BigDecimal)

        target_scaled = 0.clamp(@min_scaled || -Float::INFINITY, @max_scaled || Float::INFINITY)
        target_bd = unscaled_to_big_decimal(target_scaled)

        if current.nan?
          return Enumerator.new { |y| y << target_bd }
        end

        if current.infinite?
          return Enumerator.new do |y|
            y << target_bd
            edge_scaled = (current > 0) ? @gen_max_scaled : @gen_min_scaled
            edge_bd = unscaled_to_big_decimal(edge_scaled)
            y << edge_bd if edge_bd != target_bd
          end
        end

        val_r = current.to_r
        scaled_r = val_r * @factor
        return [].each unless scaled_r.denominator == 1

        current_scaled = scaled_r.numerator
        lo = @min_scaled || [current_scaled, @gen_min_scaled].min
        hi = @max_scaled || [current_scaled, @gen_max_scaled].max
        shrink_int_arb = IntegerArbitrary.new(lo, hi)

        Enumerator.new do |y|
          seen = {current_scaled => true}

          # Try target and truncated integer value first for cleaner decimal counterexamples.
          if !seen.key?(target_scaled)
            seen[target_scaled] = true
            y << target_bd
          end

          if @scale > 0
            truncated_scaled = current.truncate.to_i * @factor
            if truncated_scaled.between?(lo, hi) && !seen.key?(truncated_scaled)
              seen[truncated_scaled] = true
              y << unscaled_to_big_decimal(truncated_scaled)
            end
          end

          shrink_int_arb.shrink(current_scaled, target: target_scaled).each do |cand_scaled|
            next if seen.key?(cand_scaled)

            seen[cand_scaled] = true
            y << unscaled_to_big_decimal(cand_scaled)
          end
        end
      end

      private

      def load_bigdecimal!
        require "bigdecimal"
      rescue LoadError => e
        raise LoadError,
          "Pbt.big_decimal requires the 'bigdecimal' gem (a bundled gem since Ruby 3.4). " \
          "Add `gem \"bigdecimal\"` to your Gemfile. (#{e.message})"
      end

      def parse_bound!(name, value)
        return nil if value.nil?

        if value.is_a?(Float)
          raise ArgumentError, "#{name} does not accept Float to avoid binary rounding drift; pass Integer, String, Rational, or BigDecimal"
        end

        case value
        when Integer
          Rational(value, 1)
        when Rational
          value
        when ::BigDecimal
          unless value.finite?
            raise ArgumentError, "#{name} must be finite, got #{value.inspect}"
          end
          value.to_r
        when String
          bd = BigDecimal(value)
          unless bd.finite?
            raise ArgumentError, "#{name} must be finite, got #{value.inspect}"
          end
          bd.to_r
        else
          raise ArgumentError, "#{name} must be Integer, String, Rational, BigDecimal, or nil, got #{value.inspect}"
        end
      end

      def compute_generation_scaled_bounds
        if @min_scaled && @max_scaled
          [@min_scaled, @max_scaled]
        elsif @min_scaled
          span = [DEFAULT_SPAN * @factor, @min_scaled.abs].max
          [@min_scaled, [@min_scaled + span, DEFAULT_MAX * @factor].max]
        elsif @max_scaled
          span = [DEFAULT_SPAN * @factor, @max_scaled.abs].max
          [[@max_scaled - span, DEFAULT_MIN * @factor].min, @max_scaled]
        else
          [DEFAULT_MIN * @factor, DEFAULT_MAX * @factor]
        end
      end

      def compute_special_values
        values = []
        values << ::BigDecimal::NAN if @allow_nan
        if @allow_infinity
          values << ::BigDecimal::INFINITY if @max_rational.nil?
          values << -::BigDecimal::INFINITY if @min_rational.nil?
        end
        values.freeze
      end

      def unscaled_to_big_decimal(unscaled)
        return BigDecimal(unscaled.to_s) if @scale == 0

        negative = unscaled < 0
        digits = unscaled.abs.to_s.rjust(@scale + 1, "0")
        int_part = digits[0...-@scale]
        frac_part = digits[-@scale..]
        sign = negative ? "-" : ""
        BigDecimal("#{sign}#{int_part}.#{frac_part}")
      end
    end
  end
end
