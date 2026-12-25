module Awsm::Component
  # :nodoc:
  # An object owned by the host, kept by the engine without knowing its class.
  abstract class HostObject
    # :nodoc:
    class Of(T) < HostObject
      getter object : T

      def initialize(@object : T)
      end
    end
  end

  # What identifies a resource to its implementation: a core integer for
  # resources implemented by guests, an object for those implemented by hosts.
  alias Representation = UInt64 | HostObject

  # A handle to a resource, as seen by the host.
  #
  # An owned handle is spent when it is passed to a guest or dropped with
  # `Store#drop`. A borrowed handle received by a host function is only valid
  # until that function returns. Using a spent handle raises `ValueError`.
  class Resource
    getter type : Types::ResourceType
    getter? own : Bool
    @rep : Representation
    @live = true

    # :nodoc:
    def initialize(@type : Types::ResourceType, @rep : Representation, @own : Bool)
    end

    # The representation chosen by the implementation.
    def rep : Representation
      raise ValueError.new("handle to #{@type} was already consumed") unless @live
      @rep
    end

    # Whether the handle may still be used.
    def live? : Bool
      @live
    end

    # A borrow of this resource, for passing to a `borrow` parameter.
    def borrow : Resource
      Resource.new(@type, rep, false)
    end

    # :nodoc:
    # Spends the handle and returns the representation.
    def transfer : Representation
      rep.tap { @live = false }
    end

    # :nodoc:
    def expire : Nil
      @live = false
    end

    def inspect(io : IO) : Nil
      io << (@own ? "own<" : "borrow<") << @type << '>'
    end
  end

  # A resource implemented by the host.
  abstract class HostResourceType < Types::ResourceType
    # :nodoc:
    # Not abstract, since programs without any `HostResource(T)` would not compile.
    def destroy(rep : Representation) : Nil
    end
  end

  # A resource type implemented by the host with objects of type `T`.
  #
  # ```
  # FILE = Awsm::Component::HostResource(File).new("descriptor", &.close)
  #
  # FILE.own(file)     # hand a new handle to the guest
  # FILE.get(args[0])  # the object behind a handle received from the guest
  # FILE.take(args[0]) # the same, consuming an owned handle
  # ```
  #
  # The block runs when the last owner drops the resource. It does not run for
  # objects removed with `#take`.
  class HostResource(T) < HostResourceType
    @on_drop : Proc(T, Nil)?

    def initialize(name : String)
      super(name)
    end

    def initialize(name : String, &on_drop : T ->)
      super(name)
      @on_drop = on_drop
    end

    # A new owned handle to the object.
    def own(object : T) : Resource
      Resource.new(self, HostObject::Of(T).new(object), true)
    end

    # A borrowed handle to the object.
    def borrow(object : T) : Resource
      Resource.new(self, HostObject::Of(T).new(object), false)
    end

    # The object behind an owned or borrowed handle.
    def get(value : Value?) : T
      object(handle(value).rep)
    end

    # The object behind an owned handle, which is spent.
    def take(value : Value?) : T
      resource = handle(value)
      raise ValueError.new("expected an owned handle to #{name}") unless resource.own?
      object(resource.transfer)
    end

    # :nodoc:
    def destroy(rep : Representation) : Nil
      @on_drop.try(&.call(object(rep)))
    end

    private def handle(value : Value?) : Resource
      resource = value.as?(Resource)
      raise ValueError.new("expected a handle to #{name}") unless resource && resource.type == self
      resource
    end

    private def object(rep : Representation) : T
      box = rep.as?(HostObject::Of(T)) || raise ValueError.new("handle to #{name} holds an unexpected object")
      box.object
    end
  end
end
