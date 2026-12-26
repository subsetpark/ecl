## http.request

### query

#### Examples

```ecl
{query "a=1&b=%2Fx&c"} http.request.query
# => {"a" "1" "b" "/x" "c" ""}
```

### header

#### Examples

```ecl
"GET" "https://example.com" http.request.new
"Accept" "text/plain" http.request.with-header
"accept" http.request.header
# => ("text/plain")
```

### header?

#### Examples

```ecl
"GET" "https://example.com" http.request.new
"Accept" "text/plain" http.request.with-header
"accept" http.request.header?
# => 1
```

### json

#### Examples

```ecl
"POST" "https://example.com" http.request.new
"{\"n\":1}" http.request.with-body
http.request.json
# => {"n" 1}
```

### new

#### Examples

```ecl
"GET" "https://example.com" http.request.new
# => {method "GET" target "https://example.com" headers {} body ()}
```

### param

#### Examples

```ecl
"GET" "/users/42" http.request.new
"id" "42" http.request.with-param
"id" http.request.param
# => "42"
```

### text

#### Examples

```ecl
"POST" "https://example.com" http.request.new
"hello" http.request.with-body
http.request.text
# => "hello"
```

### valid?

#### Examples

```ecl
"GET" "https://example.com" http.request.new http.request.valid?
# => 1
42 http.request.valid?
# => 0
```

### with-body

#### Examples

```ecl
"POST" "https://example.com" http.request.new
"hello" http.request.with-body `body at
# => [104 101 108 108 111]
```

### with-header

#### Examples

```ecl
"GET" "https://example.com" http.request.new
"X-Id" "7" http.request.with-header `headers at
# => {"x-id" ("7")}
```

### with-param

#### Examples

```ecl
"GET" "/users/42" http.request.new
"id" "42" http.request.with-param `params at
# => {"id" "42"}
```
