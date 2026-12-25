module Awsm::Component
  # :nodoc:
  # The threads of a store that run in parallel with everything else in it, which
  # guests start with `thread.spawn-ref shared` and `thread.spawn-indirect shared`.
  #
  # They run shared core functions. Those can only use what is shared itself, which
  # no import or other built-in of a component is, so these threads never touch
  # handles, tasks or the event loop.
  class ParallelThreads
    # Handles never get so high. Built-ins do not accept the numbers of these
    # threads, none of which could do anything to one that is running.
    private FIRST_NUMBER = HandleTable::MAX_LENGTH.to_u32 + 1

    # Threads that can be expected to run at the same time.
    getter parallelism : Int32

    @failure = Atomic(Exception?).new(nil)
    @stopped = Atomic(Bool).new(false)
    @numbers = Atomic(UInt32).new(0_u32)
    @running = WaitGroup.new

    def initialize(@store : Store, @quota : ThreadQuota, @context : Fiber::ExecutionContext?)
      context = @context
      @parallelism = context.responds_to?(:capacity) ? context.capacity : 1
    end

    # What went wrong in the first thread that failed.
    def failure : Exception?
      @failure.get
    end

    # Runs a function on a new thread and returns the thread's number.
    def start(function : ::Awsm::Runtime::Function, argument : ::Awsm::Value) : UInt32
      raise LockedDown.new if @stopped.get
      @quota.take
      @running.add
      meter = ::Awsm::Runtime::Meter.current?
      begin
        spawn_fiber do
          ::Awsm::Runtime::Meter.use(meter) { function.call([argument]) }
        rescue ex
          fail(ex)
        ensure
          finish
        end
      rescue ex
        # There was no memory for its stack, for example.
        finish
        raise ex
      end
      FIRST_NUMBER + @numbers.add(1) % FIRST_NUMBER
    end

    # Makes all threads end soon. What runs in the core store ends, too.
    def stop : Nil
      # Threads that are about to start others see either this or the interruption.
      return if @stopped.swap(true) || @numbers.get == 0
      @store.core.interrupt
    end

    # Waits until no thread is left.
    def wait : Nil
      @running.wait
    end

    private def spawn_fiber(&block : ->) : Nil
      name = "awsm parallel guest thread"
      if context = @context
        context.spawn(name: name, &block)
      else
        spawn(name: name, &block)
      end
    end

    private def finish : Nil
      @quota.give_back
      @running.done
    end

    # A trap ends the store, wherever it happens.
    private def fail(error : Exception) : Nil
      # Then this did not fail but was stopped.
      return if @stopped.get
      @failure.compare_and_set(nil, error)
      @store.core.interrupt
      @store.submit { raise error unless @store.locked_down? }
      @store.drive_in_background
    end
  end
end
