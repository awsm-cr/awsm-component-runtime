# :nodoc:
module Awsm::Component::Abi
  # :nodoc:
  # Writes component values into guest memory, checking that values supplied by
  # the host have the expected type.
  module Storer
    # The pointer must be aligned and the layout's bytes in bounds.
    def self.store(cx : Context, layout : Layout, value : Value, pointer : UInt64) : Nil
      memory = cx.memory
      case layout.form
      in .scalar?         then store_int(cx, pointer, layout.size, Lowerer.scalar(layout, value))
      in .flags?          then store_int(cx, pointer, layout.size, Lowerer.flags(layout, value))
      in .representation? then store_int(cx, pointer, layout.size, Lowerer.representation(cx, layout, value))
      in .own?, .borrow?, .stream?, .future?, .error_context?
        memory.store(Lowerer.handle(cx, layout, value), pointer)
      in .string?
        store_pair(cx, pointer, StringCodec.store(cx, value))
      in .list?
        store_pair(cx, pointer, list(cx, layout, value))
      in .fixed_list?
        items = Lowerer.items(layout, value)
        length = layout.type.as(Types::ListType).length
        raise ValueError.new("expected #{length} elements, got #{items.size}") unless items.size == length
        elements(cx, layout, items, pointer)
      in .record?
        Lowerer.fields(layout, value) { |child, item, i| store(cx, child, item, pointer + layout.offsets[i]) }
      in .variant?
        index, payload = Lowerer.variant(layout, value)
        store_int(cx, pointer, layout.discriminant_size, index.to_u64)
        layout.children[index].try { |child| store(cx, child, payload.as(Value), pointer + layout.payload_offset) }
      end
    end

    def self.store_int(cx : Context, pointer : UInt64, size : UInt32, bits : UInt64) : Nil
      case size
      when 1 then cx.memory.store(bits.to_u8!, pointer)
      when 2 then cx.memory.store(bits.to_u16!, pointer)
      when 4 then cx.memory.store(bits.to_u32!, pointer)
      else        cx.memory.store(bits, pointer)
      end
    end

    private def self.store_pair(cx, pointer, pair : {UInt64, UInt64}) : Nil
      size = cx.options.wide? ? 8_u32 : 4_u32
      store_int(cx, pointer, size, pair[0])
      store_int(cx, pointer + size, size, pair[1])
    end

    # Allocates and fills a list or map. Returns its pointer and length.
    def self.list(cx : Context, layout : Layout, value : Value) : {UInt64, UInt64}
      items = Lowerer.items(layout, value)
      element = layout.child(0)
      bytes = items.size.to_u64 * element.size
      raise ValueError.new("list is too large") if bytes > UInt32::MAX
      pointer = cx.allocate(element.align, bytes, "list")
      elements(cx, layout, items, pointer)
      {pointer, items.size.to_u64}
    end

    private def self.elements(cx, layout, items : Bytes | Array(Value), pointer) : Nil
      case items
      in Bytes then cx.memory.slice(pointer, items.size.to_u64).copy_from(items)
      in Array
        element = layout.child(0)
        items.each_with_index { |item, i| store(cx, element, item, pointer + i.to_u64 * element.size) }
      end
    end
  end

  # :nodoc:
  # Turns component values into core values and handles.
  module Lowerer
    private def self.mismatch(layout, value) : NoReturn
      raise ValueError.new("expected a value of type #{layout.type}, got #{value.nil? ? "nothing" : value.class}")
    end

    # Appends the core values for a component value.
    def self.lower(cx : Context, layout : Layout, value : Value, output : Array(UInt64)) : Nil
      case layout.form
      in .scalar?         then output << scalar(layout, value)
      in .flags?          then output << flags(layout, value)
      in .representation? then output << representation(cx, layout, value)
      in .string?         then output.concat(StringCodec.store(cx, value))
      in .list?           then output.concat(Storer.list(cx, layout, value))
      in .record?         then fields(layout, value) { |child, item, _| lower(cx, child, item, output) }
      in .own?, .borrow?, .stream?, .future?, .error_context?
        output << handle(cx, layout, value).to_u64
      in .fixed_list?
        items = items(layout, value)
        length = layout.type.as(Types::ListType).length
        raise ValueError.new("expected #{length} elements, got #{items.size}") unless items.size == length
        case items
        in Bytes then items.each { |item| output << item.to_u64 }
        in Array then items.each { |item| lower(cx, layout.child(0), item, output) }
        end
      in .variant?
        size = output.size + layout.flat_count
        index, payload = variant(layout, value)
        output << index.to_u64
        layout.children[index].try { |child| lower(cx, child, payload.as(Value), output) }
        while output.size < size
          output << 0_u64
        end
      end
    end

    # Raises `ValueError` unless *value*, which is none that belongs to an instance, has
    # the right type.
    def self.check(layout : Layout, value : Value) : Nil
      case layout.form
      in .scalar? then scalar(layout, value)
      in .flags?  then flags(layout, value)
      in .string?
        mismatch(layout, value) unless value.is_a?(String | Values::EncodedString)
        raise ValueError.new("string is not valid UTF-8") if value.is_a?(String) && !value.valid_encoding?
      in .list?, .fixed_list?
        items = items(layout, value)
        length = layout.type.as(Types::ListType).length if layout.form.fixed_list?
        raise ValueError.new("expected #{length} elements, got #{items.size}") unless length.nil? || items.size == length
        items.each { |item| check(layout.child(0), item) } if items.is_a?(Array)
      in .record? then fields(layout, value) { |child, item, _| check(child, item) }
      in .variant?
        index, payload = variant(layout, value)
        layout.children[index].try { |child| check(child, payload.as(Value)) }
      in .own?, .borrow?, .representation?, .stream?, .future?, .error_context?
        mismatch(layout, value)
      end
    end

    # The bits of a scalar, extended to 32 or 64 bits as core values are.
    def self.scalar(layout : Layout, value : Value) : UInt64
      kind = layout.type.as(Types::PrimitiveType).kind
      case value
      when Bool    then return value ? 1_u64 : 0_u64 if kind.bool?
      when UInt8   then return value.to_u64 if kind.u8?
      when Int8    then return value.to_i32.to_u32!.to_u64 if kind.s8?
      when UInt16  then return value.to_u64 if kind.u16?
      when Int16   then return value.to_i32.to_u32!.to_u64 if kind.s16?
      when UInt32  then return value.to_u64 if kind.u32?
      when Int32   then return value.to_u32!.to_u64 if kind.s32?
      when UInt64  then return value if kind.u64?
      when Int64   then return value.to_u64! if kind.s64?
      when Float32 then return Lifter.canonicalize(value).unsafe_as(UInt32).to_u64 if kind.f32?
      when Float64 then return Lifter.canonicalize(value).unsafe_as(UInt64) if kind.f64?
      when Char    then return char(value) if kind.char?
      end
      mismatch(layout, value)
    end

    private def self.char(value : Char) : UInt64
      code = value.ord
      raise ValueError.new("invalid char") if code < 0 || code >= 0x110000 || 0xD800 <= code <= 0xDFFF
      code.to_u64
    end

    def self.flags(layout : Layout, value : Value) : UInt64
      flags = value.as?(Values::Flags) || mismatch(layout, value)
      labels = layout.type.as(Types::FlagsType).labels
      flags.labels.reduce(0_u64) do |bits, label|
        index = labels.index(label) || raise ValueError.new("#{layout.type} has no flag #{label.inspect}")
        bits | (1_u64 << index)
      end
    end

    # The elements of a list or map.
    def self.items(layout : Layout, value : Value) : Bytes | Array(Value)
      if layout.type.is_a?(Types::MapType)
        map = value.as?(Values::Map) || mismatch(layout, value)
        return map.entries.map { |entry| V.tuple(*entry).as(Value) }
      end
      case value
      when Values::List then value.items
      when Bytes
        layout.child(0).type == Types::U8 ? value : mismatch(layout, value)
      else mismatch(layout, value)
      end
    end

    # Yields the layout, value and position of each record or tuple field.
    def self.fields(layout : Layout, value : Value, & : Layout, Value, Int32 ->) : Nil
      type = layout.type
      if type.is_a?(Types::RecordType)
        record = value.as?(Values::Record) || mismatch(layout, value)
        raise ValueError.new("expected the fields of #{type}, got #{record.names}") unless record.names.size == type.fields.size
        ordered = record.names == type.names
        type.fields.each_with_index { |field, i| yield layout.child(i), ordered ? record.items[i] : record[field.name], i }
      else
        tuple = value.as?(Values::Tuple) || mismatch(layout, value)
        mismatch(layout, value) unless tuple.size == layout.children.size
        tuple.items.each_with_index { |item, i| yield layout.child(i), item, i }
      end
    end

    # The case index and payload of a variant-like value.
    def self.variant(layout : Layout, value : Value) : {Int32, Value?}
      index, payload = select_case(layout, value)
      if layout.children[index].nil? != payload.nil?
        raise ValueError.new("case #{index} of #{layout.type} #{payload.nil? ? "needs a payload" : "has no payload"}")
      end
      {index, payload}
    end

    private def self.select_case(layout, value) : {Int32, Value?}
      type = layout.type
      case value
      when Values::Option
        return {value.some? ? 1 : 0, value.value} if type.is_a?(Types::OptionType)
      when Values::Result
        return {value.ok? ? 0 : 1, value.payload} if type.is_a?(Types::ResultType)
      when Values::Enum
        return {find_case(type, value.name), nil} if type.is_a?(Types::EnumType)
      when Values::Variant
        return {find_case(type, value.name), value.payload} if type.is_a?(Types::VariantType | Types::UnionType)
      end
      mismatch(layout, value)
    end

    private def self.find_case(type : Types::Cases, name : String) : Int32
      type.case_index(name) || raise ValueError.new("#{type} has no case #{name.inspect}")
    end

    # Adds a handle to the guest's table and returns its index.
    def self.handle(cx : Context, layout : Layout, value : Value) : UInt32
      instance = cx.instance
      entry =
        case layout.form
        when .error_context? then value.as?(ErrorContext) || mismatch(layout, value)
        when .own?           then own(cx, layout, value)
        when .borrow?        then borrow(cx, layout, value)
        else                      return copy_end(cx, layout, value)
        end
      instance.handles.add(entry)
    end

    private def self.resource(cx, layout, value, type : Types::ResourceType) : Resource
      resource = value.as?(Resource) || mismatch(layout, value)
      unless resource.type == cx.instance.binding(type).actual
        raise ValueError.new("expected a handle to #{type}, got one to #{resource.type}")
      end
      resource
    end

    private def self.own(cx, layout, value) : ResourceHandle
      type = layout.type.as(Types::OwnType).resource
      resource = resource(cx, layout, value, type)
      raise ValueError.new("expected an owned handle to #{type}") unless resource.own?
      ResourceHandle.new(resource.type, resource.transfer, true)
    end

    private def self.borrow(cx, layout, value) : ResourceHandle
      type = layout.type.as(Types::BorrowType).resource
      resource = resource(cx, layout, value, type)
      task = cx.borrow_scope.as?(Task) || raise ValueError.new("cannot pass a borrowed handle outside of a call")
      task.num_borrows += 1
      ResourceHandle.new(resource.type, resource.rep, false, task)
    end

    # The representation of a resource, passed to its implementer.
    def self.representation(cx : Context, layout : Layout, value : Value) : UInt64
      resource(cx, layout, value, layout.type.as(Types::BorrowType).resource).rep.as?(UInt64) || mismatch(layout, value)
    end

    private def self.copy_end(cx, layout, value) : UInt32
      type = layout.type.as(Types::AsyncType)
      handle = layout.form.stream? ? value.as?(StreamReader) : value.as?(FutureReader)
      mismatch(layout, value) unless handle
      copy_end = handle.transfer
      copy_end.owner = cx.instance
      copy_end.element = type.element
      copy_end.index = cx.instance.handles.add(copy_end)
    end

    # Lowers all parameters into core values, spilling them to newly allocated
    # memory when there are too many.
    def self.params(cx : Context, signature : Signature, values : Array(Value)) : Array(UInt64)
      raise ValueError.new("expected #{signature.params.size} arguments, got #{values.size}") unless values.size == signature.params.size
      output = [] of UInt64
      if signature.spill_params?
        tuple = signature.param_tuple.not_nil!
        pointer = cx.allocate(tuple.align, tuple.size.to_u64, "argument")
        Storer.store(cx, tuple, Values::Tuple.new(values), pointer)
        output << pointer
      else
        values.each_with_index { |value, i| lower(cx, signature.params[i], value, output) }
      end
      output
    end

    # Lowers a result, into the caller's return area when `area` is given.
    def self.result(cx : Context, layout : Layout?, values : Array(Value), area : UInt64?) : Array(UInt64)
      output = [] of UInt64
      unless layout
        raise ValueError.new("expected no result, got #{values[0].class}") unless values.empty?
        return output
      end
      raise ValueError.new("expected a result of type #{layout.type}") if values.empty?
      if area
        Storer.store(cx, layout, values[0], Lifter.check_area(cx, layout, area))
      else
        lower(cx, layout, values[0], output)
      end
      output
    end
  end
end
