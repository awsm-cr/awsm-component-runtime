module Awsm::Component
  # Everything that belongs to a set of linked component instances: core
  # instances, handles, suspended tasks and host state.
  #
  # A store runs one guest thread at a time but may be used from any number of
  # fibers. Whichever fiber calls into the store drives its event loop; once the
  # call has its result, tasks still waiting for host operations keep running in
  # the background as those complete.
  #
  # After a trap the store is locked down: every later call raises `LockedDown`.
  # Call `#close` when done with a store whose tasks may still be blocked, since
  # their fibers are otherwise kept alive.
  class Store
    # The core store holding all core instances.
    getter core : ::Awsm::Runtime::Store

    # Limits applied to every core instance.
    getter limits : ::Awsm::Runtime::ExecutionLimits

    # Bytes of host memory that the values a guest passes in one call may take.
    # Exceeding them traps. Without a limit, a guest could make the host copy the
    # same part of its memory any number of times. The default is what the longest
    # list of bytes or string takes that the Component Model allows.
    property max_call_size : UInt64 = 1_u64 << 28

    # Handles that all instances together may have at a time: resources, streams,
    # futures, unfinished calls, threads and so on. More trap.
    def max_handles : Int32
      @handles.limit
    end

    # Changes `#max_handles`.
    def max_handles=(limit : Int32) : Int32
      @handles.limit = limit
    end

    # Guest threads that may exist at a time, each of which has a fiber with its
    # own stacks. Calls between components count too. More trap.
    def max_threads : Int32
      @thread_quota.limit
    end

    # Changes `#max_threads`.
    def max_threads=(limit : Int32) : Int32
      @thread_quota.limit = limit
    end

    # Instances, of components and core modules, that instantiating one component
    # may create. A small component can ask for any number by nesting.
    def max_instances : Int32
      @instances.limit
    end

    # Changes `#max_instances`.
    def max_instances=(limit : Int32) : Int32
      @instances.limit = limit
    end

    # :nodoc:
    getter handles : Quota

    # :nodoc:
    getter instances = Quota.new("instances", 10_000)

    @thread_quota : ThreadQuota

    # :nodoc:
    getter! parallel_threads : ParallelThreads

    # :nodoc:
    getter waiting = [] of GuestThread

    # :nodoc:
    property current_thread : GuestThread?

    getter? locked_down = false

    @host_data = {} of String => HostObject
    @threads = Set(GuestThread).new.compare_by_identity
    @jobs = Deque(-> Nil).new
    @jobs_lock = Sync::RWLock.new
    @driving = Atomic(Bool).new(false)
    @driver : Fiber?
    @host_operations = Atomic(Int32).new(0)
    @calls = Set(Completion).new.compare_by_identity
    @host_waits = Set(Completion).new.compare_by_identity

    # *memory_budget* limits the memory of this and other stores together.
    #
    # Threads that guests start to run in parallel, see
    # `Component.load(bytes,*,shared_everything)`, run in *thread_context*. With a
    # `Fiber::ExecutionContext::Parallel` they run on several of the operating
    # system's. nil is wherever they are started from.
    def initialize(@limits : ::Awsm::Runtime::ExecutionLimits = ::Awsm::Runtime::ExecutionLimits.default,
                   memory_budget : ::Awsm::Runtime::MemoryBudget? = nil, *,
                   thread_context : Fiber::ExecutionContext? = nil)
      @core = ::Awsm::Runtime::Store.new(memory_budget)
      @handles = Quota.new("handles", 1_000_000, @core.claim?)
      @thread_quota = ThreadQuota.new("threads", 10_000, @core.claim?)
      @parallel_threads = ParallelThreads.new(self, @thread_quota, thread_context)
    end

    # Attaches host state, retrievable by its class with `#data`.
    def attach(object : T) : T forall T
      @host_data[T.name] = HostObject::Of(T).new(object)
      object
    end

    # The attached host state of this class.
    def data(type : T.class) : T forall T
      data?(type) || raise ValueError.new("no #{T} is attached to the store")
    end

    # The attached host state of this class, or nil.
    def data?(type : T.class) : T? forall T
      @host_data[T.name]?.as?(HostObject::Of(T)).try(&.object)
    end

    # Runs the block while no guest code runs, and returns its result. Guests may
    # only be touched from within such a block.
    def exclusive(&block : -> T) : T forall T
      return block.call if inside?
      result = uninitialized T
      done = Completion.new
      submit do
        result = block.call
        done.complete
      rescue ex
        done.fail(cause(ex))
      end
      drive_until(done)
      result
    end

    # :nodoc:
    # Like `#exclusive`, but on the calling fiber. An exception ends the store, unless
    # a host function made the call, whose caller learns of it.
    def directly(fiber : Fiber = Fiber.current, & : -> T) : T forall T
      raise LockedDown.new if @locked_down
      return yield if inside?(fiber)
      # Waits for its turn when another fiber runs the store.
      while @driving.swap(true)
        exclusive { }
      end
      @driver = fiber
      begin
        raise LockedDown.new if @locked_down
        yield
      rescue ex : LockedDown
        raise ex
      rescue ex
        ex = cause(ex)
        lock_down(ex)
        raise ex
      ensure
        @driver = nil
        @driving.set(false)
        drive_in_background if jobs?
      end
    end

    # Destroys an owned handle held by the host.
    def drop(resource : Resource) : Nil
      raise ValueError.new("only owned handles can be dropped") unless resource.own?
      type = resource.type
      rep = resource.transfer
      case type
      when HostResourceType then type.destroy(rep)
      when GuestResource    then exclusive { type.destroy(rep) }
      end
    end

    # Creates a stream whose readable end can be passed to a guest.
    def stream(element : Types::ValueType? = nil) : {StreamWriter, StreamReader}
      reader = StreamEnd.new(element, nil, true)
      writer = StreamEnd.new(element, nil, false)
      reader.other = writer
      writer.other = reader
      {StreamWriter.new(self, writer), StreamReader.new(self, reader)}
    end

    # Creates a future whose readable end can be passed to a guest.
    def future(element : Types::ValueType? = nil) : {FutureWriter, FutureReader}
      reader = FutureEnd.new(element, nil, true)
      writer = FutureEnd.new(element, nil, false)
      reader.other = writer
      writer.other = reader
      {FutureWriter.new(self, writer), FutureReader.new(self, reader)}
    end

    # Terminates all blocked tasks and prevents further use. Waits for threads that
    # run in parallel to end, which they do soon.
    def close : Nil
      exclusive do
        lock_down
        @handles.close
      end
      parallel_threads.wait
      # Nobody starts or ends threads any more.
      @thread_quota.close
      @core.memory_budget.try(&.retire)
    end

    # :nodoc:
    # Calls a component function and waits for its result.
    def invoke(function : Function, args : Array(Value)) : Array(Value)
      if thread = inside_thread
        return invoke_nested(thread, function, args)
      end
      done = Completion.new
      results = [] of Value
      submit do
        raise LockedDown.new if @locked_down
        @calls << done
        function.call(-> { args }, ->(value : Array(Value)?) {
          results = value || [] of Value
          @calls.delete(done)
          done.complete
        })
      rescue ex
        ex = cause(ex)
        @calls.delete(done)
        done.fail(ex)
        raise ex unless ex.is_a?(LockedDown)
      end
      drive_until(done)
      results
    end

    # A host function calling back into a guest blocks like a synchronous import.
    private def invoke_nested(thread : GuestThread, function : Function, args : Array(Value)) : Array(Value)
      results = nil.as(Array(Value)?)
      function.call(-> { args }, ->(value : Array(Value)?) { results = value || [] of Value; nil })
      thread.wait_until { !results.nil? }
      results.not_nil!
    end

    # :nodoc:
    # Runs a host operation on its own fiber; the block given to `finish` runs
    # inside the store afterwards.
    def start_host_operation(name : String, operation : -> T, &finish : T -> Nil) : Nil forall T
      host_operation_started
      spawn(name: "awsm host #{name}") do
        outcome = begin
          operation.call
        rescue ex
          Failure.new(ex)
        end
        submit do
          host_operation_finished
          case outcome
          when Failure then raise Component.host_error(name, outcome.exception)
          else              finish.call(outcome) unless @locked_down
          end
        end
        drive_in_background
      end
    end

    private record Failure, exception : Exception

    # :nodoc:
    # Calls of the host, and stream and future ends it holds, that guests may
    # still hear from. Lets a host bound how many a guest causes.
    def host_operations : Int32
      @host_operations.get
    end

    # :nodoc:
    # Counts a stream or future end held by the host, which may still act on it.
    # While there are any, blocked guests are not deadlocked.
    def host_operation_started : Nil
      @host_operations.add(1)
    end

    # :nodoc:
    def host_operation_finished : Nil
      @host_operations.sub(1)
    end

    # :nodoc:
    def track(thread : GuestThread) : Nil
      @thread_quota.take
      @threads << thread
    end

    # :nodoc:
    def untrack(thread : GuestThread) : Nil
      @threads.delete(thread)
      @thread_quota.give_back
    end

    # :nodoc:
    # Counts the instances that the block creates.
    def instantiating(& : -> T) : T forall T
      @instances = Quota.new("instances", @instances.limit)
      ::Awsm::Runtime::Meter.use(::Awsm::Runtime::Meter.current? || new_meter) { yield }
    end

    # :nodoc:
    # Instructions for a call by the host, or nil if they are not limited.
    def new_meter : ::Awsm::Runtime::Meter?
      @limits.max_instructions.try { |limit| ::Awsm::Runtime::Meter.new(limit) }
    end

    # :nodoc:
    # Makes the current call pay for host work that takes about as long as
    # *instructions*.
    def pay(instructions : UInt64) : Nil
      ::Awsm::Runtime::Meter.current?.try(&.pay(instructions)) if instructions > 0
    end

    # :nodoc:
    # Like `#pay`, for reading or writing that many bytes.
    def pay_for_bytes(count : UInt64) : Nil
      pay(count // ::Awsm::Runtime::Activation::WorkUnit::Bytes.value)
    end

    # :nodoc:
    # Runs guest code of an instance that cannot block on the current fiber.
    def call_inline(instance : InstanceState, fiber : Fiber = Fiber.current, & : -> T) : T forall T
      previous = @current_thread
      thread = instance.inline_thread || GuestThread.inline(instance)
      instance.inline_thread = nil
      thread.reuse_inline(fiber.awsm_meter, fiber)
      @current_thread = thread
      begin
        yield
      ensure
        @current_thread = previous
        thread.finish_inline
        instance.inline_thread = thread
      end
    end

    # :nodoc:
    # The guest thread that is running.
    def guest_thread : GuestThread
      @current_thread || raise ::Awsm::Error::Trap.new("cannot call a component built-in outside of a task")
    end

    # :nodoc:
    # The guest thread whose fiber is calling, if any.
    def inside_thread(fiber : Fiber = Fiber.current) : GuestThread?
      thread = @current_thread
      thread if thread && thread.fiber.same?(fiber)
    end

    private def inside?(fiber : Fiber = Fiber.current) : Bool
      @driver.same?(fiber) || !inside_thread(fiber).nil?
    end

    # :nodoc:
    # Blocks the calling fiber until `ready` holds. `subscribe` receives a
    # callback to run whenever that may have changed. Must be called outside of
    # `#exclusive`, but may be called by a host function on a guest's stack.
    def wait_for_guest(ready : -> Bool, subscribe : Callback? -> Nil) : Nil
      if thread = inside_thread
        return thread.wait_until(&ready)
      end
      done = Completion.new
      exclusive do
        raise LockedDown.new if @locked_down
        if ready.call
          done.complete
        else
          @host_waits << done
          subscribe.call(-> {
            if ready.call
              subscribe.call(nil)
              @host_waits.delete(done)
              done.complete
            end
          })
        end
      end
      done.wait
    end

    # Ends everything. Whoever is waiting for a call learns the reason.
    private def lock_down(reason : Exception = LockedDown.new) : Nil
      @locked_down = true
      parallel_threads.stop
      @calls.each(&.fail(reason))
      @calls.clear
      @host_waits.each(&.fail(LockedDown.new))
      @host_waits.clear
      # Killing a thread runs host code while it unwinds, which can only affect
      # threads that are killed as well.
      until @threads.empty?
        thread = @threads.first
        @threads.delete(thread)
        thread.kill
      end
      @waiting.clear
    end

    # :nodoc:
    # Queues work to run inside the store, on whatever fiber drives it. If a guest
    # caused it, it uses up the instructions of the same call.
    def submit(&job : ->) : Nil
      meter = ::Awsm::Runtime::Meter.current?
      @jobs_lock.write { @jobs << -> { ::Awsm::Runtime::Meter.use(meter) { job.call } } }
    end

    private def next_job : Callback?
      @jobs_lock.write { @jobs.shift? }
    end

    private def jobs? : Bool
      @jobs_lock.read { !@jobs.empty? }
    end

    # :nodoc:
    # Drives the event loop on a new fiber, unless some fiber already does.
    def drive_in_background : Nil
      return if @driving.get
      spawn(name: "awsm event loop") { drive_until(nil) }
    end

    # How many jobs and threads run before other fibers of the host get a chance.
    private TURNS_BEFORE_YIELD = 64

    # Drives the event loop until the completion is reached, or until there is
    # nothing left to do. Returns the outcome of the completion.
    private def drive_until(done : Completion?) : Nil
      unfinished = false
      until done.try(&.done?)
        break if @driving.swap(true)
        begin
          @driver = Fiber.current
          drive(done)
          unfinished = unfinished?
        ensure
          @driver = nil
          @driving.set(false)
        end
        # Work may have arrived after the loop went idle but before it let go.
        break unless jobs?
      end
      drive_in_background if done && done.done? && (unfinished || jobs?)
      done.try(&.wait)
    end

    private def drive(done : Completion?) : Nil
      turns = 0
      until done.try(&.done?)
        if turn(done)
          # A thread and this fiber wake each other. The scheduler only looks for
          # finished input and output, and timers, once no fiber can run. So a guest
          # that polls for these would wait forever.
          Fiber.yield if (turns &+= 1) % TURNS_BEFORE_YIELD == 0
          next
        end
        detect_deadlock
        break
      end
    end

    # Whether somebody has to keep driving: a thread can run, or calls are left
    # that nothing will ever finish. Only for whoever drives the loop.
    private def unfinished? : Bool
      return false if @locked_down
      @waiting.any?(&.ready?) || (!@calls.empty? && host_operations == 0)
    end

    # Runs one job or ready thread. Returns false when there is none.
    private def turn(done : Completion?) : Bool
      if job = next_job
        guard(done) { job.call }
      elsif !@locked_down && (thread = @waiting.find(&.ready?))
        guard(done) { thread.resume }
      else
        return false
      end
      true
    end

    # A trap ends the store.
    private def guard(done : Completion?, & : ->) : Nil
      yield
    rescue ex
      ex = cause(ex)
      lock_down(ex)
      done.try(&.fail(ex))
    end

    # A failure of a thread that runs in parallel interrupts all others.
    private def cause(error : Exception) : Exception
      error.is_a?(::Awsm::Runtime::Interrupted) ? parallel_threads.failure || error : error
    end

    private def detect_deadlock : Nil
      return if @calls.empty? || host_operations > 0
      lock_down(Deadlock.new)
    end
  end

  # :nodoc:
  # The awaited outcome of work submitted to a store.
  class Completion
    @done = Atomic(Bool).new(false)
    @error : Exception?

    def initialize
      @channel = Channel(Nil).new(1)
    end

    def done? : Bool
      @done.get
    end

    def complete : Nil
      @channel.send(nil) unless @done.swap(true)
    end

    # Records an error. An error after completion replaces the result as long as
    # nobody has seen it.
    def fail(error : Exception) : Nil
      @error ||= error
      complete
    end

    # Waits for the outcome, raising the error if there is one.
    def wait : Nil
      @channel.receive
      @error.try { |error| raise error }
    end
  end

  # :nodoc:
  def self.host_error(name : String, error : Exception) : Exception
    error.is_a?(::Awsm::Error::Base) ? error : HostError.new(name, error)
  end
end
