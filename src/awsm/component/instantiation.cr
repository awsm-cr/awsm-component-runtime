module Awsm::Component
  # Evaluates the definitions of one component into a new instance.
  #
  # Relies on the component having been validated: indices are in range and types
  # match.
  #
  # :nodoc:
  class Instantiation
    getter parent : Instantiation?
    getter components = [] of ComponentClosure
    getter core_modules = [] of AST::CoreModule

    @functions = [] of Function
    @instances = [] of Instance
    @values = [] of Value
    @resources = [] of Types::ResourceType?
    @core_functions = [] of ::Awsm::Runtime::Store::FunctionInstance
    @core_tables = [] of ::Awsm::Runtime::Store::TableInstance
    @core_memories = [] of ::Awsm::Runtime::Memory
    @core_globals = [] of ::Awsm::Runtime::Store::GlobalInstance
    @core_tags = [] of ::Awsm::Runtime::TagInstance
    @core_instances = [] of Hash(String, CoreItem)

    def initialize(@store : Store, @info : ComponentInfo, @imports : Hash(String, Item), @parent : Instantiation?)
      @state = InstanceState.new(@store)
      @tasks = Canon::Tasks.new(@state)
      @exports = {} of String => Item
    end

    def run : Instance
      @info.component.definitions.each_with_index { |definition, i| define(definition, @info.notes[i]) }
      Instance.new(@store, @exports)
    end

    private def define(definition : AST::Definition, note : ComponentInfo::Note) : Nil
      case definition
      in AST::CustomSection, AST::CoreTypeDef
      in AST::TypeDef            then define_type(definition.type, note)
      in AST::CoreModule         then @core_modules << definition
      in AST::Component          then @components << ComponentClosure.new(note.as(ComponentInfo), self)
      in AST::CoreInstantiate    then instantiate_core(definition)
      in AST::CoreInlineInstance then @core_instances << definition.exports.to_h { |export| {export.name, core_item(export.target)} }
      in AST::Instantiate        then instantiate(definition, note.as(Types::InstanceType))
      in AST::InlineInstance     then @instances << Instance.new(@store, definition.exports.to_h { |export| {export.name.name, item(export.target)} })
      in AST::ExportAlias        then add(definition.sort, @instances[definition.instance].exports[definition.name])
      in AST::CoreExportAlias    then add_core(@core_instances[definition.instance][definition.name])
      in AST::OuterAlias         then alias_outer(definition)
      in AST::CanonLift          then lift(definition, note.as(Types::FuncType))
      in AST::CoreFuncCanon      then @core_functions << builtin(definition, note)
      in AST::Import             then import(@imports[definition.name.name], note.as(Types::Entity))
      in AST::Export             then export(definition, note.as(Types::Entity))
      in AST::ValueDef           then @values << Constants.value(Binary::ValueDecoder.decode(definition.encoded, note.as(Types::ValueType)), note.as(Types::ValueType))
      in AST::Start              then start(definition)
      end
    end

    private def define_type(type : AST::TypeDefinition, note) : Nil
      unless type.is_a?(AST::ResourceTypeDef)
        @resources << nil
        return
      end
      static = note.as(Types::ResourceType)
      destructor = type.destructor.try { |index| CoreFunction.new(@core_functions[index]) }
      resource = GuestResource.new(static.name, type.rep, @state, destructor)
      @state.resources[static] = ResourceBinding.new(resource, @state)
      @resources << resource
    end

    # Records which resources the static types of an item stand for.
    private def bind(entity : Types::Entity, item : Item) : Nil
      case entity
      when Types::TypeEntity
        static = entity.type
        return unless static.is_a?(Types::ResourceType)
        actual = item.as(Types::ResourceType)
        @state.resources[static] ||= ResourceBinding.new(actual, actual.as?(GuestResource).try(&.instance))
      when Types::InstanceType
        entity.exports.each { |name, nested| bind(nested, item.as(Instance).exports[name]) }
      end
    end

    private def import(item : Item, entity : Types::Entity) : Nil
      bind(entity, item)
      add(Types.sort(entity), item)
    end

    private def export(definition : AST::Export, entity : Types::Entity) : Nil
      item = item(definition.target)
      bind(entity, item)
      @exports[definition.name.name] = item
      add(definition.target.sort, item)
    end

    private def item(target : AST::SortIndex) : Item
      index = target.index
      case target.sort
      when AST::Sort::Func      then @functions[index]
      when AST::Sort::Value     then ValueItem.new(@values[index])
      when AST::Sort::Type      then @resources[index]
      when AST::Sort::Component then @components[index]
      when AST::Sort::Instance  then @instances[index]
      else                           @core_modules[index]
      end
    end

    private def add(sort : AST::Sort | AST::CoreSort, item : Item) : Nil
      case sort
      when AST::Sort::Func      then @functions << item.as(Function)
      when AST::Sort::Value     then @values << item.as(ValueItem).value
      when AST::Sort::Type      then @resources << item.as(Types::ResourceType?)
      when AST::Sort::Component then @components << item.as(ComponentClosure)
      when AST::Sort::Instance  then @instances << item.as(Instance)
      else                           @core_modules << item.as(AST::CoreModule)
      end
    end

    private def core_item(target : AST::CoreSortIndex) : CoreItem
      index = target.index
      case target.sort
      when .func?   then @core_functions[index]
      when .table?  then @core_tables[index]
      when .memory? then @core_memories[index]
      when .global? then @core_globals[index]
      when .tag?    then @core_tags[index]
      else               raise ::Awsm::Error::ValidationError.new("core #{target.sort.label} cannot be exported")
      end
    end

    private def add_core(item : CoreItem) : Nil
      case item
      in ::Awsm::Runtime::Store::FunctionInstance then @core_functions << item
      in ::Awsm::Runtime::Store::TableInstance    then @core_tables << item
      in ::Awsm::Runtime::Memory                  then @core_memories << item
      in ::Awsm::Runtime::Store::GlobalInstance   then @core_globals << item
      in ::Awsm::Runtime::TagInstance             then @core_tags << item
      end
    end

    private def alias_outer(definition : AST::OuterAlias) : Nil
      scope = self
      definition.count.times { scope = scope.parent.not_nil! }
      case definition.sort
      when AST::Sort::Component  then @components << scope.components[definition.index]
      when AST::CoreSort::Module then @core_modules << scope.core_modules[definition.index]
      when AST::Sort::Type       then @resources << (definition.count == 0 ? @resources[definition.index] : nil)
      end
    end

    private def instantiate(definition : AST::Instantiate, type : Types::InstanceType) : Nil
      closure = @components[definition.component]
      imports = definition.args.to_h { |arg| {arg.name, item(arg.target)} }
      instance = Instantiation.new(@store, closure.info, imports, closure.parent).run
      bind(type, instance)
      @instances << instance
    end

    private def instantiate_core(definition : AST::CoreInstantiate) : Nil
      core_module = @core_modules[definition.module_index].module
      linker = ::Awsm::Runtime::Linker.new
      definition.args.each { |arg| CoreLinking.define(linker, arg.name, @core_instances[arg.instance]) }
      exports = {} of String => CoreItem
      Task.run(@state) do
        instance = ::Awsm::Runtime::ModuleInstance.new(@store.core, core_module, linker, @store.limits)
        exports = CoreLinking.exports(instance)
      end
      @core_instances << exports
    end

    private def options(definition : AST::CanonOptions) : CanonOptions
      CanonOptions.new(
        string_encoding: definition.string_encoding || AST::StringEncoding::UTF8,
        memory: definition.memory.try { |index| @core_memories[index] },
        realloc: core_function(definition.realloc),
        post_return: core_function(definition.post_return),
        callback: core_function(definition.callback),
        async: definition.async)
    end

    private def core_function(index : UInt32?) : CoreFunction?
      index.try { |i| CoreFunction.new(@core_functions[i]) }
    end

    private def lift(definition : AST::CanonLift, type : Types::FuncType) : Nil
      options = options(definition.options)
      core = CoreFunction.new(@core_functions[definition.core_func])
      @functions << LiftedFunction.new("func #{@functions.size}", type, core, options, @state, @state.signature(type, :lift, options))
    end

    private def builtin(definition : AST::CoreFuncCanon, note) : ::Awsm::Runtime::Store::FunctionInstance
      case definition
      in AST::CanonLower
        Canon::Lowering.new(@functions[definition.func], note.as(Types::FuncType), options(definition.options), @state).function
      in AST::CanonTyped             then typed_builtin(definition.builtin, note)
      in AST::CanonTaskReturn        then @tasks.task_return(note.as(Types::ValueType?), options(definition.options))
      in AST::CanonSimple            then @tasks.simple(definition.builtin)
      in AST::CanonThread            then @tasks.thread_builtin(definition.builtin)
      in AST::CanonContext           then @tasks.context(definition)
      in AST::CanonSubtaskCancel     then @tasks.subtask_cancel(definition.async)
      in AST::CanonWaitableSet       then @tasks.waitable_set(definition.builtin, @core_memories[definition.memory])
      in AST::CanonThreadNewIndirect then @tasks.thread_new_indirect(note.as(::Awsm::Types::FuncType), @core_tables[definition.table])
      in AST::CanonErrorContext      then Canon.error_context(@state, definition.builtin, options(definition.options))
      in AST::CanonCopy
        Canon::Copies.new(@state, note.as(Types::AsyncType)).copy(definition.builtin.stream_read? || definition.builtin.future_read?, options(definition.options))
      in AST::CanonCancel
        Canon::Copies.new(@state, note.as(Types::AsyncType)).cancel(definition.builtin.stream_cancel_read? || definition.builtin.future_cancel_read?, definition.async)
      in AST::CanonThreadSpawnRef, AST::CanonThreadSpawnIndirect, AST::CanonThreadParallelism
        raise ::Awsm::Error::ValidationError.new("shared-everything-threads built-ins are not supported")
      end
    end

    private def typed_builtin(builtin : AST::TypedBuiltin, note) : ::Awsm::Runtime::Store::FunctionInstance
      case builtin
      in .resource_new?                                 then Canon::Resources.create(@state, note.as(Types::ResourceType))
      in .resource_rep?                                 then Canon::Resources.rep(@state, note.as(Types::ResourceType))
      in .resource_drop?                                then Canon::Resources.drop(@state, note.as(Types::ResourceType))
      in .stream_new?, .future_new?                     then Canon::Copies.new(@state, note.as(Types::AsyncType)).create
      in .stream_drop_readable?, .future_drop_readable? then Canon::Copies.new(@state, note.as(Types::AsyncType)).drop(true)
      in .stream_drop_writable?, .future_drop_writable? then Canon::Copies.new(@state, note.as(Types::AsyncType)).drop(false)
      in .stream_forward?, .future_forward?             then Canon::Copies.new(@state, note.as(Types::AsyncType)).forward
      end
    end

    private def start(definition : AST::Start) : Nil
      function = @functions[definition.func]
      args = definition.args.map { |index| @values[index] }
      results = nil.as(Array(Value)?)
      Task.run(@state) do
        function.call(-> { args }, ->(value : Array(Value)?) { results = value || [] of Value; nil }, true)
        @store.guest_thread.wait_until { !results.nil? }
      end
      @values.concat(results.not_nil!)
    end
  end

  # Conversions between core instances and linker definitions.
  #
  # :nodoc:
  module CoreLinking
    def self.define(linker : ::Awsm::Runtime::Linker, name : String, items : Hash(String, CoreItem)) : Nil
      items.each do |field, item|
        case item
        in ::Awsm::Runtime::Store::FunctionInstance then linker.define_function(name, field, item)
        in ::Awsm::Runtime::Store::TableInstance    then linker.define_table(name, field, item)
        in ::Awsm::Runtime::Memory                  then linker.define_memory(name, field, item)
        in ::Awsm::Runtime::Store::GlobalInstance   then linker.define_global(name, field, item)
        in ::Awsm::Runtime::TagInstance             then raise LinkError.new("core tag #{name}.#{field} cannot be passed between modules yet")
        end
      end
    end

    def self.exports(instance : ::Awsm::Runtime::ModuleInstance) : Hash(String, CoreItem)
      store = instance.store
      instance.module.exports.to_h do |export|
        item = case export.kind
               in .function? then store.function(instance.function_addrs[export.index])
               in .table?    then store.table(instance.table_addrs[export.index])
               in .memory?   then store.memory(instance.memory_addrs[export.index])
               in .global?   then store.global(instance.global_addrs[export.index])
               in .tag?      then store.tag(instance.tag_addrs[export.index])
               end
        {export.name, item.as(CoreItem)}
      end
    end
  end
end
