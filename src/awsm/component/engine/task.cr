module Awsm::Component
  # Supplies the arguments when a call starts.
  alias OnStart = -> Array(Value)

  # Receives the outcome of a call: its result list, or nil when cancelled.
  alias OnResolve = Array(Value)? -> Nil

  # Asks the callee of an unresolved call to stop.
  alias OnCancel = -> Nil

  # One call of a guest-implemented function. Mirrors `Task` of the Canonical
  # ABI's reference definitions.
  #
  # :nodoc:
  class Task
    enum State
      Initial
      Started
      PendingCancel
      CancelDelivered
      Resolved
    end

    getter type : Types::FuncType
    getter options : CanonOptions
    getter instance : InstanceState
    getter state = State::Initial
    getter! implicit_thread : GuestThread
    property num_borrows = 0

    # Whether the result goes to a guest rather than the host.
    getter? to_guest : Bool

    def initialize(@type : Types::FuncType, @options : CanonOptions, @instance : InstanceState, @on_start : OnStart, @on_resolve : OnResolve, @to_guest : Bool = false)
    end

    # Runs a block of guest code that takes no part in lifting, such as a start
    # function or destructor, as a synchronous call into the instance.
    def self.run(instance : InstanceState, &block : ->) : Nil
      task = new(Types::FuncType.new, CanonOptions.new, instance, -> { [] of Value }, ->(_result : Array(Value)?) { })
      task.implicit_thread = GuestThread.new(task) do |_|
        task.enter
        task.start
        block.call
        task.resolve([] of Value)
        task.exit
      end
      task.implicit_thread.resume
      task.finish_synchronously
    end

    # Runs threads of this instance until the task has its result. Called for
    # synchronously typed functions, whose callers cannot be suspended.
    def finish_synchronously : Nil
      until resolved?
        candidate = @instance.store.waiting.find { |thread| thread.task.instance.same?(@instance) && thread.ready? }
        raise ::Awsm::Error::Trap.new("cannot block a synchronous task before returning") unless candidate
        candidate.resume
      end
    end

    def implicit_thread=(thread : GuestThread)
      @implicit_thread = thread
    end

    def resolved? : Bool
      @state.resolved?
    end

    # Applies backpressure and the one-stack-per-instance rule. Returns false
    # when the task was cancelled before it could start.
    def enter : Bool
      thread = implicit_thread
      if @type.async?
        if backpressure? || @instance.num_waiting_to_enter > 0
          @instance.num_waiting_to_enter += 1
          begin
            thread.wait_until { !backpressure? }
          ensure
            @instance.num_waiting_to_enter -= 1
          end
          if deliver_pending_cancel
            cancel
            return false
          end
        end
        @instance.exclusive_thread = thread if exclusive?
      end
      thread.index = @instance.threads.add(thread)
      true
    end

    def exit : Nil
      implicit_thread.index.try { |index| @instance.threads.remove(index) }
      @instance.exclusive_thread = nil if @type.async? && exclusive?
    end

    # Whether the ABI in use allows only one such stack per instance.
    private def exclusive? : Bool
      !@options.async? || !@options.callback.nil?
    end

    private def backpressure? : Bool
      @instance.backpressure > 0 || (exclusive? && !@instance.exclusive_thread.nil?)
    end

    def request_cancellation : Nil
      if @state.initial?
        @state = State::PendingCancel
        implicit_thread.resume
      elsif @state.started?
        @state = State::PendingCancel
        implicit_thread.resume if implicit_thread.cancellable? && implicit_thread.ready?
      end
    end

    def pending_cancel? : Bool
      @state.pending_cancel?
    end

    def deliver_pending_cancel : Bool
      return false unless pending_cancel?
      @state = State::CancelDelivered
      true
    end

    def start : Array(Value)
      @state = State::Started
      @on_start.call
    end

    def resolve(result : Array(Value)) : Nil
      raise ::Awsm::Error::Trap.new("`task.return` or `task.cancel` called after the task was already resolved") if resolved?
      check_borrows
      @on_resolve.call(result)
      @state = State::Resolved
    end

    def cancel : Nil
      raise ::Awsm::Error::Trap.new("`task.cancel` called by task which has not been cancelled") unless @state.cancel_delivered?
      check_borrows
      @on_resolve.call(nil)
      @state = State::Resolved
    end

    private def check_borrows : Nil
      raise ::Awsm::Error::Trap.new("borrow handles still remain at the end of the call") if @num_borrows > 0
    end
  end
end
