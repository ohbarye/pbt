# frozen_string_literal: true

require "delegate"
require "pbt/reporter/run_execution"

module Pbt
  module Check
    # This class is an iterator of the generated/shrunken values.
    #
    # @private
    # @!attribute [r] run_execution [Reporter::RunExecution]
    class RunnerIterator < DelegateClass(Array)
      DEFAULT_MAX_SHRINK_STEPS = 10_000
      private_constant :DEFAULT_MAX_SHRINK_STEPS

      attr_reader :run_execution

      # @param source_values [Enumerator] Enumerator of generated values by arbitrary.
      # @param property [Property] Property to test. This is used to shrink the failed case.
      # @param verbose [Boolean] Controls the verbosity of the output.
      # @param target_runs [Integer, nil] Number of non-skipped random runs to complete before stopping.
      # @param max_skips [Integer, nil] Maximum number of skipped initial runs allowed via `Pbt.assume`.
      # @param max_shrink_steps [Integer] Safety cap on accepted shrink transitions when `max_shrink_attempts` is `nil`.
      # @param max_shrink_attempts [Integer, nil] Maximum total shrink candidate evaluations after a failure.
      # @param no_shrink [Boolean] Whether shrinking was disabled via `no_shrink: true`.
      # @param deadline [Float, nil] Monotonic clock deadline in seconds, or `nil`.
      # @param timeout [Numeric, nil] Configured timeout duration for error messages.
      # @param max_batch_size [Integer, nil] Optional cap on initial batch size (used for Ractor timeout chunking).
      # @param run_execution [Reporter::RunExecution, nil] Optional existing execution state (e.g. after `examples:`).
      # @param seen_bare_failures [Hash, nil] Optional pre-populated seen bare failure map (e.g. from `path:` replay).
      # @param initial_failure [Exception, nil] Optional initial failure exception (e.g. from stateful `path:` replay).
      def initialize(
        source_values,
        property,
        verbose,
        target_runs: nil,
        max_skips: nil,
        max_shrink_steps: DEFAULT_MAX_SHRINK_STEPS,
        max_shrink_attempts: nil,
        no_shrink: false,
        deadline: nil,
        timeout: nil,
        max_batch_size: nil,
        run_execution: nil,
        seen_bare_failures: nil,
        initial_failure: nil
      )
        @run_execution = run_execution || Reporter::RunExecution.new(verbose)
        @property = property
        @source_stream = source_values
        @target_runs = target_runs
        @max_skips = max_skips
        @max_shrink_steps = max_shrink_steps
        @max_shrink_attempts = max_shrink_attempts
        @no_shrink = no_shrink
        @deadline = deadline
        @timeout = timeout
        @max_batch_size = max_batch_size
        @shrink_steps = 0
        @shrink_attempts = 0
        @random_successes = 0
        @random_skips = 0
        @seen_bare_failures = seen_bare_failures ? seen_bare_failures.dup : {}
        @initial_failure = initial_failure
        @initial_offset = 0
        @shrink_level_offset = 0
        @shrink_stopped = false
        @next_values = @target_runs ? next_initial_batch(@target_runs) : source_values
        enumerator = Enumerator.new do |y|
          loop do
            y.yield @next_values.next
          end
        end
        super(enumerator) # delegate `#each` and etc. to enumerator
      end

      # @return [Boolean]
      def shrinking?
        !@initial_failure.nil?
      end

      # @return [Boolean]
      def shrink_budget_exhausted?
        return false unless shrinking?

        if !@max_shrink_attempts.nil?
          @shrink_attempts >= @max_shrink_attempts
        else
          @shrink_steps >= @max_shrink_steps
        end
      end

      # Remaining shrink attempt budget when `max_shrink_attempts` is configured, or `nil` if unbounded.
      #
      # @return [Integer, nil]
      def remaining_shrink_attempts
        return nil unless shrinking? && !@max_shrink_attempts.nil?

        [@max_shrink_attempts - @shrink_attempts, 0].max
      end

      # Account for shrink candidates already launched in a Ractor batch after an earlier candidate stopped the batch.
      #
      # @param count [Integer]
      # @return [void]
      def account_ractor_overflow_attempts(count)
        return unless shrinking? && count.positive?

        @shrink_attempts += count
      end

      # Pull the next value from the active batch without using `#each` (avoids dropping an item on early break).
      #
      # @return [Object]
      # @raise [StopIteration]
      def next_value
        @next_values.next
      end

      # @return [Boolean]
      def deadline?
        !@deadline.nil?
      end

      # @return [Boolean]
      def allow_first_initial_case?
        !shrinking? && @run_execution.num_successes.zero? && @run_execution.num_skips.zero?
      end

      # @return [Boolean]
      def deadline_exceeded?
        !@deadline.nil? && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @deadline
      end

      # Check deadline before running a case and record timeout state if expired.
      #
      # @param allow_first_case [Boolean] Allow running at least one case when no runs/examples have executed yet.
      # @return [Boolean] true if execution should stop due to timeout
      def check_deadline!(allow_first_case: false)
        return false unless deadline_exceeded?

        if shrinking?
          @run_execution.record_stop_reason(:timeout)
          @shrink_stopped = true
          @next_values = [].each
          return true
        end

        return false if @target_runs && @random_successes >= @target_runs
        return false if allow_first_case && @run_execution.num_successes.zero? && @run_execution.num_skips.zero?

        run_label = (@run_execution.num_successes > @random_successes) ? "random run(s)" : "run(s)"
        error = TimeoutError.new(
          "Property timed out after #{@timeout}s (#{@random_successes}/#{@target_runs} #{run_label} completed)"
        )
        @run_execution.record_timeout(error)
        @next_values = [].each
        true
      end

      # Check if there is a next value to test.
      # If there is no next value, it returns false. Otherwise true.
      #
      # @return [Boolean]
      def has_next?
        return false if stopped_before_peek?

        @next_values.peek
        true
      rescue StopIteration
        refill_initial_batch?
      end

      # Map a pass-local index to the stream index during initial runs, or keep local index during shrinking.
      #
      # @param local_index [Integer]
      # @return [Integer]
      def case_index(local_index)
        (@target_runs && @initial_failure.nil?) ? (@initial_offset + local_index) : (@shrink_level_offset + local_index)
      end

      # Advance the shrink-level offset when a Ractor pass evaluates a partial chunk of candidates.
      #
      # @param count [Integer]
      # @return [void]
      def advance_shrink_level_offset(count)
        @shrink_level_offset += count if shrinking?
      end

      # Handle a case discarded by `Pbt.assume`.
      # During shrinking, skipped candidates count toward `max_shrink_attempts` (when set)
      # without counting toward `max_skips`.
      #
      # @return [Boolean] whether execution should stop
      def handle_skip
        if shrinking?
          @shrink_attempts += 1
          return stop_if_shrink_budget_exhausted?
        end

        @random_skips += 1
        @run_execution.record_skip
        if @max_skips && @random_skips > @max_skips
          error = TooManySkipsError.new(
            "Too many skipped runs: #{@random_skips} skip(s) while attempting #{@target_runs} run(s) (#{@random_successes} passed)"
          )
          @run_execution.record_too_many_skips(error)
          return true
        end

        false
      end

      # Handle result of a test.
      # When a test is successful, it records the success and returns false.
      # When a test fails with an accepted failure, it records the failure, sets up the next shrink values,
      # and returns true. When a shrink candidate fails with an unrelated error according to `property#same_failure?`,
      # it is ignored and returns false so shrinking continues on the current level.
      # Properties implementing `shrink_case(c)` must return an `Enumerator` (since `#has_next?` calls `#peek`).
      #
      # @param c [Case]
      # @return [Boolean] whether the failure was accepted (or budget exhausted during shrinking)
      def handle_result(c)
        was_shrinking = shrinking?
        @shrink_attempts += 1 if was_shrinking
        return handle_success(c, was_shrinking) unless c.exception

        handle_failure(c, was_shrinking)
      end

      private

      def stopped_before_peek?
        return true if @run_execution.too_many_skips? || @run_execution.timed_out? || @shrink_stopped

        if shrinking?
          return stop_shrinking!(@no_shrink ? :no_shrink : :max_shrinks) if shrink_budget_exhausted?

          return check_deadline!
        end

        return true if initial_runs_completed?

        check_deadline!(allow_first_case: true)
      end

      def initial_runs_completed?
        !@target_runs.nil? && @random_successes >= @target_runs
      end

      def refill_initial_batch?
        return false unless @target_runs && @initial_failure.nil?

        remaining = @target_runs - @random_successes
        return false unless remaining.positive?
        return false if check_deadline!(allow_first_case: true)

        @next_values = next_initial_batch(remaining)
        @next_values.peek
        true
      end

      def handle_success(test_case, was_shrinking)
        @random_successes += 1 unless was_shrinking
        @run_execution.record_success(test_case)
        was_shrinking ? stop_if_shrink_budget_exhausted? : false
      end

      def handle_failure(test_case, was_shrinking)
        error = test_case.exception
        is_cleanup_error = error.is_a?(Pbt::CleanupError)

        if was_shrinking
          return stop_shrinking!(:cleanup_error) if reject_shrink_cleanup_error?(error, is_cleanup_error)
          return stop_if_shrink_budget_exhausted? if unrelated_shrink_failure?(error, is_cleanup_error)
        end

        @initial_failure ||= error
        @run_execution.record_failure(test_case)
        @shrink_steps += 1 if was_shrinking

        return stop_after_cleanup_error!(was_shrinking) if is_cleanup_error
        return stop_after_shrink_budget!(test_case) if shrink_limit_reached?

        @shrink_level_offset = 0
        @next_values = shrink_candidates_for(test_case)
        true
      end

      def reject_shrink_cleanup_error?(error, is_cleanup_error)
        return false unless is_cleanup_error

        # Do not mask the real counterexample with a cleanup-only or unrelated failure introduced on a smaller candidate.
        error.primary_error.nil? || !matching_failure?(error.primary_error)
      end

      def unrelated_shrink_failure?(error, is_cleanup_error)
        !is_cleanup_error && !matching_failure?(error)
      end

      def matching_failure?(candidate_error)
        !@property.respond_to?(:same_failure?) || @property.same_failure?(@initial_failure, candidate_error)
      end

      def stop_after_cleanup_error!(was_shrinking)
        reason =
          if @no_shrink
            :no_shrink
          elsif was_shrinking
            :cleanup_error
          end
        stop_shrinking!(reason)
      end

      def shrink_limit_reached?
        if @max_shrink_attempts.nil?
          @shrink_steps >= @max_shrink_steps
        else
          @shrink_attempts >= @max_shrink_attempts
        end
      end

      def stop_after_shrink_budget!(test_case)
        reason =
          if @no_shrink
            :no_shrink
          elsif @max_shrink_attempts.nil? || @max_shrink_attempts.zero?
            has_shrink_candidates_for?(test_case) ? :max_shrinks : nil
          else
            :max_shrinks
          end
        stop_shrinking!(reason)
      end

      def stop_shrinking!(reason = nil)
        @run_execution.record_stop_reason(reason) if reason
        @shrink_stopped = true
        @next_values = [].each
        true
      end

      def shrink_candidates_for(test_case)
        if @property.respond_to?(:shrink_case)
          @property.shrink_case(test_case)
        elsif test_case.sample
          test_case.sample.shrink
        else
          mark_bare_seen(test_case.val)
          filter_seen_bare_candidates(@property.shrink(test_case.val))
        end
      end

      def has_shrink_candidates_for?(test_case)
        shrink_candidates_for(test_case).peek
        true
      rescue StopIteration
        false
      end

      def stop_if_shrink_budget_exhausted?
        return false unless shrink_budget_exhausted?

        stop_shrinking!(:max_shrinks)
      end

      def mark_bare_seen(value)
        @seen_bare_failures[value] = true
      rescue
        nil
      end

      def bare_seen?(value)
        @seen_bare_failures.key?(value)
      rescue
        false
      end

      def filter_seen_bare_candidates(enum)
        Enumerator.new do |y|
          enum.each do |candidate|
            next if bare_seen?(candidate)

            y << candidate
          end
        end
      end

      def next_initial_batch(count)
        batch_count = @max_batch_size ? [count, @max_batch_size].min : count
        @initial_offset = @random_successes + @random_skips
        Enumerator.new(batch_count) do |y|
          batch_count.times do
            y.yield @source_stream.next
          end
        end
      end
    end
  end
end
