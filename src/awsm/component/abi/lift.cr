# :nodoc:
module Awsm::Component::Abi
  # :nodoc:
  # Reads component values out of guest memory.
  module Loader
    # The pointer must be aligned and the layout's bytes in bounds.
    def self.load(cx : Context, layout : Layout, pointer : UInt64) : Value
      # Strings and lists count their content themselves.
      unless layout.form.scalar? || layout.form.string? || layout.form.list? || layout.form.fixed_list?
        items = layout.form.variant? ? 1 : layout.children.size
        cx.spend((Context::HEADER + items * sizeof(Value)).to_u64)
      end
      case layout.form
      in .scalar?         then load_scalar(cx, layout, pointer)
      in .string?         then Lifter.string(cx, load_pointer(cx, pointer, 0), load_pointer(cx, pointer, 1))
      in .list?           then list(cx, layout, load_pointer(cx, pointer, 0), load_pointer(cx, pointer, 1))
      in .fixed_list?     then elements(cx, layout, pointer, layout.type.as(Types::ListType).length.not_nil!)
      in .record?         then Lifter.record(layout) { |child, i| load(cx, child, pointer + layout.offsets[i]) }
      in .flags?          then Lifter.flags(layout, load_int(cx, pointer, layout.size))
      in .own?            then Lifter.own(cx, layout, cx.memory.load(UInt32, pointer))
      in .borrow?         then Lifter.borrow(cx, layout, cx.memory.load(UInt32, pointer))
      in .stream?         then Lifter.stream(cx, layout, cx.memory.load(UInt32, pointer))
      in .future?         then Lifter.future(cx, layout, cx.memory.load(UInt32, pointer))
      in .error_context?  then Lifter.error_context(cx, cx.memory.load(UInt32, pointer))
      in .representation? then raise ::Awsm::Error::Trap.new("cannot lift a resource representation")
      in .variant?
        index = load_int(cx, pointer, layout.discriminant_size)
        Lifter.variant(layout, index) { |child| load(cx, child, pointer + layout.payload_offset) }
      end
    end

    private def self.load_int(cx, pointer : UInt64, size : UInt32) : UInt32
      case size
      when 1 then cx.memory.load(UInt8, pointer).to_u32
      when 2 then cx.memory.load(UInt16, pointer).to_u32
      else        cx.memory.load(UInt32, pointer)
      end
    end

    # The pointer or length of a string or list.
    private def self.load_pointer(cx, pointer : UInt64, slot : Int32) : UInt64
      cx.options.wide? ? cx.memory.load(UInt64, pointer + 8 * slot) : cx.memory.load(UInt32, pointer + 4 * slot).to_u64
    end

    private def self.load_scalar(cx, layout, pointer) : Value
      memory = cx.memory
      case layout.type.as(Types::PrimitiveType).kind
      when .bool? then memory.load(UInt8, pointer) != 0
      when .u8?   then memory.load(UInt8, pointer)
      when .s8?   then memory.load(Int8, pointer)
      when .u16?  then memory.load(UInt16, pointer)
      when .s16?  then memory.load(Int16, pointer)
      when .u32?  then memory.load(UInt32, pointer)
      when .s32?  then memory.load(Int32, pointer)
      when .u64?  then memory.load(UInt64, pointer)
      when .s64?  then memory.load(Int64, pointer)
      when .f32?  then Lifter.canonicalize(memory.load(UInt32, pointer).unsafe_as(Float32))
      when .f64?  then Lifter.canonicalize(memory.load(UInt64, pointer).unsafe_as(Float64))
      else             Lifter.char(memory.load(UInt32, pointer))
      end
    end

    # A list or map given by its pointer and length.
    def self.list(cx : Context, layout : Layout, pointer : UInt64, length : UInt64) : Value
      check_list(cx, layout, pointer, length)
      elements(cx, layout, pointer, length.to_u32)
    end

    # Raises unless the items are aligned and in bounds.
    def self.check_list(cx : Context, layout : Layout, pointer : UInt64, length : UInt64) : Nil
      element = layout.child(0)
      raise ::Awsm::Error::Trap.new("list byte length exceeds the maximum") if length >= Layout::MAX_SIZE || length * element.size >= Layout::MAX_SIZE
      raise ::Awsm::Error::Trap.new("unaligned pointer") unless pointer.divisible_by?(element.align)
      bytes = length * element.size
      size = cx.memory.size
      raise ::Awsm::Error::Trap.new("list content out-of-bounds") if pointer > size || bytes > size - pointer
    end

    private def self.elements(cx, layout, pointer, length : UInt32) : Value
      element = layout.child(0)
      if element.type == Types::U8
        cx.spend(length.to_u64)
        return cx.memory.slice(pointer, length.to_u64).dup
      end
      cx.spend(Context::HEADER.to_u64 + length.to_u64 * sizeof(Value))
      items = Array(Value).new(length) { |i| load(cx, element, pointer + i.to_u64 * element.size) }
      Lifter.list(layout, items)
    end
  end

  # :nodoc:
  # Turns core values and handles into component values.
  module Lifter
    # Lifts a value from the front of a list of core values.
    def self.lift(cx : Context, layout : Layout, input : Iterator(UInt64)) : Value
      case layout.form
      in .scalar?         then scalar(layout, bits(input))
      in .string?         then string(cx, pointer(cx, input), pointer(cx, input))
      in .list?           then Loader.list(cx, layout, pointer(cx, input), pointer(cx, input))
      in .record?         then record(layout) { |child, _| lift(cx, child, input) }
      in .flags?          then flags(layout, bits(input).to_u32!)
      in .own?            then own(cx, layout, bits(input).to_u32!)
      in .borrow?         then borrow(cx, layout, bits(input).to_u32!)
      in .stream?         then stream(cx, layout, bits(input).to_u32!)
      in .future?         then future(cx, layout, bits(input).to_u32!)
      in .error_context?  then error_context(cx, bits(input).to_u32!)
      in .representation? then raise ::Awsm::Error::Trap.new("cannot lift a resource representation")
      in .fixed_list?
        length = layout.type.as(Types::ListType).length.not_nil!
        items = Array(Value).new(length) { lift(cx, layout.child(0), input) }
        layout.child(0).type == Types::U8 ? Bytes.new(items.size) { |i| items[i].as(UInt8) } : list(layout, items)
      in .variant?
        index = bits(input).to_u32!
        used = 0_i64
        value = variant(layout, index) do |child|
          used = child.flat_count
          lift(cx, child, input)
        end
        (layout.flat_count - 1 - used).times { bits(input) }
        value
      end
    end

    private def self.bits(input) : UInt64
      value = input.next
      value.is_a?(UInt64) ? value : raise ::Awsm::Error::Trap.new("missing core value")
    end

    private def self.pointer(cx, input) : UInt64
      cx.options.wide? ? bits(input) : bits(input).to_u32!.to_u64
    end

    def self.scalar(layout : Layout, bits : UInt64) : Value
      case layout.type.as(Types::PrimitiveType).kind
      when .bool? then bits.to_u32! != 0
      when .u8?   then bits.to_u8!
      when .s8?   then bits.to_i8!
      when .u16?  then bits.to_u16!
      when .s16?  then bits.to_i16!
      when .u32?  then bits.to_u32!
      when .s32?  then bits.to_i32!
      when .u64?  then bits
      when .s64?  then bits.to_i64!
      when .f32?  then canonicalize(bits.to_u32!.unsafe_as(Float32))
      when .f64?  then canonicalize(bits.unsafe_as(Float64))
      else             char(bits.to_u32!)
      end
    end

    # Replaces NaNs by the canonical NaN.
    def self.canonicalize(value : Float32) : Float32
      value.nan? ? 0x7fc0_0000_u32.unsafe_as(Float32) : value
    end

    # :ditto:
    def self.canonicalize(value : Float64) : Float64
      value.nan? ? 0x7ff8_0000_0000_0000_u64.unsafe_as(Float64) : value
    end

    def self.char(code : UInt32) : Char
      raise ::Awsm::Error::Trap.new("invalid `char` bit pattern") if code >= 0x110000 || 0xD800 <= code <= 0xDFFF
      code.to_i32.unsafe_chr
    end

    def self.string(cx : Context, pointer : UInt64, length : UInt64) : Value
      string = StringCodec.load(cx, pointer, length)
      cx.for_guest? ? string : string.string
    end

    def self.list(layout : Layout, items : Array(Value)) : Value
      return Values::List.new(items) unless layout.type.is_a?(Types::MapType)
      Values::Map.new(items.map { |item| item.as(Values::Tuple).items }.map { |pair| {pair[0], pair[1]} })
    end

    def self.record(layout : Layout, & : Layout, Int32 -> Value) : Value
      items = layout.children.map_with_index { |child, i| (yield child.not_nil!, i).as(Value) }
      type = layout.type
      return Values::Tuple.new(items) unless type.is_a?(Types::RecordType)
      Values::Record.new(type.names, items)
    end

    def self.variant(layout : Layout, index : UInt32, & : Layout -> Value) : Value
      raise ::Awsm::Error::Trap.new("invalid variant discriminant") if index >= layout.children.size
      # Also for a processor that guesses that it is.
      index = ::Awsm::Asm::Speculation.guard(index.to_u64, index.to_u64, layout.children.size.to_u64 - 1)
      child = layout.children[index]
      payload = child ? yield(child) : nil
      case type = layout.type
      when Types::EnumType    then Values::Enum.new(type.labels[index])
      when Types::OptionType  then Values::Option.new(payload)
      when Types::ResultType  then Values::Result.new(index == 0, payload)
      when Types::VariantType then Values::Variant.new(type.cases[index].name, payload)
      else                         Values::Variant.new(type.as(Types::UnionType).cases[index].name, payload)
      end
    end

    def self.flags(layout : Layout, bits : UInt32) : Value
      labels = layout.type.as(Types::FlagsType).labels
      Values::Flags.from_bits(labels, bits)
    end

    def self.own(cx : Context, layout : Layout, index : UInt32) : Value
      handle = resource_handle(cx, index, layout.type.as(Types::OwnType).resource)
      raise ::Awsm::Error::Trap.new("cannot remove owned resource while borrowed") if handle.num_lends > 0
      raise ::Awsm::Error::Trap.new("cannot lift own resource from a borrow") unless handle.own?
      cx.instance.handles.remove(index)
      Resource.new(handle.type, handle.rep, true)
    end

    def self.borrow(cx : Context, layout : Layout, index : UInt32) : Value
      handle = resource_handle(cx, index, layout.type.as(Types::BorrowType).resource)
      cx.borrow_scope.as?(Subtask).try(&.add_lender(handle))
      resource = Resource.new(handle.type, handle.rep, false)
      cx.host_borrows << resource unless cx.for_guest?
      resource
    end

    private def self.resource_handle(cx, index, type) : ResourceHandle
      handle = cx.instance.handles[index]
      actual = cx.instance.binding(type).actual
      return handle if handle.is_a?(ResourceHandle) && handle.type == actual
      raise Component.wrong_handle(cx.instance, index, handle, actual)
    end

    def self.error_context(cx : Context, index : UInt32) : Value
      error = cx.instance.handles[index]
      error.is_a?(ErrorContext) ? error : raise ::Awsm::Error::Trap.new("handle index #{index} used with the wrong type")
    end

    def self.stream(cx : Context, layout : Layout, index : UInt32) : Value
      StreamReader.new(cx.instance.store, readable_end(cx, layout, index, StreamEnd), !cx.for_guest?)
    end

    def self.future(cx : Context, layout : Layout, index : UInt32) : Value
      FutureReader.new(cx.instance.store, readable_end(cx, layout, index, FutureEnd), !cx.for_guest?)
    end

    private def self.readable_end(cx, layout, index, kind : T.class) : CopyEnd forall T
      copy_end = cx.instance.handles[index]
      unless copy_end.is_a?(T) && copy_end.reader? && copy_end.element == layout.type.as(Types::AsyncType).element
        raise ::Awsm::Error::Trap.new("handle index #{index} used with the wrong type")
      end
      noun = copy_end.noun
      raise ::Awsm::Error::Trap.new("cannot remove busy #{noun}") if copy_end.busy?
      if copy_end.state.done?
        raise ::Awsm::Error::Trap.new(copy_end.future? ? "cannot lift future after previous read succeeded" : "cannot lift stream after being notified that the writable end dropped")
      end
      raise ::Awsm::Error::Trap.new("cannot lift #{noun} while it's in a waitable set") if copy_end.waitable_set
      cx.instance.handles.remove(index)
      copy_end.owner = nil
      copy_end.index = 0_u32
      copy_end
    end

    # Lifts all parameters, from core values or from memory.
    def self.params(cx : Context, signature : Signature, input : Iterator(UInt64)) : Array(Value)
      unless signature.spill_params?
        return signature.params.map { |layout| lift(cx, layout, input).as(Value) }
      end
      tuple = signature.param_tuple.not_nil!
      Loader.load(cx, tuple, check_area(cx, tuple, pointer(cx, input))).as(Values::Tuple).items
    end

    # Lifts the result of a synchronous call, or the arguments of `task.return`.
    def self.result(cx : Context, layout : Layout?, spilled : Bool, input : Iterator(UInt64)) : Array(Value)
      return [] of Value unless layout
      return [lift(cx, layout, input).as(Value)] unless spilled
      [Loader.load(cx, layout, check_area(cx, layout, pointer(cx, input))).as(Value)]
    end

    # Checks a pointer to values passed in memory.
    def self.check_area(cx : Context, layout : Layout, pointer : UInt64) : UInt64
      raise ::Awsm::Error::Trap.new("unaligned pointer") unless pointer.divisible_by?(layout.align)
      size = cx.memory.size
      raise ::Awsm::Error::Trap.new("pointer out of bounds of memory") if pointer > size || layout.size > size - pointer
      pointer
    end
  end
end
