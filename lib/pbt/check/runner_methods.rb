# frozen_string_literal: true

require "pbt/check/runner_iterator"
require "pbt/check/tosser"
require "pbt/check/case"
require "pbt/reporter/run_details_reporter"

module Pbt
  module Check
    # Exceptions that must never be treated as property failures or swallowed during shrinking.
    FATAL_EXCEPTIONS = [SystemExit, SignalException, NoMemoryError].freeze

    # Module to be
    module RunnerMethods
      include Check::Tosser

      private :toss

      RACTOR_TIMEOUT_CHUNK_SIZE = 8
      private_constant :RACTOR_TIMEOUT_CHUNK_SIZE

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
        property = property.call
        config = Pbt.configuration.to_h.merge(options.to_h)
        Check.validate_config!(config)

        if property.respond_to?(:stateful?) && property.stateful?
          if options.key?(:worker) && config[:worker] == :ractor
            raise Pbt::InvalidConfiguration, "Pbt.stateful does not support worker: :ractor. Use worker: :none instead."
          end

          config[:worker] = :none unless options.key?(:worker)
        end

        deadline = config[:timeout] ? (Process.clock_gettime(Process::CLOCK_MONOTONIC) + config[:timeout]) : nil
        initial_values = toss(property, config[:seed])

        setup_for_ractor(config, property) do
          run_it(property, initial_values, config, deadline: deadline).to_run_details(config)
        end
      end

      private

      def validate_option_keys!(options)
        unknown = options.keys - Configuration.members
        return if unknown.empty?

        raise Pbt::InvalidConfiguration, "unknown option(s): #{unknown.map(&:inspect).join(", ")}"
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

      # Run the property test for each value.
      #
      # @param property [Property] Property to test.
      # @param source_values [Enumerator] Infinite enumerator of values to test.
      # @param config [Hash] Configuration parameters.
      # @return [RunExecution] Result of the test.
      def run_it(property, source_values, config, deadline: nil)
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
          max_batch_size: max_batch_size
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
          begin
            property.run(c.val)
          rescue PreconditionNotMet
            skipped = true
          rescue *FATAL_EXCEPTIONS
            raise
          # Catch all other exceptions including RSpec's ExpectationNotMet (It inherits Exception).
          rescue Exception => e # standard:disable Lint/RescueException:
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
          Case.new(val: value.value, sample: value, index: index)
        else
          Case.new(val: value, index: index)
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
