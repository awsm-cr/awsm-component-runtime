module Awsm::Component
  # An argument or result of a `DirectCall` or `DirectHostCall`, or a part of one. It
  # stays in the memory of the guest, so that nothing has to be allocated for it.
  #
  # It knows its type, and thus where its parts are. Reading or writing something else
  # than the type says raises `ValueError`.
  #
  # ```
  # # record item { name: string, price: option<u64> }
  # # variant event { closed, sold(list<item>) }
  # value.write_case(1)
  # items = value.payload
  # items.allocate(2)
  # items[0][0].write("chair")
  # items[0][1].write_case(1, 40_u64)
  # items[1][0].write("table")
  #
  # value.case_index                  # => 1
  # value.payload.size                # => 2
  # value.payload[0][0].read(String)  # => "chair"
  # value.payload[1][1].payload?.nil? # => true
  # ```
  #
  # What is not written is zero, empty, or the first case.
  #
  # Arguments that a host function gets can be read until it begins to write its result,
  # since the guest may put that in their place. Arguments for a guest can be written until
  # the guest is called. Results can be used until the block that got the call ends. After
  # that, using them raises `ValueError`.
  struct DirectValue
    # :nodoc:
    # *flat* values are at a slot of *context*, others at an address.
    def initialize(@context : Abi::DirectContext, @layout : Abi::Layout, @address : UInt64, @flat : Bool, @writable : Bool, @stage : UInt64)
    end

    # Copies a number, truth value, character, string or `list<u8>`. The type has to be
    # the one that a `Value` would have. Of `flags`, a `UInt32` has a bit for each.
    #
    # ```
    # call[0].read(String)
    # call[1].read(Int64)
    # ```
    def read(type : T.class) : T forall T
      check_use
      mismatch(T) unless @layout.form.scalar? || (@layout.form.flags? && T == UInt32)
      value = @layout.form.flags? ? load(@layout.size).to_u32! & known_flags : guarded { Abi::Lifter.scalar(@layout, load(@layout.size)) }
      value.is_a?(T) ? value : mismatch(T)
    end

    # :ditto:
    def read(type : String.class) : String
      check_use
      mismatch(String) unless @layout.form.string?
      guarded { Abi::StringCodec.read(@context, *pair)[0] }
    end

    # :ditto:
    def read(type : Bytes.class) : Bytes
      return bytes.dup unless @layout.form.fixed_list?
      Bytes.new(size) { |i| self[i].read(UInt8) }
    end

    # Yields the content of a string as UTF-8, without copying it if the guest uses that,
    # too. It is only there within the block, and only until the guest is called: by
    # writing a string or list, for example.
    #
    # ```
    # price = call[0].read_text { |name| PRICES.find { |known, _| known.to_slice == name } }
    # ```
    def read_text(& : Bytes -> T) : T forall T
      check_use
      mismatch(String) unless @layout.form.string?
      pointer, length = pair
      yield guarded { Abi::StringCodec.view(@context, pointer, length) }
    end

    # The content of a `list<u8>` without copying it. Whoever keeps it sees what the
    # guest puts there later.
    #
    # ```
    # digest.update(call[0].bytes)
    # ```
    def bytes : Bytes
      check_use
      mismatch(Bytes) unless @layout.form.list? && @layout.child(0).type == Types::U8
      guarded do
        pointer, length = items
        @context.memory.slice(pointer, length)
      end
    end

    # How many items a list or `map` has, or how many fields a record or tuple.
    #
    # ```
    # names = Array(String).new(call[0].size) { |i| call[0][i].read(String) }
    # ```
    def size : Int32
      check_use
      case @layout.form
      when .list?       then items[1].to_i32
      when .fixed_list? then @layout.type.as(Types::ListType).length.not_nil!.to_i32
      when .record?     then @layout.children.size
      else                   mismatch("a list or record")
      end
    end

    # The item of a list, or the field of a record or tuple, in the order of its type.
    # Those of a `map` are tuples of a key and a value. Raises `IndexError` if there is
    # none.
    #
    # ```
    # call[0][2].read(String)
    # ```
    def [](index : Int) : DirectValue
      raise IndexError.new unless 0 <= index < size
      index = index.to_u64
      case @layout.form
      when .record?
        return part(@layout.child(index), @address + @layout.offsets[index]) unless @flat
        part(@layout.child(index), @address + (0_u64...index).sum(0_u64) { |i| @layout.child(i).flat_count.to_u64 })
      when .list?
        element = @layout.child(0)
        DirectValue.new(@context, element, items[0] + index * element.size, false, @writable, @stage)
      else
        element = @layout.child(0)
        part(element, @address + index * (@flat ? element.flat_count.to_u64 : element.size.to_u64))
      end
    end

    # Yields each item of a list, or each field of a record or tuple.
    #
    # ```
    # call[0].each { |name| names << name.read(String) }
    # ```
    def each(& : DirectValue ->) : Nil
      size.times { |i| yield self[i] }
    end

    # Which case a variant is, in the order of its type. For an `option`, `some` is 1.
    # For a `result`, `error` is.
    #
    # ```
    # failed = call.result.case_index == 1 # a result<u32, string>
    # ```
    def case_index : Int32
      check_use
      mismatch("a variant") unless @layout.form.variant?
      index = load(@layout.discriminant_size).to_u32!.to_u64
      count = @layout.children.size.to_u64
      guarded { raise ::Awsm::Error::Trap.new("invalid variant discriminant") } if index >= count
      # Also for a processor that guesses that it is.
      ::Awsm::Asm::Speculation.guard(index, index, count - 1).to_i32
    end

    # What the current case of a variant contains. Raises `ValueError` if that has
    # nothing.
    #
    # ```
    # message = call.result.payload.read(String) if call.result.case_index == 1
    # ```
    def payload : DirectValue
      payload? || raise ValueError.new("case #{case_index} of #{@layout.type} has no payload")
    end

    # What the current case of a variant contains, or nil if that has nothing.
    #
    # ```
    # ttl = call[1].payload?.try(&.read(Int64)) # an option<s64>
    # ```
    def payload? : DirectValue?
      @layout.children[case_index].try { |child| part(child, @address + (@flat ? 1_u64 : @layout.payload_offset.to_u64)) }
    end

    # Writes a number, truth value or character, or a copy of a string or `list<u8>`.
    # The type has to be the one that a `Value` would have. For `flags`, a `UInt32` has
    # a bit for each. A string can also be `Bytes`, which have to be valid UTF-8.
    #
    # ```
    # call.result.write("done")
    # ```
    def write(value : Bool | Int::Primitive | Float32 | Float64 | Char) : Nil
      check_writable
      return write_flags(value) if @layout.form.flags?
      mismatch(value.class) if !@layout.form.scalar? || value.is_a?(Int128 | UInt128)
      store(@layout.size, Abi::Lowerer.scalar(@layout, value))
    end

    # :ditto:
    def write(value : String) : Nil
      check_writable
      mismatch(String) unless @layout.form.string?
      store_pair(*Abi::StringCodec.store(@context, value))
    end

    # :ditto:
    def write(value : Bytes) : Nil
      check_writable
      return store_pair(*Abi::StringCodec.store_bytes(@context, value)) if @layout.form.string?
      mismatch(Bytes) unless @layout.form.in?(Abi::Layout::Form::List, Abi::Layout::Form::FixedList) && @layout.child(0).type == Types::U8
      if @layout.form.fixed_list?
        raise ValueError.new("expected #{size} elements, got #{value.size}") unless value.size == size
        return value.each_with_index { |byte, i| self[i].write(byte) }
      end
      pointer = allocate_items(value.size)
      @context.memory.slice(pointer, value.size.to_u64).copy_from(value)
    end

    # Makes this a list or `map` of so many items, which the caller writes next.
    #
    # ```
    # list.allocate(names.size)
    # names.each_with_index { |name, i| list[i].write(name) }
    # ```
    def allocate(size : Int32) : Nil
      check_writable
      mismatch("a list") unless @layout.form.list?
      raise ArgumentError.new("negative size") if size < 0
      pointer = allocate_items(size)
      @context.memory.slice(pointer, size.to_u64 * @layout.child(0).size).fill(0_u8)
    end

    # Makes this case *index* of a variant, in the order of its type. The caller writes
    # its `#payload` next, if it has any. For an `option`, `some` is 1. For a `result`,
    # `error` is.
    #
    # ```
    # call.result.write_case(0) # a result<list<string>>
    # call.result.payload.allocate(1)
    # call.result.payload[0].write("Ada")
    # ```
    def write_case(index : Int32) : Nil
      check_writable
      mismatch("a variant") unless @layout.form.variant?
      raise ValueError.new("#{@layout.type} has no case #{index}") unless 0 <= index < @layout.children.size
      clear
      store(@layout.discriminant_size, index.to_u64)
    end

    # The same with a payload that `#write` takes.
    #
    # ```
    # value.write_case(1, "sold out")
    # ```
    def write_case(index : Int32, payload : Bool | Int::Primitive | Float32 | Float64 | Char | String | Bytes) : Nil
      write_case(index)
      self.payload.write(payload)
    end

    # :nodoc:
    # Raises what taking the value over as a whole would, and counts what that takes of
    # the host's memory.
    def verify : Nil
      case @layout.form
      when .scalar?
        read(Char) if @layout.type == Types::CHAR
      when .string?
        guarded { Abi::StringCodec.check(@context, *pair) }
      when .list?
        element = @layout.child(0)
        guarded { @context.spend(items[1] * element.size) }
        each(&.verify) if verify?(element)
      when .variant?
        payload?.try(&.verify)
      when .fixed_list?, .record?
        each(&.verify) if verify?(@layout)
      end
    end

    # Whether some values of the type are invalid.
    private def verify?(layout : Abi::Layout) : Bool
      case layout.form
      when .scalar?               then layout.type == Types::CHAR
      when .record?, .fixed_list? then layout.children.any? { |child| verify?(child.not_nil!) }
      else                             !layout.form.flags?
      end
    end

    # :nodoc:
    # Makes everything zero, empty, or the first case.
    def clear : Nil
      return @context.memory.slice(@address, @layout.size.to_u64).fill(0_u8) unless @flat
      @layout.flat_count.times { |i| @context[@address + i] = 0_u64 }
    end

    private def part(layout : Abi::Layout, address : UInt64) : DirectValue
      DirectValue.new(@context, layout, address, @flat, @writable, @stage)
    end

    private def check_use : Nil
      return if @context.in?(@stage)
      raise ValueError.new("the value belongs to an earlier part of the call, or to one that is over")
    end

    private def check_writable : Nil
      check_use
      raise ValueError.new("only arguments for a guest and results of the host can be written") unless @writable
    end

    private def mismatch(what) : NoReturn
      raise ValueError.new("the value is of type #{@layout.type}, not #{what}")
    end

    private def guarded(& : -> T) : T forall T
      @context.guard { yield }
    end

    private def known_flags : UInt32
      count = @layout.type.as(Types::FlagsType).labels.size
      count >= 32 ? UInt32::MAX : (1_u32 << count) - 1
    end

    private def write_flags(value) : Nil
      mismatch(value.class) unless value.is_a?(UInt32)
      raise ValueError.new("#{@layout.type} has fewer flags") unless value & ~known_flags == 0
      store(@layout.size, value.to_u64)
    end

    # The address and length of a list, whose items are in bounds then.
    private def items : {UInt64, UInt64}
      pointer, length = pair
      guarded { Abi::Loader.check_list(@context, @layout, pointer, length) }
      {pointer, length}
    end

    private def allocate_items(count : Int32) : UInt64
      element = @layout.child(0)
      bytes = count.to_u64 * element.size
      raise ValueError.new("list is too large") if bytes >= Abi::Layout::MAX_SIZE
      pointer = @context.allocate(element.align, bytes, "list")
      store_pair(pointer, count.to_u64)
      pointer
    end

    # The two words of a string or list.
    private def pair : {UInt64, UInt64}
      return {word(@context[@address]), word(@context[@address + 1])} if @flat
      size = pointer_size
      {load(size), load(size, size)}
    end

    private def word(bits : UInt64) : UInt64
      @context.options.wide? ? bits : bits & UInt32::MAX
    end

    private def store_pair(pointer : UInt64, length : UInt64) : Nil
      size = pointer_size
      store(size, pointer)
      @flat ? (@context[@address + 1] = length) : store(size, length, size)
    end

    private def pointer_size : UInt32
      @context.options.wide? ? 8_u32 : 4_u32
    end

    # The bits of a number of *size* bytes.
    private def load(size : UInt32, offset : UInt32 = 0_u32) : UInt64
      return @context[@address] if @flat
      memory = @context.memory
      address = @address + offset
      case size
      when 1 then memory.load(UInt8, address).to_u64
      when 2 then memory.load(UInt16, address).to_u64
      when 4 then memory.load(UInt32, address).to_u64
      else        memory.load(UInt64, address)
      end
    end

    private def store(size : UInt32, bits : UInt64, offset : UInt32 = 0_u32) : Nil
      return @context[@address] = bits if @flat
      Abi::Storer.store_int(@context, @address + offset, size, bits)
    end
  end
end
