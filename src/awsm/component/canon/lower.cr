module Awsm::Component::Canon
  alias Core = ::Awsm::Types::ValueType

  # Results of asynchronous built-ins that did not complete.
  BLOCKED = 0xffff_ffff_u32

  # Wraps a block working on raw bits as a core function.
  #
  # :nodoc:
  def self.core_function(params : Array(Core), results : Array(Core), &block : Array(UInt64) -> Array(UInt64)) : ::Awsm::Runtime::Store::FunctionInstance
    core_function(::Awsm::Types::FuncType.new(params, results), &block)
  end

  # :ditto:
  def self.core_function(type : ::Awsm::Types::FuncType, &block : Array(UInt64) -> Array(UInt64)) : ::Awsm::Runtime::Store::FunctionInstance
    results = type.results
    ::Awsm::Runtime::Store::HostFunction.new(type, ->(args : Array(::Awsm::Runtime::Value)) {
      bits = block.call(args.map { |arg| CoreFunction.to_bits(arg) })
      bits.map_with_index { |value, i| CoreFunction.from_bits(value, results[i]) }
    })
  end

  # `canon lower`: a component function callable from core WebAssembly.
  #
  # :nodoc:
  class Lowering
    def initialize(@callee : Function, type : Types::FuncType, @options : CanonOptions, @instance : InstanceState)
      @signature = @instance.signature(type, Abi::Signature::Side::Lower, @options)
    end

    def function : ::Awsm::Runtime::Store::FunctionInstance
      Canon.core_function(@signature.core_type) { |args| call(args) }
    end

    private def call(args : Array(UInt64)) : Array(UInt64)
      @instance.check_may_leave
      Call.new(@callee, @signature, @options, @instance, args).run
    end

    # One call in progress.
    private class Call
      @on_progress : Callback?

      def initialize(@callee : Function, @signature : Abi::Signature, @options : CanonOptions, @instance : InstanceState, args : Array(UInt64))
        # The return area pointer follows the parameters.
        @area = @signature.spill_result? ? args.last : nil
        @args = args
        @subtask = Subtask.new
        @arguments = Abi::Context.new(@options, @instance, @subtask, !@callee.host?)
      end

      def run : Array(UInt64)
        @subtask.on_cancel = @callee.call(-> { start }, ->(result : Array(Value)?) { resolve(result) }, true)
        return finish_sync unless @options.async?
        if @subtask.resolved?
          @subtask.deliver_resolve
          return [Subtask::State::Returned.value.to_u64]
        end
        index = @instance.handles.add(@subtask)
        subtask = @subtask
        @on_progress = -> do
          subtask.notify do
            subtask.deliver_resolve if subtask.resolved?
            Event.new(:subtask, index, subtask.state.value)
          end
        end
        [(subtask.state.value | (index << 4)).to_u64]
      end

      private def finish_sync : Array(UInt64)
        unless @subtask.resolved?
          subtask = @subtask
          @instance.store.guest_thread.wait_until { subtask.resolved? }
        end
        @subtask.deliver_resolve
        @subtask.flat_results
      end

      private def start : Array(Value)
        @on_progress.try(&.call)
        @subtask.started
        Abi::Lifter.params(@arguments, @signature, @args.each)
      end

      private def resolve(result : Array(Value)?) : Nil
        @on_progress.try(&.call)
        @arguments.host_borrows.each(&.expire)
        if result
          context = Abi::Context.new(@options, @instance, @subtask)
          @subtask.resolve(:returned, Abi::Lowerer.result(context, @signature.result, result, @area))
        elsif @subtask.state.starting?
          @subtask.resolve(:cancelled_before_started)
        else
          @subtask.resolve(:cancelled_before_returned)
        end
      end
    end
  end
end
