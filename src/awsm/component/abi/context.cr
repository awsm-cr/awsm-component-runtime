# :nodoc:
module Awsm::Component::Abi
  # :nodoc:
  # Bounds-checked access to a guest's linear memory.
  struct GuestMemory
    def initialize(@memory : ::Awsm::Runtime::Memory)
    end

    def size : UInt64
      @memory.byte_size
    end

    # The bytes at an address. Only valid until guest code runs again, since the
    # memory may move when it grows.
    def slice(pointer : UInt64, length : UInt64) : Bytes
      size = self.size
      raise ::Awsm::Error::Trap.new("pointer out of bounds of memory") if pointer > size || length > size - pointer
      raise ::Awsm::Error::Trap.new("memory range is too large") if length > Int32::MAX
      return Bytes.empty if length == 0
      start, length = @memory.range(pointer, length)
      Bytes.new(start, length.to_i32!)
    end

    def load(type : T.class, pointer : UInt64) : T forall T
      IO::ByteFormat::LittleEndian.decode(T, slice(pointer, sizeof(T).to_u64))
    end

    def store(value : Int::Primitive, pointer : UInt64) : Nil
      IO::ByteFormat::LittleEndian.encode(value, slice(pointer, sizeof(typeof(value)).to_u64))
    end
  end

  # :nodoc:
  # What lifting and lowering need to know about the guest whose memory and
  # handles are involved.
  class Context
    getter options : CanonOptions
    getter instance : InstanceState

    # The call that borrowed handles belong to: a `Subtask` when lifting them
    # from the caller, a `Task` when lowering them into the callee.
    getter borrow_scope : Task | Subtask | Nil

    # Whether lifted values go straight to another guest.
    property? for_guest : Bool

    # Borrowed handles given to the host, which expire with the call.
    getter host_borrows = [] of Resource

    def initialize(@options : CanonOptions, @instance : InstanceState, @borrow_scope = nil, @for_guest = false)
    end

    def memory : GuestMemory
      GuestMemory.new(@options.memory || raise ::Awsm::Error::Trap.new("canonical option `memory` is required"))
    end

    # What a value takes on the heap besides its content, roughly.
    HEADER = 64

    @spent = 0_u64
    # Accounts for what does not fit in `UNCLAIMED`, once there is any.
    @claim : ::Awsm::Runtime::Space::Claim?
    @claimed = 0_u64

    # Bytes for which it is not worth asking whether there is memory.
    private UNCLAIMED = 65_536_u64

    # Counts host memory for lifted values. Traps when it is too much for a call.
    def spend(bytes : UInt64) : Nil
      @instance.store.pay_for_bytes(bytes)
      @spent += bytes
      claim(@spent - UNCLAIMED - @claimed) if @spent > UNCLAIMED + @claimed
      return if @spent <= @instance.store.max_call_size
      raise ::Awsm::Error::Trap.new("the values of a call take more than #{@instance.store.max_call_size} bytes of host memory")
    end

    private def claim(bytes : UInt64) : Nil
      claim = @claim ||= @instance.store.core.claim? || return
      # In steps, since this may be about one of many small values.
      bytes = Math.max(bytes, UNCLAIMED)
      raise ::Awsm::Error::Trap.new("the memory budget of the store has no room for the values of a call") unless claim.grow(bytes)
      @claimed += bytes
    end

    # Starts to count for another call.
    def reset_spending : Nil
      @spent = 0_u64
      @claim.try(&.shrink(@claimed))
      @claimed = 0_u64
    end

    # The bit that marks a `latin1+utf16` length as UTF-16.
    def utf16_tag : UInt64
      @options.wide? ? 1_u64 << 63 : 1_u64 << 31
    end

    # Allocates guest memory for some `content`, which is named in errors.
    def allocate(align : UInt32, size : UInt64, content : String = "string") : UInt64
      reallocate(0_u64, 0_u64, align, size, content)
    end

    # The fiber that uses this, which has to be the current one.
    protected def fiber : Fiber
      Fiber.current
    end

    def reallocate(pointer : UInt64, old_size : UInt64, align : UInt32, size : UInt64, content : String = "string") : UInt64
      fiber = self.fiber
      realloc = @options.realloc || raise ::Awsm::Error::Trap.new("canonical option `realloc` is required")
      result = @instance.store.call_inline(@instance, fiber) do
        @instance.without_leaving do
          realloc.prepared.call(fiber) do |slots|
            slots[0] = pointer
            slots[1] = old_size
            slots[2] = align.to_u64
            slots[3] = size
          end
        end
      end
      result &= UInt32::MAX unless @options.wide?
      raise ::Awsm::Error::Trap.new("realloc return: result not aligned, unaligned pointer to #{content}") unless result.divisible_by?(align)
      limit = memory.size
      raise ::Awsm::Error::Trap.new("realloc return: beyond end of memory, #{content} content out-of-bounds") if result > limit || size > limit - result
      result
    end
  end
end
