module Awsm::Component
  # A core function as called by the Canonical ABI, with values as raw bits.
  #
  # :nodoc:
  class CoreFunction
    getter instance : ::Awsm::Runtime::Store::FunctionInstance

    def initialize(@instance : ::Awsm::Runtime::Store::FunctionInstance)
    end

    def call(args : Array(UInt64)) : Array(UInt64)
      params = @instance.type.params
      values = args.map_with_index { |bits, i| CoreFunction.from_bits(bits, params[i]) }
      invoke(values).map { |value| CoreFunction.to_bits(value) }
    end

    private def invoke(args)
      function = @instance
      return function.invoke(args) unless function.is_a?(::Awsm::Runtime::Store::WasmFunction)
      owner = function.owner || raise ::Awsm::Error::RuntimeError.new("core function has no instance")
      index = function.module_func_idx || raise ::Awsm::Error::RuntimeError.new("core function has no index")
      owner.call_store_function(owner.function_addrs[index], args)
    end

    def self.from_bits(bits : UInt64, type : ::Awsm::Types::ValueType) : ::Awsm::Runtime::Value
      case type
      when .i32? then ::Awsm::Runtime::Value.i32(bits.to_u32!.to_i32!)
      when .i64? then ::Awsm::Runtime::Value.i64(bits.to_i64!)
      when .f32? then ::Awsm::Runtime::Value.f32(bits.to_u32!.unsafe_as(Float32))
      when .f64? then ::Awsm::Runtime::Value.f64(bits.unsafe_as(Float64))
      else            raise ::Awsm::Error::TypeMismatch.new("a number", type.to_s)
      end
    end

    def self.to_bits(value : ::Awsm::Runtime::Value) : UInt64
      case value.kind
      when .i32? then value.as_i32.to_u32!.to_u64
      when .i64? then value.as_i64.to_u64!
      when .f32? then value.as_f32.unsafe_as(UInt32).to_u64
      when .f64? then value.as_f64.unsafe_as(UInt64)
      else            raise ::Awsm::Error::TypeMismatch.new("a number", value.kind.to_s)
      end
    end
  end

  # The options of an instantiated canonical definition.
  #
  # :nodoc:
  class CanonOptions
    getter string_encoding : AST::StringEncoding
    getter memory : ::Awsm::Runtime::Memory?
    getter realloc : CoreFunction?
    getter post_return : CoreFunction?
    getter callback : CoreFunction?
    getter? async : Bool

    def initialize(@string_encoding = AST::StringEncoding::UTF8, @memory = nil, @realloc = nil, @post_return = nil, @callback = nil, @async = false)
    end

    # Whether pointers are 64 bits wide.
    def wide? : Bool
      @memory.try(&.memory64?) || false
    end
  end
end
