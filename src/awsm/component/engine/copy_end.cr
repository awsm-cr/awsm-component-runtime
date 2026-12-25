module Awsm::Component
  # :nodoc:
  # One end of a stream or future. Mirrors `End` and its subclasses of the
  # Canonical ABI's reference definitions.
  abstract class CopyEnd < Waitable
    enum State
      Idle
      Copying
      Cancelling
      Done
    end

    enum CopyResult : UInt32
      Completed
      Dropped
      Cancelled
    end

    getter state = State::Idle
    getter? reader : Bool

    # The element type as named by the owning instance.
    property element : Types::ValueType?

    # The instance whose handle table holds this end; nil while it is held by the
    # host or in transit.
    property owner : InstanceState?
    property index = 0_u32
    property other : CopyEnd?
    property buffer : CopyBuffer?

    # Called instead of delivering events to a waitable set, for ends held by
    # the host.
    property on_notify : Callback?

    # What the host's end of a stream says about its content.
    property origin : StreamOrigin?

    # Called once the other end was dropped.
    property on_peer_gone : Callback?

    def initialize(@element : Types::ValueType?, @owner : InstanceState?, @reader : Bool)
    end

    abstract def future? : Bool

    # Records that `progress` elements were copied, or that the copy ended.
    abstract def notify_progress(progress : UInt32) : Nil

    private abstract def event_code : EventCode

    def noun : String
      future? ? "future" : "stream"
    end

    def notify(&event : -> Event) : Nil
      super(&event)
      @on_notify.try(&.call)
    end

    def busy? : Bool
      @state.copying? || @state.cancelling?
    end

    # Starts copying between the buffer and the other end.
    def copy(buffer : CopyBuffer) : Nil
      @state = State::Copying
      other = @other
      return unless other
      unless other_buffer = other.buffer
        @buffer = buffer
        return
      end
      check_intra_component(other)
      if buffer.remain > 0 && other_buffer.remain > 0
        count = Math.min(buffer.remain, other_buffer.remain)
        source, sink = @reader ? {other_buffer, buffer} : {buffer, other_buffer}
        sink.write(source.read(count, !sink.is_a?(HostSink)), count)
        notify_progress(buffer.progress)
        other.notify_progress(other_buffer.progress)
        other.buffer = nil if other_buffer.remain == 0
      elsif buffer.remain > 0 || (@reader && other_buffer.remain == 0)
        other.notify_progress(0_u32)
        other.buffer = nil
        @buffer = buffer
      else
        notify_progress(0_u32)
      end
    end

    # Values with handles would need two mutable views of one handle table.
    private def check_intra_component(other : CopyEnd) : Nil
      owner = @owner
      return if owner.nil? || !owner.same?(other.owner) || Abi.none_or_number?(@element)
      raise ::Awsm::Error::Trap.new("cannot read from and write to intra-component future/stream with non-numeric payload")
    end

    def cancel : Nil
      @state = State::Cancelling
      notify_progress(0_u32) unless pending_event?
    end

    # Joins the far ends of two pairs, given the near ends of both.
    def self.forward(source : CopyEnd, sink : CopyEnd) : Nil
      writer = source.other
      reader = sink.other
      if writer.nil? || reader.nil? || writer.same?(sink)
        source.drop
        sink.drop
        return
      end
      writer.other = reader
      reader.other = writer
      writer_buffer = writer.buffer
      reader_buffer = reader.buffer
      return unless writer_buffer && reader_buffer
      smaller, buffer = reader_buffer.remain < writer_buffer.remain ? {reader, reader_buffer} : {writer, writer_buffer}
      smaller.buffer = nil
      smaller.copy(buffer)
    end

    def drop : Nil
      if other = @other
        other.other = nil
        other.notify_progress(0_u32) unless other.state.done? || other.pending_event?
        other.on_peer_gone.try(&.call)
        @other = nil
      end
      join(nil)
    end
  end

  # :nodoc:
  class StreamEnd < CopyEnd
    def future? : Bool
      false
    end

    private def event_code : EventCode
      reader? ? EventCode::StreamRead : EventCode::StreamWrite
    end

    def notify_progress(progress : UInt32) : Nil
      notify do
        @buffer = nil
        result =
          if @other.nil?
            @state = State::Done
            CopyResult::Dropped
          else
            cancelled = @state.cancelling?
            @state = State::Idle
            cancelled ? CopyResult::Cancelled : CopyResult::Completed
          end
        Event.new(event_code, @index, result.value | (progress << 4))
      end
    end
  end

  # :nodoc:
  class FutureEnd < CopyEnd
    def future? : Bool
      true
    end

    private def event_code : EventCode
      reader? ? EventCode::FutureRead : EventCode::FutureWrite
    end

    def notify_progress(progress : UInt32) : Nil
      notify do
        @buffer = nil
        result =
          if progress == 1
            @state = State::Done
            CopyResult::Completed
          elsif @other.nil?
            @state = State::Done
            CopyResult::Dropped
          else
            @state = State::Idle
            CopyResult::Cancelled
          end
        Event.new(event_code, @index, result.value)
      end
    end
  end
end
