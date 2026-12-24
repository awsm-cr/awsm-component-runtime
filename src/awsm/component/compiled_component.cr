module Awsm::Component
  # A component that was decoded and validated, ready to be instantiated any
  # number of times.
  class CompiledComponent
    # :nodoc:
    getter info : ComponentInfo

    # :nodoc:
    def initialize(@info : ComponentInfo)
    end

    # The types of the component's imports and exports.
    def type : Types::ComponentType
      @info.type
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
