# :nodoc:
module Awsm::Component::Abi
  # :nodoc:
  # Transcodes strings between guest memory and `String`, reallocating exactly as
  # the Canonical ABI prescribes for each pair of encodings.
  module StringCodec
    alias Encoding = Values::EncodedString::Encoding

    MAX_BYTE_LENGTH = (1_u64 << 28) - 1

    def self.load(cx : Context, pointer : UInt64, tagged_units : UInt64) : Values::EncodedString
      Values::EncodedString.new(*read(cx, pointer, tagged_units))
    end

    # The string with its encoding and its length in code units.
    def self.read(cx : Context, pointer : UInt64, tagged_units : UInt64) : {String, Encoding, UInt32}
      bytes, encoding, units = content(cx, pointer, tagged_units)
      {decode(bytes, encoding), encoding, units}
    end

    # The string as UTF-8, which is only a copy if the guest uses something else.
    def self.view(cx : Context, pointer : UInt64, tagged_units : UInt64) : Bytes
      bytes, encoding, _ = content(cx, pointer, tagged_units)
      encoding.utf8? && Unicode.valid?(bytes) ? bytes : decode(bytes, encoding).to_slice
    end

    # Raises what `#read` would, without copying the string unless it has to be decoded.
    def self.check(cx : Context, pointer : UInt64, tagged_units : UInt64) : Nil
      bytes, encoding, _ = content(cx, pointer, tagged_units)
      decode(bytes, encoding) unless encoding.latin1? || (encoding.utf8? && Unicode.valid?(bytes))
    end

    private def self.content(cx, pointer : UInt64, tagged_units : UInt64) : {Bytes, Encoding, UInt32}
      units = tagged_units
      encoding, unit_size, align =
        case cx.options.string_encoding
        in .utf8?  then {Encoding::UTF8, 1, 1}
        in .utf16? then {Encoding::UTF16, 2, 2}
        in .latin1_utf16?
          if units & cx.utf16_tag != 0
            units ^= cx.utf16_tag
            {Encoding::DynamicUTF16, 2, 2}
          else
            {Encoding::Latin1, 1, 2}
          end
        end
      raise ::Awsm::Error::Trap.new("string content out-of-bounds: length exceeds the maximum") if units > MAX_BYTE_LENGTH // unit_size
      raise ::Awsm::Error::Trap.new("unaligned pointer") unless pointer.divisible_by?(align)
      length = units * unit_size
      size = cx.memory.size
      if pointer > size || length > size - pointer
        raise ::Awsm::Error::Trap.new("string content out-of-bounds: string pointer/length out of bounds of memory")
      end
      # Characters of other encodings take up to twice as much in UTF-8.
      cx.spend(encoding.utf8? ? length : length * 2)
      {cx.memory.slice(pointer, length), encoding, units.to_u32}
    end

    private def self.decode(bytes : Bytes, encoding : Encoding) : String
      case encoding
      in .utf8?   then decode_utf8(bytes)
      in .latin1? then String.build(bytes.size) { |io| bytes.each { |byte| io << byte.unsafe_chr } }
      in .utf16?, .dynamic_utf16?
        decode_utf16(bytes)
      end
    end

    private def self.decode_utf8(bytes : Bytes) : String
      string = String.new(bytes)
      return string if string.valid_encoding?
      raise ::Awsm::Error::Trap.new(truncated?(bytes) ? "incomplete utf-8 byte sequence" : "invalid utf-8 sequence")
    end

    # Whether the only problem is that the last character was cut off.
    private def self.truncated?(bytes : Bytes) : Bool
      (1..Math.min(3, bytes.size)).any? do |count|
        lead = bytes[bytes.size - count]
        needed = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC2 ? 2 : 0
        next false unless needed > count && lead <= 0xF4
        rest = bytes[bytes.size - count + 1, count - 1]
        rest.all? { |byte| byte & 0xC0 == 0x80 } && String.new(bytes[0, bytes.size - count]).valid_encoding?
      end
    end

    private def self.decode_utf16(bytes : Bytes) : String
      String.build(bytes.size // 2) do |io|
        i = 0
        while i < bytes.size
          unit = unit_at(bytes, i)
          i += 2
          if 0xD800 <= unit <= 0xDFFF
            low = i < bytes.size ? unit_at(bytes, i) : 0_u32
            raise ::Awsm::Error::Trap.new("unpaired surrogate found") unless unit < 0xDC00 && 0xDC00 <= low <= 0xDFFF
            i += 2
            unit = 0x10000_u32 + ((unit - 0xD800) << 10) + (low - 0xDC00)
          end
          io << unit.to_i32.unsafe_chr
        end
      end
    end

    private def self.unit_at(bytes, index) : UInt32
      bytes[index].to_u32 | (bytes[index + 1].to_u32 << 8)
    end

    # The same as `#store` for UTF-8 that isn't in a `String`.
    def self.store_bytes(cx : Context, bytes : Bytes) : {UInt64, UInt64}
      return store(cx, String.new(bytes)) unless cx.options.string_encoding.utf8?
      raise ValueError.new("string is not valid UTF-8") unless Unicode.valid?(bytes)
      raise ValueError.new("string is too long") if bytes.size > MAX_BYTE_LENGTH
      copy(cx, bytes, 1_u32, bytes.size.to_u32)
    end

    # Copies a string into newly allocated guest memory. Returns its pointer and
    # tagged length.
    def self.store(cx : Context, value : Value) : {UInt64, UInt64}
      source =
        case value
        when Values::EncodedString then value
        when String
          raise ValueError.new("string is not valid UTF-8") unless value.valid_encoding?
          raise ValueError.new("string is too long") if value.bytesize > MAX_BYTE_LENGTH
          return copy(cx, value.to_slice, 1_u32, value.bytesize.to_u32) if cx.options.string_encoding.utf8?
          Values::EncodedString.new(value, :utf8, value.bytesize.to_u32)
        else raise ValueError.new("expected a value of type string, got #{value.class}")
        end
      raise ValueError.new("string is too long") if source.code_units > MAX_BYTE_LENGTH
      case cx.options.string_encoding
      in .utf8?         then store_utf8(cx, source)
      in .utf16?        then store_utf16(cx, source)
      in .latin1_utf16? then store_latin1_or_utf16(cx, source)
      end
    end

    private def self.copy(cx, bytes : Bytes, align : UInt32, units : UInt32) : {UInt64, UInt64}
      pointer = cx.allocate(align, bytes.size.to_u64)
      cx.memory.slice(pointer, bytes.size.to_u64).copy_from(bytes)
      {pointer, units.to_u64}
    end

    private def self.store_utf8(cx, source) : {UInt64, UInt64}
      bytes = source.string.to_slice
      return copy(cx, bytes, 1_u32, source.code_units) if source.encoding.utf8?
      # Optimistically allocate for ASCII, then for the worst case.
      units = source.code_units.to_u64
      pointer = cx.allocate(1_u32, units)
      ascii = bytes.index { |byte| byte >= 0x80 } || bytes.size
      cx.memory.slice(pointer, ascii.to_u64).copy_from(bytes[0, ascii])
      return {pointer, units} if ascii == bytes.size
      worst = units * (source.encoding.latin1? ? 2 : 3)
      pointer = cx.reallocate(pointer, units, 1_u32, worst)
      cx.memory.slice(pointer + ascii, (bytes.size - ascii).to_u64).copy_from(bytes[ascii..])
      pointer = cx.reallocate(pointer, worst, 1_u32, bytes.size.to_u64) if worst > bytes.size
      {pointer, bytes.size.to_u64}
    end

    private def self.store_utf16(cx, source) : {UInt64, UInt64}
      bytes = encode_utf16(source.string)
      return copy(cx, bytes, 2_u32, source.code_units) unless source.encoding.utf8?
      worst = source.code_units.to_u64 * 2
      pointer = cx.allocate(2_u32, worst)
      cx.memory.slice(pointer, bytes.size.to_u64).copy_from(bytes)
      pointer = cx.reallocate(pointer, worst, 2_u32, bytes.size.to_u64) if bytes.size < worst
      {pointer, (bytes.size // 2).to_u64}
    end

    private def self.store_latin1_or_utf16(cx, source) : {UInt64, UInt64}
      case source.encoding
      in .latin1?        then copy(cx, encode_latin1(source.string), 2_u32, source.code_units)
      in .dynamic_utf16? then store_probably_utf16(cx, source)
      in .utf8?, .utf16? then store_probably_latin1(cx, source)
      end
    end

    private def self.store_probably_latin1(cx, source) : {UInt64, UInt64}
      units = source.code_units.to_u64
      pointer = cx.allocate(2_u32, units)
      latin1 = encode_latin1(source.string)
      cx.memory.slice(pointer, latin1.size.to_u64).copy_from(latin1)
      if latin1.size == source.string.size
        pointer = cx.reallocate(pointer, units, 2_u32, latin1.size.to_u64) if latin1.size < units
        return {pointer, latin1.size.to_u64}
      end
      worst = units * 2
      pointer = cx.reallocate(pointer, units, 2_u32, worst)
      bytes = encode_utf16(source.string)
      cx.memory.slice(pointer, bytes.size.to_u64).copy_from(bytes)
      pointer = cx.reallocate(pointer, worst, 2_u32, bytes.size.to_u64) if worst > bytes.size
      {pointer, (bytes.size // 2).to_u64 | cx.utf16_tag}
    end

    private def self.store_probably_utf16(cx, source) : {UInt64, UInt64}
      bytes = encode_utf16(source.string)
      pointer = cx.allocate(2_u32, bytes.size.to_u64)
      cx.memory.slice(pointer, bytes.size.to_u64).copy_from(bytes)
      latin1 = encode_latin1(source.string)
      return {pointer, (bytes.size // 2).to_u64 | cx.utf16_tag} if latin1.size < source.string.size
      cx.memory.slice(pointer, latin1.size.to_u64).copy_from(latin1)
      {cx.reallocate(pointer, bytes.size.to_u64, 2_u32, latin1.size.to_u64), latin1.size.to_u64}
    end

    # Encodes up to the first character that Latin-1 cannot represent.
    private def self.encode_latin1(string : String) : Bytes
      io = IO::Memory.new(string.size)
      string.each_char do |char|
        break if char.ord >= 0x100
        io.write_byte(char.ord.to_u8)
      end
      io.to_slice
    end

    private def self.encode_utf16(string : String) : Bytes
      io = IO::Memory.new(string.bytesize * 2)
      string.each_char do |char|
        code = char.ord
        if code < 0x10000
          io.write_bytes(code.to_u16, IO::ByteFormat::LittleEndian)
        else
          code -= 0x10000
          io.write_bytes((0xD800 + (code >> 10)).to_u16, IO::ByteFormat::LittleEndian)
          io.write_bytes((0xDC00 + (code & 0x3FF)).to_u16, IO::ByteFormat::LittleEndian)
        end
      end
      io.to_slice
    end
  end
end
