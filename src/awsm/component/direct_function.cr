module Awsm::Component
  # Calls one function of a component without the cost of `Value`s and of a fiber
  # for each call. Meant for functions that are called for every request or message.
  #
  # The caller passes the arguments in the flat form of the Canonical ABI: records
  # and tuples are the sequence of their fields, and an `option` is 0 or 1 followed
  # by its content. Lists of anything but bytes are written with a `DirectValue`.
  # `awsm-bindgen` and `Instance#call` are easier to use.
  #
  # ```
  # # matches: func(key: string, body: option<list<u8>>) -> bool;
  # matches = instance.direct("example:app/filter#matches")
  #
  # matches.call do |call|
  #   call.push("orders.eu")
  #   call.push_none(2)
  #   call.run == 1
  # end
  # ```
  #
  # Several fibers may use it. They wait for each other, as for all calls into one
  # store. The function runs on the calling fiber. If it fails, that ends the store.
  class DirectFunction
    # The type of the function.
    getter type : Types::FuncType

    # Left by the last call for the next.
    @unused : DirectCall?
    @post_return : ::Awsm::Runtime::PreparedCall?
    @meter : ::Awsm::Runtime::Meter?

    # :nodoc:
    def initialize(@type : Types::FuncType, core : CoreFunction, @options : CanonOptions, @instance : InstanceState, @signature : Abi::Signature)
      @core = ::Awsm::Runtime::PreparedCall.new(core.instance)
      @post_return = @options.post_return.try { |function| ::Awsm::Runtime::PreparedCall.new(function.instance) }
    end

    # Yields a call, whose arguments the block has to push before it runs it. Returns
    # what the block does. The block must copy what it needs of the guest's memory.
    def call(& : DirectCall -> T) : T forall T
      store = @instance.store
      fiber = Fiber.current
      store.directly(fiber) do
        meter = ::Awsm::Runtime::Meter.current?(fiber) || fresh_meter
        call = @unused || DirectCall.new(@core, @post_return, @options, @instance, @signature)
        @unused = nil
        previous = store.current_thread
        store.current_thread = call.start(meter, fiber)
        begin
          result = ::Awsm::Runtime::Meter.use(meter, fiber) do
            # Passing strings and lists calls the guest, too, once for each.
            ::Awsm::Runtime::ValueStack.hold(@core.function.limits.max_stack_size, fiber) do
              value = yield call
              call.finish(fiber)
              value
            end
          end
        ensure
          store.current_thread = previous
          call.leave
        end
        @unused = call
        result
      end
    end

    # Like `Store#new_meter`, without allocating memory for each call.
    private def fresh_meter : ::Awsm::Runtime::Meter?
      limit = @instance.store.limits.max_instructions || return
      if meter = @meter
        meter.refill(limit)
        meter
      else
        @meter = ::Awsm::Runtime::Meter.new(limit)
      end
    end
  end

  # One call of a `DirectFunction`. Must not be used after the block it was given to.
  class DirectCall
    @count = 0
    @result = 0_u64
    @ran = false
    @value : DirectValue?
    @parameters : Array(::Awsm::Types::ValueType)

    # :nodoc:
    def initialize(@core : ::Awsm::Runtime::PreparedCall, @post_return : ::Awsm::Runtime::PreparedCall?,
                   options : CanonOptions, @instance : InstanceState, @signature : Abi::Signature)
      @parameters = @signature.core_type.params.types
      @thread = GuestThread.inline(@instance)
      @context = Abi::DirectContext.new(options, @instance)
    end

    # :nodoc:
    def start(meter : ::Awsm::Runtime::Meter?, fiber : Fiber) : GuestThread
      @count = 0
      @ran = false
      @value = nil
      @context.reset(fiber)
      @thread.reuse_inline(meter, fiber)
      @thread
    end

    # :nodoc:
    def finish(fiber : Fiber) : Nil
      @context.check
      return unless @ran
      @post_return.try do |post_return|
        result = @result
        @instance.without_leaving { post_return.call(fiber) { |slots| slots[0] = result } }
      end
    end

    # :nodoc:
    def leave : Nil
      @thread.finish_inline
      @context.reset
    end

    # Passes a number, truth value or character, also as the first part of a
    # `variant`, `enum`, `option` or `result`.
    def push(value : Bool) : Nil
      add(value ? 1_u64 : 0_u64, &.i32?)
    end

    # :ditto:
    def push(value : Char) : Nil
      add(value.ord.to_u64, &.i32?)
    end

    # :ditto:
    def push(value : Int8 | Int16 | Int32) : Nil
      add(value.to_i32.to_u32!.to_u64, &.i32?)
    end

    # :ditto:
    def push(value : UInt8 | UInt16 | UInt32) : Nil
      add(value.to_u64, &.i32?)
    end

    # :ditto:
    def push(value : Int64 | UInt64) : Nil
      add(value.to_u64!, &.i64?)
    end

    # :ditto:
    def push(value : Float32) : Nil
      add(value.unsafe_as(UInt32).to_u64, &.f32?)
    end

    # :ditto:
    def push(value : Float64) : Nil
      add(value.unsafe_as(UInt64), &.f64?)
    end

    # Passes a copy of the string.
    def push(value : String) : Nil
      raise ValueError.new("string is not valid UTF-8") unless value.valid_encoding?
      push_copy(value.to_slice)
    end

    # Passes a copy of the bytes as a `list<u8>`.
    def push(value : Bytes) : Nil
      push_copy(value)
    end

    # Passes a `list<u8>` of *size* bytes that the block writes. It gets the guest's
    # memory, which is only valid within the block.
    def push(size : Int32, & : Bytes ->) : Nil
      pointer = allocate(1_u32, size.to_u64)
      yield memory.slice(pointer, size.to_u64)
      add(pointer, &.i32?)
      add(size.to_u64, &.i32?)
    end

    # Passes the next parameter as a whole, which the block writes. This is the way to
    # pass lists of anything but bytes.
    #
    # ```
    # # order: func(customer: string, items: list<tuple<string, u32>>) -> u64;
    # order.call do |call|
    #   call.push("Ada")
    #   call.push do |items|
    #     items.allocate(basket.size)
    #     basket.each_with_index do |(name, count), i|
    #       items[i][0].write(name)
    #       items[i][1].write(count)
    #     end
    #   end
    #   call.run
    # end
    # ```
    def push(& : DirectValue ->) : Nil
      raise ValueError.new("the function was already called") if @ran
      slot = 0
      layout = @signature.params.find { |param| slot == @count || (slot += param.flat_count; false) }
      raise ValueError.new("no parameter begins at core value #{@count}") unless layout
      @count += layout.flat_count.to_i32
      value = DirectValue.new(@context, layout, slot.to_u64, true, true, @context.stage)
      value.clear
      yield value
    end

    # Passes `none`, whose type would take this many core values besides the first:
    # two for a string or list, one for a number.
    def push_none(size : Int32) : Nil
      add(0_u64, &.i32?)
      size.times { add(0_u64) { true } }
    end

    private def push_copy(bytes : Bytes) : Nil
      raise ValueError.new("the value is too long") if bytes.size > Abi::StringCodec::MAX_BYTE_LENGTH
      pointer = allocate(1_u32, bytes.size.to_u64)
      memory.slice(pointer, bytes.size.to_u64).copy_from(bytes)
      add(pointer, &.i32?)
      add(bytes.size.to_u64, &.i32?)
    end

    # Calls the function. Returns its result if that is a single core value. If it is
    # more, the result is in the guest's memory at the returned address. `#result` finds
    # its parts, and `#load` reads what is at an address.
    # Is 0 for a function without result.
    def run : UInt64
      raise ValueError.new("the function was already called") if @ran
      raise ValueError.new("expected #{@parameters.size} core values, got #{@count}") unless @count == @parameters.size
      @ran = true
      count = @count
      @context.advance
      @result = @context.guard { @core.call { |slots| @context.slots.copy_to(slots, count) } }
      @result &= UInt32::MAX unless wide_result?
      @result
    end

    # The result of the function, after `#run`. Raises `ValueError` if there is none.
    #
    # ```
    # # find: func(name: string) -> option<string>;
    # find.call do |call|
    #   call.push("Ada")
    #   call.run
    #   call.result.payload?.try(&.read(String))
    # end
    # ```
    def result : DirectValue
      @value ||= begin
        raise ValueError.new("the function was not called yet") unless @ran
        layout = @signature.result || raise ValueError.new("the function has no result")
        @context[0_u64] = @result
        address = @signature.spill_result? ? @context.guard { Abi::Lifter.check_area(@context, layout, @result) } : 0_u64
        DirectValue.new(@context, layout, address, !@signature.spill_result?, false, @context.stage).tap(&.verify)
      end
    end

    private def wide_result? : Bool
      @signature.core_type.results.types.first?.try { |type| type.i64? || type.f64? } || false
    end

    # The number at an address in the guest's memory.
    def load(type : T.class, address : UInt64) : T forall T
      @context.guard do
        raise ::Awsm::Error::Trap.new("unaligned pointer") unless address.divisible_by?(sizeof(T))
        memory.load(T, address)
      end
    end

    # The bytes of a list in the guest's memory whose address and length are at
    # *address*. Only valid within the block of the call.
    def load_bytes(address : UInt64) : Bytes
      @context.guard { memory.slice(load(UInt32, address).to_u64, load(UInt32, address + 4).to_u64) }
    end

    # A copy of the string whose address and length are at *address*.
    def load_string(address : UInt64) : String
      @context.guard { Abi::StringCodec.read(@context, load(UInt32, address).to_u64, load(UInt32, address + 4).to_u64)[0] }
    end

    private def memory : Abi::GuestMemory
      @context.memory
    end

    private def add(bits : UInt64, & : ::Awsm::Types::ValueType -> Bool) : Nil
      expected = @parameters[@count]? || raise ValueError.new("expected only #{@parameters.size} core values")
      raise ValueError.new("expected an #{expected} as core value #{@count}") unless yield expected
      @context[@count.to_u64] = bits
      @count += 1
    end

    private def allocate(align : UInt32, size : UInt64) : UInt64
      raise ValueError.new("the function was already called") if @ran
      @context.allocate(align, size)
    end
  end
end
