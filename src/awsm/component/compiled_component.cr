module Awsm::Component
  # A component that was decoded and validated, ready to be instantiated any
  # number of times.
  class CompiledComponent
    # :nodoc:
    getter info : ComponentInfo

    # :nodoc:
    getter core_modules = CoreModules.new

    # :nodoc:
    def initialize(@info : ComponentInfo)
    end

    # The component as it was decoded.
    def definition : AST::Component
      @info.component
    end

    # The types of the component's imports and exports.
    def type : Types::ComponentType
      @info.type
    end
  end

  # :nodoc:
  # The core modules of a component, compiled once for all of its instances.
  class CoreModules
    def initialize
      @lock = Sync::RWLock.new
      @compiled = {} of ::Awsm::AST::Module => ::Awsm::Runtime::CompiledModule
      @compiled.compare_by_identity
    end

    def [](mod : ::Awsm::AST::Module) : ::Awsm::Runtime::CompiledModule
      if compiled = @lock.read { @compiled[mod]? }
        return compiled
      end
      compiled = ::Awsm::Runtime::CompiledModule.new(mod)
      @lock.write { @compiled[mod] ||= compiled }
    end
  end

  # Decodes and validates a component.
  #
  # The component refers to `bytes`, which must not change afterwards. Raises
  # `Awsm::Error::ParseError` or `Awsm::Error::ValidationError`.
  def self.load(bytes : Bytes) : CompiledComponent
    load(Binary::Parser.parse(bytes))
  end

  # Validates a decoded or constructed component.
  def self.load(component : AST::Component) : CompiledComponent
    CompiledComponent.new(Validator.validate(component))
  end
end
