# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Per-iteration lifecycle hooks for stateless properties (#96)" do
  it "executes around (outermost first), before (FIFO), predicate, and after (LIFO) in order" do
    events = []
    base = Pbt.property(Pbt.constant(1)) { |_n| events << :body }
    hooked = base
      .around do |run|
        events << :around1_in
        run.call
        events << :around1_out
      end
      .around do |run|
        events << :around2_in
        run.call
        events << :around2_out
      end
      .before { events << :before1 }
      .before { events << :before2 }
      .after { events << :after1 }
      .after { events << :after2 }

    expect(base.hooks?).to be(false)
    expect(hooked.hooks?).to be(true)

    Pbt.assert(num_runs: 2, seed: 1) { hooked }

    single_iteration = %i[around1_in around2_in before1 before2 body after2 after1 around2_out around1_out]
    expect(events).to eq(single_iteration * 2)
  end

  it "runs hooks on examples, initial trials, shrink candidates, and path replays" do
    setup_count = 0
    teardown_count = 0

    build_prop = lambda do
      Pbt.property(Pbt.integer(min: 0, max: 100)) do |n|
        raise "too large" if n >= 10
      end
        .before { setup_count += 1 }
        .after { teardown_count += 1 }
    end

    details = Pbt.check(num_runs: 20, seed: 42, examples: [0, 1]) { build_prop.call }
    expect(details.failed).to be(true)
    expect(details.counterexample).to eq(10)
    expect(setup_count).to eq(teardown_count)
    expect(setup_count).to be > 3

    before_replay = setup_count
    replayed = Pbt.check(seed: 42, path: details.counterexample_path, no_shrink: true) { build_prop.call }
    expect(replayed.failed).to be(true)
    expect(setup_count).to eq(before_replay + 1)
    expect(teardown_count).to eq(setup_count)
  end

  it "supports Rails-style ActiveRecord transaction rollback pattern inside around" do
    rollback_class = Class.new(StandardError)
    db = []
    transaction = lambda do |&blk|
      snapshot = db.dup
      begin
        blk.call
      rescue rollback_class
        db.replace(snapshot)
      rescue Exception # standard:disable Lint/RescueException
        db.replace(snapshot)
        raise
      end
    end

    Pbt.assert(num_runs: 10, seed: 1) do
      Pbt.property(Pbt.integer) do |n|
        db << n
        raise "db leaked" unless db.size == 1
      end.around do |run|
        transaction.call do
          run.call
          raise rollback_class
        end
      end
    end

    expect(db).to be_empty
  end

  it "runs all after hooks and around cleanup on predicate failure and Pbt.assume skip" do
    cleanups = 0

    details = Pbt.check(num_runs: 5, seed: 1) do
      Pbt.property(Pbt.integer(min: 0, max: 10)) do |n|
        Pbt.assume(n.even?)
      end.after { cleanups += 1 }
    end

    expect(details.failed).to be(false)
    expect(cleanups).to eq(details.num_runs + details.num_skips)
  end

  it "preserves primary predicate error when after or around cleanup also fails, and halts shrinking" do
    calls = 0
    after_order = []

    details = Pbt.check(num_runs: 5, seed: 1) do
      Pbt.property(Pbt.integer(min: 10, max: 100)) do |_n|
        calls += 1
        raise ArgumentError, "predicate broke"
      end
        .after { after_order << :first }
        .after do
          after_order << :second
          raise IOError, "cleanup broke"
        end
    end

    expect(details.failed).to be(true)
    expect(calls).to eq(1) # shrinking halted immediately on CleanupError
    expect(after_order).to eq(%i[second first])
    expect(details.error_instance).to be_a(Pbt::CleanupError)
    expect(details.error_instance.primary_error).to be_a(ArgumentError)
    expect(details.error_instance.cleanup_error).to be_a(IOError)
    expect(details.error_message).to include("ArgumentError: predicate broke")
    expect(details.error_message).to include("IOError: cleanup broke")
  end

  it "surfaces cleanup failure as CleanupError even when predicate passes or skips via Pbt.assume" do
    pass_details = Pbt.check(num_runs: 5, seed: 1) do
      Pbt.property(Pbt.integer(min: 1, max: 10)) { |_n| nil }
        .after { raise IOError, "after failed on pass" }
    end
    expect(pass_details.failed).to be(true)
    expect(pass_details.error_instance).to be_a(Pbt::CleanupError)
    expect(pass_details.error_instance.primary_error).to be_nil
    expect(pass_details.error_instance.cleanup_error).to be_a(IOError)
    expect(pass_details.num_shrinks).to eq(0)

    skip_details = Pbt.check(num_runs: 5, seed: 1) do
      Pbt.property(Pbt.constant(1)) { |_n| Pbt.assume(false) }
        .around do |run|
          run.call
        ensure
          raise IOError, "cleanup failed on skip"
        end
    end
    expect(skip_details.failed).to be(true)
    expect(skip_details.error_instance).to be_a(Pbt::CleanupError)
    expect(skip_details.error_instance.primary_error).to be_nil
    expect(skip_details.error_instance.cleanup_error).to be_a(IOError)
  end

  it "raises InvalidConfiguration without shrinking when around fails to call run exactly once" do
    expect {
      Pbt.check(num_runs: 3, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| nil }
          .around { |_run| nil }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /must call run exactly once \(called 0 times\)/)

    expect {
      Pbt.check(num_runs: 3, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| nil }
          .around do |run|
            run.call
            run.call
          end
      end
    }.to raise_error(Pbt::InvalidConfiguration, /must call run exactly once \(called 2 times\)/)
  end

  it "re-raises predicate failure even if around rescues and swallows it" do
    details = Pbt.check(num_runs: 1, seed: 1, no_shrink: true) do
      Pbt.property(Pbt.constant(1)) { |_n| raise "must not be swallowed" }
        .around do |run|
          run.call
        rescue RuntimeError
          nil
        end
    end

    expect(details.failed).to be(true)
    expect(details.error_message).to eq("must not be swallowed")
  end

  it "validates hook block presence and arity" do
    prop = Pbt.property(Pbt.constant(1)) { |_n| nil }

    expect { prop.before }.to raise_error(ArgumentError, /requires a block/)
    expect { prop.after }.to raise_error(ArgumentError, /requires a block/)
    expect { prop.around }.to raise_error(ArgumentError, /requires a block/)
    expect { prop.before { |_x| nil } }.to raise_error(ArgumentError, /must not accept arguments/)
    expect { prop.after { |_x| nil } }.to raise_error(ArgumentError, /must not accept arguments/)
    expect { prop.around { nil } }.to raise_error(ArgumentError, /must accept a run argument/)
    expect { prop.around(&->(_a, _b) {}) }.to raise_error(ArgumentError, /must accept a run argument/)
  end

  it "does not hide the real counterexample when cleanup fails on a smaller shrink candidate" do
    details = Pbt.check(num_runs: 20, seed: 42) do
      current = nil
      Pbt.property(Pbt.integer(min: 0, max: 100)) do |n|
        current = n
        raise ArgumentError, "real failure" if n >= 10
      end.after do
        raise IOError, "cleanup fails on small input" if current < 5
      end
    end

    expect(details.failed).to be(true)
    expect(details.error_instance).to be_a(ArgumentError)
    expect(details.error_message).to eq("real failure")
    expect(details.counterexample).to be >= 10
    expect(details.stop_reason).to eq(:cleanup_error)
  end

  it "runs after hooks and preserves propagation on predicate InvalidConfiguration, Interrupt, and throw" do
    after_ran = 0
    details = Pbt.check(num_runs: 1, seed: 1) do
      Pbt.property(Pbt.constant(1)) { |_n| raise Pbt::InvalidConfiguration, "bad cfg" }
        .after { after_ran += 1 }
    end
    expect(details.failed).to be(true)
    expect(details.error_instance).to be_a(Pbt::InvalidConfiguration)
    expect(details.error_message).to eq("bad cfg")
    expect(after_ran).to eq(1)

    # Fatal exception must not be wrapped in CleanupError even if around ensure also raises
    expect {
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| raise Interrupt, "stop" }
          .around do |run|
            run.call
          ensure
            raise IOError, "secondary cleanup error"
          end
      end
    }.to raise_error(Interrupt, "stop")

    # Non-local exit via throw still runs after hooks
    throw_after = 0
    caught = catch(:escape) do
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| throw(:escape, :done) }
          .after { throw_after += 1 }
      end
    end
    expect(caught).to eq(:done)
    expect(throw_after).to eq(1)
  end

  it "includes backtrace lines in Pbt.assert failure output for CleanupError" do
    expect {
      Pbt.assert(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| raise ArgumentError, "primary boom" }
          .after { raise IOError, "after boom" }
      end
    }.to raise_error(Pbt::PropertyFailure) do |err|
      expect(err.message).to include("Pbt::CleanupError")
      expect(err.message).to include("lifecycle_hooks_spec.rb")
    end
  end

  it "rejects around hook calling run from another Fiber or after around returns" do
    expect {
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| nil }
          .around do |run|
            f = Fiber.new { run.call }
            f.resume
          end
      end
    }.to raise_error(Pbt::InvalidConfiguration, /same Fiber/)

    saved_run = nil
    expect {
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_n| nil }
          .around { |run| saved_run = run }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /call run exactly once/)

    expect { saved_run.call }.to raise_error(Pbt::InvalidConfiguration, /after returning/)
  end

  it "propagates after hook errors on non-local exit and runs earlier after hooks when a later after throws" do
    caught_details = catch(:escape) do
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_| throw(:escape, :escaped) }
          .after { raise IOError, "cleanup failed during throw" }
      end
    end
    expect(caught_details).to be_a(Pbt::Reporter::RunDetails)
    expect(caught_details.failed).to be(true)
    expect(caught_details.error_instance).to be_a(Pbt::CleanupError)
    expect(caught_details.error_instance.cleanup_error).to be_a(IOError)

    expect {
      catch(:escape) do
        Pbt.check(num_runs: 1, seed: 1) do
          Pbt.property(Pbt.constant(1)) { |_| throw(:escape, :escaped) }
            .after { raise Interrupt, "ctrl-c during throw" }
        end
      end
    }.to raise_error(Interrupt, "ctrl-c during throw")

    events = []
    result = catch(:done) do
      Pbt.check(num_runs: 1, seed: 1) do
        Pbt.property(Pbt.constant(1)) { |_| events << :pred }
          .after { events << :after1 }
          .after do
            events << :after2
            throw(:done, :thrown)
          end
      end
    end
    expect(result).to eq(:thrown)
    expect(events).to eq([:pred, :after2, :after1])
  end

  it "does not overwrite real counterexample on nested after + around cleanup failures during shrinking" do
    current = nil
    details = Pbt.check(num_runs: 20, seed: 42) do
      Pbt.property(Pbt.integer(min: 0, max: 100)) do |n|
        current = n
        raise ArgumentError, "bug" if n >= 10
      end
        .after { raise IOError, "inner" if current && current < 5 }
        .around do |run|
          run.call
        ensure
          raise StandardError, "outer" if current && current < 5
        end
    end

    expect(details.failed).to be(true)
    expect(details.counterexample).to be >= 10
    expect(details.error_instance).to be_a(ArgumentError)
    expect(details.stop_reason).to eq(:cleanup_error)
  end

  it "records stop_reason :cleanup_error when shrinking stops on a CleanupError with matching primary error" do
    details = Pbt.check(num_runs: 20, seed: 42) do
      current = nil
      Pbt.property(Pbt.integer(min: 0, max: 100)) do |n|
        current = n
        raise ArgumentError, "bug" if n >= 10
      end.after do
        raise IOError, "cleanup broke" if current && current >= 10 && current < 50
      end
    end

    expect(details.failed).to be(true)
    if details.error_instance.is_a?(Pbt::CleanupError) && details.num_shrinks > 0
      expect(details.stop_reason).to eq(:cleanup_error)
    end
  end

  it "rejects hooks with negative arities requiring positional args or required keyword args" do
    prop = Pbt.property(Pbt.constant(1)) { |_n| nil }

    expect { prop.before(&->(a, *rest) { [a, rest] }) }.to raise_error(ArgumentError, /before/)
    expect { prop.after(&->(a, *rest) { [a, rest] }) }.to raise_error(ArgumentError, /after/)
    expect { prop.before { |kw:| kw } }.to raise_error(ArgumentError, /before/)
    expect { prop.after { |kw:| kw } }.to raise_error(ArgumentError, /after/)
    expect { prop.around { |run, kw:| [run, kw] } }.to raise_error(ArgumentError, /around/)
  end

  it "rejects explicit worker: :ractor and falls back to :none when global worker is :ractor" do
    expect {
      Pbt.check(num_runs: 1, worker: :ractor) do
        Pbt.property(Pbt.constant(1)) { |_n| nil }.before { nil }
      end
    }.to raise_error(Pbt::InvalidConfiguration, /do not support worker: :ractor/)

    prop = Pbt.property(Pbt.constant(1)) { |_n| nil }.after { nil }
    expect { prop.run_in_ractor(1) }.to raise_error(Pbt::InvalidConfiguration, /do not support worker: :ractor/)

    original_worker = Pbt.configuration.worker
    begin
      Pbt.configuration.worker = :ractor
      details = Pbt.check(num_runs: 2, seed: 1) { prop }
      expect(details.failed).to be(false)
      expect(details.run_configuration[:worker]).to eq(:none)
    ensure
      Pbt.configuration.worker = original_worker
    end
  end
end
