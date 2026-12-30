module Awsm::Component
  # :nodoc:
  # Turns a linker's definitions into the items a component imports, checking
  # them against the declared types.
  class Importer
    @shared_everything = false

    def initialize(@store : Store, @linker : Linker)
    end

    def instantiate(component : CompiledComponent) : Instance
      @shared_everything = component.core_modules.shared_everything?
      resources = {} of Types::ResourceType => Types::ResourceType
      imports = {} of String => Item
      component.info.type.imports.each do |name, entity|
        imports[name] = import(name, entity, @linker.find(name), resources)
      end
      @store.exclusive do
        raise LockedDown.new if @store.locked_down?
        @store.instantiating do
          # Core modules are compiled on the way.
          @store.core.compile(@store.limits) { Instantiation.new(@store, component.info, imports, nil, component.core_modules).run }
        end
      end
    end

    private def import(path : String, entity : Types::Entity, item : Linker::Item, resources) : Item
      if item.nil?
        if entity.is_a?(Types::TypeEntity)
          type = entity.type
          return nil unless type.is_a?(Types::ResourceType)
          # Another name for the resource of an earlier import says it all.
          resources[type]?.try { |known| return known }
        end
        raise LinkError.new("import `#{path}` is not defined")
      end
      case entity
      in Types::FuncType
        return import_function(path, entity, item, resources) if item.is_a?(Function)
      in Types::InstanceType
        return import_instance(path, entity, item, resources) if item.is_a?(Linker::Interface | Instance)
      in Types::TypeEntity
        type = entity.type
        return nil unless type.is_a?(Types::ResourceType)
        if item.is_a?(Types::ResourceType)
          known = resources[type] ||= item
          raise LinkError.new("import `#{path}` must be the same resource as an earlier import") unless known == item
          return item
        end
      in Types::CoreModuleType
        if item.is_a?(AST::CoreModule)
          linked(path) do
            types = ::Awsm::Validation::Validator.validate(item.module, shared_everything: @shared_everything)
            CoreTyping.check_module(CoreTyping.module_type(item.module, types), entity)
          end
          return item
        end
      in Types::ValueEntity
        if item.is_a?(ValueItem)
          linked(path) { Abi::Lowerer.check(Abi::Layout::Compiler.new(wide: false).compile(entity.type), item.value) }
          return item
        end
      in Types::ComponentType
        if item.is_a?(ComponentClosure)
          linked(path) { Subtyping.new.check(item.info.type, entity) }
          return item
        end
      end
      raise LinkError.new("import `#{path}` is defined as something else than the component expects")
    end

    private def linked(path : String, & : ->) : Nil
      yield
    rescue ex : ::Awsm::Error::ValidationError | ValueError
      raise LinkError.new("import `#{path}`: #{ex.message}")
    end

    private def import_function(path, type : Types::FuncType, function : Function, resources) : Function
      actual = type.substitute(Types::Substitution.new { |resource| resources[resource]? || resource })
      if (declared = function.type) && declared != actual
        raise LinkError.new("import `#{path}` has type #{declared}, but the component expects #{type}")
      end
      function.is_a?(HostFunction | DirectHostFunction) ? function.bind(@store, actual) : function
    end

    # Resources come first, since the types of functions refer to them.
    private def import_instance(path, type : Types::InstanceType, source : Linker::Interface | Instance, resources) : Instance
      items = {} of String => Item
      type.exports.partition { |_, entity| entity.is_a?(Types::TypeEntity) }.each do |entities|
        entities.each do |name, entity|
          item = source.is_a?(Instance) ? source.exports[name]? : source.items[name]?
          items[name] = import("#{path}##{name}", entity, item, resources)
        end
      end
      Instance.new(@store, items)
    end
  end
end
