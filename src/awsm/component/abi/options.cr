module Awsm::Component
  # :nodoc:
  # A core function as called by the Canonical ABI, with values as raw bits.
  class CoreFunction
    getter instance : ::Awsm::Runtime::Function

    # For calls that should not allocate memory.
    getter prepared : ::Awsm::Runtime::PreparedCall { ::Awsm::Runtime::PreparedCall.new(@instance) }

    def initialize(@instance : ::Awsm::Runtime::Function)
    end

    def call(args : Array(UInt64)) : Array(UInt64)
      params = @instance.type.params
      values = args.map_with_index { |bits, i| CoreFunction.from_bits(bits, params[i]) }
      @instance.call(values).map { |value| CoreFunction.to_bits(value) }
    end

    def self.from_bits(bits : UInt64, type : ::Awsm::Types::ValueType) : ::Awsm::Value
      case type
      when .i32? then ::Awsm::Value.i32(bits.to_u32!.to_i32!)
      when .i64? then ::Awsm::Value.i64(bits.to_i64!)
      when .f32? then ::Awsm::Value.f32(bits.to_u32!.unsafe_as(Float32))
      when .f64? then ::Awsm::Value.f64(bits.unsafe_as(Float64))
      else            raise ::Awsm::Error::TypeMismatch.new("a number", type.to_s)
      end
    end

    def self.to_bits(value : ::Awsm::Value) : UInt64
      case value.kind
      when .i32? then value.as_i32.to_u32!.to_u64
      when .i64? then value.as_i64.to_u64!
      when .f32? then value.as_f32.unsafe_as(UInt32).to_u64
      when .f64? then value.as_f64.unsafe_as(UInt64)
      else            raise ::Awsm::Error::TypeMismatch.new("a number", value.kind.to_s)
      end
    end
  end

  # :nodoc:
  # The options of an instantiated canonical definition.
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
      @memory.try(&.type.limits.memory64?) || false
    end
  end
end
