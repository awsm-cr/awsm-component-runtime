module Awsm::Component
  # :nodoc:
  # Bounds how many of something the instances of a store may have at a time.
  class Quota
    property limit : Int32
    getter used = 0

    # *claim* accounts for their memory, if that is limited.
    def initialize(@noun : String, @limit : Int32, @claim : ::Awsm::Runtime::Space::Claim? = nil)
    end

    # Counts another one, which takes this many *bytes*.
    def take(bytes : UInt64 = 0_u64) : Nil
      raise ::Awsm::Error::Trap.new("the store has no room for more than #{@limit} #{@noun}") if @used >= @limit
      if (claim = @claim) && !claim.grow(bytes)
        raise ::Awsm::Error::Trap.new("the memory budget of the store has no room for more #{@noun}")
      end
      @used += 1
    end

    # Ends what `#take` began, with the same *bytes*.
    def give_back(bytes : UInt64 = 0_u64) : Nil
      @claim.try(&.shrink(bytes))
      @used -= 1
    end

    # Ends all of them. There can be no more if their memory is limited.
    def close : Nil
      @claim.try(&.close)
    end
  end

  # :nodoc:
  # Like `Quota`, for use by several threads.
  class ThreadQuota
    @limit : Atomic(Int32)
    @used = Atomic(Int32).new(0)

    # What a thread takes for its stacks and itself, roughly.
    private SIZE = 128_u64 * 1024

    # *claim* accounts for their memory, if that is limited.
    def initialize(@noun : String, limit : Int32, @claim : ::Awsm::Runtime::Space::Claim? = nil)
      @limit = Atomic(Int32).new(limit)
    end

    def limit : Int32
      @limit.get
    end

    def limit=(limit : Int32) : Int32
      @limit.set(limit)
    end

    def take : Nil
      if @used.add(1) >= limit
        @used.sub(1)
        raise ::Awsm::Error::Trap.new("the store has no room for more than #{limit} #{@noun}")
      end
      return if (claim = @claim).nil? || claim.grow(SIZE)
      @used.sub(1)
      raise ::Awsm::Error::Trap.new("the memory budget of the store has no room for more #{@noun}")
    end

    def give_back : Nil
      @claim.try(&.shrink(SIZE))
      @used.sub(1)
    end

    # Ends all of them. No other thread may use this at the same time.
    def close : Nil
      @claim.try(&.close)
    end
  end

  # :nodoc:
  # An index space handed out to guests. Index 0 is never used, and freed indices
  # are reused most recently freed first.
  class HandleTable(T)
    MAX_LENGTH = (1 << 28) - 1

    # *quota* counts the entries of this and other tables.
    def initialize(@noun : String, @quota : Quota)
      @entries = [nil] of T?
      @free = [] of UInt32
    end

    # Bytes that an entry takes, roughly. The host may keep a buffer for each
    # resource it gives to a guest.
    protected def self.size_of(entry) : UInt64
      entry.is_a?(ResourceHandle) && entry.type.is_a?(HostResourceType) ? 65_536_u64 : 256_u64
    end

    def []?(index : UInt32) : T?
      # The first entry is always nil. A processor that guesses that the index is in
      # bounds gets it, too.
      index = index.to_u64
      @entries[::Awsm::Asm::Speculation.guard(index, index, @entries.size.to_u64 - 1)]?
    end

    def [](index : UInt32) : T
      self[index]? || raise ::Awsm::Error::Trap.new("unknown #{@noun} index #{index}")
    end

    def add(entry : T) : UInt32
      @quota.take(HandleTable.size_of(entry))
      if index = @free.pop?
        @entries[index] = entry
        return index
      end
      raise ::Awsm::Error::Trap.new("#{@noun} table is full") if @entries.size > MAX_LENGTH
      @entries << entry
      (@entries.size - 1).to_u32
    end

    def remove(index : UInt32) : T
      entry = self[index]
      @entries[index] = nil
      @quota.give_back(HandleTable.size_of(entry))
      @free << index
      entry
    end

    def each(& : T ->) : Nil
      @entries.each { |entry| yield entry if entry }
    end
  end

  # :nodoc:
  # An entry of an instance's handle table that refers to a resource. Its type is
  # the actual one, not one of the static types that stand for it.
  class ResourceHandle
    getter type : Types::ResourceType
    getter rep : Representation
    getter? own : Bool

    # The task that must drop this borrow before it returns.
    getter borrow_scope : Task?

    # Number of borrows lent out from an owned handle.
    property num_lends = 0

    def initialize(@type : Types::ResourceType, @rep : Representation, @own : Bool, @borrow_scope : Task? = nil)
    end
  end
end
