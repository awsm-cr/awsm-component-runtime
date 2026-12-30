# awsm-component-runtime

[![CI](https://github.com/awsm-cr/awsm-component-runtime/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-component-runtime/actions/workflows/ci.yml)

Runs components of the **WebAssembly Component Model** in pure Crystal, including its concurrency features: `async` functions, `stream`s, `future`s and cooperative threads.

```yaml
dependencies:
  awsm-component-runtime:
    github: awsm-cr/awsm-component-runtime
    version: ~> 0.1.0
```

## Running a component

```crystal
require "awsm-component-runtime"

component = Awsm::Component.load(File.read("app.wasm").to_slice)

linker = Awsm::Component::Linker.new
linker.interface("wasi:clocks/monotonic-clock@0.2.0") do |clock|
  clock.func("now") { |_caller, _args| Time.monotonic.total_nanoseconds.to_u64 }
end

store = Awsm::Component::Store.new
instance = linker.instantiate(store, component)
instance.call("example:app/math@1.0.0#add", 1_u32, 2_u32) # => 3_u32
```

`Awsm::Component.load` decodes and validates. A loaded component and a linker can be used with any number of stores. A **store** holds everything that belongs to a set of instances; it is the unit of isolation and lifetime.

Names of interfaces match if their versions are semver-compatible: a definition of `wasi:clocks/monotonic-clock@0.2.3` satisfies an import of `@0.2.0` and the other way round. `Instance#call` finds exports by the same rule. Missing imports and imports of another kind or, if you state it, of another type than the component expects raise `LinkError` at instantiation. So do values that do not fit the type of an imported `value`.

## Values

Component values are checked strictly in both directions. Wrong values from the host raise `ValueError`.

| WIT | Crystal | Construct with |
| --- | --- | --- |
| `bool`, `u8` … `s64`, `f32`, `f64`, `char`, `string` | `Bool`, `UInt8` … `Int64`, `Float32`, `Float64`, `Char`, `String` | |
| `list<u8>` | `Bytes` | |
| `list<T>`, `tuple<…>` | `Values::List`, `Values::Tuple` | `V.list([1, 2])`, `V.tuple(1, "a")` |
| `record` | `Values::Record` | `V.record({"size" => 1_u64})` |
| `variant`, `enum`, `flags` | `Values::Variant`, `Values::Enum`, `Values::Flags` | `V.variant("some-case", 1_u8)`, `V.enum("red")`, `V.flags(["read"])` |
| `option<T>`, `result<T, E>` | `Values::Option`, `Values::Result` | `V.some(1)`, `V.none`, `V.option(x)`, `V.ok(1)`, `V.error("x")` |
| `map<K, V>` | `Values::Map` | `V.map({"a" => 1})` |
| `own<R>`, `borrow<R>` | `Resource` | `HostResource#own`, `#borrow` |
| `stream<T>`, `future<T>` | `StreamReader`, `FutureReader` | `Store#stream`, `Store#future` |
| `error-context` | `ErrorContext` | `ErrorContext.new("message")` |

`V` is `Awsm::Component::V`.

## Frequent calls

`Instance#call` checks and converts values, and gives each call a fiber of its own, which takes about a microsecond and some kilobytes of garbage. For functions that are called for every request or message, `Instance#direct` avoids both: such a call takes about a tenth of a microsecond and allocates nothing. In exchange, you pass arguments as the Canonical ABI flattens them:

```crystal
# matches: func(key: string, body: option<list<u8>>) -> bool;
matches = instance.direct("example:app/filter#matches")

matches.call do |call|
  call.push("orders.eu")
  call.push_none(2) # an option without a list, which would take two core values
  call.run == 1
end
```

Lists and other values with parts are written to the guest's memory, and read from there, by means of a `DirectValue`. It knows its type and checks every access:

```crystal
# reserve: func(items: list<tuple<string, u32>>) -> result<u64, string>;
reserve.call do |call|
  call.push do |items|
    items.allocate(basket.size)
    basket.each_with_index do |(name, count), i|
      items[i][0].write(name)
      items[i][1].write(count)
    end
  end
  call.run
  result = call.result
  raise result.payload.read(String) if result.case_index == 1
  result.payload.read(UInt64)
end
```

It is there for functions that are not `async`, in components that cannot suspend threads, without resources, streams, futures and `error-context`s in the type. `Instance#direct` raises `ValueError` for others.

## Host functions

The block receives a `Caller` and the arguments, and returns the result, or nil if there is none. Host state goes with the store:

```crystal
store.attach(MyContext.new)

linker.interface("wasi:random/random@0.2.0") do |random|
  random.func("get-random-bytes") do |caller, args|
    caller.data(MyContext).random_bytes(args[0].as(UInt64))
  end
end
```

A function defined with `func` runs on the guest's stack. It may block its fiber, which then blocks the store. One defined with `concurrent_func` runs on a fiber of its own when the guest calls it asynchronously, so that the guest's other tasks proceed; it must use `Store#exclusive` to touch the store. `Caller#cancelled?` tells whether the guest lost interest.

For functions that guests call very often, `direct_func` avoids the cost of values, like `Instance#direct` in the other direction. The block reads the arguments from the guest's memory, and then writes the result there:

```crystal
# price: func(item: string) -> result<u64, string>;
shop.direct_func("price") do |call|
  price = PRICES[call[0].read(String)]?
  price ? call.result.write_case(0, price) : call.result.write_case(1, "unknown")
end
```

It works for all functions without resources, streams, futures and `error-context`s in the type. Bindings from `awsm-bindgen` use it by themselves.

An exception in a host function reaches the caller of the guest as `HostError`, whose `cause` is the exception.

## Resources

```crystal
FILE = Awsm::Component::HostResource(File).new("descriptor", &.close)

linker.interface("example:files/files") do |files|
  files.resource("descriptor", FILE)
  files.func("open") { |_, args| FILE.own(File.open(args[0].as(String))) }
  files.func("[method]descriptor.size") { |_, args| FILE.get(args[0]).size.to_u64 }
end
```

The block given to `new` runs when the guest drops the resource. `FILE.get` returns the object behind a handle, `FILE.take` also consumes the handle. Borrowed handles expire when the host function returns. Handles that the host owns, whoever implements the resource, are dropped with `Store#drop`.

## Streams and futures

`Store#stream` and `Store#future` return a writer and a reader; the reader can be passed to a guest. Guests hand out readers too:

```crystal
writer, reader = store.stream(Awsm::Component::Types::U8)
spawn do
  writer.copy_from(input)
  writer.close
end
instance.call("consume", reader)
```

All operations block only the calling fiber. Close ends that you no longer need: as long as the host holds one, a guest waiting for it is not considered deadlocked.

## Concurrency and errors

A store may be used from any fiber. Its guests run one at a time, but calls to `async` functions overlap: while one waits, others proceed.

A trap, deadlock or failed host function ends the whole store. The call raises the reason (an `Awsm::Error::Trap`) and every later call raises `LockedDown`. `Store#close` does the same on purpose; use it to get rid of tasks that are still blocked.

Limits given to `Store.new` apply to each core instance, except for `max_instructions`: that is for everything a call by the host sets off, in other components, threads and callbacks too, and copying values between components counts by their size. Time that a guest spends waiting for the host does not count. `Store#max_call_size` bounds what the arguments or the result of one call from a guest may take in host memory, 256 MiB unless you change it: many entries of a list can refer to the same guest memory, which the host has to copy for each.

To limit the memory of several stores together, give them the same `Awsm::Runtime::MemoryBudget` with `Store.new(memory_budget: budget)`. Call `Store#close` when you are done with one, so that others can use its share.

A store has limits of its own, which trap when exceeded and can be changed before instantiating anything:

| Property | Bounds | Default |
| --- | --- | --- |
| `max_call_size` | bytes of host memory for the values of one call | 256 MiB |
| `max_handles` | resources, streams, futures, unfinished calls, threads and so on at a time | 1,000,000 |
| `max_threads` | guest threads at a time, each with stacks of its own; calls between components have one too | 10,000 |
| `max_instances` | instances that instantiating one component may create | 10,000 |

## Threads that run in parallel

Components can start threads with `thread.spawn-ref` and `thread.spawn-indirect` from the proposal [shared-everything-threads](https://github.com/WebAssembly/shared-everything-threads). It is **not finished**, so you have to allow it, and such components may stop working with any new version:

```crystal
component = Awsm::Component.load(bytes, shared_everything: true)
threads = Fiber::ExecutionContext::Parallel.new("guest", 4)
store = Awsm::Component::Store.new(thread_context: threads)
```

With `shared`, these built-ins start a thread in `thread_context`, next to everything else in the store. It runs shared core functions only, so it cannot call imports or most built-ins, but it can use shared memories, tables, globals and objects, and start other threads. Without `shared`, the thread takes turns with the others of the component. `thread.available-parallelism` returns the capacity of `thread_context`, or 1 without one.

- A trap in any thread ends the store. `Store#close` ends the threads and waits for them. They do not end with the call that started them.
- They count for `max_threads`, and use up the instructions of the call that started them.
- The numbers that the built-ins return for threads with `shared` are not indices that others accept. The specification does not say yet what those could do with such a thread.

## Conformance

`conformance/` runs the whole official test suite, in binary and in text form; see [its README](conformance/README.md).

It has no tests of the proposal below. There are only those of `wasm-tools`, about which components are valid.

## Development

```bash
crystal spec
crystal spec -Dmt
crystal tool format --check
```

The component used by the specs is built from `spec/components/guest.wat` with `wasm-tools parse`.

## License

MIT, see [LICENSE](LICENSE).
