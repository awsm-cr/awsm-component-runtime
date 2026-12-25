require "../../spec_helper"

describe "a component that polls" do
  it "does not keep the host's input, output and timers from finishing" do
    component = Awsm::Component.load(Awsm::Component::Text::Parser.parse(<<-WAT))
      (component
        (import "ready" (func $ready (result bool)))
        (core func $ready (canon lower (func $ready)))
        (core func $yield (canon thread.yield))
        (core module $m
          (import "" "ready" (func $ready (result i32)))
          (import "" "yield" (func $yield (result i32)))
          (func (export "run") (result i32) (local $polls i32)
            (loop $again
              (if (call $ready) (then (return (i32.const 1))))
              (drop (call $yield))
              (br_if $again (i32.lt_u (local.tee $polls (i32.add (local.get $polls) (i32.const 1))) (i32.const 1000000))))
            (i32.const 0)))
        (core instance $i (instantiate $m (with "" (instance (export "ready" (func $ready)) (export "yield" (func $yield))))))
        (func (export "run") async (result bool) (canon lift (core func $i "run"))))
      WAT
    done = Atomic(Bool).new(false)
    linker = Awsm::Component::Linker.new
    linker.func("ready") { done.get }
    instance = linker.instantiate(Awsm::Component::Store.new, component)
    spawn do
      sleep 1.millisecond
      done.set(true)
    end
    instance.call("run").should be_true
  end
end
