require "../../spec_helper"

# Starts reading a file, gives up at once, and closes the file.
private GIVES_UP = Awsm::Component.load(Awsm::Component::Text::Parser.parse(<<-WAT))
  (component
    (import "file" (type $file (sub resource)))
    (import "open" (func $open (result (own $file))))
    (import "read" (func $read async (param "file" (borrow $file)) (result u32)))
    (import "pause" (func $pause))
    (core module $memory (memory (export "memory") 1))
    (core instance $memory (instantiate $memory))
    (core module $program
      (import "" "open" (func $open (result i32)))
      (import "" "read" (func $read (param i32 i32) (result i32)))
      (import "" "pause" (func $pause))
      (import "" "cancel" (func $cancel (param i32) (result i32)))
      (import "" "drop-call" (func $drop-call (param i32)))
      (import "" "drop-file" (func $drop-file (param i32)))
      (func (export "run") (result i32)
        (local $file i32) (local $call i32) (local $state i32)
        (local.set $file (call $open))
        (local.set $call (i32.shr_u (call $read (local.get $file) (i32.const 0)) (i32.const 4)))
        (call $pause)
        (local.set $state (call $cancel (local.get $call)))
        (call $drop-call (local.get $call))
        (call $drop-file (local.get $file))
        (local.get $state)))
    (core func $open (canon lower (func $open)))
    (core func $read (canon lower (func $read) async (memory (core memory $memory "memory"))))
    (core func $pause (canon lower (func $pause)))
    (core func $cancel (canon subtask.cancel))
    (core func $drop-call (canon subtask.drop))
    (core func $drop-file (canon resource.drop $file))
    (core instance $program (instantiate $program (with "" (instance
      (export "open" (func $open))
      (export "read" (func $read))
      (export "pause" (func $pause))
      (export "cancel" (func $cancel))
      (export "drop-call" (func $drop-call))
      (export "drop-file" (func $drop-file))))))
    (func (export "run") (result u32) (canon lift (core func $program "run"))))
  WAT

private CANCELLED_BEFORE_RETURNED = 4_u32

# Runs the component until its call of *read* is over, too.
private def give_up(pause : -> Nil, read : Awsm::Component::HostResource(HostFile), Awsm::Component::Value -> UInt32) : Awsm::Component::Store
  store = Awsm::Component::Store.new
  file = HostFile.new("a")
  files = Awsm::Component::HostResource(HostFile).new("file", &.closed=(true))
  linker = Awsm::Component::Linker.new
  linker.resource("file", files)
  linker.func("open") { |_, _| files.own(file) }
  linker.func("pause") { |_, _| pause.call; nil }
  linker.concurrent_func("read") { |_, args| read.call(files, args[0]) }
  linker.instantiate(store, GIVES_UP).call("run").should eq CANCELLED_BEFORE_RETURNED
  file.closed.should be_true
  limit = Time.instant + 5.seconds
  while store.host_operations > 0 && Time.instant < limit
    sleep 1.millisecond
  end
  store.host_operations.should eq 0
  store
end

describe "Calls that the guest cancels" do
  it "do not start afterwards" do
    started = false
    # Without other threads, the call has no chance to start before it is cancelled.
    store = give_up(-> { }, ->(files : Awsm::Component::HostResource(HostFile), file : Awsm::Component::Value) do
      started = true
      files.get(file).name.bytesize.to_u32
    end)
    {% unless flag?(:mt) %} started.should be_false {% end %}
    store.locked_down?.should be_false
  end

  it "may find their handles gone" do
    waiting = Channel(Nil).new
    store = give_up(-> { waiting.receive }, ->(files : Awsm::Component::HostResource(HostFile), file : Awsm::Component::Value) do
      waiting.send(nil)
      sleep 20.milliseconds
      files.get(file).name.bytesize.to_u32
    end)
    store.locked_down?.should be_false
  end

  it "still report other failures" do
    waiting = Channel(Nil).new
    store = give_up(-> { waiting.receive }, ->(_files : Awsm::Component::HostResource(HostFile), _file : Awsm::Component::Value) do
      waiting.send(nil)
      sleep 20.milliseconds
      raise IO::Error.new("disk on fire")
      0_u32
    end)
    store.locked_down?.should be_true
  end
end
