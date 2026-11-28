### module port
(: "Words that open host resources and run operations on them. A library exports its factories,
    operation selectors, and endpoint selectors as opaque `` `port `` values in ordinary bindings.
    Each lookup of the same binding returns the same port value. A selector belongs to the module
    instance that issued it and to one resource kind. Using a selector with a resource of another
    kind, or using the wrong kind of port where a selector is expected, raises `` `type ``.
    Factories and selectors are borrowed: no task scope owns them, so `@give` cannot transfer them.

    An exchange is an opaque `` `port `` value for one running operation, and a task scope owns it.
    An exchange outlives the invocation that created it. Keeping the exchange value or sending it to
    another task shares its use; only `@give` transfers its ownership. When the owning task scope
    exits, the exchange aborts its outstanding work, and the exit waits until the exchange's
    cancellation cleanup has finished.

    A result or a message may contain new child resources. Those children remain provisionally owned
    until `port.result` or `port.receive` succeeds. A successful claim transfers all of the attached
    children to the receiving task scope at once. If that transfer fails, the result or message
    keeps its children, and their owners do not change. Discarding an unclaimed result or a queued
    message closes its provisional children, and the exchange's cleanup waits until those children
    have been destroyed. A port that already had an owner before it was attached shares its use and
    keeps its owner. Each child declares whether it depends on the parent that issued it. Closing a
    parent closes its dependent children and waits for them, even after `@give` has moved them. An
    independent child remains usable in the task scope that received it. A closed child remains an
    opaque value that keeps its identity.

    For a TCP listener, `port.shutdown` closes the listener. For a TCP connection, `port.shutdown`
    first delivers the writes that the connection has accepted, and then it closes the socket. A
    connection that a listener accepted remains open when the listener closes. `port.close` may
    discard connection bytes that are still queued. Both words wait until the socket's cleanup has
    finished. For a process, `port.shutdown` requests termination of the process group, escalating
    as the host's policy specifies, and `port.close` requests that the process group be killed at
    once. Both words wait until the process cleanup has finished, including any pipe transfer that
    is blocked. A process wait exchange that has completed remains observable after the resource
    closes, but a new wait operation requires an open resource.

    `port.await` and `port.result` raise `` `cancelled `` for a cancelled exchange. Observing an
    exchange does not consume its result. An operation that produces only stream output has `[]` as
    its result. Finishing input, reaching the end of output, completion, and cleanup are four
    separate events. When an operation is cancelled while it runs, its operation lane becomes free
    only after the controller acknowledges the cancellation and returns. A controller that cannot
    restore a reusable state closes its resource.

    An endpoint belongs either to a resource or to one exchange. An endpoint of a resource keeps its
    direction and its buffered data after an exchange completes. Finishing that endpoint, or closing
    its resource, ends that direction. A message may contain a sender, which the recipient uses to
    reply to a request from the resource's backend. Such a sender permits only its own direction.
    The issuing library's protocol defines request identifiers, notifications, and the order of
    responses. An endpoint keeps the identity of its source, and `@give` cannot transfer an endpoint
    separately from its source. An endpoint selector of another resource kind, or a read or write in
    the wrong direction, raises `` `type ``. An endpoint that its source does not permit raises ``
    `domain ``. A program can read buffered output before the terminal failure is raised. After a
    read returns the end of input, every later read also returns the end of input, even if the
    exchange later fails or the resource is cleaned up. When the consumer of an input exits early,
    the writers that are blocked on that input wake and raise `` `io ``. Waiting for completion does
    not drain the outputs, so a program that streams independent outputs must drain them
    concurrently when the operation needs that in order to make progress.

    `port.call` is written in ECL from the other words of this module. It closes the exchange before
    it returns the result or re-raises the exchange's terminal error, and it does not change the
    resource's owner.

    A configuration or an initial request may contain integers, floats, characters, symbols, lists,
    dictionaries, and ports. An executable word, a task, or a module anywhere inside the value
    raises `` `type ``. Each value is limited to 64 KiB of scalar and text bytes, 4,096 nodes, and
    16 port occurrences. A value that exceeds a limit raises `` `overflow `` before the resource is
    initialized or the operation is accepted. Including an existing resource in a request shares its
    use and does not transfer its ownership.

    Messages and terminal results have the same limits as requests. By default, each endpoint holds
    at most 16 messages, and all endpoints of a resource share a budget of 1 MiB of message bytes. A
    message that a controller holds keeps its reserved capacity until the controller forwards it,
    returns it as a result, or discards it, so the controller can forward a message even when the
    shared budget is full. A message larger than the resource's whole byte budget raises ``
    `overflow ``. When the budget is only temporarily full, the sender parks until capacity is
    available. Receivers compete for messages: each message goes to one receiver and is not
    broadcast. If the event for a message cannot be constructed, the message stays queued. A
    receiver whose task scope has begun closing cannot consume a message or a result: the claim
    raises `` `cancelled `` and does not consume the message or result. An abortive close, by
    `port.close` or by the owning task scope exiting, discards queued messages and unclaimed
    results, and a later claim of a discarded successful result raises `` `io ``. Reading completion
    can be repeated. A port that already existed before it was placed in a message shares its use
    and keeps its owner.")
(
 `port.core [open begin endpoint send receive finish await result cancel shutdown close] import

 ### def call
 (resource operation request -- value :
  "Begin an operation, claim its result, and close the exchange. The exchange is closed before
   `call` returns the result or re-raises the exchange's error. Use `call` only when the operation
   needs no streaming input or output.")
 (begin dup (result) cons @attempt swap close result.or-raise first) `call def
) `port @defm
