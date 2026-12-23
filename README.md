# awsm-component-runtime

[![CI](https://github.com/awsm-cr/awsm-component-runtime/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-component-runtime/actions/workflows/ci.yml)

WebAssembly Component Model runtime for Crystal — Canonical ABI lifting/lowering, Fiber-native async concurrency (`AsyncStream`, `AsyncFuture`, `ErrorContext`, `WaitableSet`), `ComponentInstance`, and `ComponentLinker`.

Part of the [`awsm-cr`](https://github.com/awsm-cr) ecosystem.

## Installation

```yaml
dependencies:
  awsm-component-runtime:
    github: awsm-cr/awsm-component-runtime
```

## Usage

```crystal
require "awsm-component-runtime"

stream = Awsm::Component::AsyncRuntime::AsyncStream(UInt8).from_bytes("hello".to_slice)
puts String.new(stream.collect_bytes) # => "hello"
```

## License

MIT — see [LICENSE](LICENSE).
