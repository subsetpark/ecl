# Opaque native buffers and deferred work

This deterministic ABI v5 fixture creates an opaque eight-byte buffer that
depends on a device. A native worker computes the buffer's checksum only after
a separate controller lane permits completion. Positioned updates are
registered operations. Cancellation interrupts the worker, joins it, and
acknowledges that the compute lane can be reused. Device cleanup joins the
backend work of every dependent buffer.

From the repository root:

```sh
timeout 300 zig build native-fixture < /dev/null
timeout 300 zig build < /dev/null
ECL_PATH="$PWD/zig-out/native-fixture" timeout 30 ./zig-out/bin/ecl examples/port-device/main.ecl < /dev/null
```

Expected output:

```text
[1 1 0]
30
[1 0 1]
'cancelled
[1 0 1]
```

Device status reports the number of live buffers, outstanding native
workers, and completed computations. A program can wait for completion more
than once, but only one claim of the result succeeds. Transferring a buffer to
another task keeps its dependency on the device. Native workers hold borrowed
references to backend state, and they receive no ECL values and no access to
the interpreter. The [SDK fixture](../../test/native/ports.zig) uses an
ordinary native thread, so it does not require accelerator hardware, and it
does not expose mapped buffer memory.
