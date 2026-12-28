module Awsm::Component
  # Calls one function of a component without the cost of `Value`s and of a fiber
  # for each call. Meant for functions that are called for every request or message.
  #
  # The caller passes the arguments in the flat form of the Canonical ABI: records
  # and tuples are the sequence of their fields, and an `option` is 0 or 1 followed
  # by its content. `awsm-bindgen` and `Instance#call` are easier to use.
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
    @realloc : ::Awsm::Runtime::PreparedCall?
    @post_return : ::Awsm::Runtime::PreparedCall?
    @meter : ::Awsm::Runtime::Meter?

    # :nodoc:
    def initialize(@type : Types::FuncType, core : CoreFunction, @options : CanonOptions, @instance : InstanceState, @signature : Abi::Signature)
      @core = ::Awsm::Runtime::PreparedCall.new(core.instance)
      @realloc = @options.realloc.try { |function| ::Awsm::Runtime::PreparedCall.new(function.instance) }
      @post_return = @options.post_return.try { |function| ::Awsm::Runtime::PreparedCall.new(function.instance) }
    end

    # Yields a call, whose arguments the block has to push before it runs it. Returns
    # what the block does. The block must copy what it needs of the guest's memory.
    def call(& : DirectCall -> T) : T forall T
      store = @instance.store
      store.directly do
        meter = ::Awsm::Runtime::Meter.current? || fresh_meter
        call = @unused || DirectCall.new(@core, @realloc, @post_return, @options, @instance, @signature)
        @unused = nil
        previous = store.current_thread
        store.current_thread = call.start(meter)
        begin
          result = ::Awsm::Runtime::Meter.use(meter) do
            value = yield call
            call.finish
            value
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
    @arguments = StaticArray(UInt64, Abi::MAX_FLAT_PARAMS).new(0_u64)
    @count = 0
    @result = 0_u64
    @ran = false
    @parameters : Array(::Awsm::Types::ValueType)

    # :nodoc:
    def initialize(@core : ::Awsm::Runtime::PreparedCall, @realloc : ::Awsm::Runtime::PreparedCall?, @post_return : ::Awsm::Runtime::PreparedCall?,
                   @options : CanonOptions, @instance : InstanceState, @signature : Abi::Signature)
      @parameters = @signature.core_type.params.types
      @thread = GuestThread.inline(@instance)
    end

    # :nodoc:
    def start(meter : ::Awsm::Runtime::Meter?) : GuestThread
      @count = 0
      @ran = false
      @thread.reuse_inline(meter)
      @thread
    end

    # :nodoc:
    def finish : Nil
      return unless @ran
      @post_return.try do |post_return|
        result = @result
        @instance.without_leaving { post_return.call { |slots| slots[0] = result } }
      end
    end

    # :nodoc:
    def leave : Nil
      @thread.finish_inline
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
    # more, the result is in the guest's memory at the returned address, see `#load`.
    # Is 0 for a function without result.
    def run : UInt64
      raise ValueError.new("the function was already called") if @ran
      raise ValueError.new("expected #{@parameters.size} core values, got #{@count}") unless @count == @parameters.size
      @ran = true
      count = @count
      arguments = pointerof(@arguments).as(UInt64*)
      @result = @core.call { |slots| arguments.copy_to(slots, count) }
      @result &= UInt32::MAX unless wide_result?
      @result
    end

    private def wide_result? : Bool
      @signature.core_type.results.types.first?.try { |type| type.i64? || type.f64? } || false
    end

    # The number at an address in the guest's memory.
    def load(type : T.class, address : UInt64) : T forall T
      raise ::Awsm::Error::Trap.new("unaligned pointer") unless address.divisible_by?(sizeof(T))
      memory.load(T, address)
    end

    # The bytes of a list in the guest's memory whose address and length are at
    # *address*. Only valid within the block of the call.
    def load_bytes(address : UInt64) : Bytes
      memory.slice(load(UInt32, address).to_u64, load(UInt32, address + 4).to_u64)
    end

    # A copy of the string whose address and length are at *address*.
    def load_string(address : UInt64) : String
      string = String.new(load_bytes(address))
      raise ::Awsm::Error::Trap.new("invalid utf-8 sequence") unless string.valid_encoding?
      string
    end

    private def memory : Abi::GuestMemory
      Abi::GuestMemory.new(@options.memory || raise ::Awsm::Error::Trap.new("canonical option `memory` is required"))
    end

    private def add(bits : UInt64, & : ::Awsm::Types::ValueType -> Bool) : Nil
      expected = @parameters[@count]? || raise ValueError.new("expected only #{@parameters.size} core values")
      raise ValueError.new("expected an #{expected} as core value #{@count}") unless yield expected
      @arguments[@count] = bits
      @count += 1
    end

    # Like `Abi::Context#allocate`.
    private def allocate(align : UInt32, size : UInt64) : UInt64
      realloc = @realloc || raise ::Awsm::Error::Trap.new("canonical option `realloc` is required")
      raise ValueError.new("the function was already called") if @ran
      @instance.store.pay_for_bytes(size)
      storage = @thread.storage
      @thread.store_slot(0, 0_u64)
      @thread.store_slot(1, 0_u64)
      pointer = @instance.without_leaving do
        realloc.call do |slots|
          slots[0] = 0_u64
          slots[1] = 0_u64
          slots[2] = align.to_u64
          slots[3] = size
        end
      end & UInt32::MAX
      @thread.store_slot(0, storage[0])
      @thread.store_slot(1, storage[1])
      raise ::Awsm::Error::Trap.new("realloc return: result not aligned") unless pointer.divisible_by?(align)
      limit = memory.size
      raise ::Awsm::Error::Trap.new("realloc return: beyond end of memory") if pointer > limit || size > limit - pointer
      pointer
    end
  end
end
