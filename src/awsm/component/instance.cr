require "awsm-component-ast"
require "awsm-component-ast"
require "awsm-runtime"

# Runtime execution primitives for the WebAssembly Component Model.
#
# ```
# instance = Awsm::Component::ComponentInstance.new(component)
# ```
module Awsm::Component
  # Component instance representing an instantiated component.
  #
  # A component instance is the runtime representation of a component that has been
  # instantiated with its imports satisfied. It maintains index spaces for all
  # component items and provides access to exports.
  #
  # ## Index Spaces
  #
  # Component instances maintain separate index spaces for different item kinds:
  # - **Core modules**: Embedded WebAssembly modules
  # - **Core instances**: Instantiated core modules
  # - **Components**: Nested components
  # - **Instances**: Instantiated components
  # - **Functions**: Component functions (canonical lift/lower)
  # - **Values**: Constant values
  # - **Types**: Type definitions
  #
  # Each index space is independent, so index 0 can refer to different items
  # in different spaces.
  #
  # ## Exports
  #
  # Exports provide access to component functionality. Each export has:
  # - A name (string identifier)
  # - A kind (function, type, instance, etc.)
  # - An index into the appropriate index space
  #
  # ## Usage
  #
  # ```
  # component = parser.parse(bytes)
  # instance = Awsm::Component::ComponentInstance.new(component)
  #
  # # Add exports
  # instance.add_export("run", Awsm::Component::ComponentInstance::ExportKind::Function, 0_u32)
  #
  # # Access exports
  # if export = instance.get_export("run")
  #   case export.kind
  #   when .function?
  #     func_index = export.index
  #     # Call the function
  #   end
  # end
  # ```
  class ComponentInstance
    # Returns the parsed `ComponentAST::Component` from which this instance was created.
    getter component : ComponentAST::Component

    # Index spaces for component items
    @core_module_addrs : Array(UInt32)
    @core_instance_addrs : Array(UInt32)
    @component_addrs : Array(UInt32)
    @instance_addrs : Array(UInt32)
    @function_addrs : Array(UInt32)
    @value_addrs : Array(UInt32)
    @type_addrs : Array(UInt32)

    # Exports from this component
    @exports : Hash(String, ComponentExport)

    # Descriptor for a single named export on a `ComponentInstance`, pairing its
    # `ExportKind` with its index in the corresponding index space.
    #
    # ```
    # export = Awsm::Component::ComponentInstance::ComponentExport.new(
    #   Awsm::Component::ComponentInstance::ExportKind::Function,
    #   0_u32
    # )
    # export.kind  # => ExportKind::Function
    # export.index # => 0_u32
    # ```
    struct ComponentExport
      # Returns the kind of item exported.
      getter kind : ExportKind
      # Returns the index of the exported item within its kind's index space.
      getter index : UInt32

      # Creates a new `ComponentExport` with the given `kind` and `index`.
      def initialize(@kind : ExportKind, @index : UInt32)
      end
    end

    # Enumeration of Component Model item kinds that can be imported or exported
    # by a `ComponentInstance`.
    #
    # ```
    # kind = Awsm::Component::ComponentInstance::ExportKind::Function
    # kind.function? # => true
    # ```
    enum ExportKind
      # Embedded core WebAssembly module.
      CoreModule
      # Instantiated core WebAssembly module.
      CoreInstance
      # Component-level function.
      Function
      # Component-level constant value.
      Value
      # Component-level type definition.
      Type
      # Nested WebAssembly component.
      Component
      # Instantiated WebAssembly component.
      Instance
    end

    # Creates a new `ComponentInstance` for the given `component` with empty
    # index spaces and export table.
    def initialize(@component : ComponentAST::Component)
      @core_module_addrs = [] of UInt32
      @core_instance_addrs = [] of UInt32
      @component_addrs = [] of UInt32
      @instance_addrs = [] of UInt32
      @function_addrs = [] of UInt32
      @value_addrs = [] of UInt32
      @type_addrs = [] of UInt32
      @exports = {} of String => ComponentExport
    end

    # Looks up an export by `name`.
    #
    # Returns the `ComponentExport` descriptor, or `nil` if no export with `name` exists.
    def get_export(name : String) : ComponentExport?
      @exports[name]?
    end

    # Returns an array of all export names registered on this instance.
    def export_names : Array(String)
      @exports.keys
    end

    # Registers an export with the given `name`, `kind`, and `index`, returning
    # the created `ComponentExport`.
    #
    # ```
    # instance.add_export("run", Awsm::Component::ComponentInstance::ExportKind::Function, 0_u32)
    # ```
    def add_export(name : String, kind : ExportKind, index : UInt32)
      @exports[name] = ComponentExport.new(kind, index)
    end

    # Appends a core module address `addr` to the core module index space and
    # returns its assigned `UInt32` index.
    def add_core_module(addr : UInt32) : UInt32
      @core_module_addrs << addr
      (@core_module_addrs.size - 1).to_u32
    end

    # Returns the core module address at `index` in the core module index space.
    def get_core_module(index : UInt32) : UInt32
      @core_module_addrs[index]
    end

    # Appends a core instance address `addr` to the core instance index space and
    # returns its assigned `UInt32` index.
    def add_core_instance(addr : UInt32) : UInt32
      @core_instance_addrs << addr
      (@core_instance_addrs.size - 1).to_u32
    end

    # Returns the core instance address at `index` in the core instance index space.
    def get_core_instance(index : UInt32) : UInt32
      @core_instance_addrs[index]
    end

    # Appends a nested component address `addr` to the component index space and
    # returns its assigned `UInt32` index.
    def add_component(addr : UInt32) : UInt32
      @component_addrs << addr
      (@component_addrs.size - 1).to_u32
    end

    # Returns the nested component address at `index` in the component index space.
    def get_component(index : UInt32) : UInt32
      @component_addrs[index]
    end

    # Appends a component instance address `addr` to the instance index space and
    # returns its assigned `UInt32` index.
    def add_instance(addr : UInt32) : UInt32
      @instance_addrs << addr
      (@instance_addrs.size - 1).to_u32
    end

    # Returns the component instance address at `index` in the instance index space.
    def get_instance(index : UInt32) : UInt32
      @instance_addrs[index]
    end

    # Appends a function address `addr` to the function index space and
    # returns its assigned `UInt32` index.
    def add_function(addr : UInt32) : UInt32
      @function_addrs << addr
      (@function_addrs.size - 1).to_u32
    end

    # Returns the function address at `index` in the function index space.
    def get_function(index : UInt32) : UInt32
      @function_addrs[index]
    end

    # Appends a value address `addr` to the value index space and
    # returns its assigned `UInt32` index.
    def add_value(addr : UInt32) : UInt32
      @value_addrs << addr
      (@value_addrs.size - 1).to_u32
    end

    # Returns the value address at `index` in the value index space.
    def get_value(index : UInt32) : UInt32
      @value_addrs[index]
    end

    # Appends a type address `addr` to the type index space and
    # returns its assigned `UInt32` index.
    def add_type(addr : UInt32) : UInt32
      @type_addrs << addr
      (@type_addrs.size - 1).to_u32
    end

    # Returns the type address at `index` in the type index space.
    def get_type(index : UInt32) : UInt32
      @type_addrs[index]
    end
  end
end
