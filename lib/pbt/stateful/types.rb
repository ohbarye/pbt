# frozen_string_literal: true

module Pbt
  module Stateful
    # Opaque symbolic token referencing the return value of an earlier step with `id == step_id`.
    Ref = Data.define(:step_id) do
      def to_s
        "v#{step_id}"
      end

      alias_method :inspect, :to_s
    end

    # Immutable record of a single generated command step.
    Step = Data.define(:id, :command, :args) do
      def format(assign: false)
        call = args.nil? ? command.to_s : "#{command}(#{Resolver.format_value(args)})"
        assign ? "v#{id} = #{call}" : call
      end

      def to_s
        format
      end
    end

    # Pure, immutable representation of a generated stateful test run.
    Run = Data.define(:initial_state, :steps) do
      def initialize(initial_state:, steps:)
        super(initial_state: initial_state, steps: steps.dup.freeze)
      end

      def size
        steps.size
      end

      def empty?
        steps.empty?
      end

      def command_names
        steps.map(&:command)
      end

      def format(failed_step_index: nil, failed_stage: nil)
        referenced_ids = Resolver.referenced_step_ids(steps)
        lines = ["initial_state: #{Resolver.format_value(initial_state)}"]
        if steps.empty?
          lines << "(no steps)"
        else
          steps.each_with_index do |step, idx|
            line = "#{idx + 1}. #{step.format(assign: referenced_ids.include?(step.id))}"
            if failed_step_index == idx && failed_stage
              line = "#{line}  # <- failed (#{failed_stage})"
            end
            lines << line
          end
        end
        lines.join("\n")
      end

      def to_s
        format
      end

      alias_method :inspect, :to_s
    end

    # Concrete execution context passed to `c.verify`.
    Context = Data.define(:step, :before, :after, :args, :result, :sut)

    # Helpers for resolving symbolic Refs, traversing containers, and deep-freezing model states.
    module Resolver
      STRUCT_MEMBERS_METHOD = ::Struct.instance_method(:members)
      STRUCT_AREF_METHOD = ::Struct.instance_method(:[])
      STRUCT_ASET_METHOD = ::Struct.instance_method(:[]=)
      DATA_TO_H_METHOD = ::Data.instance_method(:to_h)
      DATA_WITH_METHOD = ::Data.instance_method(:with)
      private_constant :STRUCT_MEMBERS_METHOD, :STRUCT_AREF_METHOD, :STRUCT_ASET_METHOD,
        :DATA_TO_H_METHOD, :DATA_WITH_METHOD

      module_function

      # Return whether `obj` is a Pbt arbitrary (explicitly avoiding false positives like `Array#sample`).
      #
      # @param obj [Object]
      # @return [Boolean]
      def arbitrary?(obj)
        obj.is_a?(Pbt::Arbitrary::Arbitrary) || (obj.respond_to?(:generate) && obj.respond_to?(:shrink))
      end

      # Deep-duplicate standard value containers and mutable Strings while preserving cycles and opaque objects.
      #
      # @param obj [Object]
      # @param cache [Hash]
      # @return [Object]
      def deep_dup(obj, cache = {}.compare_by_identity, pending_data = {}.compare_by_identity)
        return cache[obj] if cache.key?(obj)

        case obj
        when String
          obj.dup
        when Pbt::Arbitrary::SeededRandom
          cache[obj] = Pbt::Arbitrary::SeededRandom.new(obj.seed)
        when ::Random
          cache[obj] = obj.dup
        when Array
          res = []
          cache[obj] = res
          obj.each_with_index do |elem, idx|
            dup_el = deep_dup(elem, cache, pending_data)
            res << dup_el
            pending_data[dup_el]&.push(->(resolved) { res[idx] = resolved })
          end
          res
        when Hash
          res = obj.dup
          res.clear
          cache[obj] = res
          obj.each do |k, v|
            dk = deep_dup(k, cache, pending_data)
            dv = deep_dup(v, cache, pending_data)
            res[dk] = dv
            pending_data[dk]&.push(->(resolved) {
              val = res.delete(dk)
              res[resolved] = val
            })
            pending_data[dv]&.push(->(resolved) { res[dk] = resolved })
          end
          res
        when Set
          res = obj.dup
          res.clear
          cache[obj] = res
          obj.each do |elem|
            de = deep_dup(elem, cache, pending_data)
            res << de
            pending_data[de]&.push(->(resolved) {
              res.delete(de)
              res << resolved
            })
          end
          res
        when Struct
          res = obj.dup
          cache[obj] = res
          STRUCT_MEMBERS_METHOD.bind_call(obj).each do |member|
            dv = deep_dup(STRUCT_AREF_METHOD.bind_call(obj, member), cache, pending_data)
            STRUCT_ASET_METHOD.bind_call(res, member, dv)
            pending_data[dv]&.push(->(resolved) { STRUCT_ASET_METHOD.bind_call(res, member, resolved) })
          end
          res
        when Data
          sentinel = Object.new
          cache[obj] = sentinel
          callbacks = []
          pending_data[sentinel] = callbacks
          members = DATA_TO_H_METHOD.bind_call(obj)
          resolved = members.empty? ? obj : DATA_WITH_METHOD.bind_call(obj, **members.transform_values { |v| deep_dup(v, cache, pending_data) })
          cache[obj] = resolved
          pending_data.delete(sentinel)
          callbacks.each { |cb| cb.call(resolved) }
          resolved
        else
          obj
        end
      end

      # Resolve symbolic `Ref` tokens into concrete SUT return values inside standard value containers.
      # When `detach: true`, mutable Strings and frozen Structs in symbolic values are duplicated so SUT
      # mutations never corrupt immutable `Run`/`Step` values or trigger `FrozenError`, while concrete
      # `Ref` targets from `env` retain their exact object identity.
      #
      # @param obj [Object]
      # @param env [Hash{Integer => Object}]
      # @param detach [Boolean]
      # @param cache [Hash]
      # @return [Object]
      def resolve(obj, env, detach: false, cache: {}.compare_by_identity, pending_data: {}.compare_by_identity)
        return cache[obj] if cache.key?(obj)

        case obj
        when Ref
          env.fetch(obj.step_id)
        when String
          detach ? obj.dup : obj
        when Pbt::Arbitrary::SeededRandom
          detach ? (cache[obj] = Pbt::Arbitrary::SeededRandom.new(obj.seed)) : obj
        when ::Random
          detach ? (cache[obj] = obj.dup) : obj
        when Array
          res = []
          cache[obj] = res
          obj.each_with_index do |elem, idx|
            re = resolve(elem, env, detach: detach, cache: cache, pending_data: pending_data)
            res << re
            pending_data[re]&.push(->(resolved) { res[idx] = resolved })
          end
          res
        when Hash
          res = obj.dup
          res.clear
          cache[obj] = res
          obj.each do |k, v|
            rk = resolve(k, env, detach: detach, cache: cache, pending_data: pending_data)
            rv = resolve(v, env, detach: detach, cache: cache, pending_data: pending_data)
            res[rk] = rv
            pending_data[rk]&.push(->(resolved) {
              val = res.delete(rk)
              res[resolved] = val
            })
            pending_data[rv]&.push(->(resolved) { res[rk] = resolved })
          end
          res
        when Set
          res = obj.dup
          res.clear
          cache[obj] = res
          obj.each do |elem|
            re = resolve(elem, env, detach: detach, cache: cache, pending_data: pending_data)
            res << re
            pending_data[re]&.push(->(resolved) {
              res.delete(re)
              res << resolved
            })
          end
          res
        when Struct
          copy = obj.dup
          cache[obj] = copy
          STRUCT_MEMBERS_METHOD.bind_call(obj).each do |member|
            rv = resolve(STRUCT_AREF_METHOD.bind_call(obj, member), env, detach: detach, cache: cache, pending_data: pending_data)
            STRUCT_ASET_METHOD.bind_call(copy, member, rv)
            pending_data[rv]&.push(->(resolved) { STRUCT_ASET_METHOD.bind_call(copy, member, resolved) })
          end
          (!detach && obj.frozen? && pending_data.empty?) ? copy.freeze : copy
        when Data
          sentinel = Object.new
          cache[obj] = sentinel
          callbacks = []
          pending_data[sentinel] = callbacks
          members = DATA_TO_H_METHOD.bind_call(obj)
          resolved = members.empty? ? obj : DATA_WITH_METHOD.bind_call(obj, **members.transform_values { |v| resolve(v, env, detach: detach, cache: cache, pending_data: pending_data) })
          cache[obj] = resolved
          pending_data.delete(sentinel)
          callbacks.each { |cb| cb.call(resolved) }
          resolved
        else
          obj
        end
      end

      # Collect all `Ref` step IDs reachable inside standard value containers.
      #
      # @param obj [Object]
      # @param ids [Set<Integer>]
      # @param visited [Hash]
      # @return [Set<Integer>]
      def collect_ref_ids(obj, ids = Set.new, visited = {}.compare_by_identity)
        return ids if visited.key?(obj)

        case obj
        when Ref
          ids << obj.step_id
        when Array
          visited[obj] = true
          obj.each { |elem| collect_ref_ids(elem, ids, visited) }
        when Hash
          visited[obj] = true
          obj.each do |k, v|
            collect_ref_ids(k, ids, visited)
            collect_ref_ids(v, ids, visited)
          end
        when Set
          visited[obj] = true
          obj.each { |elem| collect_ref_ids(elem, ids, visited) }
        when Struct
          visited[obj] = true
          obj.members.each { |member| collect_ref_ids(obj[member], ids, visited) }
        when Data
          visited[obj] = true
          obj.to_h.each_value { |v| collect_ref_ids(v, ids, visited) }
        end
        ids
      end

      # Collect all `Ref` step IDs referenced across a step array's arguments.
      #
      # @param steps [Array<Step>]
      # @return [Set<Integer>]
      def referenced_step_ids(steps)
        ids = Set.new
        steps.each { |step| collect_ref_ids(step.args, ids) }
        ids
      end

      # Format a value for counterexample traces, rendering `Ref` as `v<id>`.
      #
      # @param obj [Object]
      # @param visited [Hash]
      # @return [String]
      def format_value(obj, visited = {}.compare_by_identity)
        case obj
        when Ref
          obj.to_s
        when Array
          return "[...]" if visited.key?(obj)

          visited[obj] = true
          begin
            "[#{obj.map { |e| format_value(e, visited) }.join(", ")}]"
          ensure
            visited.delete(obj)
          end
        when Hash
          return "{...}" if visited.key?(obj)

          visited[obj] = true
          begin
            pairs = obj.map do |k, v|
              key_str = k.is_a?(Symbol) ? "#{k}:" : "#{format_value(k, visited)} =>"
              "#{key_str} #{format_value(v, visited)}"
            end
            "{#{pairs.join(", ")}}"
          ensure
            visited.delete(obj)
          end
        when Set
          return "Set[...]" if visited.key?(obj)

          visited[obj] = true
          begin
            "Set[#{obj.map { |e| format_value(e, visited) }.join(", ")}]"
          ensure
            visited.delete(obj)
          end
        else
          obj.inspect
        end
      end

      # Deep-freeze model state to detect accidental mutation immediately.
      #
      # @param obj [Object]
      # @return [Object]
      def deep_freeze(obj)
        Ractor.make_shareable(obj)
      rescue Ractor::Error
        fallback_freeze(obj, {}.compare_by_identity)
      end

      # Invoke a Proc/lambda with only as many positional arguments as it accepts.
      #
      # @param callable [#call, #parameters]
      # @param args [Array<Object>]
      # @return [Object]
      def invoke_with_arity(callable, *args)
        params = callable.respond_to?(:parameters) ? callable.parameters : nil
        return callable.call(*args) unless params

        return callable.call(*args) if params.any? { |type, _| type == :rest }

        max_positional = params.count { |type, _| type == :req || type == :opt }
        callable.call(*args.first(max_positional))
      end

      def fallback_freeze(obj, visited)
        return obj if visited.key?(obj)

        visited[obj] = true
        case obj
        when Array
          obj.each { |elem| fallback_freeze(elem, visited) }
        when Hash
          obj.each do |k, v|
            fallback_freeze(k, visited)
            fallback_freeze(v, visited)
          end
        when Set
          obj.each { |elem| fallback_freeze(elem, visited) }
        when Struct
          obj.members.each { |member| fallback_freeze(obj[member], visited) }
        when Data
          obj.to_h.each_value { |v| fallback_freeze(v, visited) }
        end
        obj.freeze
      end
      private_class_method :fallback_freeze
    end
  end
end
