# Conformance

Runs the test suite of the [Component Model specification](https://github.com/WebAssembly/component-model/tree/main/test) against the decoder, validator, encoder and runtime.

```bash
crystal build conformance/wast_runner.cr -o wast_runner
python3 conformance/run.py ./wast_runner
python3 conformance/run.py ./wast_runner --reencode
```

This needs `wasm-tools` 1.264.0 and fetches the suite at a pinned commit.

- Valid components must decode and validate, and instantiate where the suite says so.
- Malformed and invalid ones must be rejected with `Awsm::Error::ParseError` and `Awsm::Error::ValidationError` respectively. The wording of these errors is not compared.
- `assert_return` and `assert_trap` run. Trap messages must contain the text that the suite expects.
- With `--reencode`, all of this happens with components that were decoded and encoded again, and `wasm-tools validate` must accept them.

A run fails unless what fails is exactly what `known_failures.txt` lists. After a fix, update the list with `--update`.
