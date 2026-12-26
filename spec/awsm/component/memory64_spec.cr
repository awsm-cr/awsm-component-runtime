require "../../spec_helper"

private alias Component = Awsm::Component

# Everything is above 4 GiB, so an address that loses its upper half is noticed.
private BASE = 0x1_0000_0000_u64

private WAT = <<-WAT
  (component
    (core module $memory
      (memory (export "memory") i64 65538)
      (global $next (mut i64) (i64.const #{BASE + 0x8000}))
      (func (export "realloc") (param i64 i64 i64 i64) (result i64)
        (global.get $next)
        (global.set $next (i64.add (global.get $next) (i64.and (i64.add (local.get 3) (i64.const 7)) (i64.const -8))))))
    (core instance $memory (instantiate $memory))
    (alias core export $memory "memory" (core memory $memory))
    (alias core export $memory "realloc" (core func $realloc))
    (type $bytes (stream u8))
    (type $number (future u64))
    (core func $stream.new (canon stream.new $bytes))
    (core func $stream.read (canon stream.read $bytes async (memory $memory)))
    (core func $stream.write (canon stream.write $bytes async (memory $memory)))
    (core func $stream.cancel-read (canon stream.cancel-read $bytes))
    (core func $future.new (canon future.new $number))
    (core func $future.read (canon future.read $number async (memory $memory)))
    (core func $future.write (canon future.write $number async (memory $memory)))
    (core func $set.new (canon waitable-set.new))
    (core func $set.wait (canon waitable-set.wait (memory $memory)))
    (core func $set.poll (canon waitable-set.poll (memory $memory)))
    (core func $join (canon waitable.join))
    (core func $error.new (canon error-context.new string-encoding=utf8 (memory $memory)))
    (core func $error.message (canon error-context.debug-message string-encoding=utf8 (memory $memory) (realloc $realloc)))
    (core module $threads
      (table (export "table") i64 1 funcref)
      (global (export "seen") (mut i64) (i64.const 0)))
    (core instance $threads (instantiate $threads))
    (alias core export $threads "table" (core table $table))
    (core type $start (func (param i64)))
    (core func $thread.new (canon thread.new-indirect $start $table))
    (core func $thread.switch (canon thread.yield-then-resume))
    (core module $guest
      (import "" "memory" (memory i64 1))
      (import "" "table" (table i64 1 funcref))
      (import "" "seen" (global $seen (mut i64)))
      (import "" "stream.new" (func $stream.new (result i64)))
      (import "" "stream.read" (func $stream.read (param i32 i64 i64) (result i64)))
      (import "" "stream.write" (func $stream.write (param i32 i64 i64) (result i64)))
      (import "" "stream.cancel-read" (func $stream.cancel-read (param i32) (result i32)))
      (import "" "future.new" (func $future.new (result i64)))
      (import "" "future.read" (func $future.read (param i32 i64) (result i32)))
      (import "" "future.write" (func $future.write (param i32 i64) (result i32)))
      (import "" "set.new" (func $set.new (result i32)))
      (import "" "set.wait" (func $set.wait (param i32 i64) (result i32)))
      (import "" "set.poll" (func $set.poll (param i32 i64) (result i32)))
      (import "" "join" (func $join (param i32 i32)))
      (import "" "error.new" (func $error.new (param i64 i64) (result i32)))
      (import "" "error.message" (func $error.message (param i32 i64)))
      (func $check (param i32) (if (i32.eqz (local.get 0)) (then unreachable)))
      (func (export "streams")
        (local $ends i64) (local $in i32) (local $out i32) (local $set i32)
        (local.set $ends (call $stream.new))
        (local.set $in (i32.wrap_i64 (local.get $ends)))
        (local.set $out (i32.wrap_i64 (i64.shr_u (local.get $ends) (i64.const 32))))
        (local.set $set (call $set.new))
        (i64.store (i64.const #{BASE + 0x100}) (i64.const 0x0123456789abcdef))
        ;; The reader waits, and is woken up by the writer.
        (call $check (i64.eq (call $stream.read (local.get $in) (i64.const #{BASE + 0x200}) (i64.const 8)) (i64.const 0xffffffff)))
        (call $join (local.get $in) (local.get $set))
        (call $check (i32.eqz (call $set.poll (local.get $set) (i64.const #{BASE + 0x300}))))
        (call $check (i64.eq (call $stream.write (local.get $out) (i64.const #{BASE + 0x100}) (i64.const 8)) (i64.const 0x80)))
        (call $check (i32.eq (call $set.wait (local.get $set) (i64.const #{BASE + 0x300})) (i32.const 2)))
        (call $check (i32.eq (i32.load (i64.const #{BASE + 0x300})) (local.get $in)))
        (call $check (i32.eq (i32.load (i64.const #{BASE + 0x304})) (i32.const 0x80)))
        (call $check (i64.eq (i64.load (i64.const #{BASE + 0x200})) (i64.const 0x0123456789abcdef)))
        (call $join (local.get $in) (i32.const 0))
        (drop (call $stream.read (local.get $in) (i64.const #{BASE + 0x200}) (i64.const 8)))
        (call $check (i32.eq (call $stream.cancel-read (local.get $in)) (i32.const 2))))
      (func (export "beyond") (drop (call $stream.read (i32.wrap_i64 (call $stream.new)) (i64.const #{BASE + 0x1fff9}) (i64.const 8))))
      (func (export "futures")
        (local $ends i64)
        (local.set $ends (call $future.new))
        (i64.store (i64.const #{BASE + 0x100}) (i64.const 42))
        (call $check (i32.eq (call $future.read (i32.wrap_i64 (local.get $ends)) (i64.const #{BASE + 0x200})) (i32.const -1)))
        (call $check (i32.eqz (call $future.write (i32.wrap_i64 (i64.shr_u (local.get $ends) (i64.const 32))) (i64.const #{BASE + 0x100}))))
        (call $check (i64.eq (i64.load (i64.const #{BASE + 0x200})) (i64.const 42))))
      (func (export "errors") (result i64)
        (i32.store (i64.const #{BASE + 0x100}) (i32.const 0x70616d73))
        (call $error.message (call $error.new (i64.const #{BASE + 0x100}) (i64.const 4)) (i64.const #{BASE + 0x200}))
        (i64.const #{BASE + 0x200}))
      (func $body (param i64) (global.set $seen (local.get 0)))
      (elem (table 0) (i64.const 0) func $body))
    (core instance $guest (instantiate $guest (with "" (instance
      (export "memory" (memory $memory)) (export "table" (table $table)) (export "seen" (global $threads "seen"))
      (export "stream.new" (func $stream.new)) (export "stream.read" (func $stream.read)) (export "stream.write" (func $stream.write))
      (export "stream.cancel-read" (func $stream.cancel-read))
      (export "future.new" (func $future.new)) (export "future.read" (func $future.read)) (export "future.write" (func $future.write))
      (export "set.new" (func $set.new)) (export "set.wait" (func $set.wait)) (export "set.poll" (func $set.poll)) (export "join" (func $join))
      (export "error.new" (func $error.new)) (export "error.message" (func $error.message))))))
    (core module $starter
      (import "" "seen" (global $seen (mut i64)))
      (import "" "new" (func $new (param i64 i64) (result i32)))
      (import "" "switch" (func $switch (param i32) (result i32)))
      (func (export "threads") (result i64)
        (drop (call $switch (call $new (i64.const 0) (i64.const 0x123456789a))))
        (global.get $seen)))
    (core instance $starter (instantiate $starter (with "" (instance
      (export "seen" (global $threads "seen")) (export "new" (func $thread.new)) (export "switch" (func $thread.switch))))))
    (func (export "streams") async (canon lift (core func $guest "streams")))
    (func (export "beyond") async (canon lift (core func $guest "beyond")))
    (func (export "futures") async (canon lift (core func $guest "futures")))
    (func (export "errors") (result string) (canon lift (core func $guest "errors") (memory $memory)))
    (func (export "threads") async (result u64) (canon lift (core func $starter "threads"))))
  WAT

describe "Components with 64-bit memories" do
  compiled = Component.load(Component::Binary::Encoder.encode(Component::Text::Parser.parse(WAT)))
  instantiate = -> { Component::Linker.new.instantiate(Component::Store.new(Awsm::Runtime::ExecutionLimits.new(max_memory_pages: 65_600_u64)), compiled) }

  {"streams", "futures"}.each do |name|
    it "copy through #{name}, and wait for that" do
      instantiate.call.call(name).should be_nil
    end
  end

  it "cannot copy to addresses that they do not have" do
    expect_raises(Awsm::Error::Trap) { instantiate.call.call("beyond") }
  end

  it "read messages of errors" do
    instantiate.call.call("errors").should eq "smap"
  end

  it "start threads from tables with 64-bit indices" do
    instantiate.call.call("threads").should eq 0x123456789a_u64
  end
end
