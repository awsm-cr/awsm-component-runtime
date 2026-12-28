module Awsm::Component
  # A component function: lifted from a guest or implemented by the host.
  abstract class Function
    # Name used in error messages.
    getter name : String

    def initialize(@name : String)
    end

    # The type of a guest function; nil for host functions, which take on the
    # type under which they are imported.
    abstract def type : Types::FuncType?

    # :nodoc:
    abstract def host? : Bool

    # :nodoc:
    # Starts the function. `to_guest` tells whether the result goes to a guest.
    abstract def call(on_start : OnStart, on_resolve : OnResolve, to_guest : Bool = false) : OnCancel

    def inspect(io : IO) : Nil
      io << "#<" << self.class.name << ' ' << @name << '>'
    end
  end

  # :nodoc:
  # A core function lifted with `canon lift`.
  class LiftedFunction < Function
    getter type : Types::FuncType

    # Codes returned by the core functions of the callback ABI.
    private enum CallbackCode
      Exit
      Yield
      Wait
    end

    def initialize(name : String, @type : Types::FuncType, @core : CoreFunction, @options : CanonOptions, @instance : InstanceState, @signature : Abi::Signature)
      super(name)
    end

    def host? : Bool
      false
    end

    def call(on_start : OnStart, on_resolve : OnResolve, to_guest : Bool = false) : OnCancel
      task = Task.new(@type, @options, @instance, on_start, on_resolve, to_guest)
      task.implicit_thread = GuestThread.new(task) { |_| run(task) }
      task.implicit_thread.resume
      task.finish_synchronously unless @type.async?
      -> { task.request_cancellation }
    end

    # The function for direct calls, or nil if it needs a fiber or values that these
    # do not support.
    getter direct : DirectFunction? { DirectFunction.new(@type, @core, @options, @instance, @signature) if direct? }

    private def direct? : Bool
      return false if @type.async? || @options.async? || @options.wide? || @instance.suspends?
      return false if @signature.spill_params? || !@options.string_encoding.utf8?
      @signature.params.none? { |layout| handles?(layout) } && !@signature.result.try { |layout| handles?(layout) }
    end

    # Whether values contain handles, which have to be entered into tables.
    private def handles?(layout : Abi::Layout) : Bool
      case layout.form
      in .own?, .borrow?, .representation?, .stream?, .future?, .error_context? then true
      in .scalar?, .string?, .flags?                                            then false
      in .list?, .fixed_list?, .record?, .variant?
        layout.children.any? { |child| child && handles?(child) }
      end
    end

    private def run(task : Task) : Nil
      return unless task.enter
      args = Abi::Lowerer.params(Abi::Context.new(@options, @instance, task), @signature, task.start)
      results = @core.call(args)
      if !@options.async?
        finish_sync(task, results)
      elsif callback = @options.callback
        run_event_loop(task, callback, results[0].to_u32!)
      end
      task.exit
    end

    private def finish_sync(task, results : Array(UInt64)) : Nil
      context = Abi::Context.new(@options, @instance, task, task.to_guest?)
      task.resolve(Abi::Lifter.result(context, @signature.result, @signature.spill_result?, results.each))
      @options.post_return.try do |post_return|
        @instance.without_leaving { post_return.call(results) }
      end
    end

    private def run_event_loop(task, callback : CoreFunction, packed : UInt32) : Nil
      loop do
        code = CallbackCode.from_value?(packed & 0xf) || raise ::Awsm::Error::Trap.new("unsupported callback code: #{packed & 0xf}")
        return if code.exit?
        event = task.deliver_pending_cancel ? Event.new(:task_cancelled) : wait_for_event(task, code, packed >> 4)
        packed = callback.call([event.code.value.to_u64, event.index.to_u64, event.payload.to_u64])[0].to_u32!
      end
    end

    # Gives up the instance's exclusive thread while waiting.
    private def wait_for_event(task, code : CallbackCode, set_index : UInt32) : Event
      thread = task.implicit_thread
      @instance.exclusive_thread = nil
      thread.cancellable = true
      event =
        if code.yield?
          thread.yield_until { @instance.exclusive_thread.nil? }
          Event.new(task.deliver_pending_cancel ? EventCode::TaskCancelled : EventCode::None)
        else
          @instance.waitable_set(set_index).wait_from_callback(thread)
        end
      thread.cancellable = false
      @instance.exclusive_thread = thread
      event
    end
  end

  # What a host function knows about the call it handles.
  struct Caller
    # The store the calling guest lives in.
    getter store : Store

    # :nodoc:
    def initialize(@store : Store, @cancelled : Atomic(Bool)* = Pointer(Atomic(Bool)).null)
    end

    # The host state of this class attached to the store.
    def data(type : T.class) : T forall T
      @store.data(type)
    end

    # Whether the guest cancelled the call, in which case its result is dropped.
    def cancelled? : Bool
      !@cancelled.null? && @cancelled.value.get
    end
  end

  # A function implemented by the host.
  #
  # The block runs on the guest's stack: while it blocks, so does the store. A
  # `concurrent` function instead runs on its own fiber when the guest imports it
  # as an `async` function, letting other tasks proceed.
  class HostFunction < Function
    alias Block = Caller, Array(Value) -> Value?

    # Tells whether a call would not have to wait.
    alias Check = Caller, Array(Value) -> Bool

    getter? concurrent : Bool

    # The type guests must import the function with, if the host declared one.
    getter type : Types::FuncType?

    def initialize(name : String, @type : Types::FuncType? = nil, @concurrent : Bool = false, @immediate : Check? = nil, &@block : Block)
      super(name)
    end

    # :nodoc:
    # Whether the call is better made on the guest's stack.
    def immediate?(caller : Caller, args : Array(Value)) : Bool
      return true unless concurrent?
      @immediate.try(&.call(caller, args)) || false
    end

    # :nodoc:
    def host? : Bool
      true
    end

    # :nodoc:
    def call(on_start : OnStart, on_resolve : OnResolve, to_guest : Bool = false) : OnCancel
      raise ValueError.new("host function #{name} must be bound to an import first")
    end

    # :nodoc:
    # The function as seen by an importer in the store.
    def bind(store : Store, type : Types::FuncType) : BoundHostFunction
      BoundHostFunction.new(self, store, type)
    end

    # :nodoc:
    def invoke(caller : Caller, args : Array(Value)) : Array(Value)
      result = @block.call(caller, args)
      result.nil? ? [] of Value : [result.as(Value)]
    rescue ex
      raise Component.host_error(name, ex)
    end
  end

  # :nodoc:
  class BoundHostFunction < Function
    getter type : Types::FuncType

    def initialize(@definition : HostFunction, @store : Store, @type : Types::FuncType)
      super(@definition.name)
    end

    def host? : Bool
      true
    end

    def call(on_start : OnStart, on_resolve : OnResolve, to_guest : Bool = false) : OnCancel
      args = on_start.call
      if !@type.async? || @definition.immediate?(Caller.new(@store), args)
        on_resolve.call(@definition.invoke(Caller.new(@store), args))
        return -> { }
      end
      operation = Operation.new
      definition, store = @definition, @store
      store.start_host_operation(name, -> { operation.run(definition, store, args) }) do |result|
        if operation.cancelled?
          Component.release(store, result)
        else
          operation.finish
          on_resolve.call(result)
        end
      end
      -> { on_resolve.call(nil) if operation.cancel }
    end

    # Decides whether a call ends by its result or by cancellation.
    private class Operation
      @cancelled = Atomic(Bool).new(false)
      @finished = false

      # Once a call is cancelled, the guest may drop what it lent to the call. So the
      # function must not start any more, and may fail by using such a handle.
      def run(function : HostFunction, store : Store, args : Array(Value)) : Array(Value)
        return [] of Value if cancelled?
        function.invoke(Caller.new(store, pointerof(@cancelled)), args)
      rescue ex : ValueError
        raise ex unless cancelled?
        [] of Value
      end

      def cancelled? : Bool
        @cancelled.get
      end

      def finish : Nil
        @finished = true
      end

      # Returns whether the call was still running.
      def cancel : Bool
        !@finished && !@cancelled.swap(true)
      end
    end
  end

  # :nodoc:
  # Drops the resources in values that nobody will receive.
  def self.release(store : Store, values : Enumerable(Value)) : Nil
    values.each do |value|
      case value
      when Resource                   then store.drop(value) if value.own? && value.live?
      when StreamReader, FutureReader then value.close
      when Values::List, Values::Tuple, Values::Record
        release(store, value.items)
      when Values::Variant then value.payload.try { |payload| release(store, [payload] of Value) }
      when Values::Result  then value.payload.try { |payload| release(store, [payload] of Value) }
      when Values::Option  then value.value.try { |payload| release(store, [payload] of Value) }
      when Values::Map     then value.entries.each { |entry| release(store, entry.to_a) }
      end
    end
  end

  # :nodoc:
  # A resource implemented by a guest.
  class GuestResource < Types::ResourceType
    def initialize(name : String, rep : ::Awsm::Types::ValueType, @instance : InstanceState, @destructor : CoreFunction?)
      super(name, rep)
    end

    def instance : InstanceState
      @instance
    end

    # Runs the destructor as a call into the implementing instance.
    def destroy(rep : Representation) : Nil
      destructor = @destructor || return
      bits = rep.as(UInt64)
      Task.run(@instance) { destructor.call([bits]) }
    end
  end
end
