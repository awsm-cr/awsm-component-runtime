module Awsm::Component
  # An index space handed out to guests. Index 0 is never used, and freed indices
  # are reused most recently freed first.
  #
  # :nodoc:
  class HandleTable(T)
    MAX_LENGTH = (1 << 28) - 1

    def initialize(@noun : String)
      @entries = [nil] of T?
      @free = [] of UInt32
    end

    def []?(index : UInt32) : T?
      @entries[index]?
    end

    def [](index : UInt32) : T
      self[index]? || raise ::Awsm::Error::Trap.new("unknown #{@noun} index #{index}")
    end

    def add(entry : T) : UInt32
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
      @free << index
      entry
    end

    def each(& : T ->) : Nil
      @entries.each { |entry| yield entry if entry }
    end
  end

  # An entry of an instance's handle table that refers to a resource. Its type is
  # the actual one, not one of the static types that stand for it.
  #
  # :nodoc:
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
