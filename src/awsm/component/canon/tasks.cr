# :nodoc:
module Awsm::Component::Canon
  # :nodoc:
  # Built-ins for tasks, subtasks, waitables, threads and backpressure.
  class Tasks
    NOTHING = [] of UInt64

    def initialize(@instance : InstanceState)
    end

    private def trap(message : String) : NoReturn
      raise ::Awsm::Error::Trap.new(message)
    end

    private def thread : GuestThread
      @instance.store.guest_thread
    end

    private def define(params : Array(Core), results : Array(Core), &block : Array(UInt64) -> Array(UInt64))
      Canon.core_function(@instance.store, params, results) do |args|
        @instance.check_may_leave
        block.call(args)
      end
    end

    def task_return(type : Types::ValueType?, options : CanonOptions)
      layout = type.try { |t| @instance.compiler(false, options.wide?).compile(t) }
      spilled = layout ? layout.flat_count > Abi::MAX_FLAT_PARAMS : false
      pointer = options.wide? ? Core::I64 : Core::I32
      params = spilled ? [pointer] : layout.try(&.flat) || [] of Core
      define(params, [] of Core) do |args|
        task = thread.task
        trap("invalid `task.return` signature and/or options for current task") unless returns?(task, type, options)
        context = Abi::Context.new(options, @instance, task, task.to_guest?)
        task.resolve(Abi::Lifter.result(context, layout, spilled, args.each))
        NOTHING
      end
    end

    # Whether the built-in matches the task's `canon lift`. It may omit a memory
    # that the result does not need.
    private def returns?(task, type, options) : Bool
      task.options.async? && task.type.result == type && task.options.string_encoding == options.string_encoding &&
        (options.memory.nil? || task.options.memory.same?(options.memory))
    end

    def simple(builtin : AST::SimpleBuiltin)
      i32 = [Core::I32]
      none = [] of Core
      case builtin
      in .task_cancel?
        define(none, none) do
          trap("`task.cancel` called by a synchronous task") unless thread.task.options.async?
          thread.task.cancel
          NOTHING
        end
      in .subtask_drop?
        define(i32, none) do |args|
          subtask = subtask(args[0].to_u32!)
          subtask.drop
          @instance.handles.remove(args[0].to_u32!)
          NOTHING
        end
      in .error_context_drop?
        define(i32, none) do |args|
          error = @instance.handles[args[0].to_u32!]
          raise Component.wrong_handle(@instance, args[0].to_u32!, error) unless error.is_a?(ErrorContext)
          @instance.handles.remove(args[0].to_u32!)
          NOTHING
        end
      in .waitable_set_new?
        define(none, i32) { [@instance.handles.add(WaitableSet.new).to_u64] }
      in .waitable_set_drop?
        define(i32, none) do |args|
          @instance.waitable_set(args[0].to_u32!).drop
          @instance.handles.remove(args[0].to_u32!)
          NOTHING
        end
      in .waitable_join?
        define([Core::I32, Core::I32], none) do |args|
          join(args[0].to_u32!, args[1].to_u32!)
          NOTHING
        end
      in .backpressure_inc? then backpressure(1)
      in .backpressure_dec? then backpressure(-1)
      in .thread_index?     then define(none, i32) { [thread.index.not_nil!.to_u64] }
      in .thread_resume_later?
        define(i32, none) do |args|
          suspended_thread(args[0].to_u32!).resume_later
          NOTHING
        end
      end
    end

    private def subtask(index : UInt32) : Subtask
      subtask = @instance.handles[index]
      subtask.is_a?(Subtask) ? subtask : raise Component.wrong_handle(@instance, index, subtask)
    end

    private def join(index : UInt32, set_index : UInt32) : Nil
      waitable = @instance.handles[index]
      raise Component.wrong_handle(@instance, index, waitable) unless waitable.is_a?(Waitable)
      trap("waitable cannot be used synchronously while added to a waitable set") if waitable.sync_waiter?
      waitable.join(set_index == 0 ? nil : @instance.waitable_set(set_index))
    end

    private def backpressure(delta : Int32)
      Canon.core_function(@instance.store, [] of Core, [] of Core) do
        value = @instance.backpressure + delta
        trap("backpressure counter overflow") if value >= 1 << 16
        trap("backpressure counter underflow") if value < 0
        @instance.backpressure = value
        NOTHING
      end
    end

    def waitable_set(builtin : AST::WaitableSetBuiltin, memory : ::Awsm::Runtime::Memory)
      pointer = memory.type.limits.memory64? ? Core::I64 : Core::I32
      guest_memory = Abi::GuestMemory.new(memory)
      define([Core::I32, pointer], [Core::I32]) do |args|
        set = @instance.waitable_set(args[0].to_u32!)
        event = builtin.wait? ? set.wait(thread) : set.poll
        address = args[1]
        trap("unaligned pointer") unless address.divisible_by?(4)
        size = guest_memory.size
        trap("pointer out of bounds of memory") if address > size || size - address < 8
        guest_memory.store(event.index, address)
        guest_memory.store(event.payload, address + 4)
        [event.code.value.to_u64]
      end
    end

    def subtask_cancel(async : Bool)
      define([Core::I32], [Core::I32]) do |args|
        subtask = subtask(args[0].to_u32!)
        trap("`subtask.cancel` called after terminal status delivered") if subtask.resolve_delivered? || subtask.cancellation_requested?
        trap("waitable cannot be used synchronously while added to a waitable set") if subtask.waitable_set
        unless subtask.resolved?
          subtask.cancellation_requested = true
          subtask.sync_waiter = true
          subtask.on_cancel.try(&.call)
          thread.wait_until { subtask.resolved? } unless async || subtask.resolved?
          subtask.sync_waiter = false
          next [BLOCKED.to_u64] unless subtask.resolved?
        end
        subtask.take_event
        [subtask.state.value.to_u64]
      end
    end

    def context(definition : AST::CanonContext)
      slot = definition.slot
      if definition.set
        Canon.core_function(@instance.store, [definition.type], [] of Core) do |args|
          thread.store_slot(slot, args[0])
          NOTHING
        end
      else
        Canon.core_function(@instance.store, [] of Core, [definition.type]) { [thread.storage[slot]] }
      end
    end

    def thread_builtin(builtin : AST::ThreadBuiltin)
      params = builtin.yield? || builtin.suspend? ? [] of Core : [Core::I32]
      define(params, [Core::I32]) do |args|
        case builtin
        in .yield?                then thread.yield_now
        in .suspend?              then thread.suspend
        in .suspend_then_resume?  then thread.switch_to(suspended_thread(args[0].to_u32!), requeue: false)
        in .yield_then_resume?    then thread.switch_to(suspended_thread(args[0].to_u32!), requeue: true)
        in .suspend_then_promote? then thread.promote(other_thread(args[0].to_u32!), requeue: false)
        in .yield_then_promote?   then thread.promote(other_thread(args[0].to_u32!), requeue: true)
        end
        [0_u64]
      end
    end

    private def suspended_thread(index : UInt32) : GuestThread
      other = @instance.threads[index]
      trap("cannot resume thread which is not suspended") unless other.suspended?
      other
    end

    private def other_thread(index : UInt32) : GuestThread
      trap("cannot resume thread which is not suspended") if thread.index == index
      @instance.threads[index]
    end

    def thread_new_indirect(type : ::Awsm::Types::FuncType, table : ::Awsm::Runtime::Table)
      define([table.type.index_type, type.params[0]], [Core::I32]) do |args|
        index = args[0]
        trap("undefined element: thread start function index out of bounds") if index >= table.size
        function = @instance.store.core.function(table[index]) || trap("uninitialized element: thread start function is null")
        trap("start function does not match expected type") unless function.type == type
        [new_thread(CoreFunction.new(function), args[1]).to_u64]
      end
    end

    # Makes a suspended thread of the current task and returns its index.
    def new_thread(start : CoreFunction, argument : UInt64) : UInt32
      new_thread = GuestThread.new(thread.task) do |current|
        start.call([argument])
        current.index.try { |own_index| @instance.threads.remove(own_index) }
      end
      new_thread.index = @instance.threads.add(new_thread)
    end
  end

  # Bytes of a debug message that are kept. Hosts may change them in any way.
  private MAX_MESSAGE = 1024

  private def self.shorten(message : String) : String
    message.bytesize > MAX_MESSAGE ? message.byte_slice(0, MAX_MESSAGE).scrub("") : message
  end

  # :nodoc:
  # `error-context.new` and `error-context.debug-message`.
  def self.error_context(instance : InstanceState, builtin : AST::ErrorContextBuiltin, options : CanonOptions)
    pointer = options.wide? ? Core::I64 : Core::I32
    context = Abi::Context.new(options, instance)
    case builtin
    in .new?
      core_function(instance.store, [pointer, pointer], [Core::I32]) do |args|
        instance.check_may_leave
        context.reset_spending
        message = Abi::StringCodec.load(context, args[0], args[1]).string
        [instance.handles.add(ErrorContext.new(shorten(message))).to_u64]
      end
    in .debug_message?
      core_function(instance.store, [Core::I32, pointer], [] of Core) do |args|
        instance.check_may_leave
        error = instance.handles[args[0].to_u32!]
        raise Component.wrong_handle(instance, args[0].to_u32!, error) unless error.is_a?(ErrorContext)
        layout = instance.compiler(true, options.wide?).compile(Types::STRING)
        Abi::Lowerer.result(context, layout, [error.message] of Value, args[1])
        [] of UInt64
      end
    end
  end
end
