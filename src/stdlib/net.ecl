### module net
(: "TCP listeners and connections. A program may request any local IP literal and any port number,
    subject to operating-system restrictions and runtime resource limits. Port number zero requests
    an ephemeral port. Names are never resolved. An IPv4-mapped IPv6 literal is normalized to IPv4.
    Binding uses address reuse, so a closed connection in `TIME_WAIT` does not prevent binding the
    address again. However, two live listeners cannot hold the same address and port.

    An accept occupies its operation lane, which serves accepts in the order they arrive, until it
    completes or is cancelled. Address queries use a separate control lane.

    A task scope owns each listener and each connection. Keeping a port value or sending it to
    another task shares its use; only `@give` transfers ownership. A newly accepted connection
    remains provisionally owned by its exchange until `port.result` transfers it to the receiving
    task scope. If that transfer fails, the exchange keeps provisional ownership, and closing the
    unclaimed exchange closes the connection. An accepted connection is independent of its listener,
    and it stays open after the listener closes. When a task scope closes, it aborts its resources
    and waits until their socket cleanup has finished, even if copies of the port values are stored
    elsewhere.

    A listener takes a connection from the kernel backlog only while an accept is active and
    connection capacity is available. When the connection capacity is full, an accept parks until a
    connection closes, and a waiting accept does not hold a connection slot. The resource's
    operation capacity also bounds how many operations may be admitted, and further callers park.
    Competing accepts receive distinct connections; a connection is never delivered to more than one
    of them. A peer that aborts before it is accepted is skipped. The runtime does not retry a
    failed operation or reopen a failed resource.

    The byte endpoints carry exact integer bytes in `0...255`, and they do not decode text. Only one
    read may be pending on an endpoint at a time. Writes are performed in the order they begin, and
    each call's bytes stay contiguous while the bounded queue makes writers wait. `port.finish` on
    `net.output` rejects new writers. After the accepted writes and the queued bytes have been sent,
    it sends the end of output, and the input direction remains readable. Framing, TLS, encoding,
    and protocol limits are the responsibility of libraries. To apply a deadline, combine tasks with
    `task.await-for`, cancellation, and waiting for the task to finish.")
(
 ### def listen
 (config -- listener :
  "Bind a TCP listener. The configuration has exactly these two symbol-keyed fields, and neither has
   a default:
   - `` `address ``: an IPv4 or IPv6 literal string without IPv6 brackets, such as `\"127.0.0.1\"`,
     `\"::1\"`, `\"0.0.0.0\"`, or `\"::\"`.
   - `` `port ``: an integer in `0...65535`, such as `8080`; `0` requests an ephemeral port.

   A loopback address accepts local connections. The wildcard addresses `\"0.0.0.0\"` and `\"::\"`
   bind the available interfaces of their address family, subject to operating-system restrictions.
   Hostnames are not resolved, so do not use a hostname such as `\"localhost\"`, a URL, or an
   address with an embedded port. Backlog and buffer capacities are runtime limits, not
   configuration fields. After binding port 0, read the assigned port with `net.local-address`.

   The returned listener is already listening, and the calling task scope owns it. Use `net.accept`
   to accept connections. `port.shutdown` on a listener closes its socket and stops accepting, and
   the accepts already in progress end with `` `io `` or `` `cancelled ``. `port.shutdown` on a
   connection delivers the accepted writes to the kernel before it closes the socket, which does not
   prove that the peer received them. `port.close` closes abortively, and closing again has no
   effect. A configuration that is not a dictionary, or a field of the wrong type, raises `` `type
   ``. A missing or unknown field, an invalid literal or port, or exhausted listener capacity raises
   `` `domain ``. The structured-value limits of `port` also apply. A host bind or listen failure
   raises `` `io ``. A configuration failure includes the requested address, port, and reason where
   they are available; a controller or lifecycle failure reports the ordinary error kind and
   message.

   This module provides listeners and accepted TCP connections, and it has no word for outbound
   connections. TCP is a byte stream: a read can return fewer bytes than requested, or combine data
   from several writes by the peer. Supply framing in the application, and assemble complete UTF-8
   sequences before calling `chars`. For a write-side half-close that keeps the connection readable,
   use `dup net.output port.finish`.")
 (net.core.listener swap port.open) `listen def

 ### def accept
 (listener -- connection :
  "Wait for a peer, and claim the accepted connection for the calling task scope. An accepted
   connection remains usable after its listener closes. When the host connection capacity is full,
   `accept` waits until a slot is free. Competing accepts receive distinct connections. A value that
   is not a listener raises `` `type ``. An abortive close of the listener, such as `port.close`,
   cancels the accepts in progress; `port.shutdown` may instead make them raise `` `io `` for the
   closed backend. A new call after the listener has closed raises `` `io ``. Socket or buffer
   exhaustion and host failures raise `` `io ``. Cancelling an accept closes any connection that the
   exchange still owns provisionally, so no connection is lost before delivery. A completed exchange
   keeps its own result and its own cleanup, independently of the listener.")
 (net.core.accept [] port.call) `accept def

 ### def local-address
 (resource -- address :
  "Return `{address string port int}` for an open listener or connection. An IPv4 address is
   dotted-quad text, and an IPv6 address is RFC 5952 text without brackets. A listener bound to port
   0 reports its assigned port. A connection accepted through a wildcard listener reports its actual
   local address. A resource of the wrong kind raises `` `type ``; a closed resource or a backend
   failure raises `` `io ``.")
 (net.core.local-address [] port.call) `local-address def

 ### def peer-address
 (connection -- address :
  "Return the peer's address of an open connection, in the same `{address string port int}` shape
   and canonical text as `net.local-address`. A listener has no peer. A value that is not a
   connection raises `` `type ``; a closed connection or a backend failure raises `` `io ``.")
 (net.core.peer-address [] port.call) `peer-address def

 ### def input
 (connection -- stream :
  "Return the connection's receiving direction as a readable byte stream for `stream.read`,
   `stream.read-line`, `stream.read-all`, and the `io` readers. Each call returns a new borrowed
   endpoint value for the same socket. A line reader's read-ahead belongs to the endpoint value, so
   read all lines through one value. The stream closes with the connection.")
 (net.core.input port.endpoint) `input def

 ### def output
 (connection -- stream :
  "Return the connection's sending direction as a writable byte stream for `stream.write` and
   `port.finish`. Finishing the stream sends the end of output after the accepted writes have been
   sent, and the input direction stays readable. Each call returns a new borrowed endpoint value for
   the same socket, and the stream closes with the connection.")
 (net.core.output port.endpoint) `output def

 ### def read
 (connection max -- bytes :
  "Read at most `max` bytes, where `max` is a positive integer. The host receive capacity also
   limits the read. The read parks when no data is ready. A short read is normal and does not mark a
   message boundary. The result is a list of integers in `0...255`, or `[]` only at the end of
   input, and every later read also returns `[]`. A value of the wrong kind, or a `max` that is not
   an integer, raises `` `type ``; a `max` that is not positive raises `` `domain ``; an overlapping
   read raises `` `contract ``. Bytes already buffered are returned before a transport failure
   raises `` `io ``. An abortive close may discard buffered bytes. No text is decoded, so use
   `chars` only on complete UTF-8 sequences.")
 (swap input swap stream.read) `read def

 ### def write
 (connection bytes -- :
  "Queue `bytes`, a complete list of integers in `0...255`, for sending. Writes are served in the
   order they begin, and a write parks while the bounded queue is full. Each call's bytes stay
   contiguous, but TCP does not preserve message boundaries. Convert a string explicitly with
   `bytes`. A value that is not a list, or a string, raises `` `type ``; an element outside
   `0...255` raises `` `domain ``; finished output, a closed connection, a peer reset, or another
   transport failure raises `` `io ``. When `write` returns, the bytes have been accepted. That is
   separate from delivery, from the end of output, and from resource cleanup, and it does not prove
   that the peer received them. To send the end of output and keep reading input, use `net.output
   port.finish`.")
 (swap output swap stream.write) `write def
) `net @defm
