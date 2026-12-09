# Property-Based Testing in Ruby

[![Gem Version](https://badge.fury.io/rb/pbt.svg)](https://rubygems.org/gems/pbt)
[![Build Status](https://github.com/ohbarye/pbt/actions/workflows/main.yml/badge.svg)](https://github.com/ohbarye/pbt/actions/workflows/main.yml)
[![RubyDoc](https://img.shields.io/badge/%F0%9F%93%9ARubyDoc-documentation-informational.svg)](https://www.rubydoc.info/gems/pbt)

A property-based testing library for Ruby with shrinking, stateful testing, RBS type signatures, and optional Ractor parallelism.

PBT stands for Property-Based Testing.

As for the results of the parallelization experiment, please refer the talk at RubyKaigi 2024: [Unlocking Potential of Property Based Testing with Ractor](https://rubykaigi.org/2024/presentations/ohbarye.html).

## What's Property-Based Testing?

Property-Based Testing is a testing methodology that focuses on the properties a system should always satisfy, rather than checking individual examples. Instead of writing tests for predefined inputs and outputs, PBT allows you to specify the general characteristics that your code should adhere to and then automatically generates a wide range of inputs to verify these properties.

The key benefits of property-based testing include the ability to cover more edge cases and the potential to discover bugs that traditional example-based tests might miss. It's particularly useful for identifying unexpected behaviors in your code by testing it against a vast set of inputs, including those you might not have considered.

For a more in-depth understanding of Property-Based Testing, please refer to external resources.

- Original ideas
  - [Property-based testing of privileged programs](https://ieeexplore.ieee.org/document/367311) (1994)
  - [Property-based testing: a new approach to testing for assurance](https://dl.acm.org/doi/abs/10.1145/263244.263267) (1997)
  - [QuickCheck: a lightweight tool for random testing of Haskell programs](https://dl.acm.org/doi/10.1145/351240.351266) (2000)
- Rather new introductory resources
  - Fred Hebert's book [Property-Based Testing With PropEr, Erlang and Elixir](https://propertesting.com/).
  - [fast-check - Why Property-Based?](https://fast-check.dev/docs/introduction/why-property-based/)

## Installation

Ruby 3.3 or later is required. CI tests Ruby 3.3, 3.4, 4.0, and 4.1.0-preview1.

Add this line to your application's Gemfile and run `bundle install`.

```ruby
gem 'pbt'
```

Of course you can install with `gem install pbt`.

## Basic Usage

### Simple property

```ruby
# Let's say you have your own sort method.
def sort(array)
  return array if array.size <= 2 # Here's a bug! It should be 1.
  pivot, *rest = array
  left, right = rest.partition { |n| n <= pivot }
  sort(left) + [pivot] + sort(right)
end

Pbt.assert do
  # The given block is executed 100 times with different arrays with random numbers.
  # Besides, if you set `worker: :ractor` option to `assert` method, it runs in parallel using Ractor.
  Pbt.property(Pbt.array(Pbt.integer)) do |numbers|
    result = sort(numbers)
    result.each_cons(2) do |x, y|
      raise "Sort algorithm is wrong." unless x <= y
    end
  end
end

# If the method has a bug, the test fails and it reports a minimum counterexample.
# For example, the sort method doesn't work for [0, -1].
#
# Pbt::PropertyFailure:
#   Property failed after 23 test(s)
#   seed: 43738985293126714007411539287084402325
#   counterexample: [0, -1]
#   Shrunk 40 time(s)
#   Got RuntimeError: Sort algorithm is wrong.
```

### Explain The Snippet

The above snippet is very simple but contains the basic components.

#### Runner

`Pbt.assert` is the primary runner. It executes the property returned by the block multiple times, shrinks any failure, and raises `Pbt::PropertyFailure` with reproduction details.

If you want to inspect predicate failures without raising `Pbt::PropertyFailure`, use `Pbt.check`, which returns a `Pbt::Reporter::RunDetails` struct (`failed`, `num_runs`, `num_skips`, `num_shrinks`, `seed`, `counterexample`, `counterexample_path`, `error_message`, `error_instance`, `failures`, `verbose`, `execution_summary`, `run_configuration`, `stop_reason`). Exceptions raised during property construction or value generation still propagate to the caller.

#### Preconditions (`Pbt.assume`)

Use `Pbt.assume(condition)` inside a predicate to discard inputs that do not satisfy a precondition instead of returning early (which would count skipped inputs as passed runs):

```ruby
Pbt.assert do
  Pbt.property(Pbt.integer, Pbt.integer) do |x, y|
    Pbt.assume(y != 0)
    raise "unexpected" unless (x / y) * y + (x % y) == x
  end
end
```

Discarded cases do not count toward `num_runs` and are skipped during shrinking. If skips exceed `max_skips` (default: `num_runs * 10`), `Pbt.assert` raises `Pbt::TooManySkipsError` (`< Pbt::PropertyFailure`). Prefer narrowing your arbitrary when a precondition rejects most inputs.

#### Property (v1 DSL Contract)

`Pbt` intentionally uses explicit runner/property composition (`Pbt.assert` / `Pbt.check` wrapping `Pbt.property` or `Pbt.stateful`):

1. Runner options (`seed`, `num_runs`, `verbose`, `worker`, `max_skips`, `max_shrinks`, `timeout`, `no_shrink`, `examples`, `path`) stay separated from generated inputs.
2. Each `Pbt.assert` / `Pbt.check` block runs only the single property it returns. Constructing multiple `Pbt.property` or `Pbt.stateful` instances in the same Fiber inside one block raises `Pbt::InvalidConfiguration` so discarded properties are caught rather than silently skipped. Put each property in its own `Pbt.assert` / `Pbt.check` call:

```ruby
Pbt.assert { Pbt.property(Pbt.integer) { |n| ... } }
Pbt.assert { Pbt.property(Pbt.string)  { |s| ... } }
```

3. Predicates fail by raising (including RSpec `expect(...)` and Minitest assertions under default `worker: :none`). Returning `false` alone does not fail a property.
4. Argument passing rules:
   - Single arbitrary: passed directly (`Pbt.property(Pbt.integer) { |n| ... }`)
   - Multiple positional arbitraries: wrapped as a tuple (`Pbt.property(Pbt.integer, Pbt.symbol) { |n, sym| ... }`)
   - Keyword arbitraries: wrapped as a fixed hash and passed as keyword arguments under `worker: :none` (`Pbt.property(left: Pbt.integer, right: Pbt.integer) { |left:, right:| ... }`). Under `worker: :ractor`, accept a single hash parameter (`{ |h| ... }`).
   - Mixing positional and keyword arbitraries in one `Pbt.property` call raises `ArgumentError`.

#### Per-Iteration Lifecycle Hooks (`before` / `after` / `around`)

Attach per-case setup and cleanup hooks to a stateless `Pbt.property` using immutable chainable methods `.before`, `.after`, and `.around`. Hooks run around every pinned example, random trial, shrink candidate, and path replay (for example, wrapping each iteration in an ActiveRecord transaction rollback):

```ruby
Pbt.assert do
  Pbt.property(Pbt.string(min: 1)) do |name|
    user = User.create!(name: name)
    raise "unexpected name" unless user.name == name
  end.around do |run|
    ActiveRecord::Base.transaction do
      run.call
      raise ActiveRecord::Rollback
    end
  end
end
```

- Execution order: outer `.around` (first declared) -> inner `.around` -> `.before` (declaration order) -> predicate -> `.after` (reverse declaration order, always executed even on failure, `Pbt.assume` skip, or non-local exit).
- `around` hooks must call `run.call` synchronously once per iteration; omitting or repeating `run.call` raises `Pbt::InvalidConfiguration`.
- If a cleanup hook raises, `Pbt::CleanupError` preserves both `primary_error` and `cleanup_error` and halts shrinking so corrupted state is not reused.
- Properties with lifecycle hooks run sequentially under `worker: :none` (explicit `worker: :ractor` raises `Pbt::InvalidConfiguration`). For stateful properties, use `m.sut` / `m.teardown` or `m.around` inside `Pbt.stateful`.

#### Arbitrary

Arbitrary generates random values. It is also responsible for shrinking those values if asked to shrink a failed value as input.

Built-in numeric and ranged arbitraries (`Pbt.integer`, `Pbt.nat`, `Pbt.float`, `Pbt.choose`, and large `Pbt.array`/`Pbt.string` lengths) apply seed-reproducible edge-case bias toward boundary values (such as `0`, `1`, `-1`, `min`, `max`, `0.0`, `-0.0`, and empty/max lengths) to increase the likelihood of catching common corner-case bugs within the default `num_runs: 100`.

Here, we used only one type of arbitrary, `Pbt.integer`. There are many other built-in arbitraries, and you can create a variety of inputs by combining existing ones.

#### Shrink

In PBT, If a test fails, it attempts to shrink the case that caused the failure into a form that is easier for humans to understand.
In other words, instead of stopping the test itself the first time it fails and reporting the failed value, it tries to find the minimal value that causes the error.

When there is a test that fails when given an even number, a counterexample of `[0, -1]` is simpler and easier to understand than any complex example like `[-897860, -930517, 577817, -16302, 310864, 856411, -304517, 86613, -78231]`.

### Arbitrary

There are many built-in arbitraries in `Pbt`. You can use them to generate random values for your tests. Here are some representative arbitraries.

#### Primitives

```ruby
Pbt.integer.generate                  # => 42
Pbt.integer(min: -1, max: 8).generate # => Integer between -1 and 8
Pbt.float(min: 0.0, max: 1.0).generate # => Float between 0.0 and 1.0
Pbt.float(allow_nan: true, allow_infinity: true).generate # => Float (including NaN / ±Infinity)
Pbt.big_decimal(min: "0.00", max: "100.00", scale: 2).generate # => BigDecimal (requires `bigdecimal` lazily; add `gem "bigdecimal"` on Ruby 3.4+)
Pbt.rational(min: -10, max: 10, max_denominator: 100).generate # => Rational

Pbt.symbol.generate                   # => :atq

Pbt.string.generate                   # => "aagjZfao" (printable ASCII)
Pbt.printable_string.generate         # => "a中😀" (printable Unicode)
Pbt.ascii_char.generate               # => "a"
Pbt.ascii_string.generate             # => "aagjZfao"
Pbt.utf8_string.generate              # => valid UTF-8 Unicode scalar string
Pbt.binary_string.generate            # => raw ASCII-8BIT byte string
Pbt.encoded_string(Encoding::Shift_JIS).generate # => valid string drawn from representable characters in the requested encoding
Pbt.invalid_utf8_string.generate      # => UTF-8-tagged string with invalid byte sequence

Pbt.boolean.generate                  # => true or false
Pbt.constant(42).generate             # => 42 always
Pbt.rng.generate                      # => deterministic per-case Random (rewound on shrink/replay; use `Random.new(r.seed)` to replay)
```

You can also pass a custom random number generator if needed:

```ruby
rng = Random.new(42) # with a specific seed for reproducibility
Pbt.integer.generate(rng)
```

#### Composites

```ruby
Pbt.array(Pbt.integer).generate                        # => [121, -13141, 9825]
Pbt.array(Pbt.integer, max: 1, empty: true).generate   # => [] or [42] etc.
Pbt.unique_array(Pbt.integer, min: 0, max: 5).generate # => unique elements (also accepts `by:` or a key block)
Pbt.subarray([:a, :b, :c], min: 1, max: 2).generate    # => order-preserving subsequence (pass `ordered: false` for permutations)

Pbt.tuple(Pbt.symbol, Pbt.integer).generate            # => [:atq, 42]

Pbt.fixed_hash(x: Pbt.symbol, y: Pbt.integer).generate # => {x: :atq, y: 42}
Pbt.hash(Pbt.symbol, Pbt.integer).generate             # => {atq: 121, ygab: -1142}
Pbt.set(Pbt.integer).generate                          # => #<Set: {1, 42}>

Point = Data.define(:x, :y)
Pbt.data(Point, x: Pbt.integer, y: Pbt.integer).generate # => #<data Point x=1, y=-2> (supports Data.define and Struct)

Pbt.constant_from(:a, 1, 0.1).generate                 # => :a or 1 or 0.1
Pbt.one_of(Pbt.integer, Pbt.constant(nil)).generate    # => 42 or nil
Pbt.nilable(Pbt.integer).generate                      # => nil or Integer (shrinks toward nil first)

Pbt.recursive(Pbt.integer, max_depth: 3) { |child| Pbt.array(child, max: 3) }.generate # => bounded nested structure
Pbt.lazy { Pbt.integer }.generate                      # => deferred arbitrary for mutually recursive grammars

Pbt.integer(min: 0, max: 10).map { |n| n * 2 }.generate # => 8
Pbt.integer(min: 0, max: 10).flat_map { |lo| Pbt.integer(min: lo, max: 10).map { |hi| [lo, hi] } }.generate # => [3, 7]
Pbt.integer(min: 0, max: 10).filter(&:even?).generate   # => 4
```

Note: for `Pbt.set` and `Pbt.hash`, `min:` and `max:` bound the number of element/pair draws *before* deduplication (so duplicate elements/keys can result in fewer entries than `min:`). Use `Pbt.unique_array` when you need uniqueness with guaranteed minimum size. When writing mutually recursive grammars with `Pbt.lazy`, frequency weights only control branching probabilities and do not enforce a hard depth bound; prefer `Pbt.recursive(base, max_depth: ...)` whenever you need a guaranteed maximum recursion depth.

See [ArbitraryMethods](https://github.com/ohbarye/pbt/blob/main/lib/pbt/arbitrary/arbitrary_methods.rb) module for more details.

### Weighted generators

Use `Pbt.frequency` to select generators by relative nonnegative integer weights:

```ruby
Pbt.assert(seed: 42) do
  Pbt.property(Pbt.frequency([3, Pbt.integer], [1, Pbt.constant(nil)])) do |value|
    raise "unexpected value" unless value.nil? || value.is_a?(Integer)
  end
end
```

At least one weight must be positive. Zero-weight generators are never selected.
Normal property execution retains the selected generator's shrink tree, including
inside arrays, tuples, fixed hashes, maps and filters. Shrinking stays within that
branch. Generated values and reported counterexamples remain ordinary Ruby values.

For manual shrinking, retain a sample: `sample = arb.sample(Random.new(42))`,
then inspect `sample.value` and `sample.shrink.map(&:value)`. Calling
`arb.shrink(value)` directly on `Pbt.frequency`, `Pbt.one_of`, `Arbitrary#bind` /
`#flat_map`, or `Arbitrary#map` without an `unmapper` returns no candidates because a
bare value cannot identify its source branch or preimage. Both `Pbt.property` and
`Pbt.stateful` capture `Sample` provenance automatically, so contextual generators
shrink seamlessly in both.

### Generator statistics

Inspect generated values before running a property:

```ruby
stats = Pbt.statistics(Pbt.integer, num_runs: 1000, seed: 42) do |number|
  number.negative? ? :negative : :nonnegative
end
stats.counts      # => counts grouped by label
stats.percentages # => unrounded percentages grouped by label
stats.seed        # => 42; reuse this seed to replay the sample
```

Without a block, actual generated values are counted. Each call generates exactly
`num_runs` values using its own seeded RNG; it does not execute a property or shrink
values. The default is 100 runs with a fresh seed, retained in the result. Zero runs
return empty counts and percentages. Counts are a mutable Hash local to the result;
values or labels used as its keys must remain stable. For generators that reuse mutable
objects, return a stable label from the block (for example, a symbol or integer).
Generator and classifier errors propagate to the caller.

## Stateful Testing

`Pbt.stateful` provides a yield-based model DSL for stateful / command-based property testing.
It works directly with `Pbt.assert`, `Pbt.check`, `Pbt.statistics`, and `property.replay(run)` while preserving lexical `self` (so RSpec `expect(...)`/`let` and Minitest assertions work naturally inside callbacks).

### Usage

```ruby
BankState = Data.define(:balance, :accounts)

property = Pbt.stateful(min_steps: 1, max_steps: 20) do |m|
  m.initial_state BankState.new(balance: 0, accounts: [])
  m.sut { Bank.new }
  m.teardown { |sut| sut.close } # or use `m.around { |initial_state, run| ... }`

  m.invariant(:non_negative) do |state, sut|
    raise "negative balance" unless sut.balance == state.balance && state.balance >= 0
  end

  m.command(:deposit, weight: 3) do |c|
    c.arguments Pbt.integer(min: 1, max: 100)
    c.next_state { |s, amount| s.with(balance: s.balance + amount) }
    c.run { |sut, amount| sut.deposit(amount) }
    c.verify { |ctx| raise "mismatch" unless ctx.result == ctx.after.balance }
  end

  m.command(:create_sub_account) do |c|
    # `ref` is an opaque symbolic token (`Pbt::Stateful::Ref`) referencing this step's SUT return value.
    c.next_state { |s, _args, ref| s.with(accounts: [*s.accounts, ref]) }
    c.run { |sut| sut.create_sub_account }
  end

  m.command(:close_sub_account) do |c|
    c.guard { |s| !s.accounts.empty? }
    c.arguments { |s| Pbt.constant_from(*s.accounts) }
    c.next_state { |s, id| s.with(accounts: s.accounts - [id]) }
    c.run { |sut, id| sut.close_sub_account(id) } # `id` is automatically resolved to the concrete SUT value
  end
end

Pbt.assert(seed: 42) { property }
```

### Key capabilities

- **Model hooks (`m`)**:
  - `m.initial_state`: accepts a static value, an `Arbitrary` (shrunk automatically on failure), or a zero-arg factory block. Model states are deep-frozen to catch accidental mutation immediately.
  - `m.sut { |initial_state| ... }` + optional `m.teardown { |sut| ... }`, or `m.around { |initial_state, run| ... }` (mutually exclusive with `sut`/`teardown`; must call `run.call(sut)` once). Cleanup runs in `ensure` on every trial and shrink candidate.
  - `m.command(name, weight: 1) { |c| ... }`: defines weighted commands with `c.guard`, `c.arguments` (arbitrary, keyword shorthand `c.arguments(k: arb)`, or state-dependent block `{ |state| arb }`), `c.precondition`, `c.next_state`, `c.run` (required), and `c.verify` (`Context` with `:step`, `:before`, `:after`, `:args`, `:result`, `:sut`).
  - `m.invariant(name = nil) { |state, sut| ... }`: checked after SUT setup (before step 1) and after every step's `verify`.
- **Symbolic references (`Pbt::Stateful::Ref`)**: `c.next_state { |s, args, ref| ... }` can store `ref` in the pure model state and select it in later commands' `c.arguments`. During execution, `Ref`s inside `Array`, `Hash`, `Set`, `Struct`, and `Data` are resolved to concrete SUT return values (including `nil`).
- **Best-first shrinking**: performs post-failure truncation, ddmin chunk deletion, single-step deletion, `initial_state` shrinking, and contextual step argument shrinking (preserving `Pbt.frequency`, `Pbt.one_of`, and block `#map` shrink trees), with offline model validation (`Arbitrary#cover?`, `guard`, `precondition`, `Ref` dependencies), `FailureSignature` equivalence, deduplication, and `max_shrink_attempts` budget.
- **Replay & statistics**: `details = Pbt.check { property }; property.replay(details.counterexample)` replays the minimized `Pbt::Stateful::Run`; `Pbt.statistics(property) { |run| run.command_names }` inspects generated command distributions.
- **Step count bounds (`min_steps:` / `max_steps:`)**: `min_steps:` sets the target lower bound for generated run lengths; if a run reaches a terminal state where no command `guard` is truthy, generation stops early at that terminal state.
- **Worker behavior**: `Pbt.stateful` runs sequentially by default even when `Pbt.configuration.worker = :ractor`. Passing `worker: :ractor` explicitly raises `Pbt::InvalidConfiguration` before generation.

## What if property-based tests fail?

Once a test fails it's time to debug. `Pbt` provides some features to help you debug.

### How to reproduce

When a test fails, you'll see a message like below.

```text
Pbt::PropertyFailure:
  Property failed after 23 test(s)
  seed: 43738985293126714007411539287084402325
  counterexample: [0, -1]
  Shrunk 40 time(s)
  Got RuntimeError: Sort algorithm is wrong.
  path: "22:0:1:0"
  # and backtraces
```

You can reproduce the failure by passing the `seed:` (and optionally `path:` to jump directly to the minimized counterexample without re-running shrinking) to `Pbt.assert`:

```ruby
Pbt.assert(seed: 43738985293126714007411539287084402325, path: "22:0:1:0") do
  Pbt.property(Pbt.array(Pbt.integer)) do |numbers|
    # your test
  end
end
```

`path:` ignores `num_runs:` and `max_skips:`. Pass `no_shrink: true` alongside `path:` to run only that exact target case for stateless properties. Once a bug is fixed, pin the regression input with `examples:` so it always runs before random generation without disturbing the RNG stream (if `Pbt.assume` skips a pinned example, it is recorded in `num_skips` without failing the run):

```ruby
Pbt.assert(examples: [[0, -1], []]) do
  Pbt.property(Pbt.array(Pbt.integer)) do |numbers|
    # your test
  end
end
```

For `Pbt.stateful`, `path:` replay executes intermediate runs along the path to reconstruct shrink candidates (even with `no_shrink: true`). Prefer `property.replay(details.counterexample)` or passing `[details.counterexample]` in `examples:` to re-verify a minimized `Pbt::Stateful::Run` directly.

### Verbose mode

You may want to know which values pass and which values fail. You can enable verbose mode by passing `verbose: true` to `Pbt.assert`.

```ruby
Pbt.assert(verbose: true) do
  Pbt.property(Pbt.array(Pbt.integer)) do |numbers|
    # your failed test
  end
end
```

The verbose mode prints the results of each tested values.

```text
Encountered failures were:
- [-897860, -930517, 577817, -16302, 310864, 856411, -304517, 86613, -78231]
- [310864, 856411, -304517, 86613, -78231]
- [-304517, 86613, -78231]
(snipped for README)
- [0, -3]
- [0, -2]
- [0, -1]

Execution summary:
. × [-897860, -930517, 577817, -16302, 310864, 856411, -304517, 86613, -78231]
. . √ [-897860, -930517, 577817, -16302, 310864]
. . √ [-930517, 577817, -16302, 310864, 856411]
. . √ [577817, -16302, 310864, 856411, -304517]
. . √ [-16302, 310864, 856411, -304517, 86613]
. . × [310864, 856411, -304517, 86613, -78231]
(snipped for README)
. . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . √ [-2]
. . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . √ []
. . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . × [0, -1]
. . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . √ [0]
. . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . √ [-1]
. . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . √ []
. . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . √ [0, 0]
```

## Configuration

You can configure `Pbt` by calling `Pbt.configure` before running tests.

```ruby
Pbt.configure do |config|
  # Whether to print verbose output. Default is `false`.
  config.verbose = false

  # The concurrency method to use. `:ractor` and `:none` are supported. Default is `:none`.
  config.worker = :none

  # The number of runs to perform. Default is `100`.
  config.num_runs = 100

  # The seed to use for random number generation.
  # Initialized once per process by default; pass `seed:` to `Pbt.assert` / `Pbt.check` to vary or replay a failure.
  config.seed = 42

  # Whether to report exceptions in threads.
  # It's useful to suppress error logs on Ractor that reports many errors. Default is `false`.
  config.thread_report_on_exception = false

  # Maximum number of skipped cases allowed via `Pbt.assume`.
  # Defaults to `num_runs * 10` when `nil`.
  config.max_skips = nil

  # Maximum number of shrink candidate evaluations after a failure (`nil` uses the default safety cap).
  config.max_shrinks = nil

  # Cooperative wall-clock time budget in seconds checked between cases (`nil` disables timeout).
  # Raises `Pbt::TimeoutError` if exceeded before finding a failure; halts shrinking and keeps the smallest
  # counterexample if exceeded during shrinking.
  config.timeout = nil

  # Skip shrinking after the first failure when `true`. Default is `false`.
  config.no_shrink = false
end
```

Or, you can pass the configuration to `Pbt.assert` as an argument.

```ruby
Pbt.assert(num_runs: 100, seed: 42, max_shrinks: 200, timeout: 10) do
  # ...
end
```

### Profiles and Environment Variables

Use named profiles (`:default`, `:ci`, `:quick`, or custom profiles via `Pbt.register_profile`) and the opt-in `Pbt.configure_from_env` helper to switch between fast local runs and thorough CI runs without editing specs:

```ruby
# In spec_helper.rb / test_helper.rb
Pbt.register_profile(:nightly, num_runs: 5_000, timeout: 60)
Pbt.configure_from_env # reads PBT_PROFILE, PBT_NUM_RUNS, PBT_SEED, PBT_WORKER, PBT_VERBOSE, PBT_MAX_SKIPS, PBT_MAX_SHRINKS, PBT_TIMEOUT, PBT_NO_SHRINK
```

```shell
PBT_PROFILE=ci bundle exec rspec
PBT_NUM_RUNS=20 PBT_NO_SHRINK=1 bundle exec rspec
```

## Concurrency methods

One of the key features of `Pbt` is its ability to rapidly execute test cases in parallel or concurrently, using a large number of values (by default, `100`) generated by `Arbitrary`.

For concurrent processing, you can specify `:ractor` using the `worker` option. Alternatively, choose `:none` for serial execution.

Be aware that the performance of each method depends on the test subject. For example, if the test subject is CPU-bound, `:ractor` may be the best choice. Otherwise, `:none` shall be the best choice for most cases. See [benchmarks](benchmark/README.md).

### Ractor

`:ractor` worker is useful for test cases that are CPU-bound. But it's experimental and has some limitations as described below. If you encounter any issues due to those limitations, consider falling back to `:none`.

```ruby
Pbt.assert(worker: :ractor) do
  Pbt.property(Pbt.integer) do |n|
    # ...
  end
end
```

#### Limitation

Please note that Ractor support is an experimental feature of this gem. Due to Ractor's limitations, you may encounter some issues when using it.

For example, you cannot access anything out of block.

```ruby
a = 1

Pbt.assert(worker: :ractor) do
  Pbt.property(Pbt.integer) do |n|
    # You cannot access `a` here because this block is executed in a Ractor and it doesn't allow implicit sharing of objects.
    a + n # => Ractor::RemoteError (can not share object between ractors)
  end
end
```

You cannot use any methods provided by test frameworks like `expect` or `assert` because they are not available in a Ractor.

```ruby
it do
  Pbt.assert(worker: :ractor) do
    Pbt.property(Pbt.integer) do |n|
      # This is not possible because `self` is a Ractor here.
      expect(n).to be_an(Integer) # => Ractor::RemoteError (cause by NoMethodError for `expect` or `be_an`)
    end
  end
end
```

### None

For most cases, `:none` is the best choice. It runs tests sequentially but most test cases finishes within a reasonable time.

```ruby
Pbt.assert(worker: :none) do
  Pbt.property(Pbt.integer) do |n|
    # ...
  end
end
```

## Type Signatures (RBS)

`pbt` ships complete [RBS](https://github.com/ruby/rbs) type signatures under `sig/` (`sig/pbt.rbs`, `sig/pbt/*.rbs`, and `sig/manifest.yaml`), verified in CI with both `rbs validate` and `steep check`.

Steep and RBS-aware editors pick up the bundled signatures automatically. If your `Steepfile` declares stdlib libraries manually without `rbs collection`, include `library "bigdecimal"` (and `library "set"` on Ruby 3.3 with RBS 3.x).

## Versioning and Stability

`pbt` follows [Semantic Versioning](https://semver.org/):

- **Stable public API**: top-level `Pbt.*` entry points (`assert`, `check`, `property`, `stateful`, `assume`, `statistics`, `configure`, `configuration`, and arbitrary constructors), public `Arbitrary` / `Sample` methods, the `Pbt.stateful` DSL and its value/error types (`Run`, `Step`, `Ref`, `Context`, `StepFailure`, `InvalidSpec`, `GenerationError`, `ModelError`), and `Pbt::Reporter::RunDetails`.
- **Experimental**: `worker: :ractor` remains experimental while Ruby's Ractor API continues to evolve.
- **Internal classes**: implementation helpers (such as `RunnerIterator`, `Tosser`, `Stateful::Shrinker`, `Stateful::ShrinkSession`, `Stateful::RunSample`, and `Stateful::Resolver`) are not covered by SemVer stability guarantees.
- **Seed reproducibility**: seeds reproduce identical generated values and shrink paths within the same `pbt` version. Minor and major releases may change PRNG consumption or shrinking order as generators and shrinkers improve.

## Development

### Setup

```shell
bin/setup
bundle exec rake # Run specs, Standard Ruby lint, RBS validation, and Steep type-checking
```

### Test

```shell
bundle exec rspec
```

### Lint

```shell
bundle exec rake standard:fix
```

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/ohbarye/pbt. This project is intended to be a safe, welcoming space for collaboration, and contributors are expected to adhere to the [code of conduct](https://github.com/ohbarye/pbt/blob/master/CODE_OF_CONDUCT.md).

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).

## Credits

This project draws a lot of inspiration from other testing tools, namely

- [fast-check](https://fast-check.dev/)
- [Loupe](https://github.com/vinistock/loupe)
- [RSpec](https://github.com/rspec/rspec)
- [Minitest](https://github.com/seattlerb/minitest)
- [Parallel](https://github.com/grosser/parallel)
- [PropCheck for Ruby](https://github.com/Qqwy/ruby-prop_check)
- [PropCheck for Elixir](https://github.com/alfert/propcheck)

## Code of Conduct

Everyone interacting in the Pbt project's codebases, issue trackers, chat rooms and mailing lists is expected to follow the [code of conduct](https://github.com/ohbarye/pbt/blob/master/CODE_OF_CONDUCT.md).
