# frozen_string_literal: true

require "spec_helper"
require "bigdecimal"

RSpec.describe "Expanded built-in arbitraries (#97)" do
  describe "Pbt.lazy" do
    it "defers construction until first use and delegates generate, sample, shrink, and cover?" do
      evaluated = 0
      arb = Pbt.lazy do
        evaluated += 1
        Pbt.integer(min: 0, max: 10)
      end

      expect(evaluated).to eq(0)
      val = arb.generate(Random.new(1))
      expect(evaluated).to eq(1)
      expect(val).to be_between(0, 10)
      expect(arb.cover?(5)).to be(true)
      expect(arb.cover?(100)).to be(false)
      expect(arb.shrink(5).to_a).to include(0)
      expect(evaluated).to eq(1)
    end

    it "guards against direct and mutual self-recursion and cyclic cover? values" do
      cyclic = nil
      cyclic = Pbt.lazy { cyclic }
      expect { cyclic.generate(Random.new(1)) }.to raise_error(ArgumentError, /cyclic lazy/)

      b = nil
      a = Pbt.lazy { b }
      b = Pbt.lazy { a }
      expect { a.generate(Random.new(1)) }.to raise_error(ArgumentError, /cyclic lazy/)

      node = nil
      node = Pbt.lazy do
        Pbt.frequency(
          [3, Pbt.integer(min: 0, max: 5)],
          [1, Pbt.array(node, min: 0, max: 2)]
        )
      end

      rng = Random.new(42)
      20.times do
        val = node.generate(rng)
        expect(val.is_a?(Integer) || val.is_a?(Array)).to be(true)
      end
      expect(node.cover?([1, [2]])).to be(true)

      # Self-referential array in multi-branch one_of must not overflow stack on cover?
      branch_node = nil
      branch_node = Pbt.lazy { Pbt.one_of(Pbt.array(branch_node), Pbt.array(branch_node)) }
      self_cycle = []
      self_cycle << self_cycle
      expect(branch_node.cover?(self_cycle)).to be_nil
    end
  end

  describe "Pbt.recursive" do
    it "generates bounded nested structures (JSON-like) and shrinks via single-step leaf collapse" do
      leaf = Pbt.one_of(Pbt.integer(min: 0, max: 10), Pbt.string(max: 3))
      json_arb = Pbt.recursive(leaf, max_depth: 3) do |child|
        Pbt.one_of(
          Pbt.array(child, min: 0, max: 3),
          Pbt.hash(Pbt.symbol(min: 1, max: 2), child, min: 0, max: 2)
        )
      end

      depth_of = lambda do |v|
        case v
        when Array
          v.empty? ? 1 : 1 + v.map { |x| depth_of.call(x) }.max
        when Hash
          v.empty? ? 1 : 1 + v.values.map { |x| depth_of.call(x) }.max
        else
          0
        end
      end

      rng = Random.new(123)
      depths = 50.times.map { depth_of.call(json_arb.generate(rng)) }
      expect(depths.max).to be <= 3
      expect(depths.max).to be >= 1
      expect(json_arb.cover?(5)).to be(true)
      expect(json_arb.cover?([1, {a: [2]}])).to be(true)

      # Single-step collapse from nested tree to a leaf when any value fails
      details = Pbt.check(num_runs: 30, seed: 42) do
        Pbt.property(json_arb) do |val|
          raise "fail on nested or int" if val.is_a?(Array) || val.is_a?(Integer)
        end
      end
      expect(details.failed).to be(true)
      expect(details.counterexample).to eq(0).or eq([])
    end

    it "generates only base values when max_depth is 0" do
      arb = Pbt.recursive(Pbt.integer(min: 1, max: 5), max_depth: 0) { |c| Pbt.array(c) }
      rng = Random.new(1)
      10.times { expect(arb.generate(rng)).to be_a(Integer) }
      expect(arb.cover?(3)).to be(true)
      expect(arb.cover?([3])).to be(false)
    end

    it "produces identical values from generate and sample for the same seed and supports bare shrink" do
      arb = Pbt.recursive(Pbt.integer(min: 0, max: 10), max_depth: 2) { |c| Pbt.array(c, min: 0, max: 2) }
      (1..30).each do |seed|
        expect(arb.generate(Random.new(seed))).to eq(arb.sample(Random.new(seed)).value)
      end
      expect(arb.shrink([10]).to_a).not_to be_empty
    end
  end

  describe "Pbt.nilable" do
    it "generates both nil and wrapped values and shrinks non-nil toward nil first" do
      arb = Pbt.nilable(Pbt.integer(min: 1, max: 100))
      rng = Random.new(42)
      values = 100.times.map { arb.generate(rng) }
      expect(values).to include(nil)
      expect(values.compact).not_to be_empty

      expect(arb.shrink(50).first).to be_nil
      expect(arb.cover?(nil)).to be(true)
      expect(arb.cover?(50)).to be(true)
      expect(arb.cover?(0)).to be(false)

      details = Pbt.check(num_runs: 20, seed: 1) do
        Pbt.property(arb) { |v| raise "always fails" if v.nil? || v > 0 }
      end
      expect(details.failed).to be(true)
      expect(details.counterexample).to be_nil
    end
  end

  describe "Pbt.data" do
    let(:point_data) { Data.define(:x, :y) }
    let(:pos_struct) { Struct.new(:x, :y) }
    let(:kw_struct) { Struct.new(:x, :y, keyword_init: true) } # standard:disable Style/RedundantStructKeywordInit

    it "generates, shrinks, and checks cover? for Data.define and positional/keyword Structs" do
      [point_data, pos_struct, kw_struct].each do |klass|
        arb = Pbt.data(klass, x: Pbt.integer(min: 0, max: 100), y: Pbt.string(max: 5))
        val = arb.generate(Random.new(42))
        expect(val).to be_an_instance_of(klass)
        expect(arb.cover?(val)).to be(true)
        expect(arb.cover?({x: 1, y: "a"})).to be(false)

        details = Pbt.check(num_runs: 30, seed: 42) do
          Pbt.property(arb) { |p| raise "fail" if p.x >= 10 }
        end
        expect(details.failed).to be(true)
        expect(details.counterexample.x).to eq(10)
        expect(details.counterexample.y).to eq("")
      end
    end

    it "validates class type, exact member keys, and reads stored fields directly when accessors are overridden" do
      expect { Pbt.data(String, x: Pbt.integer) }.to raise_error(ArgumentError, /Data or Struct/)
      expect { Pbt.data(point_data, x: Pbt.integer) }.to raise_error(ArgumentError, /missing field.*:y/)
      expect { Pbt.data(point_data, x: Pbt.integer, y: Pbt.integer, z: Pbt.integer) }.to raise_error(ArgumentError, /unknown field.*:z/)

      overridden_data = Data.define(:x) { def x = 99 }
      d_arb = Pbt.data(overridden_data, x: Pbt.constant(1))
      expect(d_arb.cover?(d_arb.generate(Random.new(1)))).to be(true)

      overridden_struct = Struct.new(:x) { def x = 99 }
      s_arb = Pbt.data(overridden_struct, x: Pbt.constant(1))
      expect(s_arb.cover?(s_arb.generate(Random.new(1)))).to be(true)
    end
  end

  describe "Pbt.big_decimal" do
    it "generates exact base-10 BigDecimal values, shrinks cleanly, and validates cover?" do
      arb = Pbt.big_decimal(min: "0.01", max: "100.00", scale: 2)
      rng = Random.new(42)
      values = 50.times.map { arb.generate(rng) }
      expect(values).to all(be_a(BigDecimal))
      expect(values).to all(satisfy { |v| v.between?(BigDecimal("0.01"), BigDecimal("100.00")) })
      expect(values).to all(satisfy { |v| arb.cover?(v) == true })

      expect(arb.cover?(BigDecimal("0.005"))).to be(false) # exceeds scale 2
      expect(arb.cover?(BigDecimal(0))).to be(false)
      expect(arb.cover?(1.5)).to be(false)

      details = Pbt.check(num_runs: 30, seed: 42) do
        Pbt.property(arb) { |d| raise "too big" if d >= BigDecimal("10.00") }
      end
      expect(details.failed).to be(true)
      expect(details.counterexample).to eq(BigDecimal("10.00"))
    end

    it "rejects Float bounds and raises EmptyDomainError when no value fits at scale" do
      expect { Pbt.big_decimal(min: 0.1) }.to raise_error(ArgumentError, /Float/)
      empty_arb = Pbt.big_decimal(min: "0.001", max: "0.009", scale: 2)
      expect { empty_arb.generate(Random.new(1)) }.to raise_error(Pbt::Arbitrary::EmptyDomainError)
    end

    it "supports allow_nan and allow_infinity (including when finite domain is empty)" do
      arb = Pbt.big_decimal(allow_nan: true, allow_infinity: true)
      expect(arb.cover?(BigDecimal::NAN)).to be(true)
      expect(arb.cover?(BigDecimal::INFINITY)).to be(true)
      expect(arb.cover?(-BigDecimal::INFINITY)).to be(true)
      expect(arb.shrink(BigDecimal::NAN).to_a).to eq([BigDecimal(0)])
      expect(arb.shrink(BigDecimal::INFINITY).to_a).to include(BigDecimal(0))

      nan_only = Pbt.big_decimal(min: "0.001", max: "0.009", scale: 2, allow_nan: true)
      expect(nan_only.generate(Random.new(1)).nan?).to be(true)
      expect(nan_only.cover?(BigDecimal::NAN)).to be(true)
      expect(nan_only.cover?(BigDecimal("0.01"))).to be(false)
      expect(nan_only.shrink(BigDecimal::NAN).to_a).to eq([])
    end
  end

  describe "Pbt.rational" do
    it "generates Rational values respecting bounds and max_denominator and shrinks without cycling" do
      arb = Pbt.rational(min: Rational(-10, 1), max: Rational(10, 1), max_denominator: 12)
      rng = Random.new(42)
      values = 50.times.map { arb.generate(rng) }
      expect(values).to all(be_a(Rational))
      expect(values).to all(satisfy { |r| r.between?(-10, 10) && r.denominator <= 12 })
      expect(values).to all(satisfy { |r| arb.cover?(r) == true })
      expect(arb.cover?(Rational(1, 13))).to be(false)

      details = Pbt.check(num_runs: 50, seed: 42) do
        Pbt.property(arb) { |r| raise "too large" if r > Rational(3, 2) }
      end
      expect(details.failed).to be(true)
      expect(details.counterexample).to be > Rational(3, 2)
      expect(details.counterexample).to be <= Rational(2, 1)
    end

    it "rejects Float bounds and handles narrow intervals with huge max_denominator in O(log) time" do
      expect { Pbt.rational(min: 0.5) }.to raise_error(ArgumentError, /Float/)
      empty = Pbt.rational(min: Rational(1, 5), max: Rational(1, 4), max_denominator: 3)
      expect { empty.generate(Random.new(1)) }.to raise_error(Pbt::Arbitrary::EmptyDomainError)

      # Huge max_denominator with narrow empty interval must initialize immediately
      huge_empty = Pbt.rational(min: Rational(1, 10**13), max: Rational(2, (10**13) + 1), max_denominator: 10**12)
      expect { huge_empty.generate(Random.new(1)) }.to raise_error(Pbt::Arbitrary::EmptyDomainError)

      # Singleton interval with large denominator initializes and generates immediately
      singleton = Pbt.rational(min: Rational(1, 1_000_000), max: Rational(1, 1_000_000), max_denominator: 1_000_000)
      expect(singleton.generate(Random.new(1))).to eq(Rational(1, 1_000_000))

      # Negative bounded range shrinks toward 0 (i.e. toward @max, not away toward @min)
      neg_details = Pbt.check(num_runs: 30, seed: 42) do
        Pbt.property(Pbt.rational(min: -10, max: -2, max_denominator: 10)) do |r|
          raise "too negative" if r <= -4
        end
      end
      expect(neg_details.failed).to be(true)
      expect(neg_details.counterexample).to eq(Rational(-4, 1))
    end
  end

  describe "Pbt.unique_array" do
    it "generates unique elements, degrades gracefully on small domains when >= min, and shrinks uniquely" do
      # Small domain: boolean has only 2 unique values, default min: 0, max: 10 should not fail!
      bool_uniq = Pbt.unique_array(Pbt.boolean)
      rng = Random.new(42)
      30.times do
        xs = bool_uniq.generate(rng)
        expect(xs.uniq.size).to eq(xs.size)
        expect(xs.size).to be <= 2
      end

      # Impossible min raises FilterExhaustedError
      impossible = Pbt.unique_array(Pbt.boolean, min: 3, max: 5, max_attempts: 10)
      expect { impossible.generate(Random.new(1)) }.to raise_error(Pbt::Arbitrary::FilterExhaustedError)

      # Keyed uniqueness via by: symbol or block
      keyed = Pbt.unique_array(Pbt.integer(min: 0, max: 50), min: 2, max: 5) { |n| n % 10 }
      details = Pbt.check(num_runs: 30, seed: 42) do
        Pbt.property(keyed) do |xs|
          raise "duplicate mod 10" unless xs.map { |x| x % 10 }.uniq.size == xs.size
          raise "sum too big" if xs.sum >= 20
        end
      end
      expect(details.failed).to be(true)
      expect(details.counterexample.map { |x| x % 10 }.uniq.size).to eq(details.counterexample.size)
      expect(keyed.cover?([1, 2])).to be(true)
      expect(keyed.cover?([1, 11])).to be(false)

      # cover? checks element membership before calling key extractor
      str_uniq = Pbt.unique_array(Pbt.string, by: :downcase)
      expect(str_uniq.cover?([42])).to be(false)

      # Empty element domain with min: 0 returns [] cleanly instead of raising
      empty_elem = Pbt.integer(min: 5, max: 1)
      expect(Pbt.unique_array(empty_elem, min: 0, max: 3).generate(Random.new(1))).to eq([])

      # Contextual element shrinking preserves uniqueness
      ctx_uniq = Pbt.unique_array(Pbt.one_of(Pbt.integer(min: 0, max: 20), Pbt.integer(min: 21, max: 40)), min: 2, max: 4)
      ctx_details = Pbt.check(num_runs: 20, seed: 42) do
        Pbt.property(ctx_uniq) do |xs|
          raise "duplicate" unless xs.uniq.size == xs.size
          raise "too big" if xs.sum >= 10
        end
      end
      expect(ctx_details.failed).to be(true)
      expect(ctx_details.counterexample.uniq.size).to eq(ctx_details.counterexample.size)
    end
  end

  describe "Pbt.subarray" do
    it "generates ordered subsequences preserving duplicates and shrinks cleanly" do
      source = [:a, :b, :a, :c, :d]
      arb = Pbt.subarray(source, min: 1, max: 4)
      rng = Random.new(42)
      30.times do
        sub = arb.generate(rng)
        expect(sub.size).to be_between(1, 4)
        expect(arb.cover?(sub)).to be(true)
      end

      expect(arb.cover?([:a, :a])).to be(true)
      expect(arb.cover?([:c, :b])).to be(false)
      expect(arb.cover?([:a, :a, :a])).to be(false)

      details = Pbt.check(num_runs: 30, seed: 42) do
        Pbt.property(arb) { |sub| raise "has d" if sub.include?(:d) }
      end
      expect(details.failed).to be(true)
      expect(details.counterexample).to eq([:d])
    end

    it "supports ordered: false and consistent Float::NAN / eql? semantics across both modes" do
      arb = Pbt.subarray([1, 2, 3], min: 2, max: 3, ordered: false)
      expect(arb.cover?([3, 1])).to be(true)
      expect(arb.cover?([1, 1])).to be(false)
      expect(arb.cover?([1.0, 2])).to be(false)
      expect(Pbt.subarray([1, 2, 3]).cover?([1.0, 2])).to be(false)
      rng = Random.new(42)
      samples = 30.times.map { arb.generate(rng) }
      expect(samples).to all(satisfy { |s| arb.cover?(s) })

      # Float::NAN is covered consistently in both ordered and unordered modes
      [true, false].each do |ordered|
        nan_arb = Pbt.subarray([Float::NAN, 1.0], min: 1, max: 2, ordered: ordered)
        expect(nan_arb.cover?([Float::NAN])).to be(true)
      end
    end
  end

  describe "Pbt.rng" do
    it "yields reproducible Random instances that rewind on every tuple shrink" do
      observed_first_draws = []
      details = Pbt.check(num_runs: 20, seed: 42) do
        Pbt.property(Pbt.integer(min: 0, max: 100), Pbt.rng) do |n, rng|
          raise unless rng.is_a?(Random)

          first = rng.rand(1_000_000)
          observed_first_draws << [n, rng.seed, first]
          raise "fail when n >= 10" if n >= 10
        end
      end

      expect(details.failed).to be(true)
      expect(details.counterexample[0]).to eq(10)
      expect(details.counterexample[1].inspect).to match(/\ARandom\.new\(\d+\)\z/)

      # Every shrink sharing the same rng seed must have drawn the exact same first random value
      failing_seed = details.counterexample[1].seed
      same_seed_draws = observed_first_draws.select { |_, s, _| s == failing_seed }.map(&:last).uniq
      expect(same_seed_draws.size).to eq(1)
    end

    it "rewinds Pbt.rng even when nested inside nilable / fixed_hash wrappers and reproduces cleanly via seed:" do
      observed = []
      details = Pbt.check(num_runs: 30, seed: 42) do
        Pbt.property(Pbt.integer(min: 0, max: 100), Pbt.fixed_hash(rng: Pbt.nilable(Pbt.rng))) do |n, h|
          r = h[:rng]
          draw = r&.rand(1_000_000)
          observed << [r.seed, draw] if r
          raise "fail" if n >= 10 && r
        end
      end
      expect(details.failed).to be(true)
      expect(details.counterexample[0]).to eq(10)

      seed_for_ce = details.counterexample[1][:rng].seed
      draws_for_ce_seed = observed.select { |s, _| s == seed_for_ce }.map(&:last).uniq
      expect(draws_for_ce_seed.size).to eq(1)

      replayed = Pbt.check(num_runs: 30, seed: 42) do
        Pbt.property(Pbt.integer(min: 0, max: 100), Pbt.fixed_hash(rng: Pbt.nilable(Pbt.rng))) do |n, h|
          r = h[:rng]
          raise "fail" if n >= 10 && r
        end
      end
      expect(replayed.failed).to be(true)
      expect(replayed.counterexample[0]).to eq(10)
      expect(replayed.counterexample[1][:rng].seed).to eq(seed_for_ce)
    end

    it "rewinds Pbt.rng in stateful replay while preserving advanced state of plain Random args" do
      plain_rng = Random.new(42)
      plain_rng.rand(1000) # advance once
      expected_next = plain_rng.dup.rand(1000)

      # Resolver detaching a plain Random preserves its advanced state
      detached_plain = Pbt::Stateful::Resolver.resolve([plain_rng, plain_rng], {}, detach: true)
      expect(detached_plain[0]).to equal(detached_plain[1])
      expect(detached_plain[0].rand(1000)).to eq(expected_next)

      # Resolver detaching a SeededRandom rewinds to its seed and preserves identity
      seeded = Pbt.rng.generate(Random.new(7))
      expected_seeded_first = Random.new(seeded.seed).rand(1000)
      seeded.rand(1000) # advance
      detached_seeded = Pbt::Stateful::Resolver.resolve([seeded, seeded], {}, detach: true)
      expect(detached_seeded[0]).to equal(detached_seeded[1])
      expect(detached_seeded[0].rand(1000)).to eq(expected_seeded_first)
    end
  end

  describe "encoding-aware string arbitraries" do
    it "Pbt.binary_string generates ASCII-8BIT strings and checks encoding strictly in cover?" do
      arb = Pbt.binary_string(min: 1, max: 8)
      rng = Random.new(42)
      20.times do
        s = arb.generate(rng)
        expect(s.encoding).to eq(Encoding::ASCII_8BIT)
        expect(s.bytesize).to be_between(1, 8)
        expect(arb.cover?(s)).to be(true)
      end

      expect(arb.cover?("abc".encode(Encoding::UTF_8))).to be(false)
      expect(arb.cover?("abc".b)).to be(true)
    end

    it "Pbt.utf8_string and Pbt.encoded_string generate valid strings in the requested encoding" do
      [Encoding::UTF_8, Encoding::Shift_JIS, Encoding::EUC_JP, Encoding::ISO_8859_1, Encoding::UTF_16LE].each do |enc|
        arb = (enc == Encoding::UTF_8) ? Pbt.utf8_string(min: 0, max: 6) : Pbt.encoded_string(enc, min: 0, max: 6)
        rng = Random.new(42)
        20.times do
          s = arb.generate(rng)
          expect(s.encoding).to eq(enc)
          expect(s.valid_encoding?).to be(true)
          expect(s.length).to be_between(0, 6)
          expect(arb.cover?(s)).to be(true)
        end

        other_enc = (enc == Encoding::UTF_8) ? Encoding::ASCII_8BIT : Encoding::UTF_8
        expect(arb.cover?("a".encode(other_enc))).to be(false)
      end

      expect { Pbt.encoded_string(Encoding::ISO_2022_JP) }.to raise_error(ArgumentError, /dummy encoding/)

      # Pool alignment: control byte not in ISO-8859-1 pool returns false for cover?
      latin1 = Pbt.encoded_string(Encoding::ISO_8859_1, min: 1, max: 3)
      expect(latin1.cover?("\x01".dup.force_encoding(Encoding::ISO_8859_1))).to be(false)

      # US-ASCII covers and shrinks all 128 valid US-ASCII codepoints (0..127)
      us_ascii = Pbt.encoded_string(Encoding::US_ASCII, min: 1, max: 3)
      ctrl = "\x01".encode(Encoding::US_ASCII)
      expect(us_ascii.cover?(ctrl)).to be(true)
      expect(us_ascii.shrink(ctrl).to_a).to include("\x00".encode(Encoding::US_ASCII))

      # Ractor construction safety for non-UTF-8 encodings
      ractor_result = Ractor.new do
        s = Pbt.encoded_string("Shift_JIS", min: 1, max: 3).generate(Random.new(1))
        [s.encoding.name, s.valid_encoding?]
      end
      val = ractor_result.respond_to?(:value) ? ractor_result.value : ractor_result.take
      expect(val).to eq(["Shift_JIS", true])
    end

    it "Pbt.invalid_utf8_string always generates invalid UTF-8 and shrinks monotonically without cycling" do
      arb = Pbt.invalid_utf8_string(min: 1, max: 8)
      rng = Random.new(42)
      30.times do
        s = arb.generate(rng)
        expect(s.encoding).to eq(Encoding::UTF_8)
        expect(s.valid_encoding?).to be(false)
        expect(s.bytesize).to be_between(1, 8)
        expect(arb.cover?(s)).to be(true)
      end

      expect(arb.cover?("valid")).to be(false)
      expect(arb.cover?("\x80".b)).to be(false)

      details = Pbt.check(num_runs: 10, seed: 42) do
        Pbt.property(arb) do |s|
          raise "invalid utf8" unless s.valid_encoding?
        end
      end
      expect(details.failed).to be(true)
      expect(details.counterexample.bytes).to eq([0x80])
      expect(details.counterexample.encoding).to eq(Encoding::UTF_8)
      expect(details.counterexample.valid_encoding?).to be(false)

      # Regression: min >= 2 inside contextual wrapper (one_of / tuple with rng) must terminate cleanly without cycling
      min2_details = Pbt.check(num_runs: 5, seed: 42) do
        Pbt.property(Pbt.one_of(Pbt.invalid_utf8_string(min: 2, max: 4))) do |_s|
          raise "always fails"
        end
      end
      expect(min2_details.failed).to be(true)
      expect(min2_details.counterexample.bytes).to eq([0x00, 0x80])
      expect(min2_details.num_shrinks).to be < 50

      # Shrinks to canonical minimum at lengths strictly above min
      above_min = Pbt.check(num_runs: 20, seed: 42) do
        Pbt.property(Pbt.invalid_utf8_string(min: 2, max: 30)) do |s|
          raise "too long" if s.bytesize > 3
        end
      end
      expect(above_min.failed).to be(true)
      expect(above_min.counterexample.bytes).to eq([0x00, 0x00, 0x00, 0x80])
    end
  end

  describe "review regression coverage" do
    it "handles Pbt.rng inside Set, bare constants, cyclic Array/Data, identity hashes, and Structs overriding #members" do
      # Struct overriding #members must never break runner rewind
      member_struct = Struct.new(:members).new(1)
      details = Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.integer.map { member_struct }) { |s| expect(s.members).to eq(1) }
      end
      expect(details.failed).to be(false)

      # Set containing SeededRandom rewinds on every shrink
      set_draws = []
      set_details = Pbt.check(num_runs: 10, seed: 12) do
        Pbt.property(Pbt.integer(min: 1, max: 100), Pbt.set(Pbt.rng, min: 1, max: 1)) do |n, s|
          r = s.first
          set_draws << [r.seed, r.rand(1_000_000)]
          raise "fail" if n >= 2
        end
      end
      expect(set_details.failed).to be(true)
      ce_seed = set_details.counterexample[1].first.seed
      expect(set_draws.select { |s, _| s == ce_seed }.map(&:last).uniq.size).to eq(1)

      # Bare non-Sample constant(SeededRandom) also rewinds across runs
      seeded = Pbt.rng.generate(Random.new(7))
      expected_draw = Random.new(seeded.seed).rand(1_000_000)
      bare_draws = []
      Pbt.assert(num_runs: 3, seed: 1) do
        Pbt.property(Pbt.constant(seeded)) { |r| bare_draws << r.rand(1_000_000) }
      end
      expect(bare_draws).to eq([expected_draw, expected_draw, expected_draw])

      # Cyclic Array and cyclic Data <-> Array preserve cycle identity and rewind SeededRandom
      sr = Pbt.rng.generate(Random.new(9))
      expected_sr = Random.new(sr.seed).rand(1_000_000)
      sr.rand(1_000_000)
      cyc = [sr]
      cyc << cyc
      rew_cyc = Pbt::Arbitrary::RngArbitrary.rewind(cyc)
      expect(rew_cyc[1].equal?(rew_cyc)).to be(true)
      expect(rew_cyc[0].rand(1_000_000)).to eq(expected_sr)

      cyc_data_cls = Data.define(:arr)
      a = []
      d = cyc_data_cls.new(arr: a)
      a << d << sr
      rew_d = Pbt::Arbitrary::RngArbitrary.rewind(d)
      expect(rew_d.arr[0].equal?(rew_d)).to be(true)
      expect(rew_d.arr[1].rand(1_000_000)).to eq(expected_sr)

      # Stateful Resolver deep_dup also preserves cyclic Data <-> Array
      dup_d = Pbt::Stateful::Resolver.deep_dup(d)
      expect(dup_d.arr[0].equal?(dup_d)).to be(true)
      expect(dup_d.arr[1].rand(1_000_000)).to eq(expected_sr)

      # compare_by_identity and default hashes keep metadata on rewind
      id_hash = Hash.new(99).compare_by_identity
      k1 = +"k"
      k2 = +"k"
      id_hash[k1] = sr
      id_hash[k2] = 2
      rew_hash = Pbt::Arbitrary::RngArbitrary.rewind(id_hash)
      expect(rew_hash.compare_by_identity?).to be(true)
      expect(rew_hash.size).to eq(2)
      expect(rew_hash[:missing]).to eq(99)

      # SeededRandom eql? / hash match Random#==
      r1 = Pbt::Arbitrary::SeededRandom.new(123)
      r2 = Pbt::Arbitrary::SeededRandom.new(123)
      expect(r1).to eql(r2)
      expect(r1.hash).to eq(r2.hash)
    end

    it "handles Data.define(:to_h), coercing initialize, and unconfigured Data/Struct subclasses in Pbt.data" do
      to_h_cls = Data.define(:to_h)
      to_h_arb = Pbt.data(to_h_cls, to_h: Pbt.constant(1))
      inst = to_h_arb.generate(Random.new(1))
      expect(to_h_arb.cover?(inst)).to be(true)
      expect(to_h_arb.shrink(inst).to_a).to eq([])

      coercing_data = Data.define(:id) { def initialize(id:) = super(id: id.to_s) }
      details = Pbt.check(num_runs: 30, seed: 1) do
        Pbt.property(Pbt.data(coercing_data, id: Pbt.integer(min: 0, max: 1_000))) do |x|
          raise "long id" if x.id.size > 2
        end
      end
      expect(details.failed).to be(true)
      expect(details.counterexample.id).to eq("100")

      neg_struct = Struct.new(:x) do
        def initialize(x)
          super(-x)
        end
      end
      neg_arb = Pbt.data(neg_struct, x: Pbt.integer(min: 1, max: 3))
      expect(neg_arb.cover?(neg_arb.generate(Random.new(1)))).not_to be(false)

      norm_struct = Struct.new(:x) do
        def initialize(x)
          super((x == 0) ? 1 : x)
        end
      end
      norm_arb = Pbt.data(norm_struct, x: Pbt.integer(min: 0, max: 3))
      expect(norm_arb.shrink(norm_struct.new(1)).to_a).not_to include(norm_struct.new(1))

      expect { Pbt.data(Class.new(Data)) }.to raise_error(ArgumentError)
      expect { Pbt.data(Class.new(Struct)) }.to raise_error(ArgumentError)
    end

    it "clamps Pbt.subarray max in dependent generators and guards bare shrink with cover?" do
      arb = Pbt.array(Pbt.integer, min: 1, max: 5).flat_map { |xs| Pbt.subarray(xs, min: 1, max: 3) }
      details = Pbt.check(num_runs: 30, seed: 42) do
        Pbt.property(arb) { |sub| raise "non-empty" unless sub.empty? }
      end
      expect(details.failed).to be(true)
      expect(details.counterexample.size).to eq(1)

      expect(Pbt.subarray([:a, :b], min: 1).shrink([:x, :y]).to_a).to eq([])
      expect(Pbt.big_decimal(allow_nan: false).shrink(BigDecimal::NAN).to_a).to eq([])
      expect(Pbt.rational(max_denominator: 5).shrink(Rational(1, 99)).to_a).to eq([])
    end

    it "preserves Pbt.recursive leaf collapse across multi-step shrinks, bare shrink, and custom _Arbitrary base" do
      rec = Pbt.recursive(Pbt.integer(min: 1, max: 5), max_depth: 2) { |c| Pbt.array(c, min: 2, max: 3) }
      details = Pbt.check(num_runs: 50, seed: 42) do
        Pbt.property(rec, Pbt.integer(min: 0, max: 10)) do |tree, k|
          raise "fail" if tree.is_a?(Array) || k == 0
        end
      end
      expect(details.failed).to be(true)
      expect(details.counterexample).to eq([1, 0])

      fixed_rec = Pbt.recursive(Pbt.constant(0), max_depth: 2) { |child| Pbt.tuple(child) }
      expect(fixed_rec.shrink([[0]]).to_a).to include(0)

      duck_base = Object.new
      def duck_base.generate(_rng = Random.new)
        1
      end

      def duck_base.shrink(_current)
        [].each
      end

      duck_rec = Pbt.recursive(duck_base, max_depth: 1) { |child| child.map { |v| [v, 0] } }
      val = duck_rec.generate(Random.new(1))
      expect(val == 1 || val == [1, 0]).to be(true)
    end

    it "returns false from Pbt.unique_array#cover? when by: raises KeyError on out-of-domain elements" do
      custom_arb = Object.new
      def custom_arb.generate(_rng = Random.new)
        {id: 1}
      end

      def custom_arb.shrink(_current)
        [].each
      end

      arb = Pbt.unique_array(custom_arb, min: 0, max: 2, by: ->(h) { h.fetch(:id) })
      expect(arb.cover?([{}])).to be(false)
    end
  end
end
