# awsm-component-runtime

> [!WARNING]
> **Experimental.** It does **not** yet handle real Component Model binaries or run components end to end. It is being rebuilt against the official test corpus.

[![CI](https://github.com/awsm-cr/awsm-component-runtime/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-component-runtime/actions/workflows/ci.yml)

**WebAssembly Component Model runtime** in pure Crystal — providing the **Canonical ABI** (lifting/lowering rich types across linear memory), **Component Model Async (`AsyncRuntime`)** built natively on Crystal Fibers and `Channel`s, `ComponentInstance`, and `ComponentLinker`.

## Features & Capabilities

- **Canonical ABI (`Awsm::Component::CanonicalABI`)**:
  - Lifts and lowers primitives, UTF-8/UTF-16/Latin1 strings, records, variants, lists, tuples, flags, enums, options, and results across core linear memory using guest `realloc`
  - Handles alignment, byte layout, and memory bounds checks
- **Fiber-Native Component Model Async (`Awsm::Component::AsyncRuntime`)**:
  - `AsyncStream(T)`: bounded, backpressured, Fiber-safe typed streams (`write`, `read`, `read_batch`, `collect_bytes`, `close_writable`)
  - `AsyncFuture(T)`: one-shot async futures (`resolve`, `await`, `ready?`)
  - `ErrorContext`: structured async error propagation
  - `WaitableSet` & `spawn_task`: cooperative multi-waitable polling and structured task spawning on Crystal Fibers
- **Composition & Instantiation (`ComponentInstance`, `ComponentLinker`)**:
  - Instantiates embedded core modules, links host/component imports, and invokes exported component functions

## Installation

Add `awsm-component-runtime` to your `shard.yml`:

```yaml
dependencies:
  awsm-component-runtime:
    github: awsm-cr/awsm-component-runtime
```

Run `shards install`.

## Usage

### Using Fiber-Native Async Streams & Futures

```crystal
require "awsm-component-runtime"

stream = Awsm::Component::AsyncRuntime::AsyncStream(UInt8).new(64)
done = Awsm::Component::AsyncRuntime::AsyncFuture(Int32).new

spawn do
  "hello component async!".to_slice.each { |b| stream.write(b) }
  stream.close_writable
  done.resolve(0)
end

data = stream.collect_bytes
puts String.new(data) # => "hello component async!"
puts "Exit: #{done.await}" # => 0
```

## Development & Testing

```bash
crystal spec
crystal spec -Dmt
crystal tool format --check
```

## License

MIT — see [LICENSE](LICENSE).
