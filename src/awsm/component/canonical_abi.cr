require "json"
require "awsm-component-ast"
require "awsm-component-ast"

# Runtime execution primitives for the WebAssembly Component Model.
#
# ```
# size = Awsm::Component::CanonicalABI.size(Awsm::Component::ComponentAST::ValType::U32)
# ```
module Awsm::Component
  # Canonical ABI (Application Binary Interface) implementation for Component Model.
  #
  # The Canonical ABI defines how component values are represented in linear memory
  # and how they are converted between component and core representations. This is
  # essential for:
  # - Passing rich types (strings, lists, records) across component boundaries
  # - Converting between flat core values (i32, i64, f32, f64) and component values
  # - Managing memory allocation for dynamic data structures
  #
  # ## Key Concepts
  #
  # ### Lifting
  #
  # **Lifting** converts flat core values from linear memory to rich component values.
  # For example, a string in memory (pointer + length) is lifted to a Crystal `String`.
  #
  # ### Lowering
  #
  # **Lowering** converts rich component values to flat core values in linear memory.
  # For example, a Crystal `String` is lowered to a pointer and length pair in memory.
  #
  # ### String Encodings
  #
  # The Canonical ABI supports multiple string encodings:
  # - **UTF-8**: Standard UTF-8 encoding (most common)
  # - **UTF-16**: 16-bit Unicode encoding
  # - **Compact UTF-16**: Optimized UTF-16 for mostly-ASCII text
  #
  # ### Memory Layout
  #
  # Component types have specific size and alignment requirements:
  # - Primitives: 1-8 bytes (bool=1, u32=4, f64=8, etc.)
  # - Strings/Lists: 8 bytes (pointer + length)
  # - Records: Sum of field sizes with padding for alignment
  # - Variants: Discriminant + largest case payload
  #
  # ## Usage
  #
  # ```
  # # Calculate type size
  # size = CanonicalABI.size(Binary::PrimitiveType::String) # => 8 (ptr + len)
  #
  # # Lift a string from memory
  # options = CanonicalABI::Options.new(encoding: CanonicalABI::Encoding::UTF8)
  # lifter = CanonicalABI::Lifter.new(memory, options)
  # str = lifter.lift_string(ptr: 0x1000_u32, len: 13_u32)
  #
  # # Lower a string to memory
  # lowerer = CanonicalABI::Lowerer.new(memory, options)
  # ptr, len = lowerer.lower_string("Hello, world!")
  # ```
  #
  # See the [Canonical ABI specification](https://github.com/WebAssembly/component-model/blob/main/design/mvp/CanonicalABI.md)
  # for detailed semantics.
  class CanonicalABI
    # String encoding options defined by the Component Model Canonical ABI.
    #
    # ```
    # opts = Awsm::Component::CanonicalABI::Options.new(
    #   encoding: Awsm::Component::CanonicalABI::Encoding::UTF8
    # )
    # ```
    enum Encoding
      # Standard UTF-8 encoding.
      UTF8
      # Little-endian UTF-16 encoding (2 bytes per code unit).
      UTF16
      # Latin-1 + UTF-16 compact encoding selected by pointer alignment.
      CompactUTF16
    end

    # Configuration options for Canonical ABI lifting and lowering operations.
    #
    # ```
    # options = Awsm::Component::CanonicalABI::Options.new(
    #   encoding: Awsm::Component::CanonicalABI::Encoding::UTF8,
    #   memory: 0_u32,
    #   realloc: 1_u32
    # )
    # ```
    struct Options
      # String encoding used when lifting or lowering strings.
      property encoding : Encoding
      # Optional core linear memory index.
      property memory : UInt32?
      # Optional core `cabi_realloc` function index for dynamic allocations.
      property realloc : UInt32?
      # Optional core `cabi_post_*` cleanup function index.
      property post_return : UInt32?

      # Creates a new `Options` instance with the given `encoding` and optional
      # `memory`, `realloc`, and `post_return` core indices.
      def initialize(
        @encoding = Encoding::UTF8,
        @memory = nil,
        @realloc = nil,
        @post_return = nil,
      )
      end
    end

    # Calculates the size in bytes of a Component Model `type` in linear memory.
    #
    # Raises if `type` is not supported for size calculation.
    #
    # ```
    # Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::U32)    # => 4
    # Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::String) # => 8
    # ```
    def self.size(type : Binary::ComponentType) : Int32
      case type
      when Binary::PrimitiveType::Bool
        1
      when Binary::PrimitiveType::S8, Binary::PrimitiveType::U8
        1
      when Binary::PrimitiveType::S16, Binary::PrimitiveType::U16
        2
      when Binary::PrimitiveType::S32, Binary::PrimitiveType::U32
        4
      when Binary::PrimitiveType::S64, Binary::PrimitiveType::U64
        8
      when Binary::PrimitiveType::F32
        4
      when Binary::PrimitiveType::F64
        8
      when Binary::PrimitiveType::Char
        4 # UTF-32 code point
      when Binary::PrimitiveType::String
        8 # pointer + length
      when Binary::ListType
        8 # pointer + length
      when Binary::RecordType
        size_record(type)
      when Binary::VariantType
        size_variant(type)
      when Binary::TupleType
        size_tuple(type)
      when Binary::FlagsType
        size_flags(type)
      when Binary::EnumType
        size_enum(type)
      when Binary::OptionType
        size_option(type)
      when Binary::ResultType
        size_result(type)
      when Binary::OwnType, Binary::BorrowType
        4 # Resource handle (i32)
      else
        raise "Unsupported type for size calculation"
      end
    end

    # Calculates the byte alignment requirement of a Component Model `type` in linear memory.
    #
    # Returns the alignment in bytes (always a power of two, defaulting to `1`).
    #
    # ```
    # Awsm::Component::CanonicalABI.alignment(Awsm::Component::Binary::PrimitiveType::F64) # => 8
    # ```
    def self.alignment(type : Binary::ComponentType) : Int32
      case type
      when Binary::PrimitiveType::Bool
        1
      when Binary::PrimitiveType::S8, Binary::PrimitiveType::U8
        1
      when Binary::PrimitiveType::S16, Binary::PrimitiveType::U16
        2
      when Binary::PrimitiveType::S32, Binary::PrimitiveType::U32
        4
      when Binary::PrimitiveType::S64, Binary::PrimitiveType::U64
        8
      when Binary::PrimitiveType::F32
        4
      when Binary::PrimitiveType::F64
        8
      when Binary::PrimitiveType::Char
        4
      when Binary::PrimitiveType::String
        4 # Pointer alignment
      when Binary::ListType
        4 # Pointer alignment
      when Binary::RecordType
        alignment_record(type)
      when Binary::VariantType
        alignment_variant(type)
      when Binary::TupleType
        alignment_tuple(type)
      when Binary::FlagsType
        alignment_flags(type)
      when Binary::EnumType
        4 # Discriminant is u32
      when Binary::OptionType
        alignment_option(type)
      when Binary::ResultType
        alignment_result(type)
      when Binary::OwnType, Binary::BorrowType
        4 # Resource handle alignment
      else
        1
      end
    end

    # Calculate size of a record type
    private def self.size_record(record : Binary::RecordType) : Int32
      return 0 if record.fields.empty?

      offset = 0
      record.fields.each do |field|
        field_align = alignment(field.type)
        offset = align_to(offset, field_align)
        offset += size(field.type)
      end

      # Align to record alignment
      align_to(offset, alignment_record(record))
    end

    # Calculate alignment of a record type
    private def self.alignment_record(record : Binary::RecordType) : Int32
      return 1 if record.fields.empty?

      record.fields.map { |f| alignment(f.type) }.max
    end

    # Calculate size of a variant type
    private def self.size_variant(variant : Binary::VariantType) : Int32
      return 4 if variant.cases.empty? # Just discriminant

      # Discriminant + largest case payload
      discriminant_size = size_discriminant(variant.cases.size)
      max_case_size = variant.cases.map { |c| c.type ? size(c.type.not_nil!) : 0 }.max

      discriminant_size + align_to(max_case_size, alignment_variant(variant))
    end

    # Calculate alignment of a variant type
    private def self.alignment_variant(variant : Binary::VariantType) : Int32
      discriminant_align = alignment_discriminant(variant.cases.size)
      case_aligns = variant.cases.compact_map { |c| c.type ? alignment(c.type.not_nil!) : nil }

      ([discriminant_align] + case_aligns).max
    end

    # Calculate size of a tuple type
    private def self.size_tuple(tuple : Binary::TupleType) : Int32
      return 0 if tuple.types.empty?

      offset = 0
      tuple.types.each do |type|
        type_align = alignment(type)
        offset = align_to(offset, type_align)
        offset += size(type)
      end

      align_to(offset, alignment_tuple(tuple))
    end

    # Calculate alignment of a tuple type
    private def self.alignment_tuple(tuple : Binary::TupleType) : Int32
      return 1 if tuple.types.empty?

      tuple.types.map { |t| alignment(t) }.max
    end

    # Calculate size of a flags type
    private def self.size_flags(flags : Binary::FlagsType) : Int32
      num_flags = flags.labels.size
      return 0 if num_flags == 0

      # Flags are packed into the smallest integer type that fits
      if num_flags <= 8
        1
      elsif num_flags <= 16
        2
      elsif num_flags <= 32
        4
      else
        # Multiple u32s
        ((num_flags + 31) // 32) * 4
      end
    end

    # Calculate alignment of a flags type
    private def self.alignment_flags(flags : Binary::FlagsType) : Int32
      num_flags = flags.labels.size
      return 1 if num_flags == 0

      if num_flags <= 8
        1
      elsif num_flags <= 16
        2
      else
        4
      end
    end

    # Calculate size of an enum type
    private def self.size_enum(enum_type : Binary::EnumType) : Int32
      size_discriminant(enum_type.cases.size)
    end

    # Calculate size of an option type
    private def self.size_option(option : Binary::OptionType) : Int32
      # 1 byte discriminant + payload
      1 + size(option.some_type)
    end

    # Calculate alignment of an option type
    private def self.alignment_option(option : Binary::OptionType) : Int32
      [1, alignment(option.some_type)].max
    end

    # Calculate size of a result type
    private def self.size_result(result : Binary::ResultType) : Int32
      # Discriminant + max(ok_size, err_size)
      ok_size = result.ok_type ? size(result.ok_type.not_nil!) : 0
      err_size = result.err_type ? size(result.err_type.not_nil!) : 0

      size_discriminant(2) + [ok_size, err_size].max
    end

    # Calculate alignment of a result type
    private def self.alignment_result(result : Binary::ResultType) : Int32
      ok_align = result.ok_type ? alignment(result.ok_type.not_nil!) : 1
      err_align = result.err_type ? alignment(result.err_type.not_nil!) : 1

      [alignment_discriminant(2), ok_align, err_align].max
    end

    # Calculate size of a discriminant for N cases
    private def self.size_discriminant(num_cases : Int32) : Int32
      if num_cases <= 256
        1
      elsif num_cases <= 65536
        2
      else
        4
      end
    end

    # Calculate alignment of a discriminant for N cases
    private def self.alignment_discriminant(num_cases : Int32) : Int32
      size_discriminant(num_cases)
    end

    # Align offset to alignment boundary
    private def self.align_to(offset : Int32, alignment : Int32) : Int32
      (offset + alignment - 1) & ~(alignment - 1)
    end

    # Lifter converts flat core values from linear memory to component values.
    #
    # The lifter reads from linear memory and constructs rich Crystal values
    # (strings, arrays, etc.) according to the Canonical ABI specification.
    #
    # ## Example
    #
    # ```
    # memory = Bytes.new(1024)
    # options = CanonicalABI::Options.new(encoding: CanonicalABI::Encoding::UTF8)
    # lifter = CanonicalABI::Lifter.new(memory, options)
    #
    # # Lift a string (ptr=100, len=5)
    # str = lifter.lift_string(100_u32, 5_u32)
    # ```
    class Lifter
      # Creates a new `Lifter` reading from linear `memory` according to `options`.
      def initialize(@memory : Bytes, @options : Options)
      end

      # Lifts a string of `len` bytes starting at `ptr` in linear memory using
      # the configured `@options.encoding`.
      #
      # Returns the decoded Crystal `String`. Raises on invalid UTF-16 sequences
      # or an unknown encoding.
      #
      # ```
      # str = lifter.lift_string(0_u32, 5_u32)
      # ```
      def lift_string(ptr : UInt32, len : UInt32) : String
        bytes = @memory[ptr, len]
        case @options.encoding
        when Encoding::UTF8
          String.new(bytes)
        when Encoding::UTF16
          decode_utf16(bytes)
        when Encoding::CompactUTF16
          # Compact UTF-16 (latin1+utf16): if ptr is 2-byte aligned, it's UTF-16;
          # otherwise it's Latin-1 (1 byte per code point)
          if ptr % 2 == 0
            decode_utf16(bytes)
          else
            decode_latin1(bytes)
          end
        else
          raise "Unknown encoding: #{@options.encoding}"
        end
      end

      # Decode UTF-16LE bytes to a String
      private def decode_utf16(bytes : Bytes) : String
        return "" if bytes.empty?

        # UTF-16 uses 2 bytes per code unit (minimum)
        raise "Invalid UTF-16: odd byte count" if bytes.size.odd?

        String.build do |io|
          i = 0
          while i < bytes.size
            # Read little-endian 16-bit code unit
            code_unit = bytes[i].to_u16 | (bytes[i + 1].to_u16 << 8)
            i += 2

            if code_unit >= 0xD800 && code_unit <= 0xDBFF
              # High surrogate - must be followed by low surrogate
              raise "Invalid UTF-16: truncated surrogate pair" if i + 2 > bytes.size

              low_unit = bytes[i].to_u16 | (bytes[i + 1].to_u16 << 8)
              i += 2

              raise "Invalid UTF-16: invalid surrogate pair" unless low_unit >= 0xDC00 && low_unit <= 0xDFFF

              # Decode surrogate pair to code point
              # codepoint = 0x10000 + ((high - 0xD800) * 0x400) + (low - 0xDC00)
              codepoint = 0x10000_u32 + ((code_unit.to_u32 - 0xD800) << 10) + (low_unit.to_u32 - 0xDC00)
              io << codepoint.chr
            elsif code_unit >= 0xDC00 && code_unit <= 0xDFFF
              # Lone low surrogate is invalid
              raise "Invalid UTF-16: unexpected low surrogate"
            else
              # BMP character
              io << code_unit.chr
            end
          end
        end
      end

      # Decode Latin-1 bytes to a String
      private def decode_latin1(bytes : Bytes) : String
        # Latin-1 is a subset of Unicode (U+0000 to U+00FF)
        # Each byte maps directly to a code point
        String.build do |io|
          bytes.each do |byte|
            io << byte.chr
          end
        end
      end

      # Lifts a list of `len` elements of `element_type` starting at `ptr` in linear memory.
      #
      # Returns an `Array(JSON::Any)` containing each lifted element.
      #
      # ```
      # items = lifter.lift_list(Awsm::Component::Binary::PrimitiveType::U32, 0_u32, 3_u32)
      # ```
      def lift_list(element_type : Binary::ComponentType, ptr : UInt32, len : UInt32) : Array(JSON::Any)
        result = [] of JSON::Any
        element_size = CanonicalABI.size(element_type)
        element_align = CanonicalABI.alignment(element_type)

        offset = ptr
        len.times do
          offset = CanonicalABI.align_to(offset.to_i32, element_align).to_u32
          element = lift_value(element_type, offset)
          result << element
          offset += element_size
        end

        result
      end

      # Lifts a single value of `type` from linear memory at byte `offset`.
      #
      # Returns the lifted value wrapped in `JSON::Any`. Raises if `type` is unsupported.
      #
      # ```
      # val = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::S32, 0_u32)
      # ```
      def lift_value(type : Binary::ComponentType, offset : UInt32) : JSON::Any
        case type
        when Binary::PrimitiveType::Bool
          JSON::Any.new(@memory[offset] != 0)
        when Binary::PrimitiveType::U8
          JSON::Any.new(@memory[offset].to_i64)
        when Binary::PrimitiveType::S8
          JSON::Any.new(@memory[offset].unsafe_as(Int8).to_i64)
        when Binary::PrimitiveType::U16
          val = @memory[offset].to_u16 | (@memory[offset + 1].to_u16 << 8)
          JSON::Any.new(val.to_i64)
        when Binary::PrimitiveType::S16
          val = @memory[offset].to_u16 | (@memory[offset + 1].to_u16 << 8)
          JSON::Any.new(val.unsafe_as(Int16).to_i64)
        when Binary::PrimitiveType::U32
          val = read_u32(offset)
          JSON::Any.new(val.to_i64)
        when Binary::PrimitiveType::S32
          val = read_u32(offset)
          JSON::Any.new(val.unsafe_as(Int32).to_i64)
        when Binary::PrimitiveType::U64
          val = read_u64(offset)
          JSON::Any.new(val.unsafe_as(Int64))
        when Binary::PrimitiveType::S64
          val = read_u64(offset)
          JSON::Any.new(val.unsafe_as(Int64))
        when Binary::PrimitiveType::F32
          val = read_f32(offset)
          JSON::Any.new(val.to_f64)
        when Binary::PrimitiveType::F64
          val = read_f64(offset)
          JSON::Any.new(val)
        when Binary::PrimitiveType::Char
          codepoint = read_u32(offset)
          JSON::Any.new(codepoint.chr.to_s)
        when Binary::PrimitiveType::String
          ptr = read_u32(offset)
          len = read_u32(offset + 4)
          JSON::Any.new(lift_string(ptr, len))
        when Binary::ListType
          ptr = read_u32(offset)
          len = read_u32(offset + 4)
          JSON::Any.new(lift_list(type.element_type, ptr, len))
        when Binary::OwnType, Binary::BorrowType
          handle = read_u32(offset)
          JSON::Any.new(handle.to_i64)
        else
          raise "Unsupported type for lifting: #{type.class}"
        end
      end

      private def read_u32(offset : UInt32) : UInt32
        @memory[offset].to_u32 |
          (@memory[offset + 1].to_u32 << 8) |
          (@memory[offset + 2].to_u32 << 16) |
          (@memory[offset + 3].to_u32 << 24)
      end

      private def read_u64(offset : UInt32) : UInt64
        read_u32(offset).to_u64 | (read_u32(offset + 4).to_u64 << 32)
      end

      private def read_f32(offset : UInt32) : Float32
        bits = read_u32(offset)
        pointerof(bits).as(Float32*).value
      end

      private def read_f64(offset : UInt32) : Float64
        bits = read_u64(offset)
        pointerof(bits).as(Float64*).value
      end
    end

    # Lowerer converts component values to flat core values in linear memory.
    #
    # The lowerer writes rich Crystal values to linear memory in the format
    # expected by core WebAssembly functions, handling memory allocation
    # for dynamic data structures.
    #
    # ## Example
    #
    # ```
    # memory = Bytes.new(1024)
    # options = CanonicalABI::Options.new(
    #   encoding: CanonicalABI::Encoding::UTF8,
    #   realloc: 0_u32 # Function index for realloc
    # )
    # lowerer = CanonicalABI::Lowerer.new(memory, options)
    #
    # # Lower a string (returns ptr and length)
    # ptr, len = lowerer.lower_string("Hello")
    # ```
    class Lowerer
      # Creates a new `Lowerer` writing into linear `memory` according to `options`.
      def initialize(@memory : Bytes, @options : Options)
      end

      # Lowers a Crystal `String` `value` into linear memory using `@options.encoding`.
      #
      # Allocates space via `@options.realloc` and returns a `{ptr, len}` tuple of
      # byte offset and byte length. Raises if no realloc function is available or
      # the encoding is unknown.
      #
      # ```
      # ptr, len = lowerer.lower_string("Hello")
      # ```
      def lower_string(value : String) : {UInt32, UInt32}
        case @options.encoding
        when Encoding::UTF8
          bytes = value.to_slice
          ptr = allocate(bytes.size.to_u32, 1_u32)
          bytes.each_with_index do |byte, i|
            @memory[ptr + i] = byte
          end
          {ptr, bytes.size.to_u32}
        when Encoding::UTF16
          bytes = encode_utf16(value)
          ptr = allocate(bytes.size.to_u32, 2_u32) # UTF-16 requires 2-byte alignment
          bytes.each_with_index do |byte, i|
            @memory[ptr + i] = byte
          end
          {ptr, bytes.size.to_u32}
        when Encoding::CompactUTF16
          # Compact UTF-16 (latin1+utf16): use Latin-1 if all chars fit in 0x00-0xFF,
          # otherwise use UTF-16. Alignment signals which encoding is used.
          if can_encode_latin1?(value)
            bytes = encode_latin1(value)
            # Use odd alignment to signal Latin-1
            ptr = allocate(bytes.size.to_u32, 1_u32)
            # Ensure odd address for Latin-1
            ptr = ptr | 1_u32 if ptr % 2 == 0 && bytes.size > 0
            bytes.each_with_index do |byte, i|
              @memory[ptr + i] = byte
            end
            {ptr, bytes.size.to_u32}
          else
            bytes = encode_utf16(value)
            ptr = allocate(bytes.size.to_u32, 2_u32) # Even alignment for UTF-16
            bytes.each_with_index do |byte, i|
              @memory[ptr + i] = byte
            end
            {ptr, bytes.size.to_u32}
          end
        else
          raise "Unknown encoding: #{@options.encoding}"
        end
      end

      # Check if string can be encoded as Latin-1 (all code points <= 0xFF)
      private def can_encode_latin1?(value : String) : Bool
        value.each_char do |char|
          return false if char.ord > 0xFF
        end
        true
      end

      # Encode string as Latin-1 (1 byte per code point)
      private def encode_latin1(value : String) : Bytes
        bytes = Bytes.new(value.size)
        value.each_char_with_index do |char, i|
          bytes[i] = char.ord.to_u8
        end
        bytes
      end

      # Encode string as UTF-16LE
      private def encode_utf16(value : String) : Bytes
        # Calculate required size: count code units
        code_units = 0
        value.each_char do |char|
          if char.ord > 0xFFFF
            code_units += 2 # Surrogate pair
          else
            code_units += 1
          end
        end

        bytes = Bytes.new(code_units * 2)
        i = 0

        value.each_char do |char|
          codepoint = char.ord.to_u32

          if codepoint > 0xFFFF
            # Encode as surrogate pair
            # high = 0xD800 + ((codepoint - 0x10000) >> 10)
            # low = 0xDC00 + ((codepoint - 0x10000) & 0x3FF)
            adjusted = codepoint - 0x10000
            high = (0xD800 + (adjusted >> 10)).to_u16
            low = (0xDC00 + (adjusted & 0x3FF)).to_u16

            # Write high surrogate (little-endian)
            bytes[i] = (high & 0xFF).to_u8
            bytes[i + 1] = ((high >> 8) & 0xFF).to_u8
            i += 2

            # Write low surrogate (little-endian)
            bytes[i] = (low & 0xFF).to_u8
            bytes[i + 1] = ((low >> 8) & 0xFF).to_u8
            i += 2
          else
            # BMP character
            unit = codepoint.to_u16
            bytes[i] = (unit & 0xFF).to_u8
            bytes[i + 1] = ((unit >> 8) & 0xFF).to_u8
            i += 2
          end
        end

        bytes
      end

      # Lowers an array of `values` of `element_type` into linear memory.
      #
      # Allocates contiguous aligned storage and returns a `{ptr, len}` tuple of
      # base byte offset and element count.
      #
      # ```
      # ptr, len = lowerer.lower_list(Awsm::Component::Binary::PrimitiveType::U32, [JSON::Any.new(1_i64)])
      # ```
      def lower_list(element_type : Binary::ComponentType, values : Array(JSON::Any)) : {UInt32, UInt32}
        element_size = CanonicalABI.size(element_type)
        element_align = CanonicalABI.alignment(element_type)
        total_size = values.size * element_size

        # Allocate memory for list
        ptr = allocate(total_size.to_u32, element_align.to_u32)

        offset = ptr
        values.each do |value|
          offset = CanonicalABI.align_to(offset.to_i32, element_align).to_u32
          lower_value(element_type, value, offset)
          offset += element_size
        end

        {ptr, values.size.to_u32}
      end

      # Lowers a single `value` of `type` into linear memory at byte `offset`.
      #
      # Raises if `type` is not supported for lowering.
      #
      # ```
      # lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::U32, JSON::Any.new(42_i64), 0_u32)
      # ```
      def lower_value(type : Binary::ComponentType, value : JSON::Any, offset : UInt32) : Nil
        case type
        when Binary::PrimitiveType::Bool
          @memory[offset] = value.as_bool ? 1_u8 : 0_u8
        when Binary::PrimitiveType::U8
          @memory[offset] = value.as_i64.to_u8
        when Binary::PrimitiveType::S8
          @memory[offset] = value.as_i64.to_i8.unsafe_as(UInt8)
        when Binary::PrimitiveType::U16
          val = value.as_i64.to_u16
          @memory[offset] = (val & 0xFF).to_u8
          @memory[offset + 1] = ((val >> 8) & 0xFF).to_u8
        when Binary::PrimitiveType::S16
          val = value.as_i64.to_i16
          write_u16(offset, val.unsafe_as(UInt16))
        when Binary::PrimitiveType::U32
          write_u32(offset, value.as_i64.to_u32)
        when Binary::PrimitiveType::S32
          write_u32(offset, value.as_i64.to_i32.unsafe_as(UInt32))
        when Binary::PrimitiveType::U64
          write_u64(offset, value.as_i64.to_u64)
        when Binary::PrimitiveType::S64
          write_u64(offset, value.as_i64.to_i64.unsafe_as(UInt64))
        when Binary::PrimitiveType::F32
          write_f32(offset, value.as_f.to_f32)
        when Binary::PrimitiveType::F64
          write_f64(offset, value.as_f)
        when Binary::PrimitiveType::Char
          codepoint = value.as_s.char_at(0).ord
          write_u32(offset, codepoint.to_u32)
        when Binary::PrimitiveType::String
          ptr, len = lower_string(value.as_s)
          write_u32(offset, ptr)
          write_u32(offset + 4, len)
        when Binary::ListType
          ptr, len = lower_list(type.element_type, value.as_a)
          write_u32(offset, ptr)
          write_u32(offset + 4, len)
        when Binary::OwnType, Binary::BorrowType
          write_u32(offset, value.as_i64.to_u32)
        else
          raise "Unsupported type for lowering: #{type.class}"
        end
      end

      private def write_u16(offset : UInt32, value : UInt16) : Nil
        @memory[offset] = (value & 0xFF).to_u8
        @memory[offset + 1] = ((value >> 8) & 0xFF).to_u8
      end

      private def write_u32(offset : UInt32, value : UInt32) : Nil
        @memory[offset] = (value & 0xFF).to_u8
        @memory[offset + 1] = ((value >> 8) & 0xFF).to_u8
        @memory[offset + 2] = ((value >> 16) & 0xFF).to_u8
        @memory[offset + 3] = ((value >> 24) & 0xFF).to_u8
      end

      private def write_u64(offset : UInt32, value : UInt64) : Nil
        write_u32(offset, (value & 0xFFFFFFFF).to_u32)
        write_u32(offset + 4, ((value >> 32) & 0xFFFFFFFF).to_u32)
      end

      private def write_f32(offset : UInt32, value : Float32) : Nil
        bits = pointerof(value).as(UInt32*).value
        write_u32(offset, bits)
      end

      private def write_f64(offset : UInt32, value : Float64) : Nil
        bits = pointerof(value).as(UInt64*).value
        write_u64(offset, bits)
      end

      private def allocate(size : UInt32, align : UInt32) : UInt32
        realloc_func = @options.realloc
        raise "No realloc function available for allocation" unless realloc_func

        # Call realloc(original_ptr=0, original_size=0, alignment, new_size)
        # This would need to invoke the actual WASM realloc function
        # For now, raise an error as we need runtime integration
        raise "Realloc function invocation not yet implemented"
      end
    end
  end
end
