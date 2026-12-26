## agent

#### Examples

An ambient random generator:

```ecl
[0 0] agent.start `rng set
rng (5 rand.int) agent.call
# => 0
```

### call

#### Examples

```ecl
[0 0] agent.start `g set
g (100 rand.int) agent.call g (100 rand.int) agent.call pair
# => [35 0]
[7 0] agent.start `g set
(g (1 0 div) agent.call) @attempt `err at `kind at g (dup) agent.call pair
# => (`domain [7 0])
```

### call-for

#### Examples

```ecl
0 agent.start `c set
c (1 + dup) 1000 agent.call-for
# => 1
```

### send

#### Examples

```ecl
0 agent.start `c set
c (5 +) agent.send
c (dup) agent.call
# => 5
```

### serve

#### Examples

Spawn `agent.serve` directly to keep a task handle while holding the initial
stack as state:

```ecl
(10 agent.serve) @spawn
dup task.address (5 + dup) agent.call
swap task.cancel
# => 15
```

### start

#### Examples

```ecl
0 agent.start `c set
c (1 + dup) agent.call
# => 1
```
