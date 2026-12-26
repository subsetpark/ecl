## gzip

### decompress

#### Examples

```ecl
[31 139 8 0 0 0 0 0 0 255 75 76 74 6 0 194 65 36 53 3 0 0 0] gzip.decompress
# => [97 98 99]
```

### decompress-within

#### Examples

```ecl
[31 139 8 0 0 0 0 0 0 255 75 76 74 6 0 194 65 36 53 3 0 0 0] 16 gzip.decompress-within
# => [97 98 99]
```
