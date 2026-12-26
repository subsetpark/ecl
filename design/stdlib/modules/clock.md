## clock

### sleep

#### Examples

```ecl
clock.now `start set 250 clock.sleep start clock.elapsed 250 >=
# => 1
```

### elapsed

#### Examples

```ecl
clock.now clock.elapsed 0 >=
# => 1
```

### now

#### Examples

```ecl
clock.now `monotonic has?
# => 1
```

### unix

#### Examples

```ecl
clock.unix time.to-unix 0 >
# => 1
```
