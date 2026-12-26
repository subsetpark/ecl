## task

#### Examples

Request and reply:

```ecl
(|a v| (task.receive) @spawn dup task.address {} `value v put `from rolldown put a swap task.send task.await `ok at first) `ask def
(task.receive dup `from at swap `value at 1 + task.send) @spawn task.address 41 ask
# => 42
```

### send

#### Examples

```ecl
(task.receive 1 +) @spawn dup task.address 41 task.send task.await
# => {ok [42]}
```

### address

#### Examples

```ecl
(task.receive 1 +) @spawn dup task.address 41 task.send task.await
# => {ok [42]}
```

### await

#### Examples

```ecl
(20 22 +) @spawn task.await
# => {ok [42]}
```

### await-any

#### Examples

```ecl
((50 clock.sleep 1) @spawn (2) @spawn) collect task.await-any pair
# => (1 {ok [2]})
```

### await-for

#### Examples

```ecl
(100 clock.sleep) @spawn 5 task.await-for `err at `kind at
# => timeout
```

### cancel

#### Examples

```ecl
(1000 clock.sleep) @spawn dup task.cancel task.await `err at `kind at
# => cancelled
```

### cancel-self

#### Examples

```ecl
(task.cancel-self 100 clock.sleep) @spawn task.await `err at `kind at
# => cancelled
```

### pending

#### Examples

```ecl
(1000 clock.sleep) @spawn `t set
task.pending len
t task.cancel
# => 1
```

### receive

#### Examples

```ecl
(task.receive 2 *) @spawn dup task.address 21 task.send task.await
# => {ok [42]}
```

### receive-for

#### Examples

```ecl
(5 task.receive-for `err at `kind at) @spawn task.await
# => {ok (`timeout)}
```

### self

#### Examples

```ecl
(task.self 99 task.send task.receive) @spawn task.await
# => {ok [99]}
```
