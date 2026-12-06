# frozen_string_literal: true

module Pbt
  module Reporter
    # Reporter for the run details of a property test.
    class RunDetailsReporter
      # @param run_details [Pbt::Reporter::RunExecution]
      def initialize(run_details)
        @run_details = run_details
      end

      # Report the run details of a property test.
      # If the property test failed, raise a PropertyFailure.
      #
      # @raise [PropertyFailure]
      def report_run_details
        if @run_details.failed
          if @run_details.error_instance.is_a?(TooManySkipsError)
            raise TooManySkipsError, format_too_many_skips_message
          end
          if @run_details.error_instance.is_a?(TimeoutError)
            raise TimeoutError, format_timeout_message
          end

          message = []
          message << format_error_message
          message << error_backtrace
          message << if @run_details.verbose
            verbose_details
          end

          raise PropertyFailure, message.join("\n") if message.size > 0
        end
      end

      private

      # @return [String]
      def format_too_many_skips_message
        <<~MSG.chomp
          #{@run_details.error_message}
            seed: #{@run_details.seed}
            Consider narrowing your arbitrary instead of relying heavily on Pbt.assume.
        MSG
      end

      # @return [String]
      def format_timeout_message
        <<~MSG.chomp
          #{@run_details.error_message}
            seed: #{@run_details.seed}
        MSG
      end

      # @return [String]
      def format_error_message
        counterexample_str = format_counterexample
        error_line = "Got #{@run_details.error_instance.class}: #{@run_details.error_message}"
        if @run_details.error_instance.is_a?(Pbt::Stateful::StepFailure) && @run_details.error_instance.cause
          error_line = "#{error_line}\n    (cause: #{@run_details.error_instance.cause.class})"
        end

        lines = [
          "Property failed after #{@run_details.num_runs} test(s)",
          "  seed: #{@run_details.seed}",
          "  counterexample:#{counterexample_str}",
          "  Shrunk #{@run_details.num_shrinks} time(s)",
          "  #{error_line}"
        ]
        if @run_details.counterexample_path
          lines << "  path: #{@run_details.counterexample_path.inspect}"
        end
        if @run_details.stop_reason && @run_details.stop_reason != :no_shrink
          lines << "  (shrinking stopped early: #{@run_details.stop_reason})"
        end
        lines.join("\n")
      end

      def format_counterexample
        ce = @run_details.counterexample
        if ce.is_a?(Pbt::Stateful::Run)
          err = @run_details.error_instance
          formatted =
            if err.is_a?(Pbt::Stateful::StepFailure)
              ce.format(failed_step_index: err.step_index, failed_stage: err.stage)
            else
              ce.format
            end
          indented = formatted.lines.map { |line| "    #{line.chomp}" }.join("\n")
          "\n#{indented}"
        else
          " #{format_value(ce)}"
        end
      end

      def format_value(value)
        value.is_a?(Pbt::Stateful::Run) ? value.to_s : value.inspect
      end

      def error_backtrace
        locations =
          if @run_details.error_instance.is_a?(Pbt::Stateful::StepFailure)
            @run_details.error_instance.backtrace || @run_details.error_instance.backtrace_locations
          else
            @run_details.error_instance.backtrace_locations
          end
        return "" if locations.nil? # It can be nil.

        i = @run_details.verbose ? -1 : 3
        "    #{locations[..i].join("\n    ")}"
      end

      # @return [String]
      def verbose_details
        [
          "\nEncountered failures were:",
          @run_details.failures.map { |f| "- #{format_value(f.val)}" },
          format_execution_summary
        ].join("\n")
      end

      # @return [String]
      def format_execution_summary
        summary_lines = []
        remaining_trees_and_depth = []

        @run_details.execution_summary.reverse_each do |tree|
          remaining_trees_and_depth << {depth: 1, tree:}
        end

        until remaining_trees_and_depth.empty?
          current_tree_and_depth = remaining_trees_and_depth.pop

          # format current tree according to its depth and result
          current_tree = current_tree_and_depth[:tree]
          current_depth = current_tree_and_depth[:depth]
          result_icon = case current_tree.result
          in :success
            "\x1b[32m\u221A\x1b[0m" # green "√"
          in :failure
            "\x1b[31m\u00D7\x1b[0m" # red "×"
          end
          left_padding = ". " * current_depth
          summary_lines << "#{left_padding}#{result_icon} #{format_value(current_tree.value)}"

          # push its children to the queue
          current_tree.children.reverse_each do |tree|
            remaining_trees_and_depth << {depth: current_depth + 1, tree:}
          end
        end

        "\nExecution summary:\n#{summary_lines.join("\n")}\n"
      end
    end
  end
end
