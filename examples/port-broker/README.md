# Delivery capabilities and explicit redelivery

This deterministic native fixture delivers an empty message payload with an
opaque acknowledgement capability. Redelivery is an explicit registered
operation. It creates a new delivery and invalidates acknowledgement through
the earlier capability. Only one acknowledgement succeeds, even when tasks
compete to acknowledge. Neither receiving a message nor completing its exchange
acknowledges the message.

From the repository root:

```sh
timeout 300 zig build native-fixture < /dev/null
timeout 300 zig build < /dev/null
ECL_PATH="$PWD/zig-out/native-fixture" timeout 30 ./zig-out/bin/ecl examples/port-broker/main.ecl < /dev/null
```

Expected output:

```text
0
'contract
{'id 1 'attempt 2}
2
('acknowledged 2 1)
```

The status list contains the acknowledgement state, the attempt number, and
the number of live deliveries. Discarding an unread message closes its
provisional delivery resource, and it does not cause redelivery. Closing the
broker joins the cleanup of dependent deliveries, even when another task owns
a delivery.

The [native fixture](../../test/native/ports.zig) owns the acknowledgement
and attempt state, and a mutex protects that state. The fixture accesses the
state through the SDK's typed borrowed reference to a delivery's parent. ECL
code receives only port capabilities and structured data. This example models a
broker protocol, and it does not connect to a production broker.
