## http.server

#### Examples

```ecl
{address "127.0.0.1" port 8080} net.listen `l def

([["GET" "/health" (pop 200 "ok" http.response.text)]
  ["GET" "/users/:id" ("id" http.request.param 200 swap http.response.text)]]
 http.server.route)
`handler def

l {read-timeout-ms 5000} (handler) http.server.@serve
```

### parse-request-line

#### Examples

```ecl
"GET /a?b=1 HTTP/1.1" http.server.parse-request-line
# => {method "GET" target "/a?b=1" path "/a" query "b=1" version "HTTP/1.1"}
```

### render-response

#### Examples

```ecl
{status 200 headers {"set-cookie" ("a=1" "b=2")} body "ok"}
http.server.render-response chars
# => "HTTP/1.1 200 OK\u{d}\nset-cookie: a=1\u{d}\nset-cookie: b=2\u{d}\nContent-Length: 2\u{d}\nConnection: close\u{d}\n\u{d}\nok"
```

### @serve

#### Examples

Serve requests from a listener until the enclosing unit ends or is cancelled:

```ecl
{address "127.0.0.1" port 8080} net.listen
{read-timeout-ms 5000}
(pop 200 "ok" http.response.text)
http.server.@serve
```

### content-length

#### Examples

```ecl
{"content-length" ("12")} http.server.content-length
# => 12
{} http.server.content-length
# => 0
```

### parse-headers

#### Examples

```ecl
("Host: example.com" "X-Tag: a" "x-tag: b") http.server.parse-headers
# => {"host" ("example.com") "x-tag" ("a" "b")}
```

### route

#### Examples

```ecl
{method "GET" path "/users/42"}
[["GET" "/users/:id" ("id" http.request.param 200 swap http.response.text)]]
http.server.route
# => {status 200 headers {"content-type" ("text/plain; charset=utf-8")} body "42"}
```
