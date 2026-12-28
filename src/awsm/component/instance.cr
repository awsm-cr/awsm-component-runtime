module Awsm::Component
  # :nodoc:
  # A core definition exported by a core instance.
  alias CoreItem = ::Awsm::Runtime::Extern

  # What a component instance can export and import. Types other than resources
  # have no run-time representation and appear as nil.
  alias Item = Function | Types::ResourceType | Instance | ComponentClosure | AST::CoreModule | ValueItem | Nil

  # A component-level value exported or imported by name.
  record ValueItem, value : Value

  # :nodoc:
  # A component together with the definitions it can reach in its parents.
  class ComponentClosure
    getter info : ComponentInfo
    getter parent : Instantiation?

    def initialize(@info : ComponentInfo, @parent : Instantiation?)
    end
  end

  # An instantiated component, by its exports.
  #
  # Exports are addressed by a path: the names of nested instances and finally
  # that of the item, separated by `#`.
  #
  # ```
  # instance.call("add", 1_u32, 2_u32)
  # instance.call("wasi:cli/run@0.2.0#run")
  # ```
  #
  # An interface name also finds an export with a semver-compatible version.
  class Instance
    getter store : Store
    getter exports : Hash(String, Item)

    # :nodoc:
    def initialize(@store : Store, @exports = {} of String => Item)
    end

    # The export at this path, or nil.
    def []?(path : String) : Item
      name, hash, rest = path.partition('#')
      item = @exports.fetch(name) { Names.find_compatible(@exports, name) }
      return item if hash.empty?
      item.is_a?(Instance) ? item[rest]? : nil
    end

    # The function exported at this path. Raises `Awsm::Error::ExportNotFound` or
    # `Awsm::Error::NotAFunction`.
    def func(path : String) : Function
      item = self[path]?
      return item if item.is_a?(Function)
      raise item.nil? ? ::Awsm::Error::ExportNotFound.new(path) : ::Awsm::Error::NotAFunction.new(path)
    end

    # The function exported at this path, or nil.
    def func?(path : String) : Function?
      self[path]?.as?(Function)
    end

    # The instance exported at this path, or nil.
    def instance?(path : String) : Instance?
      self[path]?.as?(Instance)
    end

    # The resource type exported at this path, or nil.
    def resource?(path : String) : Types::ResourceType?
      self[path]?.as?(Types::ResourceType)
    end

    # The function exported at this path for frequent calls. Raises `ValueError` if it
    # cannot be called that way: it must not be `async`, belong to a component that
    # uses built-ins that suspend threads, have resources, streams, futures or
    # `error-context`s among its parameters or in its result, or take more than 16 core
    # values. The guest needs a 32-bit memory and strings in UTF-8.
    def direct(path : String) : DirectFunction
      func(path).as?(LiftedFunction).try(&.direct) || raise ValueError.new("#{path} cannot be called directly")
    end

    # Calls the function exported at this path and waits for its result. Returns
    # nil for a function without result.
    #
    # Arguments must match the parameter types exactly; see `Value`. Any fiber may
    # call at any time: calls to `async` functions of one store run concurrently.
    def call(path : String, args : Array) : Value?
      function = func(path)
      type = function.type
      if type && type.params.size != args.size
        raise ::Awsm::Error::WrongNumberOfArguments.new(type.params.size, args.size)
      end
      @store.invoke(function, args.map(&.as(Value))).first?
    end

    # :ditto:
    def call(path : String, *args) : Value?
      call(path, args.to_a)
    end
  end
end
