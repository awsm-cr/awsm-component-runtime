# :nodoc:
module Awsm::Component::Canon
  # :nodoc:
  # `resource.new`, `resource.rep` and `resource.drop`.
  module Resources
    def self.create(instance : InstanceState, type : Types::ResourceType)
      Canon.core_function(instance.store, [type.rep], [Core::I32]) do |args|
        instance.check_may_leave
        [instance.handles.add(ResourceHandle.new(instance.binding(type).actual, args[0], true)).to_u64]
      end
    end

    def self.rep(instance : InstanceState, type : Types::ResourceType)
      Canon.core_function(instance.store, [Core::I32], [type.rep]) do |args|
        [handle(instance, args[0].to_u32!, type).rep.as(UInt64)]
      end
    end

    def self.drop(instance : InstanceState, type : Types::ResourceType)
      Canon.core_function(instance.store, [Core::I32], [] of Core) do |args|
        instance.check_may_leave
        index = args[0].to_u32!
        handle = handle(instance, index, type)
        raise ::Awsm::Error::Trap.new("cannot remove owned resource while borrowed") if handle.num_lends > 0
        instance.handles.remove(index)
        if handle.own?
          destroy(handle)
        else
          handle.borrow_scope.try { |task| task.num_borrows -= 1 }
        end
        [] of UInt64
      end
    end

    private def self.destroy(handle) : Nil
      case type = handle.type
      when HostResourceType then type.destroy(handle.rep)
      when GuestResource    then type.destroy(handle.rep)
      end
    end

    private def self.handle(instance, index : UInt32, type) : ResourceHandle
      handle = instance.handles[index]
      actual = instance.binding(type).actual
      return handle if handle.is_a?(ResourceHandle) && handle.type == actual
      raise Component.wrong_handle(instance, index, handle, actual)
    end
  end
end
