module Awsm::Component
  # :nodoc:
  alias HandleEntry = ResourceHandle | Waitable | WaitableSet | ErrorContext

  # :nodoc:
  # The resource a static type stands for in some instance, and the instance that
  # implements it unless the host does.
  record ResourceBinding, actual : Types::ResourceType, implementer : InstanceState?

  # :nodoc:
  # The run-time state of one component instance. Mirrors `ComponentInstance` of
  # the Canonical ABI's reference definitions.
  class InstanceState
    getter store : Store

    # Layouts of types as passed from this instance to others and back.
    getter layouts : {Abi::Layout::Compiler, Abi::Layout::Compiler} do
      {Abi::Layout::Compiler.new(false), Abi::Layout::Compiler.new(true)}
    end

    # Layouts of types as passed into this instance, where borrows of its own
    # resources become representations.
    getter lowered_layouts : {Abi::Layout::Compiler, Abi::Layout::Compiler} do
      implementer = ->(type : Types::ResourceType) { implements?(type) }
      {Abi::Layout::Compiler.new(false, implementer), Abi::Layout::Compiler.new(true, implementer)}
    end
    getter handles : HandleTable(HandleEntry)
    getter threads : HandleTable(GuestThread)

    # Resource types visible in this instance, keyed by their static type.
    getter resources = {} of Types::ResourceType => ResourceBinding

    property? may_leave = true

    # Whether its code can use built-ins that suspend the thread that calls them.
    property? suspends = false
    property backpressure = 0
    property num_waiting_to_enter = 0
    property exclusive_thread : GuestThread?

    # Left by the last `Store#call_inline` for the next.
    property inline_thread : GuestThread?

    def initialize(@store : Store)
      @store.instances.take
      @handles = HandleTable(HandleEntry).new("handle", @store.handles)
      @threads = HandleTable(GuestThread).new("thread", @store.handles)
    end

    def check_may_leave : Nil
      raise ::Awsm::Error::Trap.new("cannot leave component instance") unless @may_leave
    end

    # Runs the block with calls out of the instance forbidden.
    def without_leaving(& : -> T) : T forall T
      @may_leave = false
      result = yield
      @may_leave = true
      result
    end

    # The waitable set with this handle index.
    def waitable_set(index : UInt32) : WaitableSet
      set = @handles[index]
      set.is_a?(WaitableSet) ? set : raise Component.wrong_handle(self, index, set)
    end

    # Whether this instance implements the resource.
    def implements?(type : Types::ResourceType) : Bool
      @resources[type]?.try(&.implementer).same?(self)
    end

    def binding(type : Types::ResourceType) : ResourceBinding
      @resources[type]? || raise ::Awsm::Error::Trap.new("resource type #{type} is not bound in this instance")
    end

    # Layouts for one direction and pointer width.
    def compiler(lowering : Bool, wide : Bool) : Abi::Layout::Compiler
      (lowering ? lowered_layouts : layouts)[wide ? 1 : 0]
    end

    def signature(type : Types::FuncType, side : Abi::Signature::Side, options : CanonOptions) : Abi::Signature
      wide = options.wide?
      Abi::Signature.new(type, side, options.async?, !options.callback.nil?, wide, compiler(side.lift?, wide), compiler(side.lower?, wide))
    end
  end

  # :nodoc:
  # The trap for a handle that is not of the kind an operation needs.
  def self.wrong_handle(instance : InstanceState, index : UInt32, handle : HandleEntry, expected : Types::ResourceType? = nil) : ::Awsm::Error::Trap
    message = "handle index #{index} used with the wrong type"
    if expected && handle.is_a?(ResourceHandle)
      message += ", expected #{origin(expected)} resource but found a different #{origin(handle.type)} resource"
    end
    ::Awsm::Error::Trap.new(message)
  end

  private def self.origin(type : Types::ResourceType) : String
    type.is_a?(GuestResource) ? "guest-defined" : "host-defined"
  end
end
