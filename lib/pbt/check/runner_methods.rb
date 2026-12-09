# frozen_string_literal: true

require "pbt/check/runner_iterator"
require "pbt/check/tosser"
require "pbt/check/case"
require "pbt/reporter/run_details_reporter"

module Pbt
  module Check
    # Exceptions that must never be treated as property failures or swallowed during shrinking.
    FATAL_EXCEPTIONS = [SystemExit, SignalException, NoMemoryError].freeze

    PropertyEntry = Struct.new(:property, :kind, :location)
    private_constant :PropertyEntry

    # @private Record a property constructed during an active `Pbt.assert` / `Pbt.check` block.
    def self.record_constructed_property(property, kind, location = nil)
      stack = Thread.current[:__pbt_property_scopes]
      return unless stack && !stack.empty?

      stack.last << PropertyEntry.new(property, kind, location)
    end

    # @private Replace a tracked property when an immutable builder (e.g. `.before`/`.after`/`.around`) derives a copy.
    def self.replace_constructed_property(old_property, new_property, location = nil)
      stack = Thread.current[:__pbt_property_scopes]
      return unless stack && !stack.empty?

      frame = stack.last
      idx = frame.rindex { |entry| entry.property.equal?(old_property) }
      if idx
        frame[idx] = PropertyEntry.new(new_property, frame[idx].kind, location || frame[idx].location)
      else
        frame << PropertyEntry.new(new_property, :property, location)
      end
    end

    # @private Collect a property plus any delegated targets (`__getobj__`) and hook ancestors (`source_property`).
    def self.collect_property_lineage(property)
      lineage = []
      visited = {}.compare_by_identity
      queue = [property]
      until queue.empty?
        cursor = queue.shift
        next if cursor.nil? || visited.key?(cursor)

        visited[cursor] = true
        lineage << cursor
        queue << cursor.source_property if cursor.respond_to?(:source_property)
        queue << cursor.__getobj__ if cursor.respond_to?(:__getobj__)
      end
      lineage
    end

    # @private Mark a property (and any delegated targets or hook ancestors) as consumed in outer construction scopes.
    def self.mark_property_consumed_in_scopes(property, scopes)
      return unless scopes && !scopes.empty?

      lineage = collect_property_lineage(property)
      scopes.each do |frame|
        frame.reject! { |entry| lineage.any? { |ancestor| entry.property.equal?(ancestor) } }
      end
    end

    # Module to be extended into Pbt
    module RunnerMethods
      include Check::Tosser

      private :toss

      RUNNER_ONLY_OPTIONS = [:examples, :path].freeze
      PATH_PATTERN = /\A\d+(?::\d+)*\z/
      RACTOR_TIMEOUT_CHUNK_SIZE = 8
      private_constant :RUNNER_ONLY_OPTIONS, :PATH_PATTERN, :RACTOR_TIMEOUT_CHUNK_SIZE

      # Run a property based test and report its result.
      #
      # @see Check::Configuration
      # @param options [Hash] Optional parameters to customize the execution.
      # @param property [Proc] Proc that returns Property instance.
      # @return [void]
      # @raise [PropertyFailure]
      def assert(**options, &property)
        out = check(**options, &property)
        Reporter::RunDetailsReporter.new(out).report_run_details
      end

      # Run a property based test and return its result.
      # This doesn't throw contrary to `assert`.
      # Use `assert` unless you want to handle the result.
      #
      # @see RunnerMethods#assert
      # @see Check::Configuration
      # @param options [Hash] Optional parameters to customize the execution.
      # @param property [Proc] Proc that returns Property instance.
      # @return [RunDetails]
      def check(**options, &property)
        raise ArgumentError, "Pbt.check requires a block returning a property" unless property

        validate_option_keys!(options)
        config = Pbt.configuration.to_h.merge(options.slice(*Configuration.members))
        Check.validate_config!(config)

        examples = options[:examples]
        path = options[:path]
        validate_examples_and_path_options!(examples: examples, path: path, options: options)

        property = evaluate_property_block(property)
        validate_examples_for_property!(property, examples: examples)
        resolve_worker_compatibility!(property, config, options)

        deadline = config[:timeout] ? (Process.clock_gettime(Process::CLOCK_MONOTONIC) + config[:timeout]) : nil
        outer_scopes = Thread.current[:__pbt_property_scopes]

        without_outer_property_scopes do
          setup_for_ractor(config, property) do
            if path
              run_with_path(property, path, config, deadline, outer_scopes: outer_scopes).to_run_details(config)
            else
              run_standard(property, examples, config, deadline, outer_scopes: outer_scopes).to_run_details(config)
            end
          end
        end
      end

      private

      def without_outer_property_scopes
        previous_scopes = Thread.current[:__pbt_property_scopes]
        Thread.current[:__pbt_property_scopes] = nil
        yield
      ensure
        Thread.current[:__pbt_property_scopes] = previous_scopes
      end

      def evaluate_property_block(property_block)
        stack = (Thread.current[:__pbt_property_scopes] ||= [])
        constructed = []
        stack.push(constructed)
        returned = begin
          property_block.call
        ensure
          stack.pop
          Thread.current[:__pbt_property_scopes] = nil if stack.empty?
        end

        validate_returned_property!(returned, constructed)
        returned
      end

      def validate_returned_property!(returned, constructed)
        valid_property = returned.respond_to?(:generate) &&
          returned.respond_to?(:shrink) &&
          (returned.respond_to?(:run) || returned.respond_to?(:run_in_ractor))

        unless valid_property
          raise Pbt::InvalidConfiguration,
            "Pbt.assert / Pbt.check block must return a property (from Pbt.property or Pbt.stateful), got #{returned.class}"
        end

        accepted = Check.collect_property_lineage(returned)
        discarded = constructed.reject { |entry| accepted.any? { |prop| entry.property.equal?(prop) } }
        return if discarded.empty?

        locations = discarded.map do |entry|
          label = (entry.kind == :stateful) ? "Pbt.stateful" : "Pbt.property"
          entry.location ? "#{label} at #{entry.location.path}:#{entry.location.lineno}" : label
        end
        raise Pbt::InvalidConfiguration,
          "Pbt.assert / Pbt.check block constructed #{discarded.size} discarded " \
          "#{(discarded.size == 1) ? "property" : "properties"} (#{locations.join(", ")}). " \
          "Only the returned property is executed; wrap each property in its own Pbt.assert / Pbt.check block."
      end

      def validate_option_keys!(options)
        allowed = Configuration.members + RUNNER_ONLY_OPTIONS
        unknown = options.keys - allowed
        return if unknown.empty?

        raise Pbt::InvalidConfiguration, "unknown option(s): #{unknown.map(&:inspect).join(", ")}"
      end

      def validate_examples_and_path_options!(examples:, path:, options:)
        if !examples.nil? && !path.nil?
          raise Pbt::InvalidConfiguration, "examples and path cannot be used together"
        end

        if !examples.nil? && !examples.is_a?(Array)
          raise Pbt::InvalidConfiguration, "examples must be an Array or nil, got #{examples.class}"
        end

        unless path.nil?
          unless path.is_a?(String) && PATH_PATTERN.match?(path)
            raise Pbt::InvalidConfiguration,
              "path must be a colon-separated string of non-negative integers (e.g. \"0:1:2\"), got #{path.inspect}"
          end

          unless options.key?(:seed)
            raise Pbt::InvalidConfiguration, "path replay requires an explicit seed: option in the same call"
          end
        end
      end

      def validate_examples_for_property!(property, examples:)
        return if examples.nil? || !property.respond_to?(:validate_example!)

        examples.each_with_index do |example, index|
          property.validate_example!(example, index: index)
        end
      end

      def resolve_worker_compatibility!(property, config, options)
        if property.respond_to?(:stateful?) && property.stateful?
          if options.key?(:worker) && config[:worker] == :ractor
            raise Pbt::InvalidConfiguration, "Pbt.stateful does not support worker: :ractor. Use worker: :none instead."
          end

          config[:worker] = :none unless options.key?(:worker)
        elsif property.respond_to?(:hooks?) && property.hooks?
          if options.key?(:worker) && config[:worker] == :ractor
            raise Pbt::InvalidConfiguration,
              "Lifecycle hooks (before/after/around) do not support worker: :ractor. Use worker: :none instead."
          end

          config[:worker] = :none unless options.key?(:worker)
        end
      end

      def effective_max_shrink_attempts(config)
        config[:no_shrink] ? 0 : config[:max_shrinks]
      end

      # If using Ractor, some extra configurations are available and they need to be set up.
      #
      # - `:thread_report_on_exception`
      #   So many exception reports happen in Ractor and a console gets too messy. Suppress them to avoid that.
      #
      # @param config [Hash] Configuration parameters.
      # @param property [Property]
      # @param block [Proc]
      def setup_for_ractor(config, property, &block)
        if config[:worker] == :ractor
          original_report_on_exception = Thread.report_on_exception
          Thread.report_on_exception = config[:thread_report_on_exception]
        end

        yield
      ensure
        if config[:worker] == :ractor
          Thread.report_on_exception = original_report_on_exception
        end
      end

      def run_standard(property, examples, config, deadline, outer_scopes: nil)
        run_execution = Reporter::RunExecution.new(config[:verbose])
        Check.mark_property_consumed_in_scopes(property, outer_scopes)

        if examples && !examples.empty?
          stopped = run_examples(property, examples, config, run_execution, deadline)
          return run_execution if stopped
        end

        initial_values = toss(property, config[:seed])
        run_it(property, initial_values, config, deadline: deadline, run_execution: run_execution)
      end

      def run_examples(property, examples, config, run_execution, deadline)
        examples.each_with_index do |example, index|
          if index > 0 && deadline_reached?(deadline)
            error = TimeoutError.new(
              "Property timed out after #{config[:timeout]}s during examples (#{index}/#{examples.size} completed)"
            )
            run_execution.record_timeout(error)
            return true
          end

          test_case = Case.new(val: example, index: index)
          status = execute_single_case(property, test_case, worker: config[:worker])
          case status
          when :success
            run_execution.record_success(test_case)
          when :skip
            run_execution.record_skip
          when :failure
            run_execution.record_example_failure(test_case)
            return true
          end
        end
        false
      end

      def run_with_path(property, path, config, deadline, outer_scopes: nil)
        segments = path.split(":").map(&:to_i)
        run_execution = Reporter::RunExecution.new(config[:verbose])
        run_execution.seed_path_prefix(segments)

        raw_value = advance_initial_path_value(property, segments[0], config, deadline)
        return record_path_timeout(run_execution, config, path) if raw_value.equal?(PATH_TIMEOUT_SENTINEL)

        current_case = build_case(raw_value, segments[0])
        seen_bare = {}
        replay_status, current_case, initial_stateful_failure = replay_path_segments(
          property, current_case, segments, path, config, deadline, run_execution, seen_bare, outer_scopes
        )
        return record_path_timeout(run_execution, config, path) if replay_status == :timeout
        return run_execution if replay_status == :stopped

        advanced_along_path = segments.size > 1 || segments[0].positive?
        return record_path_timeout(run_execution, config, path) if advanced_along_path && deadline_reached?(deadline)

        execute_replayed_target(
          property, current_case, path, config, deadline, run_execution, seen_bare, initial_stateful_failure, outer_scopes
        )
      end

      PATH_TIMEOUT_SENTINEL = Object.new.freeze
      RUNNER_EXHAUSTED_SENTINEL = Object.new.freeze
      private_constant :PATH_TIMEOUT_SENTINEL, :RUNNER_EXHAUSTED_SENTINEL

      def deadline_reached?(deadline)
        !deadline.nil? && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end

      def record_path_timeout(run_execution, config, path)
        run_execution.record_timeout(
          TimeoutError.new("Property timed out after #{config[:timeout]}s while replaying path #{path.inspect}")
        )
        run_execution
      end

      def advance_initial_path_value(property, initial_index, config, deadline)
        stream = toss(property, config[:seed])
        raw_value = nil
        (initial_index + 1).times do |i|
          return PATH_TIMEOUT_SENTINEL if i > 0 && deadline_reached?(deadline)

          raw_value = stream.next
        end
        raw_value
      end

      def replay_path_segments(property, current_case, segments, path, config, deadline, run_execution, seen_bare, outer_scopes)
        initial_stateful_failure = nil

        segments[1..].each_with_index do |target_idx, depth|
          return [:timeout, current_case, initial_stateful_failure] if deadline_reached?(deadline)

          if property.respond_to?(:shrink_case)
            step_status, next_enum, initial_stateful_failure = step_stateful_path_segment(
              property, current_case, depth, segments, path, config, run_execution, initial_stateful_failure, outer_scopes
            )
            return [:stopped, current_case, initial_stateful_failure] if step_status == :stopped
          else
            next_enum = next_stateless_path_enumerator(property, current_case, seen_bare)
          end

          raw_candidate = advance_enumerator_to_index!(next_enum, target_idx, path: path, depth: depth + 1, deadline: deadline)
          return [:timeout, current_case, initial_stateful_failure] if raw_candidate.equal?(PATH_TIMEOUT_SENTINEL)

          current_case = build_case(raw_candidate, target_idx)
        end

        [:ok, current_case, initial_stateful_failure]
      end

      def step_stateful_path_segment(
        property,
        current_case,
        depth,
        segments,
        path,
        config,
        run_execution,
        initial_stateful_failure,
        outer_scopes
      )
        Check.mark_property_consumed_in_scopes(property, outer_scopes)
        status = execute_single_case(property, current_case, worker: config[:worker])
        unless status == :failure
          raise Pbt::InvalidConfiguration,
            "path #{path.inspect} could not be replayed past depth #{depth} because the intermediate " \
            "stateful run no longer fails (use property.replay(counterexample) to re-verify a minimized Run directly)"
        end

        if stateful_teardown_failure?(current_case.exception)
          run_execution.seed_path_prefix(segments[0..depth])
          run_execution.record_failure(current_case)
          return [:stopped, nil, initial_stateful_failure]
        end

        if depth.zero?
          initial_stateful_failure = current_case.exception
        elsif mismatched_stateful_failure?(property, initial_stateful_failure, current_case.exception)
          raise Pbt::InvalidConfiguration,
            "path #{path.inspect} could not be replayed past depth #{depth} because the intermediate " \
            "stateful run failed with a different failure signature (use property.replay(counterexample) to re-verify a minimized Run directly)"
        end

        [:ok, property.shrink_case(current_case), initial_stateful_failure]
      end

      def next_stateless_path_enumerator(property, current_case, seen_bare)
        return current_case.sample.shrink if current_case.sample

        begin
          seen_bare[current_case.val] = true
        rescue
          nil
        end
        filter_seen_bare(property.shrink(current_case.val), seen_bare)
      end

      def execute_replayed_target(
        property,
        current_case,
        path,
        config,
        deadline,
        run_execution,
        seen_bare,
        initial_stateful_failure,
        outer_scopes
      )
        Check.mark_property_consumed_in_scopes(property, outer_scopes)
        status = execute_single_case(property, current_case, worker: config[:worker])
        if status == :skip
          raise Pbt::InvalidConfiguration,
            "replayed path #{path.inspect} was skipped by Pbt.assume and did not execute"
        end
        if status == :success
          run_execution.record_success(current_case)
          return run_execution
        end

        if mismatched_stateful_failure?(property, initial_stateful_failure, current_case.exception)
          raise Pbt::InvalidConfiguration,
            "path #{path.inspect} could not be replayed because the target stateful run failed with a different " \
            "failure signature than the initial run (use property.replay(counterexample) to re-verify a minimized Run directly)"
        end

        continue_shrinking_from_path(
          property, current_case, config, deadline, run_execution, seen_bare, initial_stateful_failure
        )
      end

      def continue_shrinking_from_path(
        property,
        current_case,
        config,
        deadline,
        run_execution,
        seen_bare,
        initial_stateful_failure
      )
        runner = Check::RunnerIterator.new(
          [].each,
          property,
          config[:verbose],
          max_shrink_attempts: effective_max_shrink_attempts(config),
          no_shrink: config[:no_shrink],
          deadline: deadline,
          timeout: config[:timeout],
          run_execution: run_execution,
          seen_bare_failures: seen_bare,
          initial_failure: initial_stateful_failure
        )
        runner.handle_result(current_case)
        run_iterator_loop(property, runner, config)
        runner.run_execution
      end

      def stateful_teardown_failure?(error)
        error.is_a?(Pbt::Stateful::StepFailure) && error.teardown_error
      end

      def mismatched_stateful_failure?(property, initial_failure, current_error)
        return false unless initial_failure && property.respond_to?(:same_failure?)
        return false if stateful_teardown_failure?(current_error)

        !property.same_failure?(initial_failure, current_error)
      end

      def advance_enumerator_to_index!(enum, target_idx, path:, depth:, deadline: nil)
        count = 0
        raw = nil
        (target_idx + 1).times do |i|
          return PATH_TIMEOUT_SENTINEL if i > 0 && deadline_reached?(deadline)

          raw = enum.next
          count += 1
        end
        raw
      rescue StopIteration
        raise Pbt::InvalidConfiguration,
          "path #{path.inspect} out of range at depth #{depth}: index #{target_idx} (#{count} candidate(s) available)"
      end

      def filter_seen_bare(enum, seen_bare)
        Enumerator.new do |y|
          enum.each do |candidate|
            seen = begin
              seen_bare.key?(candidate)
            rescue
              false
            end
            next if seen

            y << candidate
          end
        end
      end

      def execute_single_case(property, test_case, worker:)
        run_case_for_worker(property, test_case, worker)
        :success
      rescue PreconditionNotMet
        :skip
      rescue *FATAL_EXCEPTIONS
        raise
      rescue Exception => e # standard:disable Lint/RescueException
        handle_case_exception(test_case, e, worker: worker)
      end

      def run_case_for_worker(property, test_case, worker)
        case worker
        in :none
          property.run(prepare_sequential_input(property, test_case.val))
        in :ractor
          wait_ractor_result(property.run_in_ractor(test_case.val))
        end
      end

      def prepare_sequential_input(property, input)
        stateful = property.respond_to?(:stateful?) && property.stateful?
        stateful ? input : detach_for_predicate(input)
      end

      def handle_case_exception(test_case, error, worker:)
        cause = (worker == :ractor) ? unwrap_ractor_exception(error) : error
        return :skip if cause.is_a?(PreconditionNotMet)
        raise cause if fatal_or_internal_error?(cause)

        test_case.exception = cause
        :failure
      end

      def fatal_or_internal_error?(error)
        FATAL_EXCEPTIONS.any? { |klass| error.is_a?(klass) } || internal_config_error?(error)
      end

      # Run the property test for each value.
      #
      # @param property [Property] Property to test.
      # @param source_values [Enumerator] Infinite enumerator of values to test.
      # @param config [Hash] Configuration parameters.
      # @return [RunExecution] Result of the test.
      def run_it(property, source_values, config, deadline: nil, run_execution: nil)
        max_skips = config[:max_skips].nil? ? config[:num_runs] * 10 : config[:max_skips]
        max_batch_size = (config[:worker] == :ractor && deadline) ? RACTOR_TIMEOUT_CHUNK_SIZE : nil
        runner = Check::RunnerIterator.new(
          source_values,
          property,
          config[:verbose],
          target_runs: config[:num_runs],
          max_skips: max_skips,
          max_shrink_attempts: effective_max_shrink_attempts(config),
          no_shrink: config[:no_shrink],
          deadline: deadline,
          timeout: config[:timeout],
          max_batch_size: max_batch_size,
          run_execution: run_execution
        )
        run_iterator_loop(property, runner, config)
        runner.run_execution
      end

      def run_iterator_loop(property, runner, config)
        while runner.has_next?
          case config[:worker]
          in :none
            run_it_in_sequential(property, runner)
          in :ractor
            run_it_in_ractors(property, runner)
          end
        end
      end

      # @param property [Property] Property to test.
      # @param runner [RunnerIterator]
      # @return [void]
      def run_it_in_sequential(property, runner)
        local_index = 0
        loop do
          break if runner.check_deadline!(allow_first_case: true)

          raw_value = next_runner_value(runner)
          break if raw_value.equal?(RUNNER_EXHAUSTED_SENTINEL)
          break if runner.check_deadline!(allow_first_case: true)

          test_case = build_case(raw_value, runner.case_index(local_index))
          local_index += 1
          status = execute_single_case(property, test_case, worker: :none)
          break if record_runner_case_status(runner, test_case, status)
        end
      end

      # @param property [Property] Property to test.
      # @param runner [RunnerIterator]
      # @return [void]
      def run_it_in_ractors(property, runner)
        was_shrinking = runner.shrinking?
        max_launch = ractor_launch_limit(runner, was_shrinking)
        launched, generation_error = launch_ractor_batch(property, runner, max_launch)
        stopped, evaluated_count = collect_ractor_batch_results(launched, runner)
        finalize_ractor_shrink_batch(runner, launched.size, evaluated_count, stopped) if was_shrinking
        raise generation_error if generation_error && !stopped
      end

      def next_runner_value(runner)
        runner.next_value
      rescue StopIteration
        RUNNER_EXHAUSTED_SENTINEL
      end

      def record_runner_case_status(runner, test_case, status)
        if status == :skip
          runner.handle_skip
        else
          runner.handle_result(test_case)
        end
      end

      def ractor_launch_limit(runner, was_shrinking)
        limit = runner.remaining_shrink_attempts
        return limit unless was_shrinking && runner.deadline?
        return RACTOR_TIMEOUT_CHUNK_SIZE if limit.nil?

        [limit, RACTOR_TIMEOUT_CHUNK_SIZE].min
      end

      def launch_ractor_batch(property, runner, max_launch)
        launched = []
        generation_error = nil
        local_index = 0

        begin
          loop do
            break if ractor_batch_capped?(launched, max_launch, runner)

            raw_value = next_runner_value(runner)
            break if raw_value.equal?(RUNNER_EXHAUSTED_SENTINEL)
            break if stop_ractor_launch_on_deadline?(launched, runner)

            test_case = build_case(raw_value, runner.case_index(local_index))
            local_index += 1
            test_case.ractor = property.run_in_ractor(test_case.val)
            launched << test_case
          end
        rescue *FATAL_EXCEPTIONS
          raise
        rescue Exception => e # standard:disable Lint/RescueException
          raise if internal_config_error?(e)
          generation_error = e
        end

        [launched, generation_error]
      end

      def ractor_batch_capped?(launched, max_launch, runner)
        return true if max_launch && launched.size >= max_launch

        !launched.empty? && runner.deadline_exceeded?
      end

      def stop_ractor_launch_on_deadline?(launched, runner)
        return false unless runner.deadline_exceeded?

        if launched.empty?
          return false if runner.allow_first_initial_case?

          runner.check_deadline!(allow_first_case: true)
        end
        true
      end

      def collect_ractor_batch_results(launched, runner)
        stopped = false
        evaluated_count = 0

        launched.each do |test_case|
          evaluated_count += 1
          status = await_ractor_case(test_case)
          if record_runner_case_status(runner, test_case, status)
            stopped = true
            break
          end
        end

        [stopped, evaluated_count]
      end

      def await_ractor_case(test_case)
        wait_ractor_result(test_case.ractor)
        :success
      rescue => e
        handle_case_exception(test_case, e, worker: :ractor)
      end

      def finalize_ractor_shrink_batch(runner, launched_size, evaluated_count, stopped)
        if stopped
          unaccounted = launched_size - evaluated_count
          runner.account_ractor_overflow_attempts(unaccounted) if unaccounted.positive?
        else
          runner.advance_shrink_level_offset(evaluated_count)
        end
      end

      def build_case(value, index)
        if value.is_a?(Arbitrary::Sample)
          Case.new(val: Arbitrary::RngArbitrary.rewind(value.value), sample: value, index: index)
        else
          Case.new(val: Arbitrary::RngArbitrary.rewind(value), index: index)
        end
      end

      # Detach standard mutable containers before passing a generated input to a sequential predicate
      # so in-place mutations inside the predicate cannot corrupt shrinking, counterexample reporting,
      # or `path:` direct replay.
      def detach_for_predicate(val)
        ValueGraph.transform(
          val,
          preserve_frozen: true,
          copy_frozen_containers: false,
          descend_data: false
        ) do |node, _cache|
          if node.is_a?(String)
            node.frozen? ? node : node.dup
          else
            ValueGraph::CONTINUE
          end
        end
      end

      # Ractor errors can wrap the original exception in a `cause` (e.g. `Ractor::RemoteError`).
      # If no cause exists, keep the original exception instance.
      #
      # @param error [Exception]
      # @return [Exception]
      def unwrap_ractor_exception(error)
        error.cause || error
      end

      def internal_config_error?(error)
        error.is_a?(Pbt::InvalidConfiguration) && error.instance_variable_get(:@__pbt_internal_config_error)
      end

      # Ruby 4 removed Ractor#take in favor of Ractor#value.
      #
      # @param ractor [Ractor]
      # @return [Object]
      def wait_ractor_result(ractor)
        if ractor.respond_to?(:value)
          ractor.value
        else
          ractor.take
        end
      end
    end
  end
end
