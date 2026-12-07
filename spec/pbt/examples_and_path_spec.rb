# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Pinned examples and direct path replay (#94)" do
  describe "examples:" do
    it "runs pinned examples before random generation without altering the RNG stream or path indices" do
      seen = []
      details = Pbt.check(num_runs: 5, seed: 42, examples: [-999, 0]) do
        Pbt.property(Pbt.integer(min: 1, max: 100)) do |n|
          seen << n
        end
      end

      expect(details.failed).to be(false)
      expect(details.num_runs).to eq(7)
      expect(seen.first(2)).to eq([-999, 0])

      # Random draws must match an identical run without examples:
      baseline = []
      Pbt.check(num_runs: 5, seed: 42) do
        Pbt.property(Pbt.integer(min: 1, max: 100)) { |n| baseline << n }
      end
      expect(seen[2..]).to eq(baseline)
    end

    it "does not shift counterexample_path index when examples pass before a random failure" do
      base_details = Pbt.check(num_runs: 20, seed: 123) do
        Pbt.property(Pbt.integer(min: 0, max: 100)) do |n|
          raise "too big" if n > 50
        end
      end

      with_examples = Pbt.check(num_runs: 20, seed: 123, examples: [0, 1, 2]) do
        Pbt.property(Pbt.integer(min: 0, max: 100)) do |n|
          raise "too big" if n > 50
        end
      end

      expect(with_examples.failed).to be(true)
      expect(with_examples.counterexample).to eq(base_details.counterexample)
      expect(with_examples.counterexample_path).to eq(base_details.counterexample_path)
      expect(with_examples.num_runs).to eq(base_details.num_runs + 3)
    end

    it "fails fast without shrinking when a pinned example fails and omits path from report" do
      calls = 0
      details = Pbt.check(num_runs: 10, seed: 1, examples: [100, 200]) do
        Pbt.property(Pbt.integer(min: 0, max: 10)) do |n|
          calls += 1
          raise "boom" if n >= 50
        end
      end

      expect(details.failed).to be(true)
      expect(details.counterexample).to eq(100)
      expect(details.num_runs).to eq(1)
      expect(details.num_shrinks).to eq(0)
      expect(details.counterexample_path).to be_nil
      expect(calls).to eq(1)

      expect {
        Pbt.assert(num_runs: 10, seed: 1, examples: [100]) do
          Pbt.property(Pbt.integer(min: 0, max: 10)) { |n| raise "boom" if n >= 50 }
        end
      }.to raise_error(Pbt::PropertyFailure) do |err|
        expect(err.message).to include("counterexample: 100")
        expect(err.message).to include("Shrunk 0 time(s)")
        expect(err.message).not_to include("path:")
      end
    end

    it "supports single array arbitrary, multi-positional tuples, keyword arbitraries, and stateful Runs" do
      # Single array arbitrary
      arr_seen = []
      Pbt.assert(num_runs: 2, seed: 1, examples: [[], [1, 2]]) do
        Pbt.property(Pbt.array(Pbt.integer)) { |xs| arr_seen << xs }
      end
      expect(arr_seen.first(2)).to eq([[], [1, 2]])

      # Multi-positional arbitraries
      pair_seen = []
      Pbt.assert(num_runs: 2, seed: 1, examples: [[1, "a"], [2, "b"]]) do
        Pbt.property(Pbt.integer, Pbt.string) { |n, s| pair_seen << [n, s] }
      end
      expect(pair_seen.first(2)).to eq([[1, "a"], [2, "b"]])

      # Keyword arbitraries
      kw_seen = []
      Pbt.assert(num_runs: 2, seed: 1, examples: [{x: 1, y: "a"}]) do
        Pbt.property(x: Pbt.integer, y: Pbt.string) { |x:, y:| kw_seen << [x, y] }
      end
      expect(kw_seen.first).to eq([1, "a"])

      # Stateful Run example
      prop = Pbt.stateful(max_steps: 2) do |m|
        m.initial_state 0
        m.sut { |init| [init] }
        m.command(:add) do |c|
          c.arguments Pbt.integer(min: 1, max: 5)
          c.next_state { |s, n, _ref| s + n }
          c.run { |sut, n| sut[0] += n }
          c.verify { |ctx| raise "overflow" if ctx.after > 10 }
        end
      end
      pinned_run = Pbt::Stateful::Run.new(
        initial_state: 0,
        steps: [Pbt::Stateful::Step.new(id: 0, command: :add, args: 11)]
      )
      stateful_details = Pbt.check(num_runs: 2, seed: 1, examples: [pinned_run]) { prop }
      expect(stateful_details.failed).to be(true)
      expect(stateful_details.counterexample).to eq(pinned_run)
      expect(stateful_details.num_shrinks).to eq(0)
    end

    it "counts Pbt.assume skips in examples without consuming max_skips budget" do
      details = Pbt.check(num_runs: 3, seed: 1, max_skips: 0, examples: [0, 1]) do
        Pbt.property(Pbt.integer(min: 1, max: 10)) do |n|
          Pbt.assume(n > 0)
        end
      end

      expect(details.failed).to be(false)
      expect(details.num_skips).to eq(1)
      expect(details.num_runs).to eq(4)
    end

    it "works under worker: :ractor" do
      details = Pbt.check(num_runs: 3, seed: 1, worker: :ractor, examples: [42]) do
        Pbt.property(Pbt.integer(min: 0, max: 10)) do |n|
          raise "bad example" if n == 42
        end
      end

      expect(details.failed).to be(true)
      expect(details.counterexample).to eq(42)
      expect(details.num_shrinks).to eq(0)
    end

    it "validates examples type and structural shapes before running" do
      expect {
        Pbt.check(examples: 123) { Pbt.property(Pbt.integer) {} }
      }.to raise_error(Pbt::InvalidConfiguration, /examples must be an Array/)

      expect {
        Pbt.check(examples: [[1]]) { Pbt.property(Pbt.integer, Pbt.string) { |_, _| } }
      }.to raise_error(Pbt::InvalidConfiguration, /example at index 0 must have 2 element/)

      expect {
        Pbt.check(examples: [123]) { Pbt.property(Pbt.integer, Pbt.string) { |_, _| } }
      }.to raise_error(Pbt::InvalidConfiguration, /example at index 0 must be an Array/)

      expect {
        Pbt.check(examples: [{x: 1}]) { Pbt.property(x: Pbt.integer, y: Pbt.integer) { |x:, y:| } }
      }.to raise_error(Pbt::InvalidConfiguration, /missing keys: \[:y\]/)

      expect {
        Pbt.check(examples: ["not_a_run"]) do
          Pbt.stateful(max_steps: 2) do |m|
            m.initial_state 0
            m.sut { [0] }
            m.command(:noop) { |c| c.run { |_sut, _args| nil } }
          end
        end
      }.to raise_error(Pbt::InvalidConfiguration, /Pbt::Stateful::Run/)
    end
  end

  describe "path:" do
    it "replays a stateless counterexample directly without running earlier cases" do
      seed = 42
      original = Pbt.check(num_runs: 50, seed: seed) do
        Pbt.property(Pbt.array(Pbt.integer(min: -100, max: 100), min: 0, max: 10)) do |xs|
          raise "sum exceeded" if xs.sum > 50
        end
      end
      expect(original.failed).to be(true)
      expect(original.counterexample_path).not_to be_nil

      calls = 0
      replayed = Pbt.check(seed: seed, path: original.counterexample_path, no_shrink: true) do
        Pbt.property(Pbt.array(Pbt.integer(min: -100, max: 100), min: 0, max: 10)) do |xs|
          calls += 1
          raise "sum exceeded" if xs.sum > 50
        end
      end

      expect(replayed.failed).to be(true)
      expect(replayed.counterexample).to eq(original.counterexample)
      expect(replayed.counterexample_path).to eq(original.counterexample_path)
      expect(replayed.num_shrinks).to eq(0)
      expect(calls).to eq(1)
    end

    it "replays contextual Sample arbitraries (frequency / bind / block map) via path:" do
      seed = 77
      arb = Pbt.frequency(
        [1, Pbt.integer(min: 0, max: 50).map { |n| [:int, n] }],
        [1, Pbt.integer(min: 1, max: 5).flat_map { |len| Pbt.array(Pbt.integer(min: 1, max: 20), min: len, max: len).map { |xs| [:arr, xs] } }]
      )

      original = Pbt.check(num_runs: 50, seed: seed) do
        Pbt.property(arb) do |tag, payload|
          raise "fail" if tag == :arr && payload.sum > 15
        end
      end
      expect(original.failed).to be(true)

      calls = 0
      replayed = Pbt.check(seed: seed, path: original.counterexample_path, no_shrink: true) do
        Pbt.property(arb) do |tag, payload|
          calls += 1
          raise "fail" if tag == :arr && payload.sum > 15
        end
      end

      expect(replayed.failed).to be(true)
      expect(replayed.counterexample).to eq(original.counterexample)
      expect(calls).to eq(1)
    end

    it "continues shrinking from a partial path by default" do
      seed = 42
      full = Pbt.check(num_runs: 50, seed: seed) do
        Pbt.property(Pbt.integer(min: 0, max: 10_000)) do |n|
          raise "too big" if n >= 500
        end
      end
      expect(full.failed).to be(true)
      expect(full.counterexample).to eq(500)

      first_segment = full.counterexample_path.split(":").first
      resumed = Pbt.check(seed: seed, path: first_segment) do
        Pbt.property(Pbt.integer(min: 0, max: 10_000)) do |n|
          raise "too big" if n >= 500
        end
      end

      expect(resumed.failed).to be(true)
      expect(resumed.counterexample).to eq(500)
      expect(resumed.counterexample_path).to eq(full.counterexample_path)
      expect(resumed.num_shrinks).to be > 0
    end

    it "returns passing RunDetails and stops immediately when the replayed path now passes" do
      seed = 42
      original = Pbt.check(num_runs: 50, seed: seed) do
        Pbt.property(Pbt.integer(min: 0, max: 1000)) { |n| raise "bug" if n >= 50 }
      end
      expect(original.failed).to be(true)

      calls = 0
      fixed = Pbt.check(num_runs: 100, seed: seed, path: original.counterexample_path) do
        Pbt.property(Pbt.integer(min: 0, max: 1000)) do |_n|
          calls += 1
        end
      end

      expect(fixed.failed).to be(false)
      expect(fixed.num_runs).to eq(1)
      expect(calls).to eq(1)
    end

    it "replays Pbt.stateful counterexamples via path:" do
      build_prop = lambda do |fixed: false|
        Pbt.stateful(max_steps: 6) do |m|
          m.initial_state 0
          m.sut { |init| [init] }
          m.command(:inc) do |c|
            c.arguments Pbt.integer(min: 1, max: 10)
            c.next_state { |s, n, _ref| s + n }
            c.run { |sut, n| sut[0] += n }
            c.verify { |ctx| raise "boom" if !fixed && ctx.after >= 15 }
          end
        end
      end

      seed = 9
      original = Pbt.check(num_runs: 30, seed: seed) { build_prop.call }
      expect(original.failed).to be(true)

      replayed = Pbt.check(seed: seed, path: original.counterexample_path, no_shrink: true) { build_prop.call }
      expect(replayed.failed).to be(true)
      expect(replayed.counterexample).to eq(original.counterexample)

      # When an intermediate stateful step no longer fails, path replay raises InvalidConfiguration instead of false pass
      expect {
        Pbt.check(seed: seed, path: original.counterexample_path) { build_prop.call(fixed: true) }
      }.to raise_error(Pbt::InvalidConfiguration, /property\.replay/)
    end

    it "preserves exact counterexample and path under worker: :ractor with timeout across multiple shrink chunks" do
      wide_arb = Object.new
      def wide_arb.generate(_rng = Random.new)
        100
      end

      def wide_arb.shrink(current)
        (current == 100) ? (0...20).each : [].each
      end

      none_res = Pbt.check(num_runs: 1, seed: 1, worker: :none) do
        Pbt.property(wide_arb) { |n| raise "fail" if n >= 8 }
      end
      ractor_res = Pbt.check(num_runs: 1, seed: 1, worker: :ractor, timeout: 60) do
        Pbt.property(wide_arb) { |n| raise "fail" if n >= 8 }
      end

      expect(ractor_res.counterexample).to eq(none_res.counterexample)
      expect(ractor_res.counterexample_path).to eq(none_res.counterexample_path)

      replayed = Pbt.check(seed: 1, path: ractor_res.counterexample_path, no_shrink: true) do
        Pbt.property(wide_arb) { |n| raise "fail" if n >= 8 }
      end
      expect(replayed.failed).to be(true)
      expect(replayed.counterexample).to eq(8)
    end

    it "raises InvalidConfiguration when the replayed path target is skipped by Pbt.assume" do
      expect {
        Pbt.check(seed: 1, path: "0") do
          Pbt.property(Pbt.constant(1)) { |_n| Pbt.assume(false) }
        end
      }.to raise_error(Pbt::InvalidConfiguration, /skipped by Pbt\.assume/)
    end

    it "honors timeout: during path traversal and during examples:" do
      slow_arb = Object.new
      def slow_arb.generate(_rng = Random.new)
        sleep 0.01
        1
      end

      def slow_arb.shrink(_v)
        [].each
      end

      path_timeout = Pbt.check(seed: 1, path: "5", timeout: 0.015, no_shrink: true) do
        Pbt.property(slow_arb) { |_n| nil }
      end
      expect(path_timeout.failed).to be(true)
      expect(path_timeout.error_instance).to be_a(Pbt::TimeoutError)
      expect(path_timeout.stop_reason).to eq(:timeout)

      example_timeout = Pbt.check(num_runs: 5, seed: 1, timeout: 0.015, examples: [1, 2, 3, 4, 5]) do
        Pbt.property(Pbt.constant(1)) { |_n| sleep 0.01 }
      end
      expect(example_timeout.failed).to be(true)
      expect(example_timeout.error_instance).to be_a(Pbt::TimeoutError)
      expect(example_timeout.stop_reason).to eq(:timeout)
    end

    it "prints path: in Pbt.assert failure output after the Got line" do
      expect {
        Pbt.assert(num_runs: 20, seed: 42) do
          Pbt.property(Pbt.integer(min: 0, max: 100)) { |n| raise "fail" if n >= 10 }
        end
      }.to raise_error(Pbt::PropertyFailure) do |err|
        expect(err.message).to match(/Got RuntimeError: fail\n  path: "\d+(?::\d+)*"/)
      end
    end

    it "validates path format, seed requirement, mutual exclusion with examples, and out-of-range indices" do
      expect {
        Pbt.check(path: "0") { Pbt.property(Pbt.integer) {} }
      }.to raise_error(Pbt::InvalidConfiguration, /requires an explicit seed/)

      ["", "-1", "0::1", "abc", 0].each do |bad_path|
        expect {
          Pbt.check(seed: 1, path: bad_path) { Pbt.property(Pbt.integer) {} }
        }.to raise_error(Pbt::InvalidConfiguration, /path must be/)
      end

      expect {
        Pbt.check(seed: 1, path: "0", examples: [1]) { Pbt.property(Pbt.integer) {} }
      }.to raise_error(Pbt::InvalidConfiguration, /cannot be used together/)

      expect {
        Pbt.check(seed: 1, path: "0:9999") do
          Pbt.property(Pbt.constant(1)) { |_| raise "boom" }
        end
      }.to raise_error(Pbt::InvalidConfiguration, /out of range at depth 1/)
    end

    it "reproduces identical counterexamples via path: even when predicates mutate mutable inputs in place" do
      bare_arb = Object.new
      def bare_arb.generate(_rng = Random.new)
        [10]
      end

      def bare_arb.shrink(arr)
        (arr[0] > 0) ? [[arr[0] - 1]].each : [].each
      end

      sample_arb = Pbt.integer(min: 10, max: 10).map { |n| Array.new(1, n) }

      [bare_arb, sample_arb].each do |arb|
        details = Pbt.check(num_runs: 1, seed: 1) do
          Pbt.property(arb) do |arr|
            arr[0] -= 2
            raise "too large" if arr[0] >= 7
          end
        end

        expect(details.failed).to be(true)
        expect(details.counterexample).to eq([9]).or eq([10])

        replayed = Pbt.check(seed: 1, path: details.counterexample_path, no_shrink: true) do
          Pbt.property(arb) do |arr|
            arr[0] -= 2
            raise "too large" if arr[0] >= 7
          end
        end

        expect(replayed.failed).to be(true)
        expect(replayed.counterexample).to eq(details.counterexample)
      end
    end

    it "enforces timeout before executing a 1-segment path target when advancing exceeds the deadline" do
      gen_count = 0
      slow_arb = Object.new
      slow_arb.define_singleton_method(:generate) do |_rng = Random.new|
        gen_count += 1
        sleep 0.04 if gen_count == 2
        gen_count
      end
      slow_arb.define_singleton_method(:shrink) { |_| [].each }

      details = Pbt.check(seed: 1, path: "1", timeout: 0.02, no_shrink: true) do
        Pbt.property(slow_arb) { |v| raise "should not run #{v}" }
      end

      expect(details.failed).to be(true)
      expect(details.error_instance).to be_a(Pbt::TimeoutError)
      expect(details.stop_reason).to eq(:timeout)
    end

    it "rejects stateful path replay when the failure signature drifts from the initial run" do
      build_prop = lambda do |drifted:|
        Pbt.stateful(min_steps: 2, max_steps: 4) do |m|
          m.initial_state 0
          m.sut { |init| [init] }
          m.command(:add) do |c|
            c.arguments Pbt.integer(min: 4, max: 6)
            c.next_state { |s, n, _ref| s + n }
            c.run { |sut, n| sut[0] += n }
            c.verify do |ctx|
              if drifted
                raise ArgumentError, "big" if ctx.after >= 8
                raise ZeroDivisionError, "mid" if ctx.after >= 6
              elsif ctx.after >= 6
                raise ArgumentError, "big"
              end
            end
          end
        end
      end

      seed = (1..50).find do |candidate_seed|
        d = Pbt.check(num_runs: 10, seed: candidate_seed) { build_prop.call(drifted: false) }
        next false unless d.failed && d.counterexample_path.include?(":")

        begin
          Pbt.check(seed: candidate_seed, path: d.counterexample_path, no_shrink: true) { build_prop.call(drifted: true) }
          false
        rescue Pbt::InvalidConfiguration => e
          e.message.include?("different failure signature")
        end
      end

      expect(seed).not_to be_nil
    end
  end
end
