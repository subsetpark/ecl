## http


### send

#### Examples

Send an HTTP `GET` request and read the status code and UTF-8 body:

```ecl
"GET" "https://example.com/" http.request.new
http.send
(`status at) (`body at chars) bi
# Leaves status (for example 200) and the decoded response body.
```
