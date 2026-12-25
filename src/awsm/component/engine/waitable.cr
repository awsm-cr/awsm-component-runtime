module Awsm::Component
  # :nodoc:
  enum EventCode : UInt32
    None
    Subtask
    StreamRead
    StreamWrite
    FutureRead
    FutureWrite
    TaskCancelled
  end

  # :nodoc:
  record Event, code : EventCode, index : UInt32 = 0_u32, payload : UInt32 = 0_u32

  # :nodoc:
  # Something a guest can wait for: a subtask, or the end of a stream or future.
  abstract class Waitable
    getter waitable_set : WaitableSet?
    property? sync_waiter = false
    @pending : Proc(Event)?

    # Whether this is a subtask, for error messages.
    abstract def noun : String

    # Events are computed on delivery, so a later state change can still be
    # merged into an undelivered one.
    def notify(&event : -> Event) : Nil
      @pending = event
      @waitable_set.try(&.pending.add(self))
    end

    def pending_event? : Bool
      !@pending.nil?
    end

    def take_event : Event
      pending = @pending || raise ::Awsm::Error::Trap.new("no pending event")
      @pending = nil
      @waitable_set.try(&.pending.delete(self))
      pending.call
    end

    # Blocks the thread until an event is pending.
    def wait_for_event(thread : GuestThread) : Nil
      @sync_waiter = true
      thread.wait_until { pending_event? }
    ensure
      @sync_waiter = false
    end

    def join(set : WaitableSet?) : Nil
      @waitable_set.try(&.remove(self))
      @waitable_set = set
      set.try(&.add(self))
    end
  end

  # :nodoc:
  class WaitableSet
    # Those with an event, in the order in which they got one, so that none starves
    # others.
    getter pending = Set(Waitable).new.compare_by_identity
    getter num_waiting = 0
    @size = 0

    def add(waitable : Waitable) : Nil
      @size += 1
      @pending << waitable if waitable.pending_event?
    end

    def remove(waitable : Waitable) : Nil
      @size -= 1
      @pending.delete(waitable)
    end

    def pending_event? : Bool
      !@pending.empty?
    end

    # Delivers the oldest event.
    def take_event : Event
      waitable = @pending.first? || raise ::Awsm::Error::Trap.new("no pending event")
      waitable.take_event
    end

    def poll : Event
      pending_event? ? take_event : Event.new(:none)
    end

    def wait(thread : GuestThread) : Event
      waiting { thread.wait_until { pending_event? } }
      take_event
    end

    # Waits on behalf of a task that returned to the event loop.
    def wait_from_callback(thread : GuestThread) : Event
      task = thread.task
      waiting do
        thread.wait_until { task.instance.exclusive_thread.nil? && (pending_event? || task.pending_cancel?) }
      end
      task.deliver_pending_cancel ? Event.new(:task_cancelled) : take_event
    end

    private def waiting(&) : Nil
      @num_waiting += 1
      yield
    ensure
      @num_waiting -= 1
    end

    def drop : Nil
      raise ::Awsm::Error::Trap.new("cannot drop waitable set with waiters") if @num_waiting > 0
      raise ::Awsm::Error::Trap.new("cannot drop waitable set with elements") unless @size == 0
    end
  end

  # :nodoc:
  # A call made by a guest, from the caller's side.
  class Subtask < Waitable
    enum State : UInt32
      Starting
      Started
      Returned
      CancelledBeforeStarted
      CancelledBeforeReturned
    end

    getter state = State::Starting
    getter flat_results = [] of UInt64
    property on_cancel : OnCancel?
    property? cancellation_requested = false
    @lenders : Array(ResourceHandle)? = [] of ResourceHandle

    def noun : String
      "subtask"
    end

    def started : Nil
      @state = State::Started
    end

    def resolved? : Bool
      @state.value >= State::Returned.value
    end

    def resolve(@state : State, @flat_results : Array(UInt64) = [] of UInt64) : Nil
    end

    def add_lender(handle : ResourceHandle) : Nil
      handle.num_lends += 1
      @lenders.not_nil! << handle
    end

    # Ends the loan of borrowed handles once the caller learns of the result.
    def deliver_resolve : Nil
      @lenders.try(&.each { |handle| handle.num_lends -= 1 })
      @lenders = nil
    end

    def resolve_delivered? : Bool
      @lenders.nil?
    end

    def drop : Nil
      raise ::Awsm::Error::Trap.new("cannot drop a subtask which has not yet resolved") unless resolve_delivered?
      join(nil)
    end
  end
end
