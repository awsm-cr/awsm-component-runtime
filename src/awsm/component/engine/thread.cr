module Awsm::Component
  # :nodoc:
  alias Callback = -> Nil

  # :nodoc:
  # A guest thread: one core WebAssembly stack, running on its own fiber.
  #
  # Exactly one fiber of a store runs at a time. `#resume` hands control to the
  # thread's fiber and waits until that fiber exits or blocks, so threads are
  # coroutines regardless of how many OS threads Crystal uses. This follows the
  # `Thread` class of the Canonical ABI's reference definitions.
  class GuestThread
    enum State
      # Blocked until another thread resumes it explicitly.
      Suspended
      # Blocked until its ready condition holds.
      Waiting
      Running
      Exited
    end

    # Why a thread gave up control.
    private record Pause, switch_to : GuestThread? = nil, error : Exception? = nil

    private enum Signal
      Run
      Kill
    end

    getter task : Task
    getter state = State::Suspended
    getter fiber : Fiber?
    property index : UInt32? = nil
    property? cancellable = false

    # `context.get`/`context.set` slots.
    getter storage = StaticArray(UInt64, 2).new(0_u64)

    @ready : Proc(Bool)? = nil
    # Whether the thread runs on a fiber that also has other things to do.
    @inline = false
    @body : Proc(GuestThread, Nil)?

    # Threads share the instructions of the call by the host that caused them.
    @meter : ::Awsm::Runtime::Meter?

    def initialize(@task : Task, &body : GuestThread ->)
      @body = body
      @meter = ::Awsm::Runtime::Meter.current? || @task.instance.store.new_meter
      @signals = Channel(Signal).new(1)
      @pauses = Channel(Pause).new(1)
    end

    # A stand-in for a call that runs to completion on the current fiber, such as
    # `realloc`, with thread-local state of its own. It must never block.
    def self.inline(instance : InstanceState) : self
      thread = new(Task.new(Types::FuncType.new, CanonOptions.new, instance, -> { [] of Value }, ->(_result : Array(Value)?) { })) { |_| }
      thread.run_inline
      thread
    end

    protected def run_inline : Nil
      @body = nil
      @inline = true
      @fiber = Fiber.current
      @state = State::Running
    end

    # :nodoc:
    # Makes a stand-in that is not in use any more one for the current fiber.
    def reuse_inline(meter : ::Awsm::Runtime::Meter?, @fiber : Fiber = Fiber.current) : Nil
      @state = State::Running
      @storage.fill(0_u64)
      @meter = meter
    end

    # :nodoc:
    # Forgets the fiber, which would otherwise be kept alive.
    def finish_inline : Nil
      @state = State::Exited
      @fiber = nil
      @meter = nil
    end

    def store_slot(slot : Int, value : UInt64) : Nil
      @storage[slot] = value
    end

    def store : Store
      @task.instance.store
    end

    def suspended? : Bool
      @state.suspended?
    end

    def exited? : Bool
      @state.exited?
    end

    # Whether the thread waits for a condition that now holds.
    def ready? : Bool
      @state.waiting? && @ready.not_nil!.call
    end

    # Runs the thread, and any thread it switches to, until one blocks or exits.
    # Must not be called by the thread itself. Raises what the thread raised.
    def resume : Nil
      previous = store.current_thread
      thread = self.as(GuestThread?)
      while thread
        pause = thread.run(store)
        if error = pause.error
          raise error
        end
        thread = pause.switch_to
      end
    ensure
      store.current_thread = previous
    end

    protected def run(store : Store) : Pause
      stop_waiting if @state.waiting?
      @state = State::Running
      store.current_thread = self
      if body = @body
        @body = nil
        start(body)
      else
        @signals.send(Signal::Run)
      end
      @pauses.receive
    end

    private def start(body : GuestThread ->) : Nil
      store.track(self)
      spawn(name: "awsm guest thread") do
        # Set here since another OS thread may run the fiber before `spawn` returns.
        @fiber = Fiber.current
        error = nil
        begin
          ::Awsm::Runtime::Meter.use(@meter) { body.call(self) }
        rescue ex
          error = ex
        end
        @state = State::Exited
        store.untrack(self)
        @pauses.send(Pause.new(error: error))
      end
    end

    # Unwinds a blocked thread's stack.
    def kill : Nil
      return if @state.exited? || @state.running?
      stop_waiting if @state.waiting?
      if @body
        @body = nil
        @state = State::Exited
        return
      end
      @signals.send(Signal::Kill)
      @pauses.receive
    end

    # Blocks until resumed. Must be called on the thread's own fiber.
    def suspend(switch_to : GuestThread? = nil) : Nil
      if @inline
        stop_waiting if @state.waiting?
        @state = State::Running
        raise ::Awsm::Error::Trap.new("cannot block a synchronous task before returning")
      end
      @state = State::Suspended unless @state.waiting?
      @pauses.send(Pause.new(switch_to))
      raise ThreadKilled.new if @signals.receive.kill?
    end

    # Blocks until the condition holds. Returns at once when it already does.
    def wait_until(&ready : -> Bool) : Nil
      return if ready.call
      start_waiting(ready)
      suspend
    end

    # Like `#wait_until`, but lets other ready threads run first in any case.
    def yield_until(&ready : -> Bool) : Nil
      start_waiting(ready)
      suspend
    end

    # Lets other ready threads run first.
    def yield_now : Nil
      start_waiting(-> { true })
      suspend
    end

    # Makes a suspended thread runnable.
    def resume_later : Nil
      start_waiting(-> { true })
    end

    # Blocks and transfers control to a suspended thread. With `requeue`, this
    # thread stays runnable.
    def switch_to(other : GuestThread, requeue : Bool) : Nil
      start_waiting(-> { true }) if requeue
      suspend(other)
    end

    # Like `#switch_to`, but only when `other` is ready to run.
    def promote(other : GuestThread, requeue : Bool) : Nil
      if other.ready?
        other.stop_waiting
        switch_to(other, requeue)
      elsif requeue
        yield_now
      else
        suspend
      end
    end

    private def start_waiting(ready : -> Bool) : Nil
      # The event loop looks at all of them.
      store.pay(store.waiting.size.to_u64)
      @ready = ready
      @state = State::Waiting
      store.waiting << self
    end

    protected def stop_waiting : Nil
      @ready = nil
      @state = State::Suspended
      store.waiting.delete(self)
    end
  end
end
