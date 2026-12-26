## rand

### deal

#### Examples

```ecl
[7 0] 3 10 rand.deal pair
# => ([7 3] [7 0 4])
```

### int

#### Examples

```ecl
[0 0] 100 rand.int pair
# => ([0 1] 35)
```

### ints

#### Examples

```ecl
[7 0] 4 6 rand.ints pair
# => ([7 4] [3 0 0 3])
```

### shuffle

#### Examples

```ecl
[7 0] [10 20 30 40] rand.shuffle pair
# => ([7 4] [40 20 30 10])
```

### entropy

#### Examples

Seed a generator state from host entropy:

```ecl
rand.entropy 0 pair
# Leaves [key 0], where key is drawn from the host CSPRNG.
```

### float

#### Examples

```ecl
[0 0] rand.float pair
# => ([0 1] 0.8833108082136426)
```
