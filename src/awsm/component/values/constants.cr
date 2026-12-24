module Awsm::Component
  # Values of the constants in value definitions.
  #
  # :nodoc:
  module Constants
    extend self

    def value(literal : AST::Literal, type : Types::ValueType) : Value
      case literal
      in Bool, Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64, Float32, Float64, Char, String
        literal
      in AST::LiteralList  then sequence(literal.items, type)
      in AST::LiteralCase  then variant(literal, type)
      in AST::LiteralFlags then Values::Flags.from_bits(type.as(Types::FlagsType).labels, literal.bits)
      end
    end

    private def sequence(items : Array(AST::Literal), type : Types::ValueType) : Value
      case type
      when Types::RecordType then Values::Record.new(type.names, items.map_with_index { |item, i| value(item, type.fields[i].type) })
      when Types::TupleType  then Values::Tuple.new(items.map_with_index { |item, i| value(item, type.types[i]) })
      when Types::MapType
        Values::Map.new(items.map { |item|
          key, entry = item.as(AST::LiteralList).items
          {value(key, type.key), value(entry, type.value)}
        })
      else
        element = type.as(Types::ListType).element
        return Bytes.new(items.size) { |i| items[i].as(UInt8) } if element == Types::U8
        Values::List.new(items.map { |item| value(item, element) })
      end
    end

    private def variant(literal : AST::LiteralCase, type : Types::ValueType) : Value
      index = literal.index
      case type
      when Types::EnumType    then Values::Enum.new(type.labels[index])
      when Types::OptionType  then Values::Option.new(payload(literal, type.type))
      when Types::ResultType  then Values::Result.new(index == 0, payload(literal, index == 0 ? type.ok : type.error))
      when Types::VariantType then Values::Variant.new(type.cases[index].name, payload(literal, type.cases[index].type))
      else
        item = type.as(Types::UnionType).cases[index]
        Values::Variant.new(item.name, payload(literal, item.type))
      end
    end

    private def payload(literal : AST::LiteralCase, type : Types::ValueType?) : Value?
      item = literal.payload
      item.nil? || type.nil? ? nil : value(item, type)
    end
  end
end
