# :nodoc:
module Awsm::Component::Canon
  # :nodoc:
  # Built-ins that start threads right away, from the shared-everything-threads
  # proposal. With `shared` they are shared functions themselves, and the threads run
  # in parallel. Otherwise the threads take turns like all others.
  class Spawning
    private alias CoreRuntime = ::Awsm::Runtime

    @types : ::Awsm::Types::ResolvedTypes

    # *entity* is the type of the built-in according to validation.
    def initialize(@instance : InstanceState, @tasks : Tasks, entity : Types::CoreEntity)
      @types = @instance.store.core.registry.resolve(entity.types.section)
      @index = entity.type.as(::Awsm::AST::Import::FunctionImport).type_idx.to_i32
    end

    private def trap(message : String) : NoReturn
      raise ::Awsm::Error::Trap.new(message)
    end

    private def define(&block : Array(::Awsm::Value) -> UInt32) : CoreRuntime::Function
      CoreRuntime::Function.new(@instance.store.core, @types, @index) { |_, args| [::Awsm::Value.i32(block.call(args).to_i32!)] }
    end

    def spawn_ref(shared : Bool) : CoreRuntime::Function
      define do |args|
        check_may_leave
        start(@instance.store.core.function(args[0]), args[1], shared)
      end
    end

    # The type of the functions is the one at *type_index*.
    def spawn_indirect(shared : Bool, type_index : UInt32, table : CoreRuntime::Table) : CoreRuntime::Function
      type = @types[type_index]
      define do |args|
        check_may_leave
        index = args[0].kind.i64? ? args[0].as_i64.to_u64! : args[0].as_i32.to_u32!.to_u64
        trap("undefined element: thread start function index out of bounds") if index >= table.size
        function = @instance.store.core.function(table[index])
        trap("start function does not match expected type") if function && !function.canonical.subtype_of?(type)
        start(function, args[1], shared)
      end
    end

    def available_parallelism : CoreRuntime::Function
      define { @instance.store.parallel_threads.parallelism.to_u32 }
    end

    # Whether the instance may be left is only known to the thread that runs in it.
    # Threads that run in parallel are not part of any call into it.
    private def check_may_leave : Nil
      @instance.check_may_leave if @instance.store.inside_thread
    end

    private def start(function : CoreRuntime::Function?, argument : ::Awsm::Value, shared : Bool) : UInt32
      trap("uninitialized element: thread start function is null") unless function
      return @instance.store.parallel_threads.start(function, argument) if shared
      @tasks.new_thread(CoreFunction.new(function), CoreFunction.to_bits(argument)).tap { |index| @instance.threads[index].resume_later }
    end
  end
end
