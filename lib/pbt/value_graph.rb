# frozen_string_literal: true

module Pbt
  # Internal cycle-safe traversal and transformation helpers for standard Ruby value containers:
  # `Array`, `Hash`, `Set`, `Struct`, and `Data`, bypassing user-overridable field accessors.
  #
  # @private
  module ValueGraph
    CONTINUE = Object.new.freeze
    STRUCT_MEMBERS_METHOD = ::Struct.instance_method(:members)
    STRUCT_VALUES_METHOD = ::Struct.instance_method(:values)
    STRUCT_AREF_METHOD = ::Struct.instance_method(:[])
    STRUCT_ASET_METHOD = ::Struct.instance_method(:[]=)
    DATA_TO_H_METHOD = ::Data.instance_method(:to_h)
    DATA_WITH_METHOD = ::Data.instance_method(:with)
    private_constant :STRUCT_MEMBERS_METHOD, :STRUCT_VALUES_METHOD, :STRUCT_AREF_METHOD,
      :STRUCT_ASET_METHOD, :DATA_TO_H_METHOD, :DATA_WITH_METHOD

    Options = Data.define(:preserve_frozen, :copy_frozen_containers, :descend_data, :skip_container, :leaf_transform)
    private_constant :Options

    module_function

    # Read-only, zero-allocation cycle-safe check for whether any node satisfies the block.
    def any?(obj, visited = nil, &predicate)
      return true if predicate.call(obj)
      return false unless traversable_container?(obj)

      visited = mark_visited(obj, visited)
      return false unless visited

      any_in_container?(obj, visited, &predicate)
    end

    def traversable_container?(obj)
      case obj
      when Array, Hash, Set
        !obj.empty?
      when Struct, Data
        true
      else
        false
      end
    end
    private_class_method :traversable_container?

    def any_in_container?(obj, visited, &predicate)
      case obj
      when Array, Set
        obj.any? { |child| any?(child, visited, &predicate) }
      when Hash
        obj.any? { |key, value| any?(key, visited, &predicate) || any?(value, visited, &predicate) }
      when Struct
        STRUCT_VALUES_METHOD.bind_call(obj).any? { |child| any?(child, visited, &predicate) }
      when Data
        DATA_TO_H_METHOD.bind_call(obj).each_value.any? { |child| any?(child, visited, &predicate) }
      else
        false
      end
    end
    private_class_method :any_in_container?

    def mark_visited(obj, visited)
      visited ||= {}.compare_by_identity
      return nil if visited.key?(obj)

      visited[obj] = true
      visited
    end
    private_class_method :mark_visited

    # Transform a value graph while preserving object identity, cycles including `Data` cycles,
    # and `Hash`/`Set` container metadata. The block receives non-container or pre-descent nodes
    # and returns either a replacement value or `ValueGraph::CONTINUE`.
    def transform(
      obj,
      preserve_frozen: false,
      copy_frozen_containers: true,
      descend_data: true,
      skip_container: nil,
      cache: nil,
      &leaf_transform
    )
      opts = Options.new(
        preserve_frozen: preserve_frozen,
        copy_frozen_containers: copy_frozen_containers,
        descend_data: descend_data,
        skip_container: skip_container,
        leaf_transform: leaf_transform
      )
      walk(obj, opts, cache || {}.compare_by_identity, {}.compare_by_identity)
    end

    def walk(obj, opts, cache, pending_data)
      return cache[obj] if cache.key?(obj)

      if opts.leaf_transform
        replaced = opts.leaf_transform.call(obj, cache)
        return replaced unless replaced.equal?(CONTINUE)
      end

      return obj if opts.skip_container&.call(obj)

      transform_container(obj, opts, cache, pending_data)
    end
    private_class_method :walk

    def transform_container(obj, opts, cache, pending_data)
      case obj
      when Array
        transform_array(obj, opts, cache, pending_data)
      when Hash
        transform_hash(obj, opts, cache, pending_data)
      when Set
        transform_set(obj, opts, cache, pending_data)
      when Struct
        transform_struct(obj, opts, cache, pending_data)
      when Data
        opts.descend_data ? transform_data(obj, opts, cache, pending_data) : obj
      else
        obj
      end
    end
    private_class_method :transform_container

    def transform_array(array, opts, cache, pending_data)
      return array if array.frozen? && array.empty? && !opts.copy_frozen_containers

      copy = array.dup
      copy.clear
      cache[array] = copy
      changed = should_copy_container?(array, opts)

      array.each_with_index do |element, index|
        next_element = walk(element, opts, cache, pending_data)
        changed ||= !next_element.equal?(element)
        copy << next_element
        pending_data[next_element]&.push(->(resolved) { copy[index] = resolved })
      end

      finalize_container(array, copy, changed, opts, cache, pending_data)
    end
    private_class_method :transform_array

    def transform_hash(hash, opts, cache, pending_data)
      return hash if hash.frozen? && hash.empty? && !opts.copy_frozen_containers

      copy = hash.dup
      copy.clear
      cache[hash] = copy
      changed = should_copy_container?(hash, opts)

      hash.each do |key, value|
        next_key = walk(key, opts, cache, pending_data)
        next_value = walk(value, opts, cache, pending_data)
        changed ||= !next_key.equal?(key) || !next_value.equal?(value)
        copy[next_key] = next_value
        register_hash_fixups(copy, next_key, next_value, pending_data)
      end

      finalize_container(hash, copy, changed, opts, cache, pending_data)
    end
    private_class_method :transform_hash

    def register_hash_fixups(copy, next_key, next_value, pending_data)
      pending_data[next_key]&.push(->(resolved) {
        stored = copy.delete(next_key)
        copy[resolved] = stored
      })
      pending_data[next_value]&.push(->(resolved) { copy[next_key] = resolved })
    end
    private_class_method :register_hash_fixups

    def transform_set(set, opts, cache, pending_data)
      return set if set.frozen? && set.empty? && !opts.copy_frozen_containers

      copy = set.dup
      copy.clear
      cache[set] = copy
      changed = should_copy_container?(set, opts)

      set.each do |element|
        next_element = walk(element, opts, cache, pending_data)
        changed ||= !next_element.equal?(element)
        copy << next_element
        pending_data[next_element]&.push(->(resolved) {
          copy.delete(next_element)
          copy << resolved
        })
      end

      finalize_container(set, copy, changed, opts, cache, pending_data)
    end
    private_class_method :transform_set

    def transform_struct(record, opts, cache, pending_data)
      copy = record.dup
      cache[record] = copy
      changed = should_copy_container?(record, opts)

      STRUCT_MEMBERS_METHOD.bind_call(record).each do |member|
        original = STRUCT_AREF_METHOD.bind_call(record, member)
        next_value = walk(original, opts, cache, pending_data)
        changed ||= !next_value.equal?(original)
        STRUCT_ASET_METHOD.bind_call(copy, member, next_value)
        pending_data[next_value]&.push(->(resolved) { STRUCT_ASET_METHOD.bind_call(copy, member, resolved) })
      end

      finalize_container(record, copy, changed, opts, cache, pending_data)
    end
    private_class_method :transform_struct

    def transform_data(record, opts, cache, pending_data)
      members = DATA_TO_H_METHOD.bind_call(record)
      return record if members.empty?

      sentinel = Object.new
      cache[record] = sentinel
      callbacks = []
      pending_data[sentinel] = callbacks

      next_members = members.transform_values { |value| walk(value, opts, cache, pending_data) }
      resolved = DATA_WITH_METHOD.bind_call(record, **next_members)
      cache[record] = resolved
      pending_data.delete(sentinel)
      callbacks.each { |callback| callback.call(resolved) }
      resolved
    end
    private_class_method :transform_data

    def should_copy_container?(container, opts)
      !container.frozen? || opts.copy_frozen_containers
    end
    private_class_method :should_copy_container?

    def finalize_container(original, copy, changed, opts, cache, pending_data)
      unless changed
        cache[original] = original
        return original
      end

      copy.freeze if opts.preserve_frozen && original.frozen? && pending_data.empty?
      copy
    end
    private_class_method :finalize_container
  end
end
