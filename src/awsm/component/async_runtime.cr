# WebAssembly Component Model runtime types, Canonical ABI conversion utilities,
# linker, instantiation state, and Fiber-native async primitives.
#
# ```
# require "awsm-component-runtime"
#
# future = Awsm::Component::AsyncRuntime.spawn_task { 42 }
# future.await # => 42
# ```
module Awsm::Component
  # Pure Crystal Fiber-native implementation of Component Model 0.3 / WASI 0.3
  # asynchronous primitives: `stream<T>`, `future<T>`, `error-context`,
  # `waitable-set`, and `async func` tasks.
  #
  # Because AWSM runs in pure Crystal without C-bound runtime threads, these
  # primitives map directly onto Crystal `Fiber`s and `Channel`s, enabling
  # cooperative fiber switching with zero busy-waiting and full backpressure.
  #
  # ```
  # stream = Awsm::Component::AsyncRuntime::AsyncStream(String).new
  # spawn do
  #   stream.write("hello")
  #   stream.close_writable
  # end
  # stream.read # => "hello"
  #
  # future = Awsm::Component::AsyncRuntime.spawn_task { 1 + 2 }
  # future.await # => 3
  # ```
  module AsyncRuntime
    # Component Model 0.3 `error-context` value carrying an opaque diagnostic message.
    #
    # ```
    # err = Awsm::Component::AsyncRuntime::ErrorContext.new("connection reset")
    # err.debug_message # => "connection reset"
    # err.to_s          # => "error-context(connection reset)"
    # ```
    class ErrorContext
      # Returns the human-readable diagnostic message associated with this error context.
      getter debug_message : String

      # Creates a new `ErrorContext` with the given `debug_message`.
      def initialize(@debug_message : String)
      end

      # Writes a string representation of this error context to `io`.
      def to_s(io : IO) : Nil
        io << "error-context(" << @debug_message << ")"
      end
    end

    # Component Model 0.3 `stream<T>` backed by a bounded Crystal `Channel(T)`,
    # with a zero-spawn direct-slice fast path for `from_bytes` streams.
    #
    # Producers write items with `#write` or `#write_batch` and signal EOF with
    # `#close_writable`. Consumers read items with `#read`, `#read_batch`, or
    # `#collect_bytes` and can cancel early via `#close_readable`.
    #
    # ```
    # stream = Awsm::Component::AsyncRuntime::AsyncStream(Int32).new(capacity: 16)
    # spawn do
    #   stream.write_batch([1, 2, 3])
    #   stream.close_writable
    # end
    # stream.read_batch(10) # => [1, 2, 3]
    # ```
    class AsyncStream(T)
      @channel : Channel(T)?
      @direct_buf : Slice(T)? = nil
      @direct_pos : Int32 = 0
      @closed_write : Bool = false
      @closed_read : Bool = false
      @on_ready : Channel(Nil)? = nil

      # Creates a new channel-backed `AsyncStream` with the given buffer `capacity`.
      def initialize(capacity : Int32 = 64)
        @channel = Channel(T).new(capacity)
      end

      protected def initialize(direct_buf : Slice(T))
        @channel = nil
        @direct_buf = direct_buf
        @direct_pos = 0
        @closed_write = true
      end

      # Returns `true` if the stream is closed or its underlying direct buffer has been exhausted.
      def closed? : Bool
        if ch = @channel
          ch.closed?
        else
          @closed_read || (buf = @direct_buf) && @direct_pos >= buf.size || true
        end
      end

      # Writes a single `item` to the stream, yielding the current fiber if the buffer is full.
      #
      # Returns `true` if the item was written, or `false` if the stream is read-only
      # or either end has been closed.
      #
      # ```
      # stream = Awsm::Component::AsyncRuntime::AsyncStream(Int32).new
      # stream.write(42) # => true
      # ```
      def write(item : T) : Bool
        ch = @channel
        return false if !ch || @closed_write || @closed_read || ch.closed?
        ch.send(item)
        notify_ready
        true
      rescue Channel::ClosedError
        false
      end

      # Writes each element from `items` sequentially until all are written or the stream closes.
      #
      # Returns the number of elements successfully written.
      def write_batch(items : Indexable(T)) : Int32
        written = 0
        items.each do |item|
          break unless write(item)
          written += 1
        end
        written
      end

      # Reads a single element from the stream, yielding the current fiber until data or EOF.
      #
      # Returns the next element of type `T`, or `nil` on EOF (writable end closed and
      # buffer drained) or after `#close_readable` has been called.
      #
      # ```
      # stream = Awsm::Component::AsyncRuntime::AsyncStream.from_bytes(Bytes[65, 66])
      # stream.read # => 65_u8
      # ```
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

      # Reads up to `max_count` elements from the stream.
      #
      # Yields until at least 1 element (or EOF) is available, then drains any
      # immediately available buffered elements without blocking. Returns an empty
      # array on EOF or if `max_count <= 0`.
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

      # Closes the writable end of the stream, signaling EOF to readers once buffered items are drained.
      def close_writable : Nil
        @closed_write = true
        @channel.try(&.close)
        notify_ready
      end

      # Closes the readable end of the stream, causing subsequent reads to return EOF
      # and writes to return `false`.
      def close_readable : Nil
        @closed_read = true
        @channel.try(&.close)
        notify_ready
      end

      # Attaches a readiness notification channel `ch` (used by `WaitableSet`) that is
      # signaled non-blockingly whenever data is written or the stream is closed.
      private def attach_notifier(ch : Channel(Nil)) : Nil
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

      # Creates a read-only `AsyncStream(UInt8)` directly backed by `bytes` without
      # spawning a producer fiber.
      #
      # The `chunk_capacity` parameter is accepted for API compatibility and is unused
      # by the direct-slice fast path.
      #
      # ```
      # stream = Awsm::Component::AsyncRuntime::AsyncStream.from_bytes("hello".to_slice)
      # String.new(stream.collect_bytes) # => "hello"
      # ```
      def self.from_bytes(bytes : Bytes, chunk_capacity : Int32 = 1024) : AsyncStream(UInt8)
        AsyncStream(UInt8).new(direct_buf: bytes)
      end

      # Reads and collects all remaining bytes from a `UInt8` stream until EOF.
      #
      # Returns a `Bytes` slice containing all unread bytes (or `Bytes.empty` if already at EOF).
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
    #
    # Yields the awaiting fiber until `#resolve` is called; subsequent `#await` calls
    # immediately return the cached value. Calling `#cancel` before resolution causes
    # `#await` to raise an exception.
    #
    # ```
    # future = Awsm::Component::AsyncRuntime::AsyncFuture(String).new
    # spawn { future.resolve("done") }
    # future.await # => "done"
    # ```
    class AsyncFuture(T)
      @channel : Channel(T)
      @resolved : Bool = false
      @cancelled : Bool = false
      @value : T? = nil

      # Creates a new unresolved `AsyncFuture`.
      def initialize
        @channel = Channel(T).new(1)
      end

      # Returns `true` if this future has been resolved with a value.
      def resolved? : Bool
        @resolved
      end

      # Returns `true` if this future was cancelled before being resolved.
      def cancelled? : Bool
        @cancelled
      end

      # Resolves the future with `value`, waking any fiber blocked in `#await`.
      #
      # Returns `true` if the future transitioned to the resolved state, or `false`
      # if it was already resolved or cancelled.
      #
      # ```
      # future = Awsm::Component::AsyncRuntime::AsyncFuture(Int32).new
      # future.resolve(10) # => true
      # future.resolve(20) # => false
      # ```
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

      # Blocks the current fiber until the future is resolved and returns its value.
      #
      # Subsequent calls return the cached value immediately. Raises if the future
      # is cancelled before resolution.
      #
      # ```
      # future = Awsm::Component::AsyncRuntime.spawn_task { "ok" }
      # future.await # => "ok"
      # ```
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

      # Cancels the future if it has not yet been resolved, waking any awaiting fibers with an error.
      def cancel : Nil
        return if @resolved
        @cancelled = true
        @channel.close
      end
    end

    # Component Model 0.3 `waitable-set` for multiplexing multiple async handles
    # without busy-waiting, backed by a Crystal `Channel(UInt32)`.
    #
    # ```
    # set = Awsm::Component::AsyncRuntime::WaitableSet.new
    # set.join(1_u32)
    # spawn { set.notify(1_u32) }
    # set.wait # => 1_u32
    # set.drop
    # ```
    class WaitableSet
      @events : Channel(UInt32)
      @handles : Set(UInt32)

      # Creates a new `WaitableSet` with an event channel of the given `capacity`.
      def initialize(capacity : Int32 = 64)
        @events = Channel(UInt32).new(capacity)
        @handles = Set(UInt32).new
      end

      # Registers a waitable `handle` as a member of this set.
      def join(handle : UInt32) : Nil
        @handles << handle
      end

      # Removes a waitable `handle` from this set so future notifications for it are ignored.
      def remove(handle : UInt32) : Nil
        @handles.delete(handle)
      end

      # Signals readiness for `handle` if it is currently registered in this set.
      def notify(handle : UInt32) : Nil
        return unless @handles.includes?(handle)
        @events.send(handle)
      rescue Channel::ClosedError
      end

      # Blocks the current fiber until any waitable in this set signals readiness,
      # returning the ready handle identifier.
      def wait : UInt32
        @events.receive
      end

      # Performs a non-blocking poll for readiness.
      #
      # Returns the next ready handle identifier, or `nil` if no handle is currently ready.
      def poll : UInt32?
        select
        when handle = @events.receive
          handle
        else
          nil
        end
      end

      # Clears all registered handles and closes the underlying event channel.
      def drop : Nil
        @handles.clear
        @events.close
      end
    end

    # Spawns a WASI 0.3 / Component Model `async func` as a Crystal `Fiber` and
    # returns an `AsyncFuture(T)` that resolves with the block's return value.
    #
    # ```
    # future = Awsm::Component::AsyncRuntime.spawn_task { 6 * 7 }
    # future.await # => 42
    # ```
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
