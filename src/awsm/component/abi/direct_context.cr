# :nodoc:
module Awsm::Component::Abi
  # :nodoc:
  # What the `DirectValue`s of one call at a time share: where they are, and how far
  # the call is.
  class DirectContext < Context
    # Core values that are passed without memory. Those of the result begin at 0, too.
    @slots = StaticArray(UInt64, MAX_FLAT_PARAMS).new(0_u64)

    # Values can be used in one stage. A call has two: the first is for its arguments,
    # and the next for its result.
    getter stage = 0_u64

    # The result that a host function is going to write.
    property result : DirectValue?

    # Whoever makes the call. Finding out for each value takes longer than writing it.
    @fiber : Fiber?

    # Why the call has failed.
    @failure : Exception?

    def [](slot : UInt64) : UInt64
      @slots[slot]
    end

    def []=(slot : UInt64, bits : UInt64) : UInt64
      @slots[slot] = bits
    end

    # The core values from the first on.
    def slots : UInt64*
      pointerof(@slots).as(UInt64*)
    end

    protected def fiber : Fiber
      @fiber || Fiber.current
    end

    # Begins a call by *fiber*, or ends one.
    def reset(@fiber : Fiber? = nil) : Nil
      # Values from both stages of the last call are over.
      @stage += 2
      @result = nil
      @failure = nil
      reset_spending
    end

    # Ends the arguments.
    def advance : Nil
      @stage += 1
    end

    # Whether *stage* is the current one. The result of a host function begins when it
    # is used for the first time, since it may take the place of the arguments.
    def in?(stage : UInt64) : Bool
      return true if stage == @stage
      result = @result
      return false if result.nil? || stage != @stage + 1
      result.clear
      advance
      true
    end

    # Remembers how the guest fails in the block. Code of the host may rescue that,
    # but the guest cannot continue. That is different for mistakes of the host.
    def guard(& : -> T) : T forall T
      yield
    rescue ex : ValueError | IndexError
      raise ex
    rescue ex
      @failure ||= ex
      raise ex
    end

    # Raises what somebody else has rescued.
    def check : Nil
      @failure.try { |failure| raise failure }
    end

    # Counts copying what goes there as work, unlike calls with `Value`s, which do so
    # only for what comes from guests.
    def reallocate(pointer : UInt64, old_size : UInt64, align : UInt32, size : UInt64, content : String = "string") : UInt64
      guard do
        @instance.store.pay_for_bytes(size)
        super
      end
    end
  end

  # :nodoc:
  # Memory of the host in place of a guest's, for calls that do not come from one.
  class HostContext < DirectContext
    @top = 0_u64
    @linear : ::Awsm::Runtime::Memory

    def initialize(store : Store)
      @linear = ::Awsm::Runtime::Memory.new(::Awsm::Types::Limits.new(1))
      super(CanonOptions.new(memory: @linear), InstanceState.new(store))
      # It is none of the component's.
      store.instances.give_back
    end

    # Makes room for another call.
    def rewind : Nil
      @top = 0_u64
    end

    def reallocate(pointer : UInt64, old_size : UInt64, align : UInt32, size : UInt64, content : String = "string") : UInt64
      start = Abi.align_to(@top, align)
      missing = (start + size).to_i64 - @linear.byte_size.to_i64
      if missing > 0 && @linear.grow((missing - 1) // ::Awsm::Runtime::Memory::PAGE_SIZE + 1).nil?
        raise ValueError.new("the #{content} is too large")
      end
      @top = start + size
      memory.slice(start, Math.min(old_size, size)).copy_from(memory.slice(pointer, Math.min(old_size, size)))
      start
    end
  end
end
