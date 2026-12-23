require "awsm-component-ast"
require "awsm-component-ast"
require "awsm-runtime"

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
  # instance = ComponentInstance.new(component)
  #
  # # Add exports
  # instance.add_export("run", ExportKind::Function, 0_u32)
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

    # Export descriptor
    struct ComponentExport
      getter kind : ExportKind
      getter index : UInt32

      def initialize(@kind : ExportKind, @index : UInt32)
      end
    end

    enum ExportKind
      CoreModule
      CoreInstance
      Function
      Value
      Type
      Component
      Instance
    end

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

    # Get export by name
    def get_export(name : String) : ComponentExport?
      @exports[name]?
    end

    # Get all export names
    def export_names : Array(String)
      @exports.keys
    end

    # Add export
    def add_export(name : String, kind : ExportKind, index : UInt32)
      @exports[name] = ComponentExport.new(kind, index)
    end

    # Core module index space methods
    def add_core_module(addr : UInt32) : UInt32
      @core_module_addrs << addr
      (@core_module_addrs.size - 1).to_u32
    end

    def get_core_module(index : UInt32) : UInt32
      @core_module_addrs[index]
    end

    # Core instance index space methods
    def add_core_instance(addr : UInt32) : UInt32
      @core_instance_addrs << addr
      (@core_instance_addrs.size - 1).to_u32
    end

    def get_core_instance(index : UInt32) : UInt32
      @core_instance_addrs[index]
    end

    # Component index space methods
    def add_component(addr : UInt32) : UInt32
      @component_addrs << addr
      (@component_addrs.size - 1).to_u32
    end

    def get_component(index : UInt32) : UInt32
      @component_addrs[index]
    end

    # Instance index space methods
    def add_instance(addr : UInt32) : UInt32
      @instance_addrs << addr
      (@instance_addrs.size - 1).to_u32
    end

    def get_instance(index : UInt32) : UInt32
      @instance_addrs[index]
    end

    # Function index space methods
    def add_function(addr : UInt32) : UInt32
      @function_addrs << addr
      (@function_addrs.size - 1).to_u32
    end

    def get_function(index : UInt32) : UInt32
      @function_addrs[index]
    end

    # Value index space methods
    def add_value(addr : UInt32) : UInt32
      @value_addrs << addr
      (@value_addrs.size - 1).to_u32
    end

    def get_value(index : UInt32) : UInt32
      @value_addrs[index]
    end

    # Type index space methods
    def add_type(addr : UInt32) : UInt32
      @type_addrs << addr
      (@type_addrs.size - 1).to_u32
    end

    def get_type(index : UInt32) : UInt32
      @type_addrs[index]
    end
  end
end
