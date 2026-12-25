module Awsm::Component
  # :nodoc:
  # Elements moving through a stream or future: raw bytes for integer elements,
  # values otherwise, nil when the element type is empty.
  alias Payload = Bytes | Array(Value) | Nil

  # :nodoc:
  # One side's memory for an active stream or future copy.
  abstract class CopyBuffer
    MAX_LENGTH = (1 << 28) - 1

    # Number of elements copied so far.
    getter progress = 0_u32
    getter length : UInt32

    def initialize(@length : UInt32)
    end

    def remain : UInt32
      @length - @progress
    end

    # Takes the next `count` elements out of the buffer, to be given to a guest or
    # the host.
    def read(count : UInt32, for_guest : Bool) : Payload
      take(count, for_guest).tap { @progress += count }
    end

    # Puts `count` elements into the buffer.
    def write(payload : Payload, count : UInt32) : Nil
      put(payload, count)
      @progress += count
    end

    private abstract def take(count : UInt32, for_guest : Bool) : Payload
    private abstract def put(payload : Payload, count : UInt32) : Nil

    # Size in bytes of an integer element type, which can be copied verbatim.
    def self.integer_size(type : Types::ValueType?) : Int32?
      case type.as?(Types::PrimitiveType).try(&.kind)
      when .nil?        then nil
      when .u8?, .s8?   then 1
      when .u16?, .s16? then 2
      when .u32?, .s32? then 4
      when .u64?, .s64? then 8
      end
    end
  end

  # :nodoc:
  # A buffer in guest memory.
  class GuestBuffer < CopyBuffer
    def initialize(@context : Abi::Context, @layout : Abi::Layout?, @pointer : UInt64, length : UInt32)
      raise ::Awsm::Error::Trap.new("stream or future read/write count is too large") if length > MAX_LENGTH
      super(length)
      return unless layout = @layout
      raise ::Awsm::Error::Trap.new("buffer pointer not aligned") unless @pointer.divisible_by?(layout.align)
      size = @context.memory.size
      bytes = length.to_u64 * layout.size
      raise ::Awsm::Error::Trap.new("buffer pointer out of bounds of memory") if @pointer > size || bytes > size - @pointer
    end

    private def take(count : UInt32, for_guest : Bool) : Payload
      layout = @layout || return nil
      bytes = count.to_u64 * layout.size
      if CopyBuffer.integer_size(layout.type)
        @context.instance.store.pay_for_bytes(bytes)
        payload = @context.memory.slice(@pointer, bytes).dup
      else
        @context.for_guest = for_guest
        @context.reset_spending
        @context.spend(count.to_u64 * sizeof(Value))
        payload = Array(Value).new(count) { |i| Abi::Loader.load(@context, layout, @pointer + i.to_u64 * layout.size) }
      end
      @pointer += bytes
      payload
    end

    private def put(payload : Payload, count : UInt32) : Nil
      layout = @layout || return
      case payload
      when Bytes
        @context.memory.slice(@pointer, payload.size.to_u64).copy_from(payload)
      when Array
        payload.each_with_index { |value, i| Abi::Storer.store(@context, layout, value, @pointer + i.to_u64 * layout.size) }
      end
      @pointer += count.to_u64 * layout.size
    end
  end

  # :nodoc:
  # Elements a host is sending.
  class HostSource < CopyBuffer
    def initialize(@payload : Payload, length : UInt32, @element_size : Int32)
      super(length)
    end

    private def take(count : UInt32, for_guest : Bool) : Payload
      case payload = @payload
      in Bytes then payload[progress.to_i * @element_size, count.to_i * @element_size]
      in Array then payload[progress.to_i, count.to_i]
      in Nil   then nil
      end
    end

    private def put(payload : Payload, count : UInt32) : Nil
      raise ValueError.new("cannot write to a source")
    end
  end

  # :nodoc:
  # Collects the elements a host is receiving.
  class HostSink < CopyBuffer
    getter payloads = [] of Payload

    private def take(count : UInt32, for_guest : Bool) : Payload
      raise ValueError.new("cannot read from a sink")
    end

    private def put(payload : Payload, count : UInt32) : Nil
      # Bytes handed over by another host still belong to it.
      @payloads << (payload.is_a?(Bytes) ? payload.dup : payload)
    end
  end
end
