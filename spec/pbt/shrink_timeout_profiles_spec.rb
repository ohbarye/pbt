# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Shrink/timeout controls and CI profiles (#95)" do
  around do |example|
    snapshot = Pbt.configuration.to_h
    example.run
  ensure
    snapshot.each { |k, v| Pbt.configuration[k] = v }
  end

  describe "max_shrinks: and no_shrink:" do
    it "bounds total shrink candidate evaluations (even when all candidates pass)" do
      calls = 0
      details = Pbt.check(num_runs: 1, seed: 1, max_shrinks: 3) do
        Pbt.property(Pbt.constant(100).map(->(v) { v }, ->(v) { v })) do |_n|
          calls += 1
        end
      end
      expect(details.failed).to be(false)

      # Unshrinkable failure with many passing candidates
      unshrinkable_arb = Object.new
      def unshrinkable_arb.generate(_rng = Random.new)
        1_000
      end

      def unshrinkable_arb.shrink(_current)
        (1..500).each
      end

      shrink_calls = 0
      details = Pbt.check(num_runs: 1, seed: 1, max_shrinks: 4) do
        Pbt.property(unshrinkable_arb) do |n|
          shrink_calls += 1
          raise "only initial fails" if n == 1_000
        end
      end

      expect(details.failed).to be(true)
      expect(details.counterexample).to eq(1_000)
      expect(details.num_shrinks).to eq(0)
      expect(details.stop_reason).to eq(:max_shrinks)
      expect(shrink_calls).to eq(5) # 1 initial failure + 4 shrink attempts
    end

    it "skips shrinking completely when no_shrink: true or max_shrinks: 0" do
      [:no_shrink, :max_shrinks_zero].each do |mode|
        calls = 0
        opts = (mode == :no_shrink) ? {no_shrink: true} : {max_shrinks: 0}
        details = Pbt.check(num_runs: 10, seed: 42, **opts) do
          Pbt.property(Pbt.integer(min: 100, max: 1_000)) do |n|
            calls += 1
            raise "boom" if n >= 100
          end
        end

        expect(details.failed).to be(true)
        expect(details.num_shrinks).to eq(0)
        expect(calls).to eq(1)
        expect(details.stop_reason).to eq((mode == :no_shrink) ? :no_shrink : :max_shrinks)
      end
    end

    it "respects max_shrinks: under worker: :ractor" do
      details = Pbt.check(num_runs: 10, seed: 42, worker: :ractor, max_shrinks: 2) do
        Pbt.property(Pbt.integer(min: 0, max: 10_000)) do |n|
          raise "fail" if n >= 500
        end
      end

      expect(details.failed).to be(true)
      expect(details.num_shrinks).to be <= 2
      expect(details.stop_reason).to eq(:max_shrinks)
    end

    it "rejects invalid max_shrinks and no_shrink values" do
      [-1, 1.5, "5"].each do |bad|
        expect {
          Pbt.check(max_shrinks: bad) { Pbt.property(Pbt.constant(1)) {} }
        }.to raise_error(Pbt::InvalidConfiguration, /max_shrinks/)
      end

      expect {
        Pbt.check(no_shrink: "yes") { Pbt.property(Pbt.constant(1)) {} }
      }.to raise_error(Pbt::InvalidConfiguration, /no_shrink/)
    end
  end

  describe "timeout:" do
    it "fails with Pbt::TimeoutError when timeout expires before completing initial runs" do
      details = Pbt.check(num_runs: 100, seed: 1, timeout: 0.02) do
        Pbt.property(Pbt.integer) do |_n|
          sleep 0.015
        end
      end

      expect(details.failed).to be(true)
      expect(details.error_instance).to be_a(Pbt::TimeoutError)
      expect(details.stop_reason).to eq(:timeout)
      expect(details.num_runs).to be < 100

      expect {
        Pbt.assert(num_runs: 100, seed: 1, timeout: 0.02) do
          Pbt.property(Pbt.integer) { |_n| sleep 0.015 }
        end
      }.to raise_error(Pbt::TimeoutError, /timed out.*seed: 1/m)
    end

    it "halts shrinking cleanly and preserves the smallest counterexample found so far when timeout expires during shrinking" do
      details = Pbt.check(num_runs: 10, seed: 42, timeout: 0.025) do
        Pbt.property(Pbt.integer(min: 0, max: 100_000)) do |n|
          sleep 0.012
          raise "too big" if n >= 1_234
        end
      end

      expect(details.failed).to be(true)
      expect(details.error_instance).to be_a(RuntimeError)
      expect(details.error_message).to eq("too big")
      expect(details.stop_reason).to eq(:timeout)
      expect(details.counterexample).to be_a(Integer)
      expect(details.counterexample_path).not_to be_nil
    end

    it "succeeds cleanly when all runs finish within timeout" do
      details = Pbt.check(num_runs: 1, seed: 1, timeout: 0.005) do
        Pbt.property(Pbt.constant(1)) { |_n| sleep 0.01 }
      end

      expect(details.failed).to be(false)
      expect(details.num_runs).to eq(1)
    end

    it "rejects invalid timeout values" do
      [0, -1, Float::NAN, Float::INFINITY, "5", Complex(1, 1)].each do |bad|
        expect {
          Pbt.check(timeout: bad) { Pbt.property(Pbt.constant(1)) {} }
        }.to raise_error(Pbt::InvalidConfiguration, /timeout/)
      end
    end
  end

  describe "profiles and configure_from_env" do
    it "supports built-in :default, :ci, :quick profiles and custom registered profiles" do
      original_seed = Pbt.configuration.seed

      Pbt.load_profile(:ci)
      expect(Pbt.configuration.num_runs).to eq(1_000)
      expect(Pbt.configuration.seed).to eq(original_seed)

      Pbt.load_profile(:quick)
      expect(Pbt.configuration.num_runs).to eq(20)

      Pbt.register_profile(:nightly_test, num_runs: 500, timeout: 30, max_shrinks: 200, verbose: true)
      Pbt.load_profile("nightly_test")
      expect(Pbt.configuration.num_runs).to eq(500)
      expect(Pbt.configuration.timeout).to eq(30)
      expect(Pbt.configuration.max_shrinks).to eq(200)
      expect(Pbt.configuration.verbose).to be(true)

      # Switching back to :default resets custom fields cleanly without leaking prior profile overrides
      Pbt.load_profile(:default)
      expect(Pbt.configuration.num_runs).to eq(100)
      expect(Pbt.configuration.timeout).to be_nil
      expect(Pbt.configuration.max_shrinks).to be_nil
      expect(Pbt.configuration.verbose).to be(false)
      expect(Pbt.configuration.seed).to eq(original_seed)
    end

    it "validates profile names and options eagerly" do
      expect { Pbt.register_profile("", num_runs: 10) }.to raise_error(Pbt::InvalidConfiguration, /profile name/)
      expect { Pbt.register_profile(:bad, examples: [1]) }.to raise_error(Pbt::InvalidConfiguration, /unknown profile option/)
      expect { Pbt.register_profile(:bad, num_runs: 0) }.to raise_error(Pbt::InvalidConfiguration, /num_runs/)
      expect { Pbt.load_profile(:nonexistent_profile_xyz) }.to raise_error(Pbt::InvalidConfiguration, /unknown profile/)
    end

    it "applies PBT_* environment variables via configure_from_env and ignores empty strings" do
      Pbt.register_profile(:env_profile_test, num_runs: 250, max_shrinks: 50)

      Pbt.configure_from_env({
        "PBT_PROFILE" => "env_profile_test",
        "PBT_NUM_RUNS" => "75",
        "PBT_SEED" => "12345",
        "PBT_WORKER" => "none",
        "PBT_VERBOSE" => "true",
        "PBT_MAX_SKIPS" => "10",
        "PBT_MAX_SHRINKS" => "",
        "PBT_TIMEOUT" => "12.5",
        "PBT_NO_SHRINK" => "1"
      })

      expect(Pbt.configuration.num_runs).to eq(75)
      expect(Pbt.configuration.seed).to eq(12345)
      expect(Pbt.configuration.worker).to eq(:none)
      expect(Pbt.configuration.verbose).to be(true)
      expect(Pbt.configuration.max_skips).to eq(10)
      expect(Pbt.configuration.max_shrinks).to eq(50) # preserved from profile because "" is unset
      expect(Pbt.configuration.timeout).to eq(12.5)
      expect(Pbt.configuration.no_shrink).to be(true)
    end

    it "leaves stop_reason nil when shrinking naturally finishes within budget and stops reading on budget exhaustion" do
      arb = Object.new
      def arb.generate(_rng = Random.new)
        10
      end

      def arb.shrink(current)
        (current == 10) ? [1, 2, 3].each : [].each
      end

      details = Pbt.check(num_runs: 1, seed: 1, max_shrinks: 4) do
        Pbt.property(arb) { |n| raise "only 10" if n == 10 }
      end

      expect(details.failed).to be(true)
      expect(details.counterexample).to eq(10)
      expect(details.stop_reason).to be_nil

      # Does not peek/evaluate another shrink candidate after max_shrinks is exhausted
      exploding_shrink_arb = Object.new
      def exploding_shrink_arb.generate(_rng = Random.new)
        10
      end

      def exploding_shrink_arb.shrink(current)
        return [].each unless current == 10

        Enumerator.new do |y|
          y << 0
          raise "shrinker should not be pulled after budget exhaustion"
        end
      end

      [:none, :ractor].each do |worker|
        details = Pbt.check(num_runs: 1, seed: 1, max_shrinks: 1, worker: worker) do
          Pbt.property(exploding_shrink_arb) { |n| raise "only 10" if n == 10 }
        end

        expect(details.failed).to be(true)
        expect(details.counterexample).to eq(10)
        expect(details.counterexample_path).to eq("0")
        expect(details.stop_reason).to eq(:max_shrinks)
      end
    end

    it "leaves stop_reason nil when max_shrinks: 0 on a value with no shrink candidates" do
      details = Pbt.check(num_runs: 1, seed: 1, max_shrinks: 0) do
        Pbt.property(Pbt.constant(5)) { |_n| raise "boom" }
      end

      expect(details.failed).to be(true)
      expect(details.counterexample).to eq(5)
      expect(details.stop_reason).to be_nil
    end

    it "honors explicit max_shrinks above DEFAULT_MAX_SHRINK_STEPS" do
      arb = Object.new
      def arb.generate(_rng = Random.new)
        10_005
      end

      def arb.shrink(current)
        (current > 0) ? [current - 1].each : [].each
      end

      details = Pbt.check(num_runs: 1, seed: 1, max_shrinks: 20_000) do
        Pbt.property(arb) { |_n| raise "always fails" }
      end

      expect(details.failed).to be(true)
      expect(details.counterexample).to eq(0)
      expect(details.stop_reason).to be_nil
    end

    it "does not run another case or generate extra values after timeout expires" do
      # After case 1 exhausts timeout, case 2 must not even be generated
      gen_calls = 0
      slow_prop_arb = Object.new
      slow_prop_arb.define_singleton_method(:generate) do |_rng = Random.new|
        gen_calls += 1
        raise "extra generate" if gen_calls == 2
        1
      end
      slow_prop_arb.define_singleton_method(:shrink) { |_| [].each }

      details = Pbt.check(num_runs: 5, seed: 1, timeout: 0.01) do
        Pbt.property(slow_prop_arb) { |_n| sleep 0.02 }
      end
      expect(details.failed).to be(true)
      expect(details.error_instance).to be_a(Pbt::TimeoutError)
      expect(gen_calls).to eq(1)

      # If generating case 2 itself exceeds timeout, neither :none nor :ractor runs predicate on case 2
      [:none, :ractor].each do |worker|
        n_gen = 0
        slow_gen_arb = Object.new
        slow_gen_arb.define_singleton_method(:generate) do |_rng = Random.new|
          n_gen += 1
          sleep 0.04 if n_gen == 2
          n_gen
        end
        slow_gen_arb.define_singleton_method(:shrink) { |_| [].each }

        details = Pbt.check(num_runs: 2, seed: 1, timeout: 0.02, worker: worker) do
          Pbt.property(slow_gen_arb) { |v| raise "ran expired case" if v == 2 }
        end
        expect(details.failed).to be(true)
        expect(details.error_instance).to be_a(Pbt::TimeoutError)
      end
    end

    it "preserves recording predicate-raised Pbt::InvalidConfiguration as a property failure" do
      details = Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| raise Pbt::InvalidConfiguration, "user error" }
      end

      expect(details.failed).to be(true)
      expect(details.error_instance).to be_a(Pbt::InvalidConfiguration)
      expect(details.error_message).to eq("user error")
    end

    it "rejects non-boolean verbose and thread_report_on_exception in profiles and checks" do
      expect { Pbt.register_profile(:bad_verbose, verbose: "yes") }.to raise_error(Pbt::InvalidConfiguration, /verbose/)
      expect { Pbt.register_profile(:bad_tre, thread_report_on_exception: "no") }.to raise_error(Pbt::InvalidConfiguration, /thread_report_on_exception/)
    end

    it "accepts Rational timeout values" do
      details = Pbt.check(num_runs: 2, seed: 1, timeout: Rational(1, 2)) do
        Pbt.property(Pbt.constant(1)) { |_n| nil }
      end
      expect(details.failed).to be(false)
    end

    it "raises InvalidConfiguration naming the env var on malformed values without partially mutating configuration" do
      Pbt.configuration.num_runs = 42
      expect {
        Pbt.configure_from_env({"PBT_NUM_RUNS" => "777", "PBT_TIMEOUT" => "bad"})
      }.to raise_error(Pbt::InvalidConfiguration, /PBT_TIMEOUT/)
      expect(Pbt.configuration.num_runs).to eq(42)

      expect { Pbt.configure_from_env({"PBT_NUM_RUNS" => "abc"}) }.to raise_error(Pbt::InvalidConfiguration, /PBT_NUM_RUNS/)
      expect { Pbt.configure_from_env({"PBT_NUM_RUNS" => "0"}) }.to raise_error(Pbt::InvalidConfiguration, /PBT_NUM_RUNS/)
      expect { Pbt.configure_from_env({"PBT_SEED" => "nope"}) }.to raise_error(Pbt::InvalidConfiguration, /PBT_SEED/)
      expect { Pbt.configure_from_env({"PBT_WORKER" => "thread"}) }.to raise_error(Pbt::InvalidConfiguration, /PBT_WORKER/)
      expect { Pbt.configure_from_env({"PBT_VERBOSE" => "maybe"}) }.to raise_error(Pbt::InvalidConfiguration, /PBT_VERBOSE/)
      expect { Pbt.configure_from_env({"PBT_MAX_SHRINKS" => "-1"}) }.to raise_error(Pbt::InvalidConfiguration, /PBT_MAX_SHRINKS/)
      expect { Pbt.configure_from_env({"PBT_TIMEOUT" => "-5"}) }.to raise_error(Pbt::InvalidConfiguration, /PBT_TIMEOUT/)
      expect { Pbt.configure_from_env({"PBT_NO_SHRINK" => "invalid"}) }.to raise_error(Pbt::InvalidConfiguration, /PBT_NO_SHRINK/)
    end
  end
end
