# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Discarded property detection (#104)" do
  it "raises InvalidConfiguration when multiple Pbt.property calls appear in one Pbt.assert block" do
    expect {
      Pbt.assert(num_runs: 5, seed: 1) do
        Pbt.property(Pbt.integer) { |_n| raise "should have been caught before running" }
        Pbt.property(Pbt.string) { |_s| nil }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /constructed 1 discarded property.*Pbt\.property.*discarded_property_spec\.rb/)
  end

  it "raises InvalidConfiguration when multiple Pbt.property calls appear in one Pbt.check block" do
    expect {
      Pbt.check(num_runs: 5, seed: 1) do
        Pbt.property(Pbt.integer) { |_n| nil }
        Pbt.property(Pbt.integer) { |_n| nil }
        Pbt.property(Pbt.integer) { |_n| nil }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /constructed 2 discarded properties/)
  end

  it "detects discarded Pbt.stateful calls inside Pbt.assert / Pbt.check" do
    expect {
      Pbt.check(num_runs: 3, seed: 1) do
        Pbt.stateful(max_steps: 2) do |m|
          m.initial_state 0
          m.sut { [0] }
          m.command(:noop) { |c| c.run { |_sut, _args| nil } }
        end
        Pbt.property(Pbt.constant(1)) { |_n| nil }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /discarded property.*Pbt\.stateful/)
  end

  it "raises InvalidConfiguration when a block constructs a property but returns a different pre-built property" do
    outer_prop = Pbt.property(Pbt.constant(1)) { |_n| nil }

    expect {
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(2)) { |_n| nil }
        outer_prop
      end
    }.to raise_error(Pbt::InvalidConfiguration, /constructed 1 discarded property/)
  end

  it "raises InvalidConfiguration when the block does not return a property" do
    expect {
      Pbt.check(num_runs: 1, seed: 1) { nil }
    }.to raise_error(Pbt::InvalidConfiguration, /must return a property.*NilClass/)

    expect {
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| nil }
        42
      end
    }.to raise_error(Pbt::InvalidConfiguration, /must return a property.*Integer/)
  end

  it "allows returning a property constructed outside the block" do
    prop = Pbt.property(Pbt.integer(min: 0, max: 10)) { |n| raise unless n >= 0 }

    details = Pbt.check(num_runs: 5, seed: 1) { prop }
    expect(details.failed).to be(false)
    expect(details.num_runs).to eq(5)
  end

  it "allows chaining lifecycle hooks (.before/.after/.around) inside the block" do
    log = []
    details = Pbt.check(num_runs: 2, seed: 1) do
      Pbt.property(Pbt.constant(1)) { |_n| log << :body }
        .before { log << :before }
        .after { log << :after }
        .around do |run|
          log << :around_in
          run.call
          log << :around_out
        end
    end

    expect(details.failed).to be(false)
    expect(log.first(5)).to eq(%i[around_in before body after around_out])
  end

  it "detects discarded branch when chaining lifecycle hooks without returning one branch" do
    expect {
      Pbt.check(num_runs: 1, seed: 1) do
        base = Pbt.property(Pbt.constant(1)) { |_n| nil }
        base.before { nil }
        base.after { nil }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /discarded property/)
  end

  it "isolates nested Pbt.check calls inside predicates and inside property blocks" do
    details = Pbt.check(num_runs: 3, seed: 1) do
      Pbt.property(Pbt.integer(min: 1, max: 3)) do |n|
        inner = Pbt.check(num_runs: 2, seed: 1) do
          Pbt.property(Pbt.constant(n)) { |v| raise unless v == n }
        end
        raise "inner failed" if inner.failed
      end
    end
    expect(details.failed).to be(false)

    # Nested check consuming a property constructed inside outer block
    outer_details = Pbt.check(num_runs: 2, seed: 1) do
      helper = Pbt.property(Pbt.constant(1)) { |_n| nil }
      Pbt.check(num_runs: 1, seed: 1) { helper }
      Pbt.property(Pbt.constant(2)) { |_n| nil }
    end
    expect(outer_details.failed).to be(false)

    # Nested check consuming a hook-derived copy of a property constructed inside outer block
    derived_outer_details = Pbt.check(num_runs: 2, seed: 1) do
      helper = Pbt.property(Pbt.constant(1)) { |_n| nil }
      Pbt.check(num_runs: 1, seed: 1) { helper.before { nil } }
      Pbt.property(Pbt.constant(2)) { |_n| nil }
    end
    expect(derived_outer_details.failed).to be(false)

    # Failed inner config validation must not mark outer property as consumed
    expect {
      Pbt.check(num_runs: 1, seed: 1) do
        helper = Pbt.property(Pbt.constant(1)) { |_n| nil }
        begin
          Pbt.check(num_runs: 0) { helper }
        rescue Pbt::InvalidConfiguration
          nil
        end
        Pbt.property(Pbt.constant(2)) { |_n| nil }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /discarded property/)
  end

  it "cleans up thread-local scope stack even when the block raises" do
    expect {
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| nil }
        raise "boom during setup"
      end
    }.to raise_error(RuntimeError, "boom during setup")

    details = Pbt.check(num_runs: 2, seed: 1) do
      Pbt.property(Pbt.constant(1)) { |_n| nil }
    end
    expect(details.failed).to be(false)
  end

  it "does not leak properties created inside an inner Pbt.check predicate into the outer construction scope" do
    details = Pbt.check(num_runs: 1, seed: 1) do
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) do |_n|
          Pbt.property(Pbt.constant(2)) { |_m| nil }.run(2)
        end
      end
      Pbt.property(Pbt.constant(3)) { |_n| nil }
    end
    expect(details.failed).to be(false)
  end

  it "does not mark an outer property consumed when an inner path replay fails before executing it" do
    expect {
      Pbt.check(num_runs: 1, seed: 1) do
        helper = Pbt.property(Pbt.constant(1)) { |_n| nil }
        begin
          Pbt.check(seed: 1, path: "0:99") { helper }
        rescue Pbt::InvalidConfiguration
          nil
        end
        Pbt.property(Pbt.constant(2)) { |_n| nil }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /discarded property/)
  end

  it "accepts SimpleDelegator wrappers around Pbt.property without false positives" do
    require "delegate"
    details = Pbt.check(num_runs: 2, seed: 1) do
      SimpleDelegator.new(Pbt.property(Pbt.constant(1)) { |_n| nil })
    end
    expect(details.failed).to be(false)
  end

  it "validates property-independent runner options before evaluating the property block" do
    block_called = false
    expect {
      Pbt.check(num_runs: 0) do
        block_called = true
        Pbt.property(Pbt.constant(1)) { |_n| nil }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /num_runs/)
    expect(block_called).to be(false)
  end
end
