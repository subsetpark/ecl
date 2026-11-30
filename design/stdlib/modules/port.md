## port

#### Operations

| Word | Effect | Contract |
|---|---|---|
| `port.open` | `( factory config -- resource )` | Initialize a resource and transfer it to the calling task scope. If initialization fails, the word waits until the resource's cleanup has finished before it raises. |
| `port.begin` | `( resource operation request -- exchange )` | Begin a registered operation on its declared operation lane, which serves operations in the order they arrive. The word parks while the lane's capacity is full. |
| `port.call` | `( resource operation request -- value )` | Begin an operation, claim its result, and close the exchange. Use it only when the operation needs no streaming input or output. |
| `port.endpoint` | `( source selector -- endpoint )` | Return a borrowed endpoint for one direction. The resource must support the endpoint, or the exchange's operation must permit it. Registered byte endpoints and message endpoints are supported, and a byte endpoint is a stream for the `stream` words. |
| `port.send` | `( sender message -- )` | Queue one complete structured message: the whole message is queued, or none of it is. The word parks while the queue is full. An empty value is a valid message. |
| `port.receive` | `( receiver -- event )` | Return `{kind message value value}` or `{kind eof}`. A receive that overlaps another receive on the same endpoint raises `` `contract ``. |
| `port.finish` | `( endpoint -- )` | Finish a writable byte endpoint or a message sender. After the accepted writes or sends are delivered, its reader reads the end of input or receives `{kind eof}`. Finishing it again has no effect, and a later write or send raises `` `io ``. |
| `port.await` | `( exchange -- )` | Wait for successful completion, or raise the terminal error. The word may be repeated, and it does not drain output. |
| `port.result` | `( exchange -- value )` | Wait, and claim the terminal result. A result can be claimed once; a later claim of a successful result raises `` `contract ``. |
| `port.cancel` | `( exchange -- )` | Request cancellation; requesting it again has no effect. Completion can still be awaited, and it happens only after the controller returns. |
| `port.shutdown` | `( resource -- )` | Stop accepting new operations, perform the kind's registered graceful shutdown, and wait until cleanup has finished. A resource whose kind has no graceful shutdown raises `` `domain ``. A repeated call has the same outcome. |
| `port.close` | `( resource-or-exchange -- )` | Abort, and wait until cleanup has finished. Closing any resource or exchange again has no effect. |
