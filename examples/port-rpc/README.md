# Native requests and opaque ECL replies

This example runs the deterministic ABI v5 conformance fixture. It receives
two native requests with an interleaved notification, then replies in reverse
order. Each request contains an opaque sender, so ECL code never receives an
operation number, a native pointer, or a descriptor.

From the repository root:

```sh
timeout 300 zig build native-fixture < /dev/null
timeout 300 zig build < /dev/null
ECL_PATH="$PWD/zig-out/native-fixture" timeout 30 ./zig-out/bin/ecl examples/port-rpc/main.ecl < /dev/null
```

Expected output:

```text
{'notification 7}
[2 20]
[1 10]
42
```

The child task owns both the resource and the exchange. When the task scope
exits, it joins cleanup, even if handling a request fails. The explicit closes
demonstrate the normal completion path. The program claims the exchange's
terminal result once, after it has consumed the replies. Waiting for
completion does not drain messages.

The native side is the `rpc` operation in
[the SDK fixture](../../test/native/ports.zig). It constructs requests with
`MessageBuilder`, adds reply senders with `replyEndpoint`, and receives
responses through `Controller`. That protocol defines how replies are
correlated with requests and in what order they arrive. Cancellation
interrupts blocked transport, and the controller must acknowledge the
cancellation before the lane is reused.

This is a conformance example, not a production RPC library.
