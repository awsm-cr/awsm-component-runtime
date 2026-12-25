module Awsm::Component
  # A component's imports could not be satisfied.
  class LinkError < ::Awsm::Error::Base
  end

  # A host supplied a value that does not match the expected component type.
  class ValueError < ::Awsm::Error::Base
  end

  # A host function raised. The store is locked down, as after any trap.
  class HostError < ::Awsm::Error::Trap
    def initialize(name : String, cause : Exception)
      super("host function #{name} failed: #{cause.message || cause.class}", cause)
    end
  end

  # No task can make progress and no host operation is pending.
  class Deadlock < ::Awsm::Error::Trap
    def initialize
      super("deadlock detected: event loop cannot make further progress")
    end
  end

  # The store trapped earlier or was closed, so nothing in it may run again.
  class LockedDown < ::Awsm::Error::Trap
    def initialize
      super("cannot enter component instance: the store trapped or was closed")
    end
  end

  # Unwinds the stack of a guest thread that will never be resumed.
  class ThreadKilled < ::Awsm::Error::Trap
    def initialize
      super("guest thread was terminated")
    end
  end

  # :nodoc:
  # Runs the block, which makes something of what the function *export* returned. Its
  # type is up to the component. Raises `LinkError` if it is not what the block takes
  # it for.
  def self.interpret(export : String, & : -> T) : T forall T
    yield
  rescue TypeCastError
    raise LinkError.new("the component exports `#{export}` with another type than its interface has")
  end
end
