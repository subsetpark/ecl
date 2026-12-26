## http.response


### class

#### Examples

```ecl
200 http.response.new http.response.class
# => 2
404 http.response.new http.response.class
# => 4
```

### header

#### Examples

```ecl
200 "ok" http.response.text "Content-Type" http.response.header
# => ("text/plain; charset=utf-8")
```

### header?

#### Examples

```ecl
200 "ok" http.response.text "Content-Type" http.response.header?
# => 1
```

### json

#### Examples

```ecl
200 {"ok" true} http.response.json
# => {status 200 headers {"content-type" ("application/json")} body "{\"ok\":true}"}
```

### new

#### Examples

```ecl
204 http.response.new
# => {status 204 headers {} body ""}
```

### not-found

#### Examples

```ecl
http.response.not-found
# => {status 404 headers {"content-type" ("text/plain; charset=utf-8")} body "not found"}
```

### ok?

#### Examples

```ecl
200 http.response.new http.response.ok?
# => 1
404 http.response.new http.response.ok?
# => 0
```

### redirect

#### Examples

```ecl
"/login" http.response.redirect
# => {status 302 headers {"location" ("/login")} body ""}
```

### text

#### Examples

```ecl
200 "hello" http.response.text
# => {status 200 headers {"content-type" ("text/plain; charset=utf-8")} body "hello"}
```

### valid?

#### Examples

```ecl
200 http.response.new http.response.valid?
# => 1
{} http.response.valid?
# => 0
```

### with-body

#### Examples

```ecl
200 http.response.new "ok" http.response.with-body `body at
# => "ok"
```

### with-header

#### Examples

```ecl
200 http.response.new "X-Id" "7" http.response.with-header `headers at
# => {"X-Id" ("7")}
```

### with-headers

#### Examples

```ecl
200 http.response.new {"X-A" "1" "X-B" "2"} http.response.with-headers `headers at
# => {"X-A" "1" "X-B" "2"}
```

### with-status

#### Examples

```ecl
200 http.response.new 201 http.response.with-status `status at
# => 201
```
