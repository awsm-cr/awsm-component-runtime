module Awsm::Component
  # Tells a host where a stream or future comes from. Subclass it to recognise
  # those of the host's own that a guest hands back, instead of copying what they
  # hold. See `CopyEndHandle#origin`.
  abstract class StreamOrigin
  end

  # Base of the host's handles to stream and future ends.
  #
  # All operations may be called from any fiber and block only that fiber. While
  # the host holds an open end, guests waiting for the other end are not
  # considered deadlocked, so always close ends that are no longer needed.
  abstract class CopyEndHandle
    @live = true

    # :nodoc:
    # `held` is false for ends merely passing from one guest to another.
    def initialize(@store : Store, @end : CopyEnd, @held : Bool = true)
      @store.host_operation_started if @held
    end

    # The element type, if the stream or future has one.
    def element : Types::ValueType?
      @end.element
    end

    # What the host marked the other end with, while that is open.
    def origin : StreamOrigin?
      @store.exclusive { @end.other.try(&.origin) }
    end

    # Marks this end for whoever gets the other one.
    def origin=(origin : StreamOrigin?)
      @store.exclusive { @end.origin = origin }
      origin
    end

    # Closes this end. Has no effect on an end that is already closed. An
    # operation in progress on another fiber ends as if the other end was gone.
    def close : Nil
      @store.exclusive do
        if @live
          release
          @end.cancel if @end.busy? && !@end.pending_event?
          @end.take_event if @end.busy? && @end.pending_event?
          @end.drop
        end
      end
    end

    # :nodoc:
    # Takes the end away from the host, to give it to a guest.
    def transfer : CopyEnd
      raise ValueError.new("#{@end.noun} was already closed or passed on") unless @live
      raise ValueError.new("cannot pass on a busy #{@end.noun}") unless @end.state.idle?
      release
      @end
    end

    private def release : Nil
      @live = false
      @store.host_operation_finished if @held
      @held = false
    end

    # Copies between the buffer and the guest until something was transferred or
    # the other end is gone. Returns nil in the latter case.
    private def copy(buffer : CopyBuffer) : CopyBuffer?
      open = @store.exclusive do
        raise ValueError.new("#{@end.noun} was already closed or passed on") unless @live
        raise ValueError.new("another operation on this #{@end.noun} is in progress") if @end.busy?
        next false if @end.state.done?
        @end.copy(buffer)
        true
      end
      return nil unless open
      copy_end = @end
      @store.wait_for_guest(-> { !@live || copy_end.pending_event? }, ->(callback : Callback?) { copy_end.on_notify = callback; nil })
      @store.exclusive do
        next nil unless @live
        @end.take_event
        buffer if buffer.progress > 0 || !@end.state.done?
      end
    end
  end

  # Reads from a stream written by a guest or by the host.
  class StreamReader < CopyEndHandle
    # Default number of elements requested at once.
    CHUNK = 65_536

    # Waits for up to `max` elements. Returns nil at the end of the stream.
    # Elements of a stream without element type are empty tuples.
    def read(max : Int = CHUNK) : Array(Value)?
      sink = copy(HostSink.new(max.to_u32)).as?(HostSink)
      sink.try { |buffer| Payloads.to_values(buffer.payloads, buffer.progress, element) }
    end

    # Like `#read`, for a `stream<u8>`.
    def read_bytes(max : Int = CHUNK) : Bytes?
      raise ValueError.new("cannot read bytes from a stream of #{element || "nothing"}") unless element == Types::U8
      sink = copy(HostSink.new(max.to_u32)).as?(HostSink) || return nil
      Payloads.join(sink.payloads)
    end

    # Reads a whole `stream<u8>` into the IO and returns the number of bytes.
    def copy_to(io : IO) : UInt64
      total = 0_u64
      while chunk = read_bytes
        io.write(chunk)
        total += chunk.size
      end
      total
    end
  end

  # Writes to a stream read by a guest or by the host.
  class StreamWriter < CopyEndHandle
    # Writes all elements, waiting for the reader to take them. Returns false
    # when the reader is gone; the elements it did not take are lost.
    def write(values : Array(Value)) : Bool
      payload = Payloads.from_values(values, element)
      write_all(payload, values.size.to_u32, CopyBuffer.integer_size(element) || 1)
    end

    # Like the other overload, for a `stream<u8>`.
    def write(bytes : Bytes) : Bool
      raise ValueError.new("cannot write bytes to a stream of #{element || "nothing"}") unless element == Types::U8
      write_all(bytes, bytes.size.to_u32, 1)
    end

    # Waits until the reader takes some of the bytes and returns how many, or nil
    # if it went away instead.
    def write_some(bytes : Bytes) : Int32?
      raise ValueError.new("cannot write bytes to a stream of #{element || "nothing"}") unless element == Types::U8
      copy(HostSource.new(bytes, bytes.size.to_u32, 1)).try(&.progress.to_i32)
    end

    # Waits until the reader asks for elements, so that they need not be produced
    # before. Returns false when the reader is gone.
    def wait_for_reader : Bool
      !copy(HostSource.new(nil, 0_u32, 1)).nil?
    end

    # Runs the block as soon as the reader goes away, or at once if it is gone
    # already. Lets a host that waits for elements give up. The block runs inside
    # the store, before the guest that dropped the reader proceeds, so it must not
    # wait. A later block replaces an earlier one.
    def on_reader_gone(&block : ->) : Nil
      @store.exclusive do
        @end.on_peer_gone = block
        block.call if @end.other.nil?
      end
    end

    # Copies the IO to a `stream<u8>` until it ends. Returns false when the
    # reader is gone.
    def copy_from(io : IO) : Bool
      buffer = Bytes.new(StreamReader::CHUNK)
      while (count = io.read(buffer)) > 0
        return false unless write(buffer[0, count])
      end
      true
    end

    private def write_all(payload : Payload, length : UInt32, element_size : Int32) : Bool
      offset = 0_u32
      while offset < length
        rest = case payload
               in Bytes then payload[offset * element_size..]
               in Array then payload[offset..]
               in Nil   then nil
               end
        source = copy(HostSource.new(rest, length - offset, element_size)) || return false
        offset += source.progress
      end
      true
    end
  end

  # Receives the value of a future.
  class FutureReader < CopyEndHandle
    # Waits for the value. Returns nil if the writer closed the future without
    # one, or if the future was already read. A future without element type
    # yields an empty tuple.
    def read : Value?
      sink = copy(HostSink.new(1_u32)).as?(HostSink) || return nil
      Payloads.to_values(sink.payloads, sink.progress, element).first?
    end
  end

  # Provides the value of a future.
  class FutureWriter < CopyEndHandle
    # Writes the value and waits until it was taken. Returns false when the
    # reader is gone. The value of a future without element type is ignored.
    def write(value : Value? = nil) : Bool
      values = value.nil? ? [] of Value : [value.as(Value)]
      raise ValueError.new("future needs a value of type #{element}") if values.empty? && element
      payload = Payloads.from_values(values, element)
      !copy(HostSource.new(payload, 1_u32, CopyBuffer.integer_size(element) || 1)).nil?
    end
  end

  # :nodoc:
  # Conversions between stream payloads and values.
  module Payloads
    def self.join(payloads : Array(Payload)) : Bytes
      chunks = payloads.compact_map(&.as?(Bytes))
      return chunks[0] if chunks.size == 1
      io = IO::Memory.new(chunks.sum(&.size))
      chunks.each { |chunk| io.write(chunk) }
      io.to_slice
    end

    def self.to_values(payloads : Array(Payload), count : UInt32, element : Types::ValueType?) : Array(Value)
      return Array(Value).new(count) { V.tuple.as(Value) } unless element
      values = [] of Value
      payloads.each do |payload|
        case payload
        when Array then values.concat(payload)
        when Bytes then decode(payload, element) { |value| values << value }
        end
      end
      values
    end

    def self.from_values(values : Array(Value), element : Types::ValueType?) : Payload
      return nil unless element
      return values unless CopyBuffer.integer_size(element)
      io = IO::Memory.new
      values.each { |value| encode(io, value, element) }
      io.to_slice
    end

    private INTEGERS = {U8: UInt8, S8: Int8, U16: UInt16, S16: Int16, U32: UInt32, S32: Int32, U64: UInt64, S64: Int64}

    private def self.decode(bytes : Bytes, element : Types::ValueType, & : Value ->) : Nil
      io = IO::Memory.new(bytes)
      {% for kind, type in INTEGERS %}
        if element == Types::{{ kind }}
          (bytes.size // sizeof({{ type }})).times { yield io.read_bytes({{ type }}, IO::ByteFormat::LittleEndian) }
        end
      {% end %}
    end

    private def self.encode(io : IO, value : Value, element : Types::ValueType) : Nil
      {% for kind, type in INTEGERS %}
        return io.write_bytes(value, IO::ByteFormat::LittleEndian) if value.is_a?({{ type }}) && element == Types::{{ kind }}
      {% end %}
      raise ValueError.new("expected #{element}, got #{value.class}")
    end
  end
end
