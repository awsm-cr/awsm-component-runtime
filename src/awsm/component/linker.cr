require "awsm-component-ast"
require "./instance"

# Runtime execution primitives for the WebAssembly Component Model.
#
# ```
# linker = Awsm::Component::ComponentLinker.new
# instance = linker.instantiate(component)
# ```
module Awsm::Component
  # Component linker managing component imports and instantiation.
  #
  # The linker provides a registry for component imports and handles the
  # instantiation process. It acts as a dependency resolver, ensuring that
  # all component imports are satisfied before instantiation.
  #
  # ## Import Resolution
  #
  # Components declare imports that must be satisfied during instantiation.
  # The linker maintains a flat namespace of import names to values:
  #
  # ```
  # linker = Awsm::Component::ComponentLinker.new
  #
  # # Define imports
  # linker.define("log", Awsm::Component::ComponentInstance::ExportKind::Function, func_addr)
  # linker.define("config", Awsm::Component::ComponentInstance::ExportKind::Instance, instance_addr)
  #
  # # Instantiate component (imports are resolved automatically)
  # instance = linker.instantiate(component)
  # ```
  #
  # ## Instantiation Process
  #
  # When instantiating a component, the linker:
  # 1. Processes type definitions
  # 2. Resolves all imports from the registry
  # 3. Instantiates nested components recursively
  # 4. Creates component instances with arguments
  # 5. Builds the export table
  #
  # ## Usage
  #
  # ```
  # linker = Awsm::Component::ComponentLinker.new
  #
  # # Define host function import
  # linker.define("host.log", Awsm::Component::ComponentInstance::ExportKind::Function, 0_u32)
  #
  # # Parse and instantiate component
  # component = parser.parse(bytes)
  # instance = linker.instantiate(component)
  #
  # # Access exports
  # instance.export_names.each do |name|
  #   puts "Export: #{name}"
  # end
  # ```
  class ComponentLinker
    # Registered imports (flat namespace, no module grouping)
    @imports : Hash(String, ComponentImport)

    # Descriptor for a registered component import in `ComponentLinker`, storing
    # the item's `ComponentInstance::ExportKind` and runtime address/index `value`.
    #
    # ```
    # imp = Awsm::Component::ComponentLinker::ComponentImport.new(
    #   Awsm::Component::ComponentInstance::ExportKind::Function,
    #   0_u32
    # )
    # imp.kind  # => ComponentInstance::ExportKind::Function
    # imp.value # => 0_u32
    # ```
    struct ComponentImport
      # Returns the expected `ComponentInstance::ExportKind` of the imported item.
      getter kind : ComponentInstance::ExportKind
      # Returns the runtime address or index value bound to this import.
      getter value : UInt32

      # Creates a new `ComponentImport` with the given `kind` and `value`.
      def initialize(@kind : ComponentInstance::ExportKind, @value : UInt32)
      end
    end

    # Creates a new `ComponentLinker` with an empty import registry.
    def initialize
      @imports = {} of String => ComponentImport
    end

    # Registers an import under `name` with the specified `kind` and runtime `value`,
    # returning the created `ComponentImport`.
    #
    # ```
    # linker = Awsm::Component::ComponentLinker.new
    # linker.define("host.log", Awsm::Component::ComponentInstance::ExportKind::Function, 0_u32)
    # ```
    def define(name : String, kind : ComponentInstance::ExportKind, value : UInt32)
      @imports[name] = ComponentImport.new(kind, value)
    end

    # Looks up a registered import by `name`.
    #
    # Returns the `ComponentImport` descriptor, or `nil` if `name` has not been defined.
    def get(name : String) : ComponentImport?
      @imports[name]?
    end

    # Returns `true` if an import with `name` is registered in this linker, `false` otherwise.
    def has?(name : String) : Bool
      @imports.has_key?(name)
    end

    # Instantiates `component` using the imports registered in this linker.
    #
    # Processes type definitions, resolves and validates all declared imports,
    # recursively instantiates nested components, populates instance index spaces,
    # and registers exports on the returned `ComponentInstance`.
    #
    # Raises if a required import is missing or has a mismatched kind.
    #
    # ```
    # linker = Awsm::Component::ComponentLinker.new
    # linker.define("log", Awsm::Component::ComponentInstance::ExportKind::Function, 0_u32)
    # instance = linker.instantiate(component)
    # ```
    def instantiate(component : ComponentAST::Component) : ComponentInstance
      instance = ComponentInstance.new(component)

      # Process types
      instantiate_types(instance, component)

      # Process imports
      instantiate_imports(instance, component)

      # Process nested components
      instantiate_components(instance, component)

      # Process instances
      instantiate_instances(instance, component)

      # Process exports
      process_exports(instance, component)

      instance
    end

    private def instantiate_types(instance : ComponentInstance, component : ComponentAST::Component)
      component.types.each_with_index do |type, index|
        # For now, just add the index directly
        # In a full implementation, we'd add to a type store
        instance.add_type(index.to_u32)
      end
    end

    private def instantiate_imports(instance : ComponentInstance, component : ComponentAST::Component)
      component.imports.each do |import|
        # Look up the import in the linker
        import_value = get(import.name)
        unless import_value
          raise "Import not found: #{import.name}"
        end

        # Verify the import kind matches
        expected_kind = import_descriptor_to_kind(import.descriptor)
        unless import_value.kind == expected_kind
          raise "Import kind mismatch for #{import.name}: expected #{expected_kind}, got #{import_value.kind}"
        end

        # Add to appropriate index space
        case import_value.kind
        when .function?
          instance.add_function(import_value.value)
        when .value?
          instance.add_value(import_value.value)
        when .type?
          instance.add_type(import_value.value)
        when .component?
          instance.add_component(import_value.value)
        when .instance?
          instance.add_instance(import_value.value)
        when .core_module?
          instance.add_core_module(import_value.value)
        when .core_instance?
          instance.add_core_instance(import_value.value)
        end
      end
    end

    private def instantiate_components(instance : ComponentInstance, component : ComponentAST::Component)
      component.components.each do |nested_component|
        # Recursively instantiate nested components
        nested_instance = instantiate(nested_component)
        # For now, just add a placeholder address
        # In a full implementation, we'd have a component store
        instance.add_component(0_u32)
      end
    end

    private def instantiate_instances(instance : ComponentInstance, component : ComponentAST::Component)
      component.instances.each do |inst|
        case instantiation = inst.instantiation
        when ComponentAST::ComponentInstantiation
          # Instantiate from a component index
          # For now, just add placeholder
          instance.add_instance(instantiation.component_index)
        when ComponentAST::ExportInstantiation
          # Create instance from inline exports
          # For now, just add placeholder
          instance.add_instance(0_u32)
        end
      end
    end

    private def process_exports(instance : ComponentInstance, component : ComponentAST::Component)
      component.exports.each do |export|
        case descriptor = export.descriptor
        when ComponentAST::ExportFunc
          instance.add_export(export.name, ComponentInstance::ExportKind::Function, descriptor.index)
        when ComponentAST::ExportValue
          instance.add_export(export.name, ComponentInstance::ExportKind::Value, descriptor.index)
        when ComponentAST::ExportType
          instance.add_export(export.name, ComponentInstance::ExportKind::Type, descriptor.index)
        when ComponentAST::ExportComponent
          instance.add_export(export.name, ComponentInstance::ExportKind::Component, descriptor.index)
        when ComponentAST::ExportInstance
          instance.add_export(export.name, ComponentInstance::ExportKind::Instance, descriptor.index)
        when ComponentAST::ExportCoreModule
          instance.add_export(export.name, ComponentInstance::ExportKind::CoreModule, descriptor.index)
        end
      end
    end

    private def import_descriptor_to_kind(descriptor : ComponentAST::ImportDescriptor) : ComponentInstance::ExportKind
      case descriptor
      when ComponentAST::ImportFunc
        ComponentInstance::ExportKind::Function
      when ComponentAST::ImportValue
        ComponentInstance::ExportKind::Value
      when ComponentAST::ImportType
        ComponentInstance::ExportKind::Type
      when ComponentAST::ImportComponent
        ComponentInstance::ExportKind::Component
      when ComponentAST::ImportInstance
        ComponentInstance::ExportKind::Instance
      when ComponentAST::ImportCoreModule
        ComponentInstance::ExportKind::CoreModule
      else
        raise "Unknown import descriptor type: #{descriptor.class}"
      end
    end
  end
end
