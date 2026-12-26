## json

### parse

#### Examples

```ecl
"{\"a\":[1,null]}" json.parse
# => {"a" (1 `null)}
```

### emit

#### Examples

```ecl
{"a" (1 null true)} json.emit
# => "{\"a\":[1,null,true]}"
```
