## time

### format

#### Examples

```ecl
0 time.from-unix time.format
# => "1970-01-01T00:00:00.000Z"
```

### parse

#### Examples

```ecl
"2024-02-29T12:34:56.789+05:30" time.parse time.format
# => "2024-02-29T07:04:56.789Z"
```

### to-utc

#### Examples

```ecl
951782400000 time.from-unix time.to-utc
# => {year 2000 month 2 day 29 hour 0 minute 0 second 0 millisecond 0 weekday 1}
```

### add

#### Examples

```ecl
0 time.from-unix 5 time.minutes time.add time.format
# => "1970-01-01T00:05:00.000Z"
```

### cmp

#### Examples

```ecl
1000 time.from-unix 2000 time.from-unix time.cmp
# => -1
```

### days

#### Examples

```ecl
2 time.days
# => 172800000
```

### diff

#### Examples

```ecl
5000 time.from-unix 1500 time.from-unix time.diff
# => 3500
```

### from-unix

#### Examples

```ecl
1000 time.from-unix
# => {unix 1000}
```

### from-utc

#### Examples

```ecl
{year 2000 month 2 day 29} time.from-utc time.format
# => "2000-02-29T00:00:00.000Z"
```

### hours

#### Examples

```ecl
2 time.hours
# => 7200000
```

### minutes

#### Examples

```ecl
5 time.minutes
# => 300000
```

### seconds

#### Examples

```ecl
30 time.seconds
# => 30000
```

### to-unix

#### Examples

```ecl
"1970-01-01T00:00:01.000Z" time.parse time.to-unix
# => 1000
```
