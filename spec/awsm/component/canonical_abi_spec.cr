require "../../spec_helper"

describe "Awsm::Component::CanonicalABI" do
  describe ".size" do
    it "calculates size of primitive types" do
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::Bool).should eq(1)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::U8).should eq(1)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::S8).should eq(1)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::U16).should eq(2)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::S16).should eq(2)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::U32).should eq(4)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::S32).should eq(4)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::U64).should eq(8)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::S64).should eq(8)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::F32).should eq(4)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::F64).should eq(8)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::Char).should eq(4)
      Awsm::Component::CanonicalABI.size(Awsm::Component::Binary::PrimitiveType::String).should eq(8)
    end

    it "calculates size of list type" do
      list = Awsm::Component::Binary::ListType.new(Awsm::Component::Binary::PrimitiveType::U32)
      Awsm::Component::CanonicalABI.size(list).should eq(8) # pointer + length
    end

    it "calculates size of simple record" do
      fields = [
        Awsm::Component::Binary::RecordField.new("x", Awsm::Component::Binary::PrimitiveType::U32),
        Awsm::Component::Binary::RecordField.new("y", Awsm::Component::Binary::PrimitiveType::U32),
      ]
      record = Awsm::Component::Binary::RecordType.new(fields)

      Awsm::Component::CanonicalABI.size(record).should eq(8) # 4 + 4
    end

    it "calculates size of record with alignment padding" do
      fields = [
        Awsm::Component::Binary::RecordField.new("a", Awsm::Component::Binary::PrimitiveType::U8),
        Awsm::Component::Binary::RecordField.new("b", Awsm::Component::Binary::PrimitiveType::U32),
      ]
      record = Awsm::Component::Binary::RecordType.new(fields)

      # u8 (1 byte) + 3 bytes padding + u32 (4 bytes) = 8 bytes
      Awsm::Component::CanonicalABI.size(record).should eq(8)
    end

    it "calculates size of tuple type" do
      types = [
        Awsm::Component::Binary::PrimitiveType::U32,
        Awsm::Component::Binary::PrimitiveType::U32,
      ] of Awsm::Component::Binary::ComponentType
      tuple = Awsm::Component::Binary::TupleType.new(types)

      Awsm::Component::CanonicalABI.size(tuple).should eq(8)
    end

    it "calculates size of flags type" do
      # 8 flags = 1 byte
      flags_8 = Awsm::Component::Binary::FlagsType.new(["a", "b", "c", "d", "e", "f", "g", "h"])
      Awsm::Component::CanonicalABI.size(flags_8).should eq(1)

      # 16 flags = 2 bytes
      flags_16 = Awsm::Component::Binary::FlagsType.new((1..16).map(&.to_s))
      Awsm::Component::CanonicalABI.size(flags_16).should eq(2)

      # 32 flags = 4 bytes
      flags_32 = Awsm::Component::Binary::FlagsType.new((1..32).map(&.to_s))
      Awsm::Component::CanonicalABI.size(flags_32).should eq(4)

      # 64 flags = 8 bytes (2 x u32)
      flags_64 = Awsm::Component::Binary::FlagsType.new((1..64).map(&.to_s))
      Awsm::Component::CanonicalABI.size(flags_64).should eq(8)
    end

    it "calculates size of enum type" do
      # Small enum (< 256 cases) = 1 byte
      enum_small = Awsm::Component::Binary::EnumType.new(["red", "green", "blue"])
      Awsm::Component::CanonicalABI.size(enum_small).should eq(1)

      # Medium enum (256-65536 cases) = 2 bytes
      enum_medium = Awsm::Component::Binary::EnumType.new((1..300).map(&.to_s))
      Awsm::Component::CanonicalABI.size(enum_medium).should eq(2)
    end

    it "calculates size of option type" do
      option = Awsm::Component::Binary::OptionType.new(Awsm::Component::Binary::PrimitiveType::U32)

      # 1 byte discriminant + 4 bytes payload = 5 bytes
      Awsm::Component::CanonicalABI.size(option).should eq(5)
    end

    it "calculates size of result type" do
      result = Awsm::Component::Binary::ResultType.new(
        Awsm::Component::Binary::PrimitiveType::U32,
        Awsm::Component::Binary::PrimitiveType::String
      )

      # Discriminant (1 byte) + max(4, 8) = 1 + 8 = 9 bytes
      Awsm::Component::CanonicalABI.size(result).should eq(9)
    end

    it "calculates size of variant type" do
      cases = [
        Awsm::Component::Binary::VariantCase.new("none", nil),
        Awsm::Component::Binary::VariantCase.new("some", Awsm::Component::Binary::PrimitiveType::U32),
      ]
      variant = Awsm::Component::Binary::VariantType.new(cases)

      # Discriminant (1 byte) + largest case (4 bytes) = 5 bytes
      Awsm::Component::CanonicalABI.size(variant).should eq(5)
    end

    it "calculates size of resource handle" do
      own = Awsm::Component::Binary::OwnType.new(0_u32)
      borrow = Awsm::Component::Binary::BorrowType.new(0_u32)

      Awsm::Component::CanonicalABI.size(own).should eq(4)
      Awsm::Component::CanonicalABI.size(borrow).should eq(4)
    end
  end

  describe ".alignment" do
    it "calculates alignment of primitive types" do
      Awsm::Component::CanonicalABI.alignment(Awsm::Component::Binary::PrimitiveType::Bool).should eq(1)
      Awsm::Component::CanonicalABI.alignment(Awsm::Component::Binary::PrimitiveType::U8).should eq(1)
      Awsm::Component::CanonicalABI.alignment(Awsm::Component::Binary::PrimitiveType::U16).should eq(2)
      Awsm::Component::CanonicalABI.alignment(Awsm::Component::Binary::PrimitiveType::U32).should eq(4)
      Awsm::Component::CanonicalABI.alignment(Awsm::Component::Binary::PrimitiveType::U64).should eq(8)
      Awsm::Component::CanonicalABI.alignment(Awsm::Component::Binary::PrimitiveType::F32).should eq(4)
      Awsm::Component::CanonicalABI.alignment(Awsm::Component::Binary::PrimitiveType::F64).should eq(8)
    end

    it "calculates alignment of record type" do
      fields = [
        Awsm::Component::Binary::RecordField.new("a", Awsm::Component::Binary::PrimitiveType::U8),
        Awsm::Component::Binary::RecordField.new("b", Awsm::Component::Binary::PrimitiveType::U64),
      ]
      record = Awsm::Component::Binary::RecordType.new(fields)

      # Alignment is the max field alignment (8 for u64)
      Awsm::Component::CanonicalABI.alignment(record).should eq(8)
    end

    it "calculates alignment of tuple type" do
      types = [
        Awsm::Component::Binary::PrimitiveType::U8,
        Awsm::Component::Binary::PrimitiveType::U32,
      ] of Awsm::Component::Binary::ComponentType
      tuple = Awsm::Component::Binary::TupleType.new(types)

      # Alignment is the max element alignment (4 for u32)
      Awsm::Component::CanonicalABI.alignment(tuple).should eq(4)
    end

    it "calculates alignment of flags type" do
      flags_8 = Awsm::Component::Binary::FlagsType.new((1..8).map(&.to_s))
      Awsm::Component::CanonicalABI.alignment(flags_8).should eq(1)

      flags_16 = Awsm::Component::Binary::FlagsType.new((1..16).map(&.to_s))
      Awsm::Component::CanonicalABI.alignment(flags_16).should eq(2)

      flags_32 = Awsm::Component::Binary::FlagsType.new((1..32).map(&.to_s))
      Awsm::Component::CanonicalABI.alignment(flags_32).should eq(4)
    end

    it "calculates alignment of enum type" do
      enum_type = Awsm::Component::Binary::EnumType.new(["a", "b", "c"])
      Awsm::Component::CanonicalABI.alignment(enum_type).should eq(4)
    end
  end

  describe "Options" do
    it "creates options with defaults" do
      options = Awsm::Component::CanonicalABI::Options.new

      options.encoding.should eq(Awsm::Component::CanonicalABI::Encoding::UTF8)
      options.memory.should be_nil
      options.realloc.should be_nil
      options.post_return.should be_nil
    end

    it "creates options with custom values" do
      options = Awsm::Component::CanonicalABI::Options.new(
        encoding: Awsm::Component::CanonicalABI::Encoding::UTF16,
        memory: 0_u32,
        realloc: 1_u32,
        post_return: 2_u32
      )

      options.encoding.should eq(Awsm::Component::CanonicalABI::Encoding::UTF16)
      options.memory.should eq(0)
      options.realloc.should eq(1)
      options.post_return.should eq(2)
    end
  end

  describe "Lifter" do
    it "lifts bool values" do
      memory = Bytes[1, 0]
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::Bool, 0_u32)
      value.as_bool.should be_true

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::Bool, 1_u32)
      value.as_bool.should be_false
    end

    it "lifts u8 values" do
      memory = Bytes[42, 255]
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::U8, 0_u32)
      value.as_i64.should eq(42)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::U8, 1_u32)
      value.as_i64.should eq(255)
    end

    it "lifts s8 values" do
      memory = Bytes[42, 0xFF]
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::S8, 0_u32)
      value.as_i64.should eq(42)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::S8, 1_u32)
      value.as_i64.should eq(-1)
    end

    it "lifts u16 values (little-endian)" do
      memory = Bytes[0x34, 0x12] # 0x1234 = 4660
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::U16, 0_u32)
      value.as_i64.should eq(4660)
    end

    it "lifts u32 values (little-endian)" do
      memory = Bytes[0x78, 0x56, 0x34, 0x12] # 0x12345678 = 305419896
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::U32, 0_u32)
      value.as_i64.should eq(305419896)
    end

    it "lifts u64 values (little-endian)" do
      memory = Bytes[0x21, 0x43, 0x65, 0x87, 0x21, 0x43, 0x65, 0x87]
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::U64, 0_u32)
      value.as_i64.should be_a(Int64)
    end

    it "lifts f32 values" do
      # IEEE 754: 3.14159 ≈ 0x40490FD0
      memory = Bytes[0xD0, 0x0F, 0x49, 0x40]
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::F32, 0_u32)
      value.as_f.should be_close(3.14159, 0.00001)
    end

    it "lifts f64 values" do
      # IEEE 754: 3.14159265359 ≈ 0x400921FB54442D18
      memory = Bytes[0x18, 0x2D, 0x44, 0x54, 0xFB, 0x21, 0x09, 0x40]
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::F64, 0_u32)
      value.as_f.should be_close(3.14159265359, 0.00000000001)
    end

    it "lifts char values (Unicode codepoint)" do
      # 'A' = U+0041 = 65
      memory = Bytes[0x41, 0x00, 0x00, 0x00]
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::Char, 0_u32)
      value.as_s.should eq("A")
    end

    it "lifts string values (UTF-8)" do
      # String "Hello" at offset 8
      # Memory layout: [ptr(4 bytes)][len(4 bytes)][string bytes...]
      string_bytes = "Hello".to_slice
      memory = Bytes.new(20)
      memory[0] = 0x08 # ptr = 8 (little-endian)
      memory[4] = 0x05 # len = 5 (little-endian)
      string_bytes.each_with_index { |b, i| memory[8 + i] = b }

      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      value = lifter.lift_value(Awsm::Component::Binary::PrimitiveType::String, 0_u32)
      value.as_s.should eq("Hello")
    end

    it "lifts resource handles" do
      memory = Bytes[0x2A, 0x00, 0x00, 0x00] # handle = 42
      options = Awsm::Component::CanonicalABI::Options.new
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      own_type = Awsm::Component::Binary::OwnType.new(0_u32)
      value = lifter.lift_value(own_type, 0_u32)
      value.as_i64.should eq(42)

      borrow_type = Awsm::Component::Binary::BorrowType.new(0_u32)
      value = lifter.lift_value(borrow_type, 0_u32)
      value.as_i64.should eq(42)
    end

    it "lifts string values (UTF-16 BMP characters)" do
      # "Hello" in UTF-16LE: H=0x0048, e=0x0065, l=0x006C, l=0x006C, o=0x006F
      memory = Bytes[
        0x48, 0x00, # H
        0x65, 0x00, # e
        0x6C, 0x00, # l
        0x6C, 0x00, # l
        0x6F, 0x00, # o
      ]
      options = Awsm::Component::CanonicalABI::Options.new(encoding: Awsm::Component::CanonicalABI::Encoding::UTF16)
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      str = lifter.lift_string(0_u32, 10_u32)
      str.should eq("Hello")
    end

    it "lifts string values (UTF-16 with surrogate pairs)" do
      # "A😀B" - 'A', emoji (U+1F600), 'B'
      # U+1F600 = 0x1F600 -> surrogate pair: high=0xD83D, low=0xDE00
      memory = Bytes[
        0x41, 0x00, # A
        0x3D, 0xD8, # high surrogate (0xD83D little-endian)
        0x00, 0xDE, # low surrogate (0xDE00 little-endian)
        0x42, 0x00, # B
      ]
      options = Awsm::Component::CanonicalABI::Options.new(encoding: Awsm::Component::CanonicalABI::Encoding::UTF16)
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      str = lifter.lift_string(0_u32, 8_u32)
      str.should eq("A😀B")
    end

    it "lifts string values (Compact UTF-16 as Latin-1 with odd pointer)" do
      # "Hello" in Latin-1: just the ASCII bytes
      memory = Bytes[
        0x00, # padding to make string start at odd address
        0x48, # H
        0x65, # e
        0x6C, # l
        0x6C, # l
        0x6F, # o
      ]
      options = Awsm::Component::CanonicalABI::Options.new(encoding: Awsm::Component::CanonicalABI::Encoding::CompactUTF16)
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      # ptr=1 (odd) signals Latin-1
      str = lifter.lift_string(1_u32, 5_u32)
      str.should eq("Hello")
    end

    it "lifts string values (Compact UTF-16 as UTF-16 with even pointer)" do
      # "Hi" in UTF-16LE at even address
      memory = Bytes[
        0x48, 0x00, # H
        0x69, 0x00, # i
      ]
      options = Awsm::Component::CanonicalABI::Options.new(encoding: Awsm::Component::CanonicalABI::Encoding::CompactUTF16)
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      # ptr=0 (even) signals UTF-16
      str = lifter.lift_string(0_u32, 4_u32)
      str.should eq("Hi")
    end

    it "lifts Latin-1 characters with codes > 127" do
      # Latin-1 extended chars: 'é' (0xE9), 'ñ' (0xF1), '©' (0xA9)
      memory = Bytes[
        0x00, # padding for odd address
        0xE9, # é
        0xF1, # ñ
        0xA9, # ©
      ]
      options = Awsm::Component::CanonicalABI::Options.new(encoding: Awsm::Component::CanonicalABI::Encoding::CompactUTF16)
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      str = lifter.lift_string(1_u32, 3_u32)
      str.should eq("éñ©")
    end

    it "raises on invalid UTF-16 with odd byte count" do
      memory = Bytes[0x48, 0x00, 0x65] # Odd number of bytes
      options = Awsm::Component::CanonicalABI::Options.new(encoding: Awsm::Component::CanonicalABI::Encoding::UTF16)
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      expect_raises(Exception, "Invalid UTF-16: odd byte count") do
        lifter.lift_string(0_u32, 3_u32)
      end
    end

    it "raises on invalid UTF-16 with lone low surrogate" do
      memory = Bytes[0x00, 0xDE, 0x00, 0x00] # Low surrogate without high
      options = Awsm::Component::CanonicalABI::Options.new(encoding: Awsm::Component::CanonicalABI::Encoding::UTF16)
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      expect_raises(Exception, "Invalid UTF-16: unexpected low surrogate") do
        lifter.lift_string(0_u32, 4_u32)
      end
    end

    it "raises on truncated surrogate pair" do
      memory = Bytes[0x3D, 0xD8] # High surrogate only
      options = Awsm::Component::CanonicalABI::Options.new(encoding: Awsm::Component::CanonicalABI::Encoding::UTF16)
      lifter = Awsm::Component::CanonicalABI::Lifter.new(memory, options)

      expect_raises(Exception, "Invalid UTF-16: truncated surrogate pair") do
        lifter.lift_string(0_u32, 2_u32)
      end
    end
  end

  describe "Lowerer" do
    it "lowers bool values" do
      memory = Bytes.new(2)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::Bool, JSON::Any.new(true), 0_u32)
      memory[0].should eq(1)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::Bool, JSON::Any.new(false), 1_u32)
      memory[1].should eq(0)
    end

    it "lowers u8 values" do
      memory = Bytes.new(2)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::U8, JSON::Any.new(42_i64), 0_u32)
      memory[0].should eq(42)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::U8, JSON::Any.new(255_i64), 1_u32)
      memory[1].should eq(255)
    end

    it "lowers s8 values" do
      memory = Bytes.new(2)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::S8, JSON::Any.new(42_i64), 0_u32)
      memory[0].should eq(42)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::S8, JSON::Any.new(-1_i64), 1_u32)
      memory[1].should eq(0xFF)
    end

    it "lowers u16 values (little-endian)" do
      memory = Bytes.new(2)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::U16, JSON::Any.new(4660_i64), 0_u32) # 0x1234
      memory[0].should eq(0x34)
      memory[1].should eq(0x12)
    end

    it "lowers u32 values (little-endian)" do
      memory = Bytes.new(4)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::U32, JSON::Any.new(305419896_i64), 0_u32) # 0x12345678
      memory[0].should eq(0x78)
      memory[1].should eq(0x56)
      memory[2].should eq(0x34)
      memory[3].should eq(0x12)
    end

    it "lowers u64 values (little-endian)" do
      memory = Bytes.new(8)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::U64, JSON::Any.new(0x123456789ABCDEF0_i64), 0_u32)
      memory[0].should eq(0xF0)
      memory[1].should eq(0xDE)
      memory[2].should eq(0xBC)
      memory[3].should eq(0x9A)
      memory[4].should eq(0x78)
      memory[5].should eq(0x56)
      memory[6].should eq(0x34)
      memory[7].should eq(0x12)
    end

    it "lowers f32 values" do
      memory = Bytes.new(4)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::F32, JSON::Any.new(3.14159), 0_u32)

      # Read back and verify
      bits = memory[0].to_u32 | (memory[1].to_u32 << 8) | (memory[2].to_u32 << 16) | (memory[3].to_u32 << 24)
      value = pointerof(bits).as(Float32*).value
      value.should be_close(3.14159, 0.00001)
    end

    it "lowers f64 values" do
      memory = Bytes.new(8)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::F64, JSON::Any.new(3.14159265359), 0_u32)

      # Read back and verify
      bits_lo = memory[0].to_u32 | (memory[1].to_u32 << 8) | (memory[2].to_u32 << 16) | (memory[3].to_u32 << 24)
      bits_hi = memory[4].to_u32 | (memory[5].to_u32 << 8) | (memory[6].to_u32 << 16) | (memory[7].to_u32 << 24)
      bits = bits_lo.to_u64 | (bits_hi.to_u64 << 32)
      value = pointerof(bits).as(Float64*).value
      value.should be_close(3.14159265359, 0.00000000001)
    end

    it "lowers char values" do
      memory = Bytes.new(4)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      lowerer.lower_value(Awsm::Component::Binary::PrimitiveType::Char, JSON::Any.new("A"), 0_u32)
      memory[0].should eq(0x41) # 'A' = 65
      memory[1].should eq(0x00)
      memory[2].should eq(0x00)
      memory[3].should eq(0x00)
    end

    it "lowers resource handles" do
      memory = Bytes.new(4)
      options = Awsm::Component::CanonicalABI::Options.new
      lowerer = Awsm::Component::CanonicalABI::Lowerer.new(memory, options)

      own_type = Awsm::Component::Binary::OwnType.new(0_u32)
      lowerer.lower_value(own_type, JSON::Any.new(42_i64), 0_u32)

      # Read back u32
      value = memory[0].to_u32 | (memory[1].to_u32 << 8) | (memory[2].to_u32 << 16) | (memory[3].to_u32 << 24)
      value.should eq(42)
    end
  end
end
