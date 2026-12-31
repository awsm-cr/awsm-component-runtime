module Awsm::Component
  # One call of a function that the host defined with `Linker::Interface#direct_func`.
  # Must not be used after the block it was given to.
  #
  # ```
  # # price: func(item: string) -> result<u64, string>;
  # shop.direct_func("price") do |call|
  #   price = PRICES[call[0].read(String)]?
  #   price ? call.result.write_case(0, price) : call.result.write_case(1, "unknown")
  # end
  # ```
  class DirectHostCall
    # What the function knows about its caller.
    #
    # ```
    # call.caller.data(MyContext)
    # ```
    getter caller : Caller

    # All of them, if they are in memory.
    @arguments : DirectValue?
    # When the arguments can be read.
    @stage = 0_u64
    @area = 0_u64
    # The first slot of each parameter.
    @offsets : Array(UInt64)

    # :nodoc:
    def initialize(@context : Abi::DirectContext, @signature : Abi::Signature)
      @caller = Caller.new(@context.instance.store)
      offset = 0_u64
      @offsets = @signature.params.map { |layout| offset.tap { offset += layout.flat_count.to_u64! } }
    end

    # The argument at this position. Raises `IndexError` if there is none, and
    # `ValueError` once the function has begun to write its result.
    #
    # ```
    # call[0].read(String)
    # ```
    def [](index : Int) : DirectValue
      raise ValueError.new("arguments have to be read before the result is written") if written?
      return @arguments.not_nil![index] if @signature.spill_params?
      DirectValue.new(@context, @signature.params[index], @offsets[index], true, false, @stage)
    end

    # The result, which the function has to write if its type has one. The arguments
    # cannot be used any more after that.
    #
    # ```
    # call.result.write(true)
    # ```
    def result : DirectValue
      @context.result ||= begin
        layout = @signature.result || raise ValueError.new("expected no result")
        address = @signature.spill_result? ? @context.guard { Abi::Lifter.check_area(@context, layout, @area) } : 0_u64
        DirectValue.new(@context, layout, address, !@signature.spill_result?, true, @stage + 1)
      end
    end

    private def written? : Bool
      @context.stage != @stage
    end

    # :nodoc:
    # Runs the block with the arguments in *slots*, and leaves the result there.
    def run(name : String, slots : UInt64*, & : self ->) : Nil
      start(slots)
      begin
        yield self
      rescue ex
        raise Component.host_error(name, ex)
      end
      @context.check
      raise ValueError.new("host function #{name} has not written its result") if @signature.result && !written?
      slots[0] = @context[0_u64] if @signature.result && !@signature.spill_result?
      @context.reset
    end

    private def start(slots : UInt64*) : Nil
      @context.reset(Fiber.current)
      @stage = @context.stage
      count = @signature.core_type.params.size
      if @signature.spill_result?
        count -= 1
        @area = word(slots[count])
      end
      slots.copy_to(@context.slots, count)
      if @signature.spill_params?
        tuple = @signature.param_tuple.not_nil!
        address = Abi::Lifter.check_area(@context, tuple, word(slots[0]))
        @arguments = DirectValue.new(@context, tuple, address, false, false, @stage).tap(&.verify)
      else
        @signature.params.size.times { |i| self[i].verify }
      end
    end

    private def word(bits : UInt64) : UInt64
      @context.options.wide? ? bits : bits & UInt32::MAX
    end
  end

  # :nodoc:
  # A function of the host that works on the memory of its caller.
  class DirectHostFunction < Function
    alias Block = DirectHostCall ->

    # The type guests must import the function with, if the host declared one.
    getter type : Types::FuncType?

    def initialize(name : String, @type : Types::FuncType? = nil, &@block : Block)
      super(name)
    end

    def host? : Bool
      true
    end

    def call(on_start : OnStart, on_resolve : OnResolve, to_guest : Bool = false) : OnCancel
      raise ValueError.new("host function #{name} must be bound to an import first")
    end

    # The function as seen by an importer in the store.
    def bind(store : Store, type : Types::FuncType) : BoundDirectHostFunction
      if Component.handles?(type)
        raise LinkError.new("host function #{name} cannot be direct, since its type has resources, streams, futures or `error-context`s")
      end
      BoundDirectHostFunction.new(name, store, type, @block)
    end
  end

  # :nodoc:
  class BoundDirectHostFunction < Function
    getter type : Types::FuncType
    getter block : DirectHostFunction::Block

    # For calls that do not come from a guest.
    @context : Abi::HostContext?

    def initialize(name : String, @store : Store, @type : Types::FuncType, @block : DirectHostFunction::Block)
      super(name)
    end

    def host? : Bool
      true
    end

    # Calls with `Value`s come from the host, or from the start of a component. They
    # take the way through memory, too.
    def call(on_start : OnStart, on_resolve : OnResolve, to_guest : Bool = false) : OnCancel
      args = on_start.call
      context = @context || Abi::HostContext.new(@store)
      @context = nil
      context.rewind
      signature = context.instance.signature(@type, :lower, context.options)
      slots = Abi::Lowerer.params(context, signature, args)
      area = signature.result.try { |layout| context.allocate(layout.align, layout.size.to_u64, "result") } if signature.spill_result?
      area ? slots << area : slots << 0_u64
      DirectHostCall.new(context, signature).run(name, slots.to_unsafe, &@block)
      results = Abi::Lifter.result(context, signature.result, signature.spill_result?, [area || slots[0]].each)
      @context = context
      on_resolve.call(results)
      -> { }
    end
  end
end
