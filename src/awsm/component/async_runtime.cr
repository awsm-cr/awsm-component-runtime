module Awsm::Component
  # Pure Crystal Fiber-native implementation of Component Model 0.3 / WASI 0.3
  # asynchronous primitives: `stream<T>`, `future<T>`, `error-context`,
  # `waitable-set`, and `async func` tasks.
  #
  # Because AWSM runs in pure Crystal without C-bound runtime threads, these
  # primitives map directly onto Crystal `Fiber`s and `Channel`s, enabling
  # cooperative fiber switching with zero busy-waiting and full backpressure.
  module AsyncRuntime
    # Component Model 0.3 `error-context` value.
    class ErrorContext
      getter debug_message : String

      def initialize(@debug_message : String)
      end

      def to_s(io : IO) : Nil
        io << "error-context(" << @debug_message << ")"
      end
    end

    # Component Model 0.3 `stream<T>` backed by a bounded Crystal `Channel(T)`,
    # with a zero-spawn direct-slice fast path for `from_bytes` streams.
    class AsyncStream(T)
      @channel : Channel(T)?
      @direct_buf : Slice(T)? = nil
      @direct_pos : Int32 = 0
      @closed_write : Bool = false
      @closed_read : Bool = false
      @on_ready : Channel(Nil)? = nil

      def initialize(capacity : Int32 = 64)
        @channel = Channel(T).new(capacity)
      end

      protected def initialize(direct_buf : Slice(T))
        @channel = nil
        @direct_buf = direct_buf
        @direct_pos = 0
        @closed_write = true
      end

      def closed? : Bool
        if ch = @channel
          ch.closed?
        else
          @closed_read || (buf = @direct_buf) && @direct_pos >= buf.size || true
        end
      end

      # Write a single element, yielding the current fiber if the buffer is full.
      # Returns false if the readable end has been dropped/closed.
      def write(item : T) : Bool
        ch = @channel
        return false if !ch || @closed_write || @closed_read || ch.closed?
        ch.send(item)
        notify_ready
        true
      rescue Channel::ClosedError
        false
      end

      # Write a batch of elements, returning the number written.
      def write_batch(items : Indexable(T)) : Int32
        written = 0
        items.each do |item|
          break unless write(item)
          written += 1
        end
        written
      end

      # Read a single element, yielding the current fiber until data or EOF.
      # Returns nil on EOF (writable end closed and buffer drained).
      def read : T?
        return nil if @closed_read
        if buf = @direct_buf
          return nil if @direct_pos >= buf.size
          val = buf[@direct_pos]
          @direct_pos += 1
          return val
        end
        @channel.not_nil!.receive?
      end

      # Read up to `max_count` elements. Blocks for at least 1 element (or EOF),
      # then drains any immediately available buffered elements without blocking.
      def read_batch(max_count : Int32) : Array(T)
        result = [] of T
        return result if max_count <= 0 || @closed_read

        if buf = @direct_buf
          avail = buf.size - @direct_pos
          return result if avail <= 0
          take = Math.min(avail, max_count)
          result = Array(T).new(take) { |i| buf[@direct_pos + i] }
          @direct_pos += take
          return result
        end

        ch = @channel.not_nil!
        first = ch.receive?
        return result if first.nil?
        result << first

        while result.size < max_count
          select
          when item = ch.receive?
            break if item.nil?
            result << item
          else
            break
          end
        end
        result
      end

      def close_writable : Nil
        @closed_write = true
        @channel.try(&.close)
        notify_ready
      end

      def close_readable : Nil
        @closed_read = true
        @channel.try(&.close)
        notify_ready
      end

      # Attach a readiness notification channel (used by WaitableSet)
      def attach_notifier(ch : Channel(Nil)) : Nil
        @on_ready = ch
      end

      private def notify_ready : Nil
        if ch = @on_ready
          select
          when ch.send(nil)
          else
          end
        end
      end

      # Convenience: create a byte stream from a Bytes slice (zero fiber spawn!)
      def self.from_bytes(bytes : Bytes, chunk_capacity : Int32 = 1024) : AsyncStream(UInt8)
        AsyncStream(UInt8).new(direct_buf: bytes)
      end

      # Convenience: collect all bytes from a UInt8 stream until EOF
      def collect_bytes : Bytes
        if buf = @direct_buf
          return Bytes.empty if @closed_read || @direct_pos >= buf.size
          slice = buf[@direct_pos..]
          @direct_pos = buf.size
          return slice.dup
        end
        io = IO::Memory.new
        while b = read
          io.write_byte(b.as(UInt8))
        end
        io.to_slice
      end
    end

    # Component Model 0.3 `future<T>` backed by a 1-slot Crystal `Channel(T)`.
    # Yields the awaiting fiber until resolved; subsequent awaits return the cached value.
    class AsyncFuture(T)
      @channel : Channel(T)
      @resolved : Bool = false
      @cancelled : Bool = false
      @value : T? = nil

      def initialize
        @channel = Channel(T).new(1)
      end

      def resolved? : Bool
        @resolved
      end

      def cancelled? : Bool
        @cancelled
      end

      def resolve(value : T) : Bool
        return false if @resolved || @cancelled
        @value = value
        @resolved = true
        @channel.send(value)
        @channel.close
        true
      rescue Channel::ClosedError
        false
      end

      def await : T
        return @value.not_nil! if @resolved
        if val = @channel.receive?
          @value = val
          @resolved = true
          val
        else
          raise "Future was cancelled before resolution"
        end
      end

      def cancel : Nil
        return if @resolved
        @cancelled = true
        @channel.close
      end
    end

    # Component Model 0.3 `waitable-set` for multiplexing multiple async handles
    # without busy-waiting, backed by a Crystal `Channel(UInt32)`.
    class WaitableSet
      @events : Channel(UInt32)
      @handles : Set(UInt32)

      def initialize(capacity : Int32 = 64)
        @events = Channel(UInt32).new(capacity)
        @handles = Set(UInt32).new
      end

      def join(handle : UInt32) : Nil
        @handles << handle
      end

      def remove(handle : UInt32) : Nil
        @handles.delete(handle)
      end

      def notify(handle : UInt32) : Nil
        return unless @handles.includes?(handle)
        @events.send(handle)
      rescue Channel::ClosedError
      end

      # Block the current fiber until any waitable in this set signals readiness.
      def wait : UInt32
        @events.receive
      end

      # Non-blocking poll: returns the next ready handle, or nil if none ready.
      def poll : UInt32?
        select
        when handle = @events.receive
          handle
        else
          nil
        end
      end

      def drop : Nil
        @handles.clear
        @events.close
      end
    end

    # Spawn a WASI 0.3 / Component Model `async func` as a Crystal Fiber returning an `AsyncFuture(T)`.
    def self.spawn_task(&block : -> T) : AsyncFuture(T) forall T
      future = AsyncFuture(T).new
      spawn do
        result = block.call
        future.resolve(result)
      end
      future
    end
  end
end
