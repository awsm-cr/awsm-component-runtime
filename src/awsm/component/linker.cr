module Awsm::Component
  # Provides host functions, resources and other components to the components that
  # import them.
  #
  # ```
  # linker = Awsm::Component::Linker.new
  # linker.interface("wasi:clocks/monotonic-clock@0.2.0") do |clock|
  #   clock.func("now") { |_caller, _args| Time.monotonic.total_nanoseconds.to_u64 }
  # end
  # instance = linker.instantiate(store, Awsm::Component.load(bytes))
  # ```
  #
  # An imported interface matches a definition with the same name or, failing
  # that, the newest definition with a semver-compatible version. A linker holds
  # no per-store state, so it can serve any number of stores.
  class Linker
    # Definitions that can be imported together as one instance.
    class Interface
      # :nodoc:
      getter items = {} of String => Item

      # Defines a function, which receives its caller and arguments and returns
      # its result, or nil if it has none. A given type is checked against the
      # type each guest imports the function with. While the block waits, no
      # other guest code in the store runs.
      def func(name : String, type : Types::FuncType? = nil, &block : HostFunction::Block) : self
        define(name, HostFunction.new(name, type, &block))
      end

      # Defines a function whose block runs on its own fiber when imported as an
      # `async` function, so that other tasks proceed while it waits. Such a block
      # must use `Store#exclusive` to touch guest state.
      #
      # Calls for which *immediate* returns true run on the guest's stack instead,
      # so that the guest has the result at once.
      def concurrent_func(name : String, type : Types::FuncType? = nil, immediate : HostFunction::Check? = nil, &block : HostFunction::Block) : self
        define(name, HostFunction.new(name, type, true, immediate, &block))
      end

      # Defines a function that reads its arguments from the memory of the guest and
      # writes its result there, without the cost of `Value`s. Meant for functions that
      # guests call very often. Its counterpart for functions of guests is
      # `Instance#direct`.
      #
      # ```
      # # price: func(item: string) -> result<u64, string>;
      # shop.direct_func("price") do |call|
      #   price = PRICES[call[0].read(String)]?
      #   price ? call.result.write_case(0, price) : call.result.write_case(1, "unknown")
      # end
      # ```
      #
      # Otherwise it is like `#func`. Instantiating a component that imports the function
      # with resources, streams, futures or `error-context`s in its type raises
      # `LinkError`.
      def direct_func(name : String, type : Types::FuncType? = nil, &block : DirectHostCall ->) : self
        define(name, DirectHostFunction.new(name, type, &block))
      end

      # Defines a resource type.
      def resource(name : String, type : HostResourceType) : self
        define(name, type)
      end

      # Defines a nested instance.
      def interface(name : String, & : Interface ->) : self
        nested = @items[name]?.as?(Interface) || Interface.new
        yield nested
        define(name, nested)
      end

      # Defines a constant value.
      def value(name : String, value : Value) : self
        define(name, ValueItem.new(value))
      end

      # Defines a core module, which is validated when it is linked.
      def core_module(name : String, bytes : Bytes) : self
        define(name, AST::CoreModule.new(bytes, ::Awsm::Binary::Parser.parse(bytes)))
      end

      # Defines any export of a component instance.
      def item(name : String, item : Item) : self
        define(name, item)
      end

      private def define(name : String, item : Item) : self
        @items[name] = item
        self
      end
    end

    # What a linker can hold.
    alias Item = Component::Item | Interface

    # Definitions imported directly by name.
    getter root = Interface.new

    # Defines a function imported directly by name. See `Interface#func`.
    def func(name : String, type : Types::FuncType? = nil, &block : HostFunction::Block) : self
      @root.func(name, type, &block)
      self
    end

    # Defines a function imported directly by name whose block runs on its own
    # fiber. See `Interface#concurrent_func`.
    def concurrent_func(name : String, type : Types::FuncType? = nil, immediate : HostFunction::Check? = nil, &block : HostFunction::Block) : self
      @root.concurrent_func(name, type, immediate, &block)
      self
    end

    # Defines a function imported directly by name that works on the memory of the
    # guest. See `Interface#direct_func`.
    #
    # ```
    # linker.direct_func("double") { |call| call.result.write(call[0].read(UInt32) * 2) }
    # ```
    def direct_func(name : String, type : Types::FuncType? = nil, &block : DirectHostCall ->) : self
      @root.direct_func(name, type, &block)
      self
    end

    # Defines a resource type imported directly by name.
    def resource(name : String, type : HostResourceType) : self
      @root.resource(name, type)
      self
    end

    # Defines a constant value imported directly by name.
    def value(name : String, value : Value) : self
      @root.value(name, value)
      self
    end

    # Defines a core module imported directly by name.
    def core_module(name : String, bytes : Bytes) : self
      @root.core_module(name, bytes)
      self
    end

    # Defines any export of a component instance, imported directly by name.
    def item(name : String, item : Item) : self
      @root.item(name, item)
      self
    end

    # Defines an interface, adding to it if it was defined before.
    def interface(name : String, & : Interface ->) : self
      @root.interface(name) { |interface| yield interface }
      self
    end

    # Makes the exports of an instance available for import: as one interface when
    # a name is given, otherwise each under its own name.
    def instance(instance : Instance, name : String? = nil) : self
      if name
        @root.item(name, instance)
      else
        instance.exports.each { |export_name, item| @root.item(export_name, item) }
      end
      self
    end

    # What an import of this name would be linked to, or nil.
    def find(name : String) : Item?
      @root.items.fetch(name) { Names.find_compatible(@root.items, name) }
    end

    # Links the component's imports and instantiates it. Raises `LinkError` when
    # an import is missing or of the wrong type.
    def instantiate(store : Store, component : CompiledComponent) : Instance
      Importer.new(store, self).instantiate(component)
    end
  end
end
