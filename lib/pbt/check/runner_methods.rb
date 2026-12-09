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
          if deadline && index > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            error = TimeoutError.new(
              "Property timed out after #{config[:timeout]}s during examples (#{index}/#{examples.size} completed)"
            )
            run_execution.record_timeout(error)
            return true
          end

          c = Case.new(val: example, index: index)
          status = execute_single_case(property, c, config)
          case status
          when :success
            run_execution.record_success(c)
          when :skip
            run_execution.record_skip
          when :failure
            run_execution.record_example_failure(c)
            return true
          end
        end
        false
      end

      def run_with_path(property, path, config, deadline, outer_scopes: nil)
        segments = path.split(":").map(&:to_i)
        run_execution = Reporter::RunExecution.new(config[:verbose])
        run_execution.seed_path_prefix(segments)

        stream = toss(property, config[:seed])
        initial_index = segments[0]
        raw_value = nil
        (initial_index + 1).times do |i|
          if deadline && i > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            run_execution.record_timeout(
              TimeoutError.new("Property timed out after #{config[:timeout]}s while replaying path #{path.inspect}")
            )
            return run_execution
          end
          raw_value = stream.next
        end
        current_case = build_case(raw_value, initial_index)
        seen_bare = {}
        initial_stateful_failure = nil

        segments[1..].each_with_index do |target_idx, depth|
          if deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            run_execution.record_timeout(
              TimeoutError.new("Property timed out after #{config[:timeout]}s while replaying path #{path.inspect}")
            )
            return run_execution
          end

          if property.respond_to?(:shrink_case)
            Check.mark_property_consumed_in_scopes(property, outer_scopes)
            status = execute_single_case(property, current_case, config)
            unless status == :failure
              raise Pbt::InvalidConfiguration,
                "path #{path.inspect} could not be replayed past depth #{depth} because the intermediate " \
                "stateful run no longer fails (use property.replay(counterexample) to re-verify a minimized Run directly)"
            end

            if current_case.exception.is_a?(Pbt::Stateful::StepFailure) && current_case.exception.teardown_error
              run_execution.seed_path_prefix(segments[0..depth])
              run_execution.record_failure(current_case)
              return run_execution
            end

            if depth.zero?
              initial_stateful_failure = current_case.exception
            elsif initial_stateful_failure && property.respond_to?(:same_failure?) &&
                !property.same_failure?(initial_stateful_failure, current_case.exception)
              raise Pbt::InvalidConfiguration,
                "path #{path.inspect} could not be replayed past depth #{depth} because the intermediate " \
                "stateful run failed with a different failure signature (use property.replay(counterexample) to re-verify a minimized Run directly)"
            end

            next_enum = property.shrink_case(current_case)
          elsif current_case.sample
            next_enum = current_case.sample.shrink
          else
            begin
              seen_bare[current_case.val] = true
            rescue
              nil
            end
            next_enum = filter_seen_bare(property.shrink(current_case.val), seen_bare)
          end

          raw_candidate = advance_enumerator_to_index!(next_enum, target_idx, path: path, depth: depth + 1, deadline: deadline)
          if raw_candidate.equal?(PATH_TIMEOUT_SENTINEL)
            run_execution.record_timeout(
              TimeoutError.new("Property timed out after #{config[:timeout]}s while replaying path #{path.inspect}")
            )
            return run_execution
          end
          current_case = build_case(raw_candidate, target_idx)
        end

        if deadline && (segments.size > 1 || initial_index > 0) && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          run_execution.record_timeout(
            TimeoutError.new("Property timed out after #{config[:timeout]}s while replaying path #{path.inspect}")
          )
          return run_execution
        end

        Check.mark_property_consumed_in_scopes(property, outer_scopes)
        status = execute_single_case(property, current_case, config)
        if status == :skip
          raise Pbt::InvalidConfiguration,
            "replayed path #{path.inspect} was skipped by Pbt.assume and did not execute"
        end
        if status == :success
          run_execution.record_success(current_case)
          return run_execution
        end

        if initial_stateful_failure && property.respond_to?(:same_failure?) &&
            !(current_case.exception.is_a?(Pbt::Stateful::StepFailure) && current_case.exception.teardown_error) &&
            !property.same_failure?(initial_stateful_failure, current_case.exception)
          raise Pbt::InvalidConfiguration,
            "path #{path.inspect} could not be replayed because the target stateful run failed with a different " \
            "failure signature than the initial run (use property.replay(counterexample) to re-verify a minimized Run directly)"
        end

        max_shrink_attempts = effective_max_shrink_attempts(config)
        runner = Check::RunnerIterator.new(
          [].each,
          property,
          config[:verbose],
          max_shrink_attempts: max_shrink_attempts,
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

      PATH_TIMEOUT_SENTINEL = Object.new.freeze
      private_constant :PATH_TIMEOUT_SENTINEL

      def advance_enumerator_to_index!(enum, target_idx, path:, depth:, deadline: nil)
        count = 0
        raw = nil
        (target_idx + 1).times do |i|
          if deadline && i > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            return PATH_TIMEOUT_SENTINEL
          end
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

      def execute_single_case(property, c, config)
        case config[:worker]
        in :none
          run_val = (property.respond_to?(:stateful?) && property.stateful?) ? c.val : detach_for_predicate(c.val)
          property.run(run_val)
          :success
        in :ractor
          ractor = property.run_in_ractor(c.val)
          wait_ractor_result(ractor)
          :success
        end
      rescue PreconditionNotMet
        :skip
      rescue *FATAL_EXCEPTIONS
        raise
      rescue Exception => e # standard:disable Lint/RescueException
        cause = (config[:worker] == :ractor) ? unwrap_ractor_exception(e) : e
        return :skip if cause.is_a?(PreconditionNotMet)
        raise cause if FATAL_EXCEPTIONS.any? { |klass| cause.is_a?(klass) }
        raise cause if internal_config_error?(cause)

        c.exception = cause
        :failure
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

          val = begin
            runner.next_value
          rescue StopIteration
            break
          end

          break if runner.check_deadline!(allow_first_case: true)

          c = build_case(val, runner.case_index(local_index))
          local_index += 1
          skipped = false
          run_val = (property.respond_to?(:stateful?) && property.stateful?) ? c.val : detach_for_predicate(c.val)
          begin
            property.run(run_val)
          rescue PreconditionNotMet
            skipped = true
          rescue *FATAL_EXCEPTIONS
            raise
          # Catch all other exceptions including RSpec's ExpectationNotMet (It inherits Exception).
          rescue Exception => e # standard:disable Lint/RescueException:
            raise if internal_config_error?(e)
            c.exception = e
          end

          if skipped
            break if runner.handle_skip
          elsif runner.handle_result(c)
            break # Ignore the rest of the cases when failure is accepted or budget exhausted.
          end
        end
      end

      # @param property [Property] Property to test.
      # @param runner [RunnerIterator]
      # @return [void]
      def run_it_in_ractors(property, runner)
        launched = []
        generation_error = nil
        was_shrinking = runner.shrinking?
        shrink_limit = runner.remaining_shrink_attempts
        max_launch = shrink_limit
        if was_shrinking && runner.deadline? && (max_launch.nil? || max_launch > RACTOR_TIMEOUT_CHUNK_SIZE)
          max_launch = RACTOR_TIMEOUT_CHUNK_SIZE
        end

        begin
          local_index = 0
          loop do
            break if max_launch && launched.size >= max_launch
            break if !launched.empty? && runner.deadline_exceeded?

            val = begin
              runner.next_value
            rescue StopIteration
              break
            end

            if runner.deadline_exceeded? && (!launched.empty? || !runner.allow_first_initial_case?)
              runner.check_deadline!(allow_first_case: true) if launched.empty?
              break
            end

            c = build_case(val, runner.case_index(local_index))
            local_index += 1
            c.ractor = property.run_in_ractor(c.val)
            launched << c
          end
        rescue *FATAL_EXCEPTIONS
          raise
        rescue Exception => e # standard:disable Lint/RescueException
          raise if internal_config_error?(e)
          generation_error = e
        end

        stopped = false
        evaluated_count = 0
        launched.each do |c|
          evaluated_count += 1
          skipped = false
          begin
            wait_ractor_result(c.ractor)
          rescue => e
            cause = unwrap_ractor_exception(e)
            if cause.is_a?(PreconditionNotMet)
              skipped = true
            else
              raise cause if FATAL_EXCEPTIONS.any? { |klass| cause.is_a?(klass) }
              raise cause if internal_config_error?(cause)
              c.exception = cause
            end
          end

          if skipped
            if runner.handle_skip
              stopped = true
              break
            end
          elsif runner.handle_result(c) # Ignore the rest of the cases when failure is accepted or budget exhausted.
            stopped = true
            break
          end
        end

        if was_shrinking
          if stopped
            unaccounted = launched.size - evaluated_count
            runner.account_ractor_overflow_attempts(unaccounted) if unaccounted.positive?
          else
            runner.advance_shrink_level_offset(evaluated_count)
          end
        end
        raise generation_error if generation_error && !stopped
      end

      def build_case(value, index)
        if value.is_a?(Arbitrary::Sample)
          Case.new(val: Arbitrary::RngArbitrary.rewind(value.value), sample: value, index: index)
        else
          Case.new(val: Arbitrary::RngArbitrary.rewind(value), index: index)
        end
      end

      STRUCT_MEMBERS_METHOD = ::Struct.instance_method(:members)
      STRUCT_AREF_METHOD = ::Struct.instance_method(:[])
      STRUCT_ASET_METHOD = ::Struct.instance_method(:[]=)
      private_constant :STRUCT_MEMBERS_METHOD, :STRUCT_AREF_METHOD, :STRUCT_ASET_METHOD

      # Detach standard mutable containers before passing a generated input to a sequential predicate
      # so in-place mutations inside the predicate cannot corrupt shrinking, counterexample reporting,
      # or `path:` direct replay.
      def detach_for_predicate(val, cache = nil)
        case val
        when String
          val.frozen? ? val : val.dup
        when Array
          return val if val.frozen? && val.empty?

          cache ||= {}.compare_by_identity
          return cache[val] if cache.key?(val)

          if val.frozen?
            changed = false
            mapped = val.map do |el|
              detached = detach_for_predicate(el, cache)
              changed ||= !detached.equal?(el)
              detached
            end
            unless changed
              cache[val] = val
              return val
            end

            mapped.freeze
            return cache[val] = mapped
          end

          copy = val.dup
          copy.clear
          cache[val] = copy
          val.each { |el| copy << detach_for_predicate(el, cache) }
          copy
        when Hash
          return val if val.frozen? && val.empty?

          cache ||= {}.compare_by_identity
          return cache[val] if cache.key?(val)

          copy = val.dup
          copy.clear
          cache[val] = copy
          changed = !val.frozen?
          val.each do |k, v|
            dk = detach_for_predicate(k, cache)
            dv = detach_for_predicate(v, cache)
            changed ||= !dk.equal?(k) || !dv.equal?(v)
            copy[dk] = dv
          end
          unless changed
            cache[val] = val
            return val
          end

          copy.freeze if val.frozen?
          copy
        when Set
          return val if val.frozen? && val.empty?

          cache ||= {}.compare_by_identity
          return cache[val] if cache.key?(val)

          copy = val.dup
          copy.clear
          cache[val] = copy
          changed = !val.frozen?
          val.each do |el|
            de = detach_for_predicate(el, cache)
            changed ||= !de.equal?(el)
            copy << de
          end
          unless changed
            cache[val] = val
            return val
          end

          copy.freeze if val.frozen?
          copy
        when Struct
          cache ||= {}.compare_by_identity
          return cache[val] if cache.key?(val)

          copy = val.dup
          cache[val] = copy
          changed = !val.frozen?
          STRUCT_MEMBERS_METHOD.bind_call(val).each do |member|
            orig = STRUCT_AREF_METHOD.bind_call(val, member)
            detached = detach_for_predicate(orig, cache)
            changed ||= !detached.equal?(orig)
            STRUCT_ASET_METHOD.bind_call(copy, member, detached)
          end
          unless changed
            cache[val] = val
            return val
          end

          copy.freeze if val.frozen?
          copy
        else
          val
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
