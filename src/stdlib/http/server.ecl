### module http.server
# A framing failure is a `` `domain `` error whose `` `data `` holds the
# `` `status `` of the response the server sends. Therefore the connection
# handler converts any such error into a minimal response, without a second
# set of error codes.
(: "HTTP/1.1 serving over `net` connections, written in ECL. The module has no authority of its own:
    `@serve` takes a listener that the program already obtained through `net.listen`, so a program
    that cannot bind cannot serve, and every socket operation is one of the `net` words. The
    parsers, the response renderer, and `route` take and return ordinary values and never use a
    connection, so they can be used and tested without a socket. Requests and responses are the
    dictionaries `http.request` and `http.response` build and read.

    A request is the dictionary `{method target path query headers body peer}`:

    - `` `method `` and `` `target `` are the first two tokens of the request line, as strings;
    - `` `path `` and `` `query `` are the target split at the first `?`, undecoded; `` `query `` is
      `\"\"` when the target has no `?`;
    - `` `headers `` is a dictionary from ASCII-lowercased header name to the list of its trimmed
      values in arrival order, so a repeated header keeps every value;
    - `` `body `` is the exact byte list `Content-Length` specifies, `[]` when the request has none;
      and
    - `` `peer `` is the peer's `address:port` formatted from `net.peer-address`, with an IPv6
      address in brackets.

    A response is the dictionary `{status headers body}` with exactly those keys: an integer status
    in `200...599`, since interim 1xx responses are not served, with an empty body when the status
    is 204, 205, or 304; a headers dictionary whose keys are strings and whose values are a string
    or a list of strings, written once per value in the given order and with the name as given; and
    a body that is a string, written as UTF-8, or a byte list. The names `content-length`,
    `connection`, and `transfer-encoding` are reserved in any letter case: the server writes
    `Content-Length` and `Connection: close` itself, and a response that contains one of them raises
    `` `domain ``. Header names must be nonempty HTTP tokens, and values may not contain CR, LF,
    NUL, or a control character other than tab, so a value built from request data cannot split the
    response.

    Framing is HTTP/1.1 with `Content-Length` bodies only. The server responds to an HTTP/1.0
    request in the same way, and only an HTTP/1.1 request must contain one `Host` header. The
    response to a HEAD request has the handler's status and headers and no body. The server responds
    to any `Transfer-Encoding` header with 411, and to a version other than `HTTP/1.1` or `HTTP/1.0`
    with 505. There is no keep-alive: every response contains `Connection: close`, and the
    connection is closed after the response has been written. TLS, chunked bodies, pipelining, and
    upgrades are the responsibility of a proxy in front of the server.

    The `@serve` configuration is a dictionary whose keys are all optional; `{}` is valid. Each
    limit is an integer greater than zero.

    - `` `max-header-bytes `` (default `32768`): the most bytes accepted before the CRLFCRLF that
      ends the head; more bytes receive a 431 response.
    - `` `max-body-bytes `` (default `1048576`): the largest `Content-Length` accepted; a larger one
      receives a 413 response before any body byte is read.
    - `` `max-in-flight `` (default `128`): the number of acceptor children, each handling one
      connection at a time.
    - `` `read-timeout-ms `` (default `10000`): the deadline for reading one whole request, head and
      body; when it expires, the server responds with 408.
    - `` `on-failure `` (default `(str io.eprint)`): a quotation `( error -- )` applied to the error
      dictionary of every request that receives a 500 response; a failure of the quotation itself is
      discarded.

    When the server cannot serve a request, it responds with a minimal `text/plain` response that
    has one of the statuses below, and then it closes the connection:

    - 400: a malformed request line; a header line without `:` or beginning with space or tab
      (obsolete folding); an HTTP/1.1 request without exactly one `Host` header of the form
      `uri-host [\":\" port]`; non-UTF-8 bytes in the head; a `Content-Length` that is not a digit
      string or whose repeated values differ; end of stream after some bytes arrived but before the
      head or the body is complete.
    - 408: `` `read-timeout-ms `` elapses while the request is being read.
    - 411: any `Transfer-Encoding` header.
    - 413: `Content-Length` exceeds `` `max-body-bytes ``.
    - 431: `` `max-header-bytes `` is exceeded before the head ends.
    - 500: the handler fails, leaves other than exactly one value, or leaves a response
      `render-response` rejects.
    - 505: a version other than `HTTP/1.1` or `HTTP/1.0`.

    A peer that connects and closes without sending a byte, or that resets or otherwise fails during
    the read or the write, is closed silently: nothing is written and `` `on-failure `` is not
    applied.

    The handler is a quotation with the contract `( request -- response )`. For each request, the
    server applies it as `[request] handler @attempt` in a fresh unit, so a handler's failure is
    data to the server, and the caller's stack never crosses the boundary. A successful handler
    leaves exactly one value, and `render-response` must accept that value. Any other outcome (a
    raised error, an empty or multi-valued result, or a malformed response) produces a 500 response,
    and the server applies the `` `on-failure `` quotation to the error dictionary. For a wrong
    result count, the error is a `` `contract `` error that reports the count. The serving unit and
    every other request in flight are unaffected. Every response the server writes, whether it is
    the handler's or the server's own, is validated in full before any byte is written.

    `@serve` serves up to `` `max-in-flight `` connections at a time, each in a child unit that owns
    its connection, so a connection is closed on every path. Beyond that bound, and at the host's
    live-connection maximum, further connections wait in the kernel backlog.

    `@serve` does not return. The serving unit ends only in two cases: when it is cancelled, and
    `@serve` raises `` `cancelled ``; or when an acceptor's `net.accept` fails, and `@serve` raises
    that error. An abortive close of the listener, such as `port.close`, cancels an accept in
    progress, while `port.shutdown` may instead make it raise `` `io `` for the closed backend. An
    accept that begins after the listener has closed raises `` `io ``. In either case, the ordinary
    task scope rules cancel every acceptor, reader, and handler child and wait for them, and every
    connection those children own is closed. The listener itself is not changed: `@serve` never
    calls `port.shutdown` on the listener it was given. The caller closes the listener explicitly or
    through its own task scope, and it may serve the listener again.")
(
 ### setp crlf
 # String literals have no `\r` escape, so the line terminator is spelled out.
 (-- string : "Return the CR LF line terminator.")
 "\u{D}\u{A}" `crlf setp

 ### defp framing-error
 (status message -- : "Raise a `domain error whose data carries the response status.")
 (|status message|
  `domain error.new message error.with-message
  `status status pair dict.from-kvs error.with-data raise) `framing-error defp

 ### defp domain-error
 (message -- error : "Build a `domain error with the message.")
 (`domain error.new swap error.with-message) `domain-error defp

 ### defp type-error
 (message -- error : "Build a `type error with the given message.")
 (`type error.new swap error.with-message) `type-error defp

 ### defp checked-string
 (value message -- value : "Return a string or raise `type with the message.")
 (|value message| value str.str? message type-error assert value) `checked-string defp

 ### defp split-target
 (target -- path query : "Split a request target at its first `?`; the query is empty when absent.")
 ("?" str.split
  dup len 1 =
  (first "")
  (dup first swap rest "?" str.join)
  if) `split-target defp

 ### defp supported-version?
 (version -- bool : "Return 1 for the two request versions the server answers.")
 (dup "HTTP/1.1" match? swap "HTTP/1.0" match? or) `supported-version? defp

 ### def parse-request-line
 (line -- request-line :
  "Parse a request line such as `\"GET /users?id=42 HTTP/1.1\"` into `{method target path query
   version}`: three space-separated tokens, with `` `path `` and `` `query `` the target split at
   its first `?`, undecoded, and `` `query `` `\"\"` when there is no `?`. Any other token count
   raises `` `domain `` with `` `data {status 400} ``, and a version other than `HTTP/1.1` or
   `HTTP/1.0` raises `` `domain `` with `` `data {status 505} ``. A value that is not a string
   raises `` `type ``.")
 ("http.server.parse-request-line expects a string" checked-string
  " " str.split
  dup len 3 = () (400 "malformed request line" framing-error) if
  dup 2 at supported-version? () (505 "unsupported HTTP version" framing-error) if
  (|tokens| tokens 0 at tokens 1 at tokens 1 at split-target tokens 2 at) apply
  (|method target path query version|
   `method method `target target `path path `query query `version version 10 pack dict.from-kvs)
  apply) `parse-request-line def

 ### defp blank?
 (char -- bool : "Return 1 for a space or horizontal tab.")
 (dup \space = swap \tab = or) `blank? defp

 ### defp header-line
 (headers line -- headers :
  "Fold one `name: value` line into the dict of lowercased names to value lists.")
 (dup len 0 = (400 "malformed header line" framing-error) when
  dup first blank? (400 "obsolete line folding" framing-error) when
  dup ":" str.contains? (400 "malformed header line" framing-error) unless
  dup ":" str.index-of
  (|line index| line index take line index 1 + drop str.trim) apply
  swap dup str.lower swap dup str.trim match? (400 "malformed header name" framing-error) unless
  dup len 0 = (400 "malformed header name" framing-error) when
  dup (blank?) any? (400 "malformed header name" framing-error) when
  swap
  (|headers name value| headers name value wrap value (append) cons dict.update-or) apply)
 `header-line defp

 ### def parse-headers
 (lines -- headers :
  "Fold a list of header-line strings into a dictionary from ASCII-lowercased name to the list of
   its values in arrival order, so `(\"Host: a\" \"host: b\")` yields `{\"host\" (\"a\" \"b\")}`.
   The name is the text before the first `:`, and the value is the rest with surrounding ASCII
   whitespace removed. `()` returns `{}`. A line that has no `:`, has an empty name or a name that
   contains whitespace, or begins with a space or tab (obsolete line folding) raises `` `domain ``
   with `` `data {status 400} ``. A value that is not a list, or a line that is not a string, raises
   `` `type ``.")
 (dup type `list match? "http.server.parse-headers expects a list of header lines" type-error assert
  dup (str.str?) all? "http.server.parse-headers expects every header line to be a string"
  type-error assert
  {} swap (header-line) fold) `parse-headers def

 ### defp digit?
 (char -- bool : "Return 1 for an ASCII decimal digit.")
 (dup \0 >= swap \9 <= and) `digit? defp

 ### defp decimal?
 (text -- bool : "Return 1 for a nonempty string of ASCII digits.")
 (dup len 0 > swap (digit?) all? and) `decimal? defp

 ### defp strip-zeros
 (digits -- digits : "Remove leading zeros from a digit string, keeping at least one digit.")
 (dup (\0 = not) each where dup len 0 = (pop dup len 1 - drop) (first drop) if) `strip-zeros defp

 ### defp representable?
 (digits -- bool : "Return 1 when a zero-stripped digit string fits a signed 64-bit int.")
 (dup len 19 < (pop 1) (dup len 19 = ("9223372036854775807" cmp 1 <) (pop 0) if) if)
 `representable? defp

 ### def content-length
 (headers -- length :
  "Return the request body length specified by a headers dictionary as `parse-headers` builds it:
   `0` when `content-length` is absent, otherwise the integer every occurrence spells, leading zeros
   allowed, so `{\"content-length\" (\"5\")}` returns 5. A value that is not a nonempty string of
   decimal digits, or repeated values that differ, raise `` `domain `` with `` `data {status 400}
   ``. A value too large for a 64-bit integer exceeds every body limit, so it raises `` `domain ``
   with `` `data {status 413} ``. A value that is not a dictionary raises `` `type ``.")
 (dup type `dict match? "http.server.content-length expects a header dict" type-error assert
  "content-length" [] dict.get
  dup len 0 =
  (pop 0)
  (dup first dup decimal? () (400 "malformed Content-Length" framing-error) if
   swap over (match?) cons all? () (400 "conflicting Content-Length values" framing-error) if
   strip-zeros dup representable? ()
   (413 "Content-Length exceeds the representable range" framing-error) if
   int)
  if) `content-length def

 ### defp reason
 (status -- text : "Return the reason phrase for a known status code, or the empty string.")
 ([200 ("OK")
   201 ("Created")
   204 ("No Content")
   301 ("Moved Permanently")
   302 ("Found")
   304 ("Not Modified")
   400 ("Bad Request")
   401 ("Unauthorized")
   403 ("Forbidden")
   404 ("Not Found")
   405 ("Method Not Allowed")
   408 ("Request Timeout")
   411 ("Length Required")
   413 ("Content Too Large")
   431 ("Request Header Fields Too Large")
   500 ("Internal Server Error")
   503 ("Service Unavailable")
   505 ("HTTP Version Not Supported")
   (pop "")]
  case) `reason defp

 ### defp reserved-header?
 (name -- bool : "Return 1 for a header the server writes itself.")
 (str.lower
  dup "content-length" match? over "connection" match? or swap "transfer-encoding" match? or)
 `reserved-header? defp

 ### defp token-char?
 (char -- bool :
  "Return 1 for an HTTP token character: a letter, digit, or one of !#$%&'*+-.^_`|~.")
 (dup digit?
  over dup \a >= swap \z <= and or
  over dup \A >= swap \Z <= and or
  swap "!#$%&'*+-.^_`|~" in? or) `token-char? defp

 ### defp token?
 (name -- bool : "Return 1 for a nonempty string of HTTP token characters.")
 (dup str.str? (dup len 0 > swap (token-char?) all? and) (pop 0) if) `token? defp

 ### defp field-char?
 (char -- bool :
  "Return 1 for a character allowed in a header value: tab, or anything from space up that is not
   DEL.")
 (dup \tab = swap dup \space >= swap 127 char = not and or) `field-char? defp

 ### defp field-value?
 (value -- bool : "Return 1 for a string whose every character may appear in a header value.")
 (dup str.str? ((field-char?) all?) (pop 0) if) `field-value? defp

 ### defp header-values?
 (value -- bool : "Return 1 for a header value or a list of them.")
 (dup str.str? (field-value?) (dup type `list match? ((field-value?) all?) (pop 0) if) if)
 `header-values? defp

 ### defp checked-header
 (pair -- :
  "Validate one [name values] header entry: a token name that is not reserved and clean values.")
 (dup first token? "http.server response header names must be nonempty HTTP tokens" domain-error
  assert
  dup first reserved-header? not
  "http.server response may not set content-length, connection, or transfer-encoding" domain-error
  assert
  1 at header-values?
  "http.server response header values must be strings without CR, LF, NUL, or control characters, or lists of them"
  domain-error assert) `checked-header defp

 ### defp byte?
 (value -- bool : "Return 1 for an int in 0...255.")
 (dup type `int match? (dup 0 >= swap 255 <= and) (pop 0) if) `byte? defp

 ### defp body?
 (value -- bool : "Return 1 for a string or a byte list.")
 (dup str.str? (pop 1) (dup type `list match? ((byte?) all?) (pop 0) if) if) `body? defp

 ### defp checked-response
 (response -- response : "Validate a response dict in full before anything is written.")
 (dup type `dict match? "http.server response must be a dict" type-error assert
  dup [status headers body] dict.keys-exactly?
  "http.server response needs exactly `status, `headers, and `body" domain-error assert
  dup `status at dup type `int match? (dup 200 >= swap 599 <= and) (pop 0) if
  "http.server response status must be an int in 200...599; interim 1xx responses are not served"
  domain-error assert
  dup `headers at dup type `dict match? "http.server response headers must be a dict" domain-error
  assert
  dict.pairs (checked-header) for
  dup `body at body? "http.server response body must be a string or a byte list" domain-error assert
  dup `status at [204 205 304] in? not over `body at len 0 = or
  "http.server response with status 204, 205, or 304 must have an empty body" domain-error assert)
 `checked-response defp

 ### defp header-lines
 (headers -- lines : "Render one `name: value` line per header value.")
 (dict.pairs
  (dup first swap 1 at dup str.str? (wrap) () if
   swap ": " cat (swap cat) cons each)
  each
  raze) `header-lines defp

 ### defp body-bytes
 (body -- bytes : "Encode a string body as UTF-8; a byte list is returned unchanged.")
 (dup str.str? (bytes) () if) `body-bytes defp

 ### def render-response
 (response -- bytes :
  "Validate a response dictionary in full and return the exact bytes the server writes for it:
   `HTTP/1.1 <status> <reason>` CRLF, one `name: value` line per header value in the given order
   with the name as given, so `{\"set-cookie\" (\"a=1\" \"b=2\")}` writes two lines,
   `Content-Length: <n>` CRLF (omitted for 204 and 304, whose length is not the empty body's),
   `Connection: close` CRLF, CRLF, then the body bytes, a string written as UTF-8. The reason phrase
   comes from a fixed table covering 200, 201, 204, 301, 302, 304, 400, 401, 403, 404, 405, 408,
   411, 413, 431, 500, 503, and 505 and is empty for any other status, with the space before it
   always written. Every byte the server writes has passed this word.

   A value that is not a dictionary raises `` `type ``. Each of the following raises `` `domain ``:
   keys other than exactly `` `status ``, `` `headers ``, and `` `body ``; a status that is not an
   integer in `200...599`, since interim 1xx responses are not served; a nonempty body with status
   204, 205, or 304; a headers value that is not a dictionary; a header name that is not a nonempty
   string of HTTP token characters; a header value that is neither a string nor a list of strings,
   or that contains CR, LF, NUL, or a control character other than tab; a header whose lowercased
   name is `content-length`, `connection`, or `transfer-encoding`; and a body that is neither a
   string nor a list of integers in `0...255`.")
 (checked-response
  (|response|
   response `body at body-bytes
   response `status at dup reason pair "HTTP/1.1 {} {}" str.format
   response `headers at header-lines cons
   response `status at [204 304] in? (over len wrap "Content-Length: {}" str.format append) unless
   "Connection: close" append "" append "" append
   crlf str.join bytes swap cat)
  apply) `render-response def

 ### defp checked-route
 (row -- : "Validate one [method pattern handler] route row.")
 (dup type `list match? "http.server.route expects [method pattern handler] rows" type-error assert
  dup len 3 = `shape error.new "http.server.route rows have exactly three elements"
  error.with-message assert
  dup 0 at str.str? "http.server.route methods must be strings" type-error assert
  dup 1 at str.str? "http.server.route patterns must be strings" type-error assert
  2 at type `list match? "http.server.route handlers must be quotations" type-error assert)
 `checked-route defp

 ### defp segment-ok?
 (pair -- bool : "Return 1 when a [path-segment pattern-segment] pair matches.")
 (dup first swap 1 at
  (|actual expected| expected ":" str.starts? actual len 0 > and actual expected match? or) apply)
 `segment-ok? defp

 ### defp match-pattern
 (path pattern -- bool params :
  "Match a slash path against a pattern; params bind `:name` segments.")
 ("/" str.split swap "/" str.split swap
  dup2 len swap len =
  (zip dup (segment-ok?) all? swap (1 at ":" str.starts?) filter (dup 1 at 1 drop swap first pair)
   each
   dict.from-pairs)
  (pop pop 0 {})
  if) `match-pattern defp

 ### defp route-matches
 (routes path -- rows : "Return the rows whose pattern matches the path.")
 ((|row path| path row 1 at match-pattern pop) cons filter) `route-matches defp

 ### def route
 (request routes -- response :
  "Dispatch a request over a list of `[method pattern handler]` rows. The method is a string
   compared exactly against the request's `` `method ``. A pattern is a slash path such as
   `\"/users/:id\"` whose segments must equal the request's `` `path `` segments one for one, except
   that a segment beginning with `:` binds any nonempty path segment under its name in a string
   dictionary. The first row whose pattern and method both match has the request, with `` `params ``
   set to that dictionary, passed to its handler, which is applied inline with the contract `(
   request -- response )`. Middleware is composition: wrap the handler quotation with `cat`.

   When some pattern matches but no matching row's method does, the result is `405 \"method not
   allowed\" text` with an `allow` header joining the matching rows' methods with `,`; when no
   pattern matches, the result is `http.response.not-found`. Every row is checked before any
   comparison: a routes value that is not a list raises `` `type ``; a row that is not a list of
   three elements raises `` `shape ``; and a method or pattern that is not a string, or a handler
   that is not a quotation, raises `` `type ``.")
 (dup type `list match? "http.server.route expects a list of rows" type-error assert
  dup (checked-route) for
  over `path at route-matches
  dup len 0 =
  (pop pop http.response.not-found)
  (over `method at over swap (|row method| row 0 at method match?) cons filter
   dup len 0 =
   (pop (0 at) each ", " str.join "allow" swap wrap pair dict.from-kvs
    405 "method not allowed" http.response.text swap over `headers at swap dict.merge `headers swap
    put nip)
   (nip first over `path at over 1 at match-pattern nip
    (|request row params| request `params params put row 2 at apply)
    apply)
   if)
  if) `route def

 ### defp default-config
 (-- config : "Return the serving configuration with every limit at its default.")
 ({max-header-bytes 32768
   max-body-bytes 1048576
   max-in-flight 128
   read-timeout-ms 10000
   on-failure (str io.eprint)}) `default-config defp

 ### defp config-keys
 (-- keys : "Return the recognized configuration keys.")
 ([max-header-bytes max-body-bytes max-in-flight read-timeout-ms on-failure]) `config-keys defp

 ### defp config-entry-problem
 (pair -- problem :
  "Classify one configuration entry as `ok, `unknown-key, `wrong-type, or `out-of-range.")
 (dup first config-keys in? not
  (pop `unknown-key)
  (dup first `on-failure match?
   (1 at type `list match? (`ok) (`wrong-type) if)
   (1 at dup type `int match? (0 > (`ok) (`out-of-range) if) (pop `wrong-type) if)
   if)
  if) `config-entry-problem defp

 ### defp checked-config
 (config -- config : "Validate a serving configuration and fill in the defaults.")
 (dup type `dict match? "http.server.@serve expects a configuration dict" type-error assert
  dup dict.pairs (config-entry-problem) each
  dup (`unknown-key match?) any? not
  "http.server.@serve configuration accepts only `max-header-bytes, `max-body-bytes, `max-in-flight, `read-timeout-ms, and `on-failure"
  domain-error assert
  dup (`wrong-type match?) any? not
  "http.server.@serve limits must be ints and `on-failure a quotation" type-error assert
  (`out-of-range match?) any? not
  "http.server.@serve limits must be greater than zero" domain-error assert
  default-config swap dict.merge) `checked-config defp

 ### defp peer-text
 (address -- text : "Format {address port} as address:port, bracketing an IPv6 address.")
 (dup `address at dup ":" str.contains? ("[" swap cat "]" cat) () if
  swap `port at pair "{}:{}" str.format) `peer-text defp

 ### defp peer-gone
 (-- : "Raise the `io error that marks a peer which sent nothing before closing.")
 (`io error.new "peer closed before sending a request" error.with-message raise) `peer-gone defp

 ### defp head-end
 (bytes -- index : "Return the index of the first CR LF CR LF in a byte list, or -1.")
 (4 ([13 10 13 10] match?) stencil where dup len 0 = (pop -1) (first) if) `head-end defp

 ### defp hex-digit?
 (char -- bool : "Return 1 for an ASCII hexadecimal digit.")
 (dup digit? over dup \a >= swap \f <= and or swap dup \A >= swap \F <= and or) `hex-digit? defp

 ### defp host-char?
 (char -- bool :
  "Return 1 for a character allowed in a registered host name: unreserved, sub-delims, or %.")
 (dup digit?
  over dup \a >= swap \z <= and or
  over dup \A >= swap \Z <= and or
  swap "-._~!$&'()*+,;=%" in? or) `host-char? defp

 ### defp ip-literal-char?
 (char -- bool : "Return 1 for a character allowed inside an IP-literal's brackets.")
 (dup hex-digit? swap ":." in? or) `ip-literal-char? defp

 ### defp port?
 (text -- bool : "Return 1 for a possibly empty string of digits.")
 ((digit?) all?) `port? defp

 ### defp bracketed-host?
 (value -- bool : "Return 1 for [IP-literal] with an optional :port.")
 ("]" str.split dup len 2 =
  (dup first 1 drop dup len 0 > swap (ip-literal-char?) all? and
   swap 1 at dup "" match? swap dup ":" str.starts? (1 drop port?) (pop 0) if or
   and)
  (pop 0)
  if) `bracketed-host? defp

 ### defp host-value?
 (value -- bool :
  "Return 1 for a Host value of the form uri-host with an optional :port, as RFC 9112 admits.")
 (dup "[" str.starts?
  (bracketed-host?)
  (dup ":" str.contains?
   (":" str.split dup len 2 = (dup first (host-char?) all? swap 1 at port? and) (pop 0) if)
   ((host-char?) all?)
   if)
  if) `host-value? defp

 ### defp read-head-step
 (connection limit buffer -- connection limit buffer :
  "Read more head bytes. Raise a 431 framing error past the limit, a 400 framing error at the end of
   input after some bytes, and `io at the end of input before any byte.")
 (|connection limit buffer|
  buffer len limit > (431 "request header fields too large" framing-error) when
  connection limit 4 + buffer len - 1 max net.read
  dup len 0 = buffer len 0 = and (peer-gone) when
  dup len 0 = (400 "incomplete request head" framing-error) when
  buffer swap cat connection limit rolldown) `read-head-step defp

 ### defp read-head
 (connection limit -- connection buffer index :
  "Read until the head terminator appears and return its index.")
 ([] (dup head-end -1 =) (read-head-step) while nip dup head-end) `read-head defp

 ### defp decode-head
 (bytes -- text :
  "Decode the head as UTF-8 text. Bytes that are not UTF-8 raise a 400 framing error.")
 ((chars) cons @attempt dup `ok has? (`ok at first)
  (pop 400 "malformed request head" framing-error) if) `decode-head defp

 ### defp read-body-step
 (connection length buffer -- connection length buffer :
  "Read more body bytes. The end of input before `length` bytes raises a 400 framing error.")
 (|connection length buffer|
  connection length buffer len - net.read
  dup len 0 = (400 "incomplete request body" framing-error) when
  buffer swap cat connection length rolldown) `read-body-step defp

 ### defp read-body
 (connection leftover length -- body :
  "Complete a Content-Length body from the leftover head bytes and the connection.")
 (swap (dup2 len >) (read-body-step) while swap take nip) `read-body defp

 ### defp build-request
 (connection request-line headers body -- request :
  "Assemble the request dict handed to the handler.")
 (|connection request-line headers body|
  `method request-line `method at
  `target request-line `target at
  `path request-line `path at
  `query request-line `query at
  `headers headers
  `body body
  `peer connection net.peer-address peer-text
  14 pack dict.from-kvs) `build-request defp

 ### defp read-request
 (connection config -- request :
  "Frame one request from the connection: head, request line, headers, and Content-Length body.")
 (|connection config|
  connection config `max-header-bytes at read-head
  (|connection buffer index| connection buffer index 4 + drop buffer index take decode-head crlf
   str.split)
  apply
  dup first parse-request-line swap rest parse-headers
  over `version at "HTTP/1.1" match?
  (dup "host" () dict.get dup len 1 = swap (host-value?) all? and
   (400 "an HTTP/1.1 request needs exactly one well-formed Host header" framing-error)
   unless)
  when
  dup "transfer-encoding" has? (411 "length required" framing-error) when
  dup content-length
  dup config `max-body-bytes at > (413 "content too large" framing-error) when
  (|connection leftover request-line headers length|
   connection request-line headers connection leftover length read-body build-request)
  apply) `read-request defp

 ### defp answer
 (connection config status -- :
  "Write the minimal text response for a status that the server produces itself.")
 (dup reason http.response.text 0 swap write-response) `answer defp

 ### defp report
 (config error -- :
  "Hand a request failure to the configured `on-failure quotation; its own failure is discarded.")
 (swap `on-failure at cons @attempt pop) `report defp

 ### defp fail-request
 (connection config error -- : "Report a request failure to `on-failure, and respond with 500.")
 (|connection config error| config error report connection config 500 answer) `fail-request defp

 ### defp write-response
 # This word is the module's only write to a connection. Every byte that a
 # server sends has passed render-response, so an invalid response dict makes
 # the server send a 500 response, never a malformed message. The source
 # audit restricts the write word to this one call site.
 (connection config head? response -- :
  "Validate and encode a response in full, and then write it, without its body when the request was
   HEAD. A rejected response is reported, and the server responds with 500 instead.")
 ((render-response) cons @attempt
  dup `ok has?
  (`ok at first swap (head-only) when nip net.write)
  (`err at nip fail-request)
  if) `write-response defp

 ### defp head-only
 (bytes -- bytes : "Keep a rendered response's status line and headers, dropping the body.")
 (dup head-end 4 + take) `head-only defp

 ### defp handler-success
 (connection config head? values -- :
  "Write the single response that a handler left, or report the failure and respond with 500.")
 (dup len 1 =
  (first write-response)
  (nip len wrap "handler left {} values instead of one response" str.format
   `contract error.new swap error.with-message fail-request)
  if) `handler-success defp

 ### defp run-handler
 (connection config handler request -- :
  "Run the handler in a fresh unit and write its response; a HEAD request gets no body.")
 (dup `method at "HEAD" match? swap wrap rolldown cat @attempt
  dup `ok has?
  (`ok at handler-success)
  (`err at nip fail-request)
  if) `run-handler defp

 ### defp read-failure
 (connection config error -- :
  "Respond to a framing failure with its status, close silently when the peer has gone, or report
   any other failure.")
 (dup `kind at
  [timeout (pop 408 answer)
   io (pop pop pop)
   (pop dup `data {} dict.get `status 0 dict.get dup 0 =
    (pop fail-request)
    (nip answer)
    if)]
  case) `read-failure defp

 ### defp dispatch-read
 (connection config handler reader result -- :
  "Continue from the reader child's result or its failure.")
 (dup `ok has?
  (nip `ok at first run-handler)
  (`err at swap dup task.cancel task.await pop nip read-failure)
  if) `dispatch-read defp

 ### defp handle-connection
 (connection config handler -- :
  "Serve one connection: frame the request under the read deadline, run the handler, write the
   response.")
 (|connection config handler|
  connection config handler
  connection config pair (read-request) cat @spawn
  dup config `read-timeout-ms at task.await-for
  dispatch-read) `handle-connection defp

 ### defp serve-connection
 (connection config handler -- :
  "Serve one connection that this unit owns: frame one request and respond to it, close the
   connection, and report any failure other than `io through `on-failure.")
 (|connection config handler|
  connection config handler 3 pack (handle-connection) cat @attempt
  connection port.shutdown
  config swap
  dup `err has?
  (`err at dup `kind at `io match? (pop pop) (report) if)
  (pop pop)
  if) `serve-connection defp

 ### defp accept-one
 (listener config handler tasks -- listener config handler tasks :
  "Accept one connection and give it to a child unit that owns it for its whole life.")
 (|listener config handler tasks|
  listener config handler
  tasks
  listener net.accept wrap config handler pair (serve-connection) cat @give
  append) `accept-one defp

 ### defp reap-one
 (tasks -- tasks :
  "Park until some child unit finishes, then drop it from the live set. Its result is discarded:
   serve-connection reports its own failures.")
 (dup task.await-any pop del) `reap-one defp

 ### defp serve-step
 (listener config handler tasks -- listener config handler tasks :
  "Wait until a connection finishes when the in-flight cap is reached, then accept one more
   connection.")
 (|listener config handler tasks|
  listener config handler
  tasks dup len config `max-in-flight at >= (reap-one) when
  accept-one) `serve-step defp

 ### defp accept-loop
 (listener config handler -- :
  "Accept and serve connections forever, with at most `max-in-flight connections in flight.")
 ([] (1) (serve-step) while) `accept-loop defp

 ### def @serve
 (listener config (handler: request -- response) -- :
  "*Unit constructor*, the handler's effect enforced per request. Serve HTTP/1.1 requests from a
   `net` listener until the unit ends: accept in a loop and give each connection to a child unit
   that owns it. The child frames one request under the read deadline, applies the handler as
   `[request] handler @attempt` in a fresh unit, writes its single response with `Content-Length`
   and `Connection: close`, and closes the connection.

   The request is the dictionary `{method target path query headers body peer}`: `` `method `` and
   `` `target `` are the request-line tokens; `` `path `` and `` `query `` are the target split at
   the first `?`, undecoded, with `` `query `` `\"\"` when absent; `` `headers `` maps each
   ASCII-lowercased header name to the list of its trimmed values in arrival order; `` `body `` is
   the exact `Content-Length` byte list, `[]` when there is none; `` `peer `` is the peer's
   `address:port`, an IPv6 address in brackets. The response is the dictionary `{status headers
   body}` that `render-response` accepts; every byte written to a connection has passed
   `render-response`.

   The configuration is a dictionary whose keys are all optional, so `{}` is valid. Each limit is an
   int greater than zero.
   - `` `max-header-bytes `` (32768): the most head bytes accepted before the CRLFCRLF terminator;
     more bytes receive a 431 response.
   - `` `max-body-bytes `` (1048576): the largest `Content-Length` accepted; a larger one receives a
     413 response before any body byte is read.
   - `` `max-in-flight `` (128): the most connections served at once; accepting waits until one
     finishes.
   - `` `read-timeout-ms `` (10000): the deadline for reading one whole request; when it expires,
     the server responds with 408.
   - `` `on-failure `` (`(str io.eprint)`): a `( error -- )` quotation applied to the error of every
     request that receives a 500 response; a failure of the quotation itself is discarded.

   The response to a HEAD request has the handler's status and headers and no body. When the server
   cannot serve a request, it sends a minimal `text/plain` response and closes the connection: 400
   for a malformed request line or header, an HTTP/1.1 request without exactly one well-formed Host
   header, non-UTF-8 head bytes, a bad `Content-Length`, or end of stream after some bytes; 411 for
   any `Transfer-Encoding`; 505 for a version other than HTTP/1.1 or HTTP/1.0; 431 and 413 for the
   size limits; 408 for the deadline; 500 when the handler fails, leaves other than one value, or
   leaves a response that `render-response` rejects, in which case `` `on-failure `` receives the
   error. The connection to a peer that sends nothing before closing, or that resets during the
   request, is closed silently.

   The arguments are validated completely before any request is accepted. A listener that is not a
   port, a configuration that is not a dictionary, a handler that is not a quotation, a limit that
   is not an integer, or an `` `on-failure `` that is not a quotation raises `` `type ``. An unknown
   configuration key, or a limit that is not greater than zero, raises `` `domain ``. The word
   raises `` `cancelled `` when the serving unit is cancelled, and it re-raises an acceptor's `` `io
   `` failure of `net.accept`. Closing the listener ends an accept in progress with `` `io `` or ``
   `cancelled ``, and an accept that begins after closure raises `` `io ``. The task scope rules
   cancel every child and wait for it, and every connection a child owns is closed with that child.
   `@serve` never closes the listener; the caller closes it.")
 (|listener config handler|
  listener type `port match? "http.server.@serve expects a net listener" type-error assert
  handler type `list match? "http.server.@serve expects a handler quotation" type-error assert
  listener config checked-config handler accept-loop) `@serve def
) `http.server @defm
