module Awsm::Component
  # Compound component values.
  module Values
    # The value alias below needs these names before their definitions.
    {% for name in %w(List Record Tuple Variant Enum Flags Option Result Map EncodedString) %}
      class {{name.id}}
      end
    {% end %}
  end

  # A component-level value.
  #
  # Scalars are plain Crystal values of the exact matching type (`u64` is a
  # `UInt64`), strings are `String` and `list<u8>` is `Bytes`. Everything else
  # uses the classes in `Values`; `V` builds them concisely:
  #
  # ```
  # V.ok(V.record({"size" => 12_u64, "kind" => V.enum("file")}))
  # ```
  alias Value = Bool | Int8 | UInt8 | Int16 | UInt16 | Int32 | UInt32 | Int64 | UInt64 | Float32 | Float64 |
                Char | String | Bytes | Values::List | Values::Record | Values::Tuple | Values::Variant |
                Values::Enum | Values::Flags | Values::Option | Values::Result | Values::Map | Resource |
                StreamReader | FutureReader | ErrorContext | Values::EncodedString

  # An error with a debug message, passed between components as `error-context`.
  class ErrorContext
    getter message : String

    def initialize(@message : String)
    end
  end

  module Values
    # A `list` of anything but `u8`. Lists of `u8` are `Bytes`.
    class List
      include Indexable(Value)
      getter items : Array(Value)

      def initialize(@items : Array(Value))
      end

      def size : Int32
        @items.size
      end

      def unsafe_fetch(index : Int) : Value
        @items.unsafe_fetch(index)
      end

      def_equals @items
    end

    # A `tuple`.
    class Tuple
      include Indexable(Value)
      getter items : Array(Value)

      def initialize(@items : Array(Value))
      end

      def size : Int32
        @items.size
      end

      def unsafe_fetch(index : Int) : Value
        @items.unsafe_fetch(index)
      end

      def_equals @items
    end

    # A `record`. Field order follows the type once a value was lifted; hosts may
    # list fields in any order.
    class Record
      getter names : Array(String)
      getter items : Array(Value)

      def initialize(@names : Array(String), @items : Array(Value))
        raise ValueError.new("record has #{@names.size} names but #{@items.size} values") unless @names.size == @items.size
      end

      # The value of a field. Raises `ValueError` when there is no such field.
      def [](name : String) : Value
        index = @names.index(name) || raise ValueError.new("record has no field #{name.inspect}")
        @items[index]
      end

      # The value of a field, or nil.
      def []?(name : String) : Value?
        @names.index(name).try { |index| @items[index] }
      end

      def to_h : Hash(String, Value)
        @names.zip(@items).to_h
      end

      def ==(other : self) : Bool
        to_h == other.to_h
      end
    end

    # A `variant` or `union` case with its optional payload.
    class Variant
      getter name : String
      getter payload : Value?

      def initialize(@name : String, @payload : Value? = nil)
      end

      def_equals @name, @payload
    end

    # An `enum` case.
    class Enum
      getter name : String

      def initialize(@name : String)
      end

      def_equals @name
    end

    # The set labels of a `flags` value.
    class Flags
      getter labels : Array(String)

      def initialize(@labels : Array(String))
      end

      # :nodoc:
      # The labels whose bits are set.
      def self.from_bits(labels : Array(String), bits : UInt32) : self
        set = [] of String
        labels.each_with_index { |label, i| set << label if bits.bit(i) == 1 }
        new(set)
      end

      # Whether the label is set.
      def includes?(label : String) : Bool
        @labels.includes?(label)
      end

      def ==(other : self) : Bool
        @labels.to_set == other.labels.to_set
      end
    end

    # An `option`; `value` is nil for `none`.
    class Option
      getter value : Value?

      def initialize(@value : Value? = nil)
      end

      def some? : Bool
        !@value.nil?
      end

      def none? : Bool
        @value.nil?
      end

      def_equals @value
    end

    # A `result` with its optional payload.
    class Result
      getter? ok : Bool
      getter payload : Value?

      def initialize(@ok : Bool, @payload : Value? = nil)
      end

      def error? : Bool
        !@ok
      end

      def_equals @ok, @payload
    end

    # A `map`, as its entries in order. Keys may repeat.
    class Map
      getter entries : Array({Value, Value})

      def initialize(@entries : Array({Value, Value}))
      end

      # The value of the last entry with this key.
      def []?(key : Value) : Value?
        @entries.reverse_each { |(candidate, value)| return value if candidate == key }
        nil
      end

      def_equals @entries
    end

    # A string on its way from one guest to another. It remembers the source
    # encoding, on which the Canonical ABI's allocation pattern depends. Hosts
    # never see it.
    class EncodedString
      # How the string was encoded.
      enum Encoding
        UTF8
        UTF16
        Latin1
        # UTF-16 chosen dynamically under `latin1+utf16`.
        DynamicUTF16
      end

      getter string : String
      getter encoding : Encoding
      getter code_units : UInt32

      def initialize(@string : String, @encoding : Encoding, @code_units : UInt32)
      end

      def ==(other : self) : Bool
        @string == other.string
      end
    end
  end

  # Concise constructors for component values.
  module V
    extend self

    # A list of *items*.
    def list(items : Enumerable) : Values::List
      Values::List.new(items.map { |item| item.as(Value) }.to_a)
    end

    # A tuple of *items*.
    def tuple(*items) : Values::Tuple
      values = Array(Value).new(items.size)
      items.each { |item| values << item }
      Values::Tuple.new(values)
    end

    # A record with these fields, in the order of its type.
    def record(fields : Hash(String, _)) : Values::Record
      Values::Record.new(fields.keys, fields.values.map { |value| value.as(Value) })
    end

    # The case *name* of a variant.
    def variant(name : String, payload : Value? = nil) : Values::Variant
      Values::Variant.new(name, payload)
    end

    def enum(name : String) : Values::Enum
      Values::Enum.new(name)
    end

    def flags(labels : Enumerable(String) = [] of String) : Values::Flags
      Values::Flags.new(labels.to_a)
    end

    def some(value : Value) : Values::Option
      Values::Option.new(value)
    end

    def none : Values::Option
      Values::Option.new
    end

    # `some(value)`, or `none` for nil.
    def option(value : Value?) : Values::Option
      Values::Option.new(value)
    end

    # The success case of a result.
    def ok(value : Value? = nil) : Values::Result
      Values::Result.new(true, value)
    end

    # The error case of a result.
    def error(value : Value? = nil) : Values::Result
      Values::Result.new(false, value)
    end

    # A map with these entries.
    def map(entries : Hash) : Values::Map
      Values::Map.new(entries.map { |key, value| {key.as(Value), value.as(Value)} })
    end
  end
end
