# :nodoc:
module Awsm::Component::Canon
  # :nodoc:
  # Built-ins operating on the ends of streams and futures.
  class Copies
    def initialize(@instance : InstanceState, @type : Types::AsyncType)
      @noun = @type.is_a?(Types::FutureType) ? "future" : "stream"
    end

    private def future? : Bool
      @type.is_a?(Types::FutureType)
    end

    private def trap(message : String) : NoReturn
      raise ::Awsm::Error::Trap.new(message)
    end

    def create
      Canon.core_function(@instance.store, [] of Core, [Core::I64]) do
        @instance.check_may_leave
        kind = future? ? FutureEnd : StreamEnd
        reader = kind.new(@type.element, @instance, true)
        writer = kind.new(@type.element, @instance, false)
        reader.other = writer
        writer.other = reader
        reader.index = @instance.handles.add(reader)
        writer.index = @instance.handles.add(writer)
        [reader.index.to_u64 | (writer.index.to_u64 << 32)]
      end
    end

    # `{stream,future}.{read,write}`.
    def copy(reader : Bool, options : CanonOptions)
      pointer = options.wide? ? Core::I64 : Core::I32
      params = future? ? [Core::I32, pointer] : [Core::I32, pointer, pointer]
      layout = @type.element.try { |element| @instance.compiler(reader, options.wide?).compile(element) }
      Canon.core_function(@instance.store, params, [future? ? Core::I32 : pointer]) do |args|
        @instance.check_may_leave
        copy_end = fetch(args[0].to_u32!, reader)
        check_ready(copy_end)
        trap("waitable cannot be used synchronously while added to a waitable set") if copy_end.waitable_set && !options.async?
        length = future? ? 1_u64 : args[2]
        trap("stream or future read/write count is too large") if length > CopyBuffer::MAX_LENGTH
        context = Abi::Context.new(options, @instance)
        # A dropped peer is reported by the event that is already pending.
        copy_end.copy(GuestBuffer.new(context, layout, args[1], length.to_u32))
        [finish(copy_end, options.async?)]
      end
    end

    private def check_ready(copy_end : CopyEnd) : Nil
      trap("cannot have concurrent operations active on a future/stream") if copy_end.busy?
      return unless copy_end.state.done?
      if future?
        trap("cannot #{copy_end.reader? ? "read from future after previous read succeeded" : "write to future after previous write succeeded or readable end dropped"}")
      elsif copy_end.reader?
        trap("cannot read from stream after being notified that the writable end dropped")
      else
        trap("cannot write to stream after being notified that the readable end dropped")
      end
    end

    # `{stream,future}.cancel-{read,write}`.
    def cancel(reader : Bool, async : Bool)
      Canon.core_function(@instance.store, [Core::I32], [Core::I32]) do |args|
        @instance.check_may_leave
        copy_end = fetch(args[0].to_u32!, reader)
        trap("cannot cancel a #{@noun} operation which is not in progress") unless copy_end.state.copying?
        trap("cannot cancel a synchronous #{@noun} operation") if copy_end.sync_waiter?
        trap("waitable cannot be used synchronously while added to a waitable set") if copy_end.waitable_set && !async
        copy_end.cancel
        [finish(copy_end, async)]
      end
    end

    private def finish(copy_end : CopyEnd, async : Bool) : UInt64
      unless copy_end.pending_event?
        return BLOCKED.to_u64 if async
        copy_end.wait_for_event(@instance.store.guest_thread)
      end
      copy_end.take_event.payload.to_u64
    end

    # `{stream,future}.drop-{readable,writable}`.
    def drop(reader : Bool)
      Canon.core_function(@instance.store, [Core::I32], [] of Core) do |args|
        @instance.check_may_leave
        index = args[0].to_u32!
        copy_end = fetch(index, reader)
        trap("cannot #{reader ? "remove" : "drop"} busy #{@noun}") if copy_end.busy?
        trap("cannot drop future write end without first writing a value") if future? && !reader && !copy_end.state.done?
        @instance.handles.remove(index)
        copy_end.drop
        [] of UInt64
      end
    end

    # `{stream,future}.forward`.
    def forward
      Canon.core_function(@instance.store, [Core::I32, Core::I32], [] of Core) do |args|
        @instance.check_may_leave
        source = take_idle(args[0].to_u32!, true)
        sink = take_idle(args[1].to_u32!, false)
        CopyEnd.forward(source, sink)
        [] of UInt64
      end
    end

    private def take_idle(index : UInt32, reader : Bool) : CopyEnd
      copy_end = fetch(index, reader)
      trap("cannot forward busy #{@noun}") if copy_end.busy?
      if copy_end.state.done?
        reason = future? ? "previous #{reader ? "read" : "write"} succeeded" : "being notified that the #{reader ? "writable" : "readable"} end dropped"
        trap("cannot forward #{@noun} after #{reason}")
      end
      trap("cannot forward #{@noun} while it's in a waitable set") if copy_end.waitable_set
      @instance.handles.remove(index)
      copy_end
    end

    private def fetch(index : UInt32, reader : Bool) : CopyEnd
      copy_end = @instance.handles[index]
      if copy_end.is_a?(CopyEnd) && copy_end.reader? == reader && copy_end.future? == future? && copy_end.element == @type.element
        return copy_end
      end
      raise Component.wrong_handle(@instance, index, copy_end)
    end
  end
end
