module Awsm::Component
  # A component that was decoded and validated, ready to be instantiated any
  # number of times.
  class CompiledComponent
    # :nodoc:
    getter info : ComponentInfo

    # :nodoc:
    getter core_modules : CoreModules

    # :nodoc:
    def initialize(@info : ComponentInfo, shared_everything : Bool = false)
      @core_modules = CoreModules.new(shared_everything)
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
    # Whether the modules may use the shared-everything-threads proposal.
    getter? shared_everything : Bool

    def initialize(@shared_everything : Bool)
      @lock = Sync::RWLock.new
      @compiled = {} of ::Awsm::AST::Module => ::Awsm::Runtime::CompiledModule
      @compiled.compare_by_identity
    end

    def [](mod : ::Awsm::AST::Module) : ::Awsm::Runtime::CompiledModule
      if compiled = @lock.read { @compiled[mod]? }
        return compiled
      end
      compiled = ::Awsm::Runtime::CompiledModule.new(mod, shared_everything: @shared_everything)
      @lock.write { @compiled[mod] ||= compiled }
    end
  end

  # Decodes and validates a component.
  #
  # The component refers to `bytes`, which must not change afterwards. Raises
  # `Awsm::Error::ParseError` or `Awsm::Error::ValidationError`.
  #
  # The component may only use the shared-everything-threads proposal, which is not
  # finished, if *shared_everything* is set.
  def self.load(bytes : Bytes, *, shared_everything : Bool = false) : CompiledComponent
    load(Binary::Parser.parse(bytes), shared_everything: shared_everything)
  end

  # Validates a decoded or constructed component.
  def self.load(component : AST::Component, *, shared_everything : Bool = false) : CompiledComponent
    CompiledComponent.new(Validator.validate(component, shared_everything: shared_everything), shared_everything)
  end
end
