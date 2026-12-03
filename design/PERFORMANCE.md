# Performance baselines

Performance claims in this repository are release-mode, target-specific
characterizations through public runtime surfaces. They are not portable
constants. Regenerate a baseline on the target under discussion rather than
copying timings from this file.

The subsequent [direct filesystem measurements](performance/runtime-overhead.md#direct-filesystem-runtime)
compare the restored direct runtime with both the pre-SDK baseline and the
optimized SDK predecessor. The cutover measurements below remain historical
evidence of the regression that motivated that change.

## Word dispatch reads a cell — 2026-11-27

A word's link is the id of a cell, and the run loop runs what the cell holds:
the code of a builtin that belongs to no module, or else a definition. It
reads no publication counter and probes no per-fiber table. Control is master
`1fdd606f`, where the loop probed the fiber's resolution table at every word.

Zig 0.17.1 ReleaseFast, Apple M4 Max, macOS arm64. Each workload is
`0 3000000 (BODY) times` with the body's phrase written 4 times and 24 times,
run through `ecl -e` five times per binary and length, the two binaries
interleaved in random order. The figure is the difference between the minimum
instructions retired (`/usr/bin/time -l`) at 24 and at 4 phrases, per phrase
and iteration, so the loop and process startup cancel.

| Phrase | Master | Cells | Unit |
|---|---:|---:|---|
| `id` | 152.2 | 96.3 | instructions per form |
| `dup pop` | 178.2 | 122.3 | instructions per form |
| `1 +` | 170.7 | 143.8 | instructions per form |
| `w`, after ``(id) `w def`` | 607.5 | 537.6 | instructions per call |
| `m.w`, after ``((id) `w def) `m @defm`` | 622.5 | 581.6 | instructions per call |

A builtin form costs 56 instructions fewer, 37% of `id`. A call of a one-word
user word costs 70 fewer, the caller's form and the body's, or 11.5%; a module
word's call 41 fewer, 6.6%. The minima at 24 `id` forms were 12,012,974,529
instructions on master and 7,993,970,290 with cells. User CPU time moved with
the counts (5.0 to 3.5 ns per `id` form) but was not the measured quantity.

The read is one load of a shelf address, found by the id's leading bit, and
one sequentially consistent load of the cell's builtin code. Cell contents are
sixteen bytes on shelves of their own, four to a cache line, apart from the
place and spelling a lookup reads. A registration empties every cell it can
change, so the first use of each word after a reload pays one lookup; that
cost was not measured, since redefinition is not a performance target.

### Readers other than dispatch

`execute`, idiom recognition, and stack summaries read the same cell, and a
fiber keeps no table of resolutions. Same method and machine, 1,000,000
iterations; "before" is the tree in which only dispatch read cells and those
readers still probed the fiber's table.

| Phrase | Master | Before | After | Repeats |
|---|---:|---:|---:|---|
| `dup execute`, the symbol written as `` `id `` | 461.5 | 320.6 | 313.6 | 4 and 24 |
| `dup execute`, the symbol an error's `word` | 472.5 | 1181.7 | 564.6 | 4 and 24 |
| `(1 2 3) (dup *) each pop` | 7182.9 | 7108.8 | 7056.4 | 1 and 3 |
| `3 (dup *) (1 +) bi pop pop` | 2273.3 | 1977.0 | 1942.0 | 1 and 3 |
| `3 (sq) (inc) bi pop pop`, two user words | 3279.9 | 2931.6 | 2896.6 | 1 and 3 |
| `1 2 (1 +) dip pop pop` | 1469.5 | 1293.8 | 1273.8 | 1 and 3 |

A symbol the implementation built for itself has no link, so running it finds
its cell by a keyed lookup under the cell table's lock each time: 92
instructions more than master's table probe, and half of what resolving it
afresh cost. The combinator rows are taken at 1 and 3 repeats because a
quotation's summary is remembered in 64 places found by the quotation's
address: at 24 repeats 48 quotations share them, some are read again on every
iteration, and the count moved by up to 4% between runs of one binary and
by 13% between two builds, with where the lists were allocated.

## Aggregation as `group-by`, `table.at`, and `each` — 2026-11-22

`table.aggregate` is gone. Aggregation is composed: `group-by dict.vals
table.at` turns every column into per-group slices with one nested gather per
column, `(sum) each` reduces a slice list through the existing nested path, and
`((first) each) each` over the key columns, or `(first) each table.at` over the
group indices, recovers the keys. Two intermediate designs were measured on the
way. One ran a quotation once per group on a sub-table and took 388 ms for one
reducer and 848 ms for three at 200,000 groups: interpreted dispatch, a dict,
and a record per group, which idiom recognition cannot reach because it fuses
only one application of a combinator to a user quotation. The other ran one quotation over the grouped columns
and matched the composed form.

Zig 0.17.1 ReleaseSafe, Apple M4 Max, macOS. Each figure is the hyperfine mean
of nine process runs after one warmup, less a run of the same build that only
builds the table and groups it (18-23 ms at 100 groups, 37-41 ms at 200,000).
The table has 1,000,000 int rows keyed by row number modulo the group count.
One reducer is `sum`; three are `sum`, `len`, and `(min) fold1`. The control is
`aggregate` with `[output input reducer]` triples at the previous commit.

| Groups | Reducers | Triples | Composed, keys by `((first) each) each` |
|---:|---:|---:|---:|
| 100 | 1 | 1 ms | 6 ms |
| 100 | 3 | 7 ms | 6 ms |
| 200,000 | 1 | 33 ms | 61 ms |
| 200,000 | 3 | 87 ms | 82 ms |

The value column is gathered once however many reducers read it, which is why
three reducers come out ahead. Recovering keys by gathering the whole key
column and taking each slice's first cell is the cost at one reducer; taking
the first index of each group and gathering the key columns flat brings 200,000
groups and one reducer to 45 ms. Triples read keys from the group dictionary
for free.

## Vector primitives under `csv`, and `csv.emit` as one gather — 2026-11-13

Baseline is `e601af13`. Zig 0.17.1 ReleaseFast on macOS arm64 (M4 Max),
unstripped. Six primitives that `csv` leans on were slow for reasons local to
their kernels:

| Primitive | Before | After | Unit |
|---|---:|---:|---|
| `text \, =`, a character leaf against a scalar | 2.14 | 0.38 | instructions per element |
| `mask 1 =`, a byte leaf against a scalar | 2.14 | 0.43 | instructions per element |
| `mask 0 (not=) scan` | 6.53 | 2.38 | instructions per element |
| `raze` of 1.14M seven-character strings | 134 | 52 | instructions per string |
| `1 wrap n take` | 20.1 | 0.36 | instructions per element |
| `put` of 114k ints into 4M small ints | 12.7 | 1.2 | ms |

The `scan` expressions above are the measured list-first spelling; `scan` now takes the accumulator first (`0 mask (not=) scan`).

A comparison of a narrow leaf with an int scalar widened every element to meet
the int; it now narrows the scalar once when the element type holds it. A scan
of `not=` over a mask is a running parity and takes eight positions a step.
`raze` retained and released each child around its copy and made one trip
through its driver per child; it now runs child after child and copies sixteen
bytes or fewer inline. A cyclic `take` copied one period at a time and now
doubles what it has written. A `put` of ints into a list stored a byte per
element left the typed path, because the result had to widen, and boxed every
element; the typed path now widens into a fresh int result.

`csv.emit` built one `[quote body tail]` list per field and flattened twice.
It now reads its output through one index vector over the doubled field text
followed by the five pieces of punctuation, with no per-field list.

`csv.parse` and `csv.emit`, `ECL_WORKERS=1`, in-process millisecond clock, the
median over five alternating rounds of the best of three runs, on the
synthetic inputs of the section below (8.8, 11.8, and 55.6 MB):

| ms | Parse, before | Parse, after | Emit, before | Emit, after |
|---|---:|---:|---:|---:|
| 100,000 rows × 8 integers | 77 | 63 | 155 | 77 |
| 100,000 rows × 3 quoted Unicode fields | 68 | 56 | 94 | 58 |
| 613,295 rows × 12 mixed fields | 542 | 472 | 1372 | 635 |

The new `csv.emit` writes the same bytes as the old on all three. With the
earlier pieces of this series (no chain scan, the block-wise `or` fold), parse
on these inputs was 90, 85, and 658 ms at `958ab67b`, and emit 173, 102, and
1559.

What remains in parse is one allocation a field: creating and destroying a
seven-character string costs about 700 instructions.

## Straight-line arithmetic chains no longer fuse — 2026-11-13

Since `d588f1e5` a numeric word meeting a list scanned the words after it on
every dispatch, to run a chain of them as one scalar program. The scan resolved
each following word and compared spellings, and it ran whether or not a chain
followed. Removing it leaves user quotations passed to a combinator
(`(2 * 1 +) each`) as the only compiled arithmetic. Idiom recognition also compares interned names now, not
spellings.

Zig 0.17.1, macOS arm64 (M4 Max), unstripped. "With" is the tree before the
removal, with name comparison already by id; "without" stubs the chain branch.

`csv.parse` and `csv.emit`, `ECL_WORKERS=1`, in-process millisecond clock, the
median over five alternating rounds of the best of three runs. Inputs are
synthetic: 100,000 rows × 8 integers (8.8 MB); 100,000 rows × 3 quoted Unicode
fields with embedded newlines and CRLF (11.8 MB); 613,295 rows × 12 mixed
fields (55.6 MB).

| ms | Parse, with | Parse, without | Emit, with | Emit, without |
|---|---:|---:|---:|---:|
| integers, ReleaseFast | 90 | 84 | 173 | 171 |
| integers, ReleaseSafe | 163 | 148 | 322 | 329 |
| quoted, ReleaseFast | 85 | 76 | 102 | 97 |
| quoted, ReleaseSafe | 158 | 141 | 202 | 200 |
| mixed, ReleaseFast | 658 | 608 | 1559 | 1584 |
| mixed, ReleaseSafe | 1241 | 1131 | 2725 | 2841 |

Parse retires 12–15% fewer instructions without the scan; emit is unchanged
within its spread.

The plain scalar n-body program (ten pairs per step, 3-vector arithmetic),
ReleaseFast, instructions retired per step at 65,536 steps:

| Build | Instructions per step |
|---|---:|
| `cb5e559` (2026-10-28, before chains) | 327k |
| `958ab67b` | 432k |
| names compared by id | 361k |
| without chain fusion | 260k |

A chain that did fuse was not faster here either. ReleaseFast, 200 passes
over a million elements, wall seconds, the unfused control wrapping each later
word in `(…) apply`: a four-word float chain 0.14 fused against 0.12, a
four-word int chain 0.36 against 0.31. A five-word boolean chain over
24M-element masks, 30 passes, took 0.23 fused against 0.16 in ReleaseFast and
0.19 against 0.29 in ReleaseSafe, the one case fusion won; `csv.parse`, which
builds its masks 64K characters at a time, did not see that gain. The x86-64
float-chain figures below were not re-measured.

## CSV in ECL — 2026-11-09

`csv` at `87c55648` is an ECL module over the vector primitives; the native
parser it replaces is gone, so the comparison is with array-language CSV
splitters doing the same job: CBQN (`o3n-singeli`) running `bqn-libs`
`csv.bqn` `Split`, and ngn/k running `ngnk-libs` `csv.k` `csvorig`, both built
from source on the day. macOS arm64, `ECL_WORKERS=1`, three runs each,
medians, millisecond clocks. Inputs are synthetic: 100,000 rows × 8 integers
(8.3 MB); 100,000 rows × 3 quoted Unicode fields with embedded newlines and
CRLF (7.0 MB); 613,295 rows × 12 mixed fields (70 MiB).

| Split to rows of strings, ms | 8.3 MB | 7.0 MB | 70 MiB |
|---|---:|---:|---:|
| CBQN `Split` | 62 | 36 | 462 |
| `csv.parse`, ReleaseFast | 100 | 66 | 931 |
| `csv.parse`, ReleaseSafe | 183 | 122 | 1772 |
| ngn/k `csvorig` | 186 | 162 | 1678 |

`csv.parse` also validates quoting and record widths and strips CRLF, which
neither library does. Peak RSS on the 70 MiB input is 1022 MiB in ReleaseFast
and 1087 MiB in ReleaseSafe, against 1311 MiB for CBQN and 1285 MiB for ngn/k.

ReleaseSafe is about 1.8× ReleaseFast here. A ReleaseSafe CLI allocates through
`std.heap.SafeAllocator`, whose per-allocation footers and checksums were about
11% of samples in a profile of `csv.parse`, with freed-memory fills and
`munmap` of the per-block masks beside them. A cross-language comparison is a
ReleaseFast one; the ReleaseSafe row is for comparison with the rest of this
file.

| `csv.emit` of the parsed rows, ms | 8.3 MB | 7.0 MB | 70 MiB |
|---|---:|---:|---:|
| ReleaseFast | 184 | 96 | 1963 |
| ReleaseSafe | 488 | 174 | 3782 |
| native `csv.emit` at `b4dc1f0b`, ReleaseSafe | 502 | 303 | 4272 |

`csv.emit` renders 4096 records at a time. Unbatched it was 10–25% faster and
peaked at 5.2 GiB on the 70 MiB input, against 1.0 GiB batched.

`cut` afterwards cuts consecutive pieces within one turn, shares one empty
list among empty pieces, and profiles a generic piece from the source's own
cells. In ReleaseFast over the 23.9 MB input, cutting 23.9M characters into
2.4M fields goes from 80 ms to 57 (CBQN's group: 98), cutting those fields
into 200,000 rows from 22 ms to 17 (CBQN: 2), and `csv.parse` on the three
inputs from 95, 63, and 875 ms to 86, 59, and 790.

Converting 800,000 string fields with `(int) each` or `(float) each` takes
about 290 ms through the per-element route and 80 ms through the recognized
conversion in ReleaseSafe (66 ms in ReleaseFast); `table.cast` over eight
columns of 100,000 goes from 290 ms to 85.

## Byte masks through chains and scans, and typed copies — 2026-11-09

Baseline is `a69cb130`; updated keeps a mask's byte class through a fused
chain, stores a 0/1 scan as a mask, passes every binary word's reduction to
the typed loop, and moves typed list copies with `memmove`. Both are Zig
0.17.1 ReleaseSafe on macOS arm64 with `ECL_WORKERS=1`, measured in one
session. The input is a 23.9 MB ASCII text of 200,000 comma-separated
records; masks are its 23,861,520-element character comparisons. Values are
milliseconds, medians of two or three runs; the clock has millisecond
resolution.

| Operation over 23.9M elements | Baseline | Updated |
|---|---:|---:|
| `a b or` (one word, unchanged path) | 4 | 3 |
| `a b or not` | 47 | 7 |
| `a b or c d or and` | 57 | 8 |
| `mask 0 (not=) scan` | 389 | 15 |
| `mask 0 (bxor) scan` | 210 | 43 |
| `mask 0 (or) scan` | 38 | 22 |
| `mask 0 (+) scan 2 mod` (prior parity spelling) | 52 | 53 |
| `[0] mask cat` | 9 | 3 |
| `mask -1 drop` | 8 | 3 |
| `mask 1 rotate` | 8 | 3 |
| `text text cat` | 17 | 6 |

The `scan` rows are the measured list-first spelling; `scan` now takes the accumulator first (`0 mask (not=) scan`).

A baseline chain widened each byte operand to ints a block at a time and wrote
an int result, eight bytes per position. `not=` and `bxor` were not recognized
reductions and ran as boxed scalar programs. A typed copy of one
representation was an element-by-element forward loop.

Chains of boolean words over those masks cost 3, 6, 7, and 8 ms at one, two,
three, and five words: the cost is the memory each pass reads and writes, and
a further word in a chain adds about 0.5 ms.

An array-style RFC 4180 split written in ECL (quote parity by scan, separator
and drop masks, `where`, `cut`; validation of quoting; 64K-character blocks)
over three inputs, three runs each. The updated run spells parity
`0 (not=) scan`; the baseline spells it `0 (+) scan 2 mod`.

| Input | Baseline ms | Updated ms |
|---|---:|---:|
| 100,000 rows × 8 integers, 8.3 MB | 365 | 214 |
| 100,000 rows × 3 quoted Unicode fields, 7.0 MB | 232 | 126 |
| 613,295 rows × 12 mixed fields, 70 MiB | 3422 | 2105 |

Peak RSS is unchanged, since the blocks bound mask storage either way. The
split's result matches `csv.parse` with a text schema on all three inputs. The
stripped CLI grows from 6,797,664 to 6,945,408 bytes (2.2%).

## Complete bundled SDK cutover — 2026-09-13

Zig 0.16.0, ReleaseSafe, native x86_64 Linux (kernel 7.1.9-1-MANJARO).
The baseline is `8aae611`; the final build is `729304f` with the final child
failure and filesystem publication fixes. Both use the unchanged public harness
in `test/service_benchmark.py`. The final binary was built with `-Dapps=false`.
Each workload has one warmup followed by five fresh processes, with other build
and test jobs stopped. Times include startup and joined shutdown. Interpreter
thread and peak RSS samples use `/proc` at 1 ms intervals; controlled peers and
subprocesses are excluded.

Filesystem directory creation retains 256 resources at once, repeated 16 times.
Stat performs 10000 requests; reading transfers 64 files of 65536 bytes each.
Staging cleanup creates and abandons eight trees of 128 empty directories.
Network and process workloads are the same 32-resource workloads described below.

| Workload | Backend | Seconds, five runs | Peak threads, five runs | Peak RSS KiB, five runs |
|---|---|---|---|---|
| filesystem-directory-resources | Interpreter | 0.433426, 0.485983, 0.498439, 0.612899, 0.886914 | 15, 15, 15, 15, 15 | 10548, 10328, 10428, 10276, 10340 |
| filesystem-directory-resources | SDK | 3.786572, 3.784034, 4.161821, 3.768813, 4.445691 | 16, 16, 16, 16, 16 | 16376, 16344, 16372, 16360, 16336 |
| filesystem-stat | Interpreter | 0.284972, 0.261406, 0.188306, 0.196192, 0.225153 | 1, 1, 1, 1, 1 | 5640, 5640, 5640, 5636, 5620 |
| filesystem-stat | SDK | 33.685874, 41.609647, 41.624559, 33.266978, 33.206145 | 16, 16, 16, 16, 16 | 15032, 14864, 14936, 14896, 14892 |
| filesystem-read | Interpreter | 0.040651, 0.048895, 0.044235, 0.036711, 0.043362 | 1, 1, 1, 1, 1 | 6048, 6048, 6048, 6044, 6048 |
| filesystem-read | SDK | 0.515348, 0.510924, 0.489109, 0.491748, 0.483576 | 16, 16, 16, 16, 16 | 17912, 18060, 17692, 17708, 17708 |
| filesystem-staging-cleanup | Interpreter | 0.281021, 0.277044, 0.295301, 0.298383, 0.347684 | 15, 15, 15, 15, 15 | 10372, 10400, 10336, 10404, 10404 |
| filesystem-staging-cleanup | SDK | 3.376790, 4.180538, 4.685909, 4.935143, 4.742647 | 16, 16, 16, 16, 16 | 15404, 15356, 15236, 15232, 15376 |
| network-connections | Interpreter | 0.365955, 0.274239, 0.284627, 0.325775, 0.357771 | 148, 148, 148, 148, 148 | 51116, 51124, 51120, 51136, 51312 |
| network-connections | SDK | 0.176929, 0.175796, 0.179605, 0.163857, 0.161131 | 147, 147, 147, 147, 147 | 58228, 58232, 58232, 58208, 58260 |
| process-duplex | Interpreter | 2.148608, 2.357761, 2.209333, 2.126780, 2.045827 | 220, 240, 237, 240, 240 | 81356, 81832, 82180, 82244, 82672 |
| process-duplex | SDK | 2.318282, 1.790505, 2.147240, 2.020890, 2.159044 | 224, 218, 225, 234, 229 | 89016, 88476, 88520, 90356, 90148 |

| Workload | Baseline median throughput | SDK median throughput |
|---|---|---|
| filesystem-directory-resources | 8217.7 units/s | 1081.7 units/s |
| filesystem-stat | 44414.3 units/s | 296.9 units/s |
| filesystem-read | 96727295.9 bytes/s | 8529371.4 bytes/s |
| filesystem-staging-cleanup | 3467.6 units/s | 218.5 units/s |
| network-connections | 98.2 units/s | 182.0 units/s |
| process-duplex | 14.9 units/s | 14.9 units/s |

The filesystem cutover regresses these workloads substantially: median elapsed
time increases about 7.6× for directory resources, 150× for stat, 11.3× for reads,
and 15.9× for staging cleanup. It also increases peak memory. Cooperative native
work starts the shared scheduler pool and timer service; the old scalar stat
and read paths used one thread in these workloads. The directory test still
peaks at 16 threads with 256 simultaneously retained resources, confirming that
filesystem resource creation introduces no per-resource controller thread.
These measurements establish the regression, not an isolated causal profile.

Every measured run verified its result and completed joined cleanup without a
private `.ecl-fs-*` entry or abandoned destination. The final network median is
0.176 s versus 0.326 s at baseline; process median is 2.147 s versus 2.149 s.
Both consume more interpreter memory than baseline. Earlier intermediate
network/process timings below are separate measurements and should not be
substituted for the complete-cutover results.

## Bundled network SDK migration — 2026-09-12

Zig 0.16.0, ReleaseSafe, native x86_64 Linux (kernel 7.1.9-1-MANJARO).
The baseline is `8aae611`; the SDK row is the network cutover together with
its preceding common native-lifecycle changes. Each row has one warmup and five
fresh CLI processes, with other build and test jobs stopped. The SDK binary was
built with `-Dapps=false`, exercising bundled availability without applications.

The public workload accepts 32 controlled loopback peers, retains all connections,
closes their listener, then reads one byte and joins each connection's cleanup.
It includes interpreter startup and shutdown. Thread and peak interpreter RSS
samples come from `/proc` at 1 ms intervals; the host fixture is excluded. These
measurements characterize this short lifecycle workload, not bulk TCP throughput.

| Backend | Elapsed seconds, five runs | Peak threads, five runs | Peak RSS KiB, five runs |
|---|---|---|---|
| Interpreter network service | 0.365955, 0.274239, 0.284627, 0.325775, 0.357771 | 148, 148, 148, 148, 148 | 51116, 51124, 51120, 51136, 51312 |
| Bundled SDK descriptor | 0.107063, 0.112998, 0.107756, 0.118275, 0.106031 | 147, 147, 147, 147, 147 | 57600, 57532, 57532, 57532, 57532 |

Peak memory increased by about 6.3 MiB in this workload. The public network suite
separately verifies immediate rebinding after joined close, independent accepted
connections, reset handling, cancellation, capacity waiting, and backpressure.
`test/service_benchmark.py --workload network-connections` reproduces the harness;
its positional arguments are the ReleaseSafe binary and output JSON, followed by
`--commit <source-revision>`.

## Bundled process SDK migration — 2026-09-12

Zig 0.16.0, ReleaseSafe, native x86_64 Linux (kernel 7.1.9-1-MANJARO).
The baseline is `8aae611`; the SDK row is `47968e4` plus the process cutover.
The SDK binary uses `-Dapps=false`. Each row has one warmup and five fresh CLI
processes, with other build and test jobs finished during measurement.

The public workload starts 32 concurrent `/bin/cat` processes through `proc.run`,
sends 4096 bytes to each, concurrently captures their outputs, checks all returned
lengths, and joins cleanup. Times include interpreter startup and shutdown. The
1 ms `/proc` samples count interpreter threads and RSS, excluding child processes.
This measures short process lifecycle and duplex transfer, not bulk pipe throughput.

| Backend | Elapsed seconds, five runs | Peak threads, five runs | Peak RSS KiB, five runs |
|---|---|---|---|
| Interpreter process service | 2.148608, 2.357761, 2.209333, 2.126780, 2.045827 | 220, 240, 237, 240, 240 | 81356, 81832, 82180, 82244, 82672 |
| Bundled SDK descriptor | 1.029935, 0.770128, 1.105366, 1.020238, 1.064394 | 219, 223, 234, 228, 219 | 85540, 87324, 90460, 87792, 86444 |

Median elapsed time decreased from 2.149 s to 1.030 s; median peak interpreter
RSS increased from 80.3 MiB to 85.3 MiB. The SDK supervisor owns the escalation
deadline alongside reaping, with four declared activities per process. Public
acceptance separately verifies process-group cleanup, cancellation, bounded
capture, and preservation of backpressured output after natural exit.
`test/service_benchmark.py --workload process-duplex` reproduces this workload.

## Further compile-time trials — 2026-09-11

These incremental trials start at `5922754`, using the same Zig 0.16.0,
ReleaseSafe, native x86_64 Linux host and CLI-only fresh-local-cache build
procedure described below. Each row is one isolated build with LLVM IR emission;
individual timing differences are exploratory, not repeated speedup estimates.
The baseline's isolated build was 256.6 seconds with 159.19 MiB of IR. The
series began with CPU energy preference `power`; `balance_performance` was
observed during the later arithmetic-helper trial. The initial timings below
therefore cannot establish isolated code-change speedups across that transition.

| Change | Build, seconds | Unoptimized IR, MiB |
|---|---:|---:|
| Shared validated builtin installation | 246.0 | 155.89 |
| Shared unary and sequential reduction preparation | 243.8 | 154.16 |
| Shared cold scalar fault replay | 237.7 | 148.47 |

The builtin installer preserves static declaration validation and runtime
installation/allocation order. Effect builders specialize by token count instead
of authored spelling. Environment object-function code falls from 107,474 to
26,285 bytes. In 31 alternating before/after ReleaseSafe CLI processes executing
`1 2 +`, with `ECL_WORKERS=1` and no concurrent build/test workload, whole-process
p50 was 33.42/32.96 ms and p95 was 36.33/35.29 ms. This includes startup and
teardown; it does not establish a runtime speedup.

Shared unary/reduction plans reduce numeric-kernel object-function code from
952,822 to 857,853 bytes without changing the element loops. The same
31-alternating-pair method, timing warmed batches inside the CLI, gives these
before/after p50 milliseconds: small unary 113/115, large unary 153/153,
small fold 97/97, large fold 119/120, and large scan 25/25. Small batches execute
20,000 iterations over `[1 2 3]`; large unary/fold batches execute 20 iterations
over a retained million-element integer range, and scan uses 100,000 elements.
Unary uses `neg`; fold and scan use seed `0` and quotation `(+)`. Corresponding
p95 pairs are 135/136, 170/173, 108/110, 140/143, and 32/34 ms.

Shared fault replay removes 873 numeric-kernel IR definitions (3,548 to 2,675).
Numeric-kernel machine code increases by 22,058 bytes, so the improvement is in
the input to LLVM rather than final code size. The 31-pair warmed-batch method
gives small numeric addition p50 79/79 ms and p95 89/87 ms, and character offset
p50 94/96 ms and p95 106/110 ms. Each batch performs 20,000 iterations of
`[1 2 3] 1 + pop` or `"aλ🙂" 1 + pop`, respectively. A public regression test
covers fault kind and first index when unique-buffer reuse changes integer and
float representation; a deliberately wrong index was confirmed to fail the
77-test kernel slice before restoration.

An isolated instrumented compiler invocation at `9991eb2`, using the CLI's exact
module arguments with `--time-report` and without IR dumping, took 248.12
seconds. File processing took 0.30 seconds, declaration work 18.51 seconds,
LLVM object emission 228.79 seconds, and linker flush 0.27 seconds. LLVM thus
accounted for about 92% of this invocation. Its largest individual pass wall
times were x86 instruction selection (24.20 seconds), instruction combining
(21.40 seconds), and inlining (19.69 seconds). Pass timing instrumentation makes
this a separate series from the ordinary IR-emitting builds above; these
measurements should not be averaged together.

The first shared arithmetic-helper implementation built in 240.48 seconds.
Inlining its type adapter produced a 95.81-second build, but the CPU policy
change made that apparent improvement inconclusive. Under the newly recorded
`balance_performance` policy, the preceding commit `9991eb2` also rebuilt in
92.99 seconds. CPU preference is recorded before and after subsequent controlled
builds, each with a fresh local cache and identical IR-emission options.
The inline-adapter trial took 93.85 seconds under that same recorded policy,
with larger IR (149.27 versus 148.47 MiB) and numeric-kernel machine code
(897,964 versus 879,911 bytes). Neither arithmetic-helper variant was retained:
there was no demonstrated compile-time benefit to justify the refactor.

With CPU placement unrestricted but energy preference recorded as
`balance_performance`, two fresh-cache builds of `5922754` took 100.26 and
118.65 seconds; the retained `9991eb2` state took 92.99 and 106.13 seconds.
That variation motivated a final series pinned to logical CPU 2 (a performance
core thread, listed maximum 4.3 GHz), in before/after/after/before order.
Pinning is scoped to the benchmark processes with `taskset -c 2`; it does not
change the build defaults or the machine's power policy.

| Fixed-core ReleaseSafe CLI build | Run 1, seconds | Run 2, seconds | Mean, seconds |
|---|---:|---:|---:|
| Starting commit `5922754` | 115.85 | 120.97 | 118.41 |
| Retained changes `9991eb2` | 108.08 | 107.73 | 107.90 |

CPU energy preference remained `balance_performance` at both ends of every
fixed-core build. The mean reduction is 8.9%, with only two observations per
variant; this is target-specific evidence, not a portable timing guarantee.
Unoptimized IR falls 6.7%, from 159.19 to 148.47 MiB. The much larger drop from
the initial multi-minute builds coincided with the host policy transition and
must not be attributed to the code changes. All non-model local gates passed
before each retained source commit, and each retained numeric refactor matched 525
ReleaseSafe CLI cases against its predecessor, including exit status and error
output. Model checking was omitted by explicit instruction for this work.
The final retained tree also passed all 77 kernel-slice tests in ReleaseSafe,
including representation-changing reuse, first-fault reporting, bounded work,
and typed-write allocation failures.

A separate build-only cache-splitting experiment compiled the existing runtime
aggregation module as a static library. Its 2,710-byte archive contained no
text symbols: public Zig declarations remain source imports, not independently
linked definitions. That shortcut was rejected. Reusable runtime machine code
would require an explicit external boundary; merely adding another build module
or library does not provide it.

## Binary kernel specialization — 2026-09-11

Compared `ebaa07d` with shared binary-kernel preparation and compile-time
exclusion of unreachable character and scalar-storage combinations. Both
variants use Zig 0.16.0, ReleaseSafe, native x86_64 Linux on an Intel Core Ultra
5 125U with 16 GiB RAM. The host's energy preference remained `power`.

Each variant builds from a separate source snapshot and a fresh local Zig
cache, sharing an already populated global dependency/toolchain cache. The
measured artifact is the CLI executable, without tests or native fixtures.
IR emission is enabled identically for both variants:

```sh
timeout 1200 zig build -Doptimize=ReleaseSafe --summary all \
  --cache-dir /tmp/ecl-compile-cache --prefix /tmp/ecl-compile-out \
  --verbose-llvm-ir=/tmp/ecl-compile.ll < /dev/null > /tmp/ecl-compile.log 2>&1
build_status=$?
printf 'build_exit=%s\n' "$build_status"
```

Use distinct empty cache and output directories for each variant and repeat;
an unchanged build against its existing cache measures cache validation instead
of compilation. This is a warm-dependency rebuild measurement, not a completely
cold installation of Zig and the project's dependencies.

### Compilation time

Both variants completed two fresh-local-cache builds. The first pass overlapped
local verification; its approximate elapsed times come from log creation and
final-write timestamps at one-second resolution. The repeat ran the two builds
serially with no other build, test, or benchmark process active, measured by a
monotonic clock around each complete `zig build` invocation. Both passes include
the identical IR-emission option, build-runner work, and installation.

| Pass | Before, seconds | After, seconds |
|---|---:|---:|
| Initial diagnostic, concurrent verification | ~329 | ~295 |
| Isolated repeat | 330.3 | 256.6 |

The isolated repeat removes 73.7 seconds, or 22.3% of build time. These are two
observations per variant, not a portable compile-time guarantee; the explicit
isolation makes the second pair the useful comparison. LLVM compilation still
takes several minutes on this host.

### Emitted size

The IR numbers include debug metadata and precede LLVM optimization. Function
counts are emitted definitions, including generated helpers. Object code bytes
sum text-symbol sizes reported by `nm -S`; they exclude debug information.

| Measurement | Before | After |
|---|---:|---:|
| Unoptimized LLVM IR, MiB | 220.92 | 159.19 |
| Numeric-kernel IR definitions | 8,798 | 3,578 |
| Shared flat-kernel IR definitions | 1,934 | 689 |
| Numeric-kernel emitted functions | 2,336 | 1,190 |
| Numeric-kernel object code, bytes | 2,478,037 | 970,549 |
| Total object function code, bytes | 5,973,607 | 4,464,543 |
| CLI executable, MiB | 32.46 | 26.28 |

The reachable arithmetic loops retain their specialized element types and
operation bodies. Shared preparation removes repeated allocation and ownership
setup, while selection avoids generating loops for unsupported character
operations and storage classes that a scalar cannot have.

### Runtime comparison

Each workload has 31 before/after pairs with alternating execution order,
`ECL_WORKERS=1`, and ReleaseSafe CLI binaries. No build or test process ran
during this comparison. Each sample starts a fresh CLI process, loads `clock`,
performs its setup and three warmup iterations, then uses `clock.now` and
`clock.elapsed` around the measured batch. Session startup and input setup are
excluded. Times are whole milliseconds for a batch, not per-element times.
For the large cases, setup binds `1000000 range` to `x`; retaining that binding
exercises fresh output allocation rather than unique-input reuse.

| Workload | Iterations | Before p50 | After p50 | Before p95 | After p95 |
|---|---:|---:|---:|---:|---:|
| `[1 2 3] 1 + pop` | 20,000 | 79 | 78 | 87 | 87 |
| `x 1 + pop` | 20 | 140 | 139 | 153 | 148 |
| `1 x + pop` | 20 | 140 | 140 | 148 | 154 |
| `x x + pop` | 20 | 146 | 142 | 174 | 153 |
| `"aλ🙂" 1 + pop` | 20,000 | 94 | 94 | 103 | 103 |
| `[[1 2] [3]] 1 + pop` | 10,000 | 1,399 | 1,400 | 1,443 | 1,449 |

Medians remain within 2.8%; the tails vary in both directions. No consistent
runtime regression was observed. The 76-test kernel slice also passes in Debug
and ReleaseSafe,
including differential representation checks, fault indices, aliased output,
bounded work, and typed-write allocation failures. New public character cases
cover width combinations, both scalar broadcasts, and byte-subtraction
fallback; a deliberately incorrect expected value was confirmed to fail the
selected test before restoration.

## WorkDriver baseline — 2026-08-28

This baseline was recorded by the WorkDriver harness added on top of `f63f189`, using
Zig 0.16.0 on macOS arm64 (Apple M4 Max, 16 logical CPUs, 128 GiB). The full
run uses 101 timing repetitions at sizes 1, 32, 1,024, 65,535, 65,536, 65,537,
and 1,048,576 with one and eight workers. The mixed workload queues two long
flat sums ahead of a short task; the cancellation workload cancels and awaits
an already running infinite task.

Reproduce both the timing and counter passes with:

```sh
timeout 500 zig build bench-workdrivers -Doptimize=ReleaseSafe < /dev/null
timeout 500 zig build bench-workdrivers -Doptimize=ReleaseFast < /dev/null
```

`-- --quick` selects reduced size sets with three repetitions. It is a smoke
gate and is not performance evidence. `-- --cursor-storage-only` selects the
focused first-frame cursor workload, `-- --nested-cursor-only` selects the
structural shared-budget workload, `-- --materializer-budget-only` selects the
result-materialization shared-budget workload, `-- --call-site-only` selects
the repeated qualified-call workload, `-- --local-call-site-only` selects the
module-local hit and core-fallback workloads, and `-- --latency-only` selects
the mixed short-task and cancellation safeguards. Without `--quick`, each
retains the full 101 repetitions.

### Selected timing results

All values below are wall-clock microseconds. The complete command output is
versioned CSV: the uninstrumented timing pass reports polls, CPU p50/p95, and
wall p50/p95/p99, while the counter pass reports allocation count, peak
temporary bytes, and root-Fiber execution counters. Values are untrimmed; the
ReleaseFast task/cancellation tails below include host-scheduling outliers and
must be reproduced before attributing them to a runtime change.

| Mode | Case | Workers | Size | p50 | p95 | p99 |
|---|---|---:|---:|---:|---:|---:|
| ReleaseSafe | flat × scalar | 1 | 65,536 | 103.5 | 113.2 | 119.7 |
| ReleaseSafe | flat × scalar | 1 | 1,048,576 | 1,146.8 | 1,306.0 | 1,455.5 |
| ReleaseSafe | range materialize | 1 | 1,048,576 | 1,076.9 | 1,148.5 | 1,204.3 |
| ReleaseSafe | mixed short latency | 1 | 5,000,000 | 641.3 | 1,081.0 | 2,064.5 |
| ReleaseSafe | mixed short latency | 8 | 5,000,000 | 164.9 | 201.4 | 215.5 |
| ReleaseSafe | cancellation latency | 1 | — | 38.8 | 46.7 | 47.6 |
| ReleaseSafe | cancellation latency | 8 | — | 139.6 | 230.5 | 266.7 |
| ReleaseFast | flat × scalar | 1 | 65,536 | 84.6 | 95.8 | 97.3 |
| ReleaseFast | flat × scalar | 1 | 1,048,576 | 933.8 | 1,020.5 | 1,047.6 |
| ReleaseFast | range materialize | 1 | 1,048,576 | 819.0 | 1,274.8 | 3,192.5 |
| ReleaseFast | mixed short latency | 1 | 5,000,000 | 186.8 | 4,132.9 | 10,337.8 |
| ReleaseFast | mixed short latency | 8 | 5,000,000 | 206.0 | 281.5 | 348.8 |
| ReleaseFast | cancellation latency | 1 | — | 41.3 | 48.0 | 50.5 |
| ReleaseFast | cancellation latency | 8 | — | 131.0 | 208.3 | 260.1 |

### Deterministic counters and disposition

Both scaling cases make 27 measured allocation/remap requests independent of
size. `flat × scalar` takes four driver resumes through 65,536 elements, five
at 65,537, and 34 at 1,048,576. `range materialize` takes one additional
resume. Neither case hands back to the scheduler below 65,537; both record one
handoff at 65,537 and 30 at 1,048,576. Counts are identical at one and eight
workers and in ReleaseSafe and ReleaseFast.

The baseline therefore does not justify changing queue topology or the
scheduler quantum: non-task throughput is insensitive to worker count, and the
mixed/cancellation results do not show a uniform eight-worker improvement. It
instead selected the separately identified first-frame `ChunkStack` allocation
as the first bounded intervention, recorded below.

## Inline-first `ChunkStack` A/B — 2026-08-28

The first bounded intervention compared the original heap-first `ChunkStack`
with a treatment holding exactly one entry inline. Both variants were compiled
from the same source behind a temporary build-time switch; the switch was
removed after acceptance so production retains no dormant container path. The
focused public workload applies scalar membership over a generic spine once per
input element. It changes neither root polls nor logical transition counts, so
the result isolates cursor storage rather than a different execution path.

ReleaseSafe results below are 101 repetitions on macOS arm64 (Apple M4 Max),
Zig 0.16.0. Times are wall-clock milliseconds.

| Workers | Operations | Control p50 | Inline p50 | Reduction | Control allocations | Inline allocations |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 32 | 0.234 | 0.083 | 64.3% | 96 | 64 |
| 1 | 1,024 | 5.176 | 0.860 | 83.4% | 1,088 | 64 |
| 1 | 65,536 | 326.186 | 50.824 | 84.4% | 65,600 | 64 |
| 8 | 32 | 0.236 | 0.082 | 65.1% | 96 | 64 |
| 8 | 1,024 | 5.161 | 0.854 | 83.5% | 1,088 | 64 |
| 8 | 65,536 | 330.830 | 50.686 | 84.7% | 65,600 | 64 |

The allocation delta is exactly one per operation at every measured size while
polls, driver resumes, application resumes, and scheduler handoffs are
identical. The treatment therefore clears both gates: it removes the attributed
allocation rather than moving it, and produces a large repeated release-mode
improvement on the affected path. The general throughput cases remain at their
27-allocation fixed baseline because they do not construct this cursor; the
focused case remains in the versioned WorkDriver schema to keep that
distinction observable.

## Nested-cursor budget A/B — 2026-08-28

The second intervention tested the conservative boundary between generic-spine
membership and structural equality. The control handed `MatchCursor` an integer
remaining count and returned to the scheduler whenever the child completed,
because the parent could not know the exact consumption. The treatment passes
one `WorkBudget` through both cursors, allowing the parent to continue only
while that same bounded allowance remains. Both variants were compiled from
one temporary build-time switch, removed after acceptance.

The focused public workload searches a generic spine of structurally compared
dictionaries and deliberately misses so every candidate crosses the nested
cursor boundary. ReleaseSafe timings below are 101 repetitions on macOS arm64
(Apple M4 Max), Zig 0.16.0; times are wall-clock milliseconds.

| Workers | Candidates | Control p50 | Shared-budget p50 | Reduction | Control resumes | Shared-budget resumes | Control handoffs | Shared-budget handoffs |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 32 | 0.036 | 0.033 | 9.0% | 36 | 4 | 32 | 0 |
| 1 | 1,024 | 0.224 | 0.122 | 45.7% | 1,028 | 4 | 1,024 | 0 |
| 1 | 65,536 | 12.803 | 5.946 | 53.6% | 65,540 | 13 | 65,536 | 9 |
| 8 | 32 | 0.034 | 0.032 | 6.0% | 36 | 4 | 32 | 0 |
| 8 | 1,024 | 0.228 | 0.122 | 46.4% | 1,028 | 4 | 1,024 | 0 |
| 8 | 65,536 | 13.339 | 5.946 | 55.4% | 65,540 | 13 | 65,536 | 9 |

Allocation count (38), peak temporary bytes (82,280), logical dispatch (3),
and application resumes (0) are identical. At 65,536 candidates the treatment
still makes nine scheduler handoffs, proving the throughput change did not turn
the traversal into one unbounded slice. Two reversed-order 101-repetition
latency comparisons left the unrelated mixed short-task and cancellation
p50/p95 results within 3.1%, with identical deterministic counters; a first
eight-worker tail was not reproducible. The treatment therefore clears the
throughput and hard-progress gates without motivating a scheduler or quantum
change. The focused workload and the optional `--latency-only` selection remain
in schema `ecl.workdrivers.*.v6`.

## Membership materializer budget A/B — 2026-08-28

The third intervention tested the remaining conservative boundary inside
generic-spine membership. The control handed `ValueMaterializer` an integer
remaining count and returned to the scheduler even when a small result
materializer completed early. The treatment adds the same `advanceWithBudget`
composition used by structural matching, so result profiling and writes draw
from the parent's exact allowance and the parent continues only while that
allowance remains. Both variants were compiled from one temporary build-time
switch, removed after acceptance.

The focused public workload applies membership to a generic spine of singleton
lists against a scalar collection. Every singleton creates a small nested
result materializer, while scalar comparison avoids the structural
`MatchCursor` measured by the preceding A/B. ReleaseSafe timings below are 101
repetitions on macOS arm64 (Apple M4 Max), Zig 0.16.0; times are wall-clock
milliseconds.

| Workers | Results | Control p50 | Shared-budget p50 | Reduction | Control resumes | Shared-budget resumes | Control handoffs | Shared-budget handoffs |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 32 | 0.051 | 0.046 | 9.1% | 40 | 7 | 33 | 0 |
| 1 | 1,024 | 0.418 | 0.324 | 22.6% | 1,032 | 7 | 1,025 | 0 |
| 1 | 65,536 | 24.985 | 20.554 | 17.7% | 65,545 | 18 | 65,538 | 11 |
| 8 | 32 | 0.048 | 0.045 | 5.6% | 40 | 7 | 33 | 0 |
| 8 | 1,024 | 0.414 | 0.323 | 22.0% | 1,032 | 7 | 1,025 | 0 |
| 8 | 65,536 | 25.316 | 20.612 | 18.6% | 65,545 | 18 | 65,538 | 11 |

Allocation counts are identical at every size. Peak bytes rise within a single
quantum because releases are drained at its end (for example 220,107 to
317,427 bytes at 1,024 results), but both variants converge at 6,155,211 bytes
by 65,536 results and the treatment still makes eleven scheduler handoffs.
A reversed-order 101-repetition comparison reproduced the 65,536-result p50
improvement at 19.5% with one worker and 18.6% with eight. The unrelated mixed
short-task and cancellation latency safeguard showed no treatment regression,
with identical polls, logical transitions, driver resumes, application
resumes, and scheduler handoffs. The accepted path therefore retains one
shared-budget implementation with no experimental or legacy control branch;
the focused workload remains in schema `ecl.workdrivers.*.v6`.

## Generation-guarded qualified call-site cache A/B — 2026-08-28

The fourth intervention tested repeated qualified dispatch from one source call
site. The control performed the complete module-prefix, registry-generation,
and export lookup on every call. The treatment gives each Fiber a fixed
16-entry, allocation-free lookaside keyed by owned code root, instruction
index, and word id. An entry owns a generation guard and stable binding cell;
every hit first proves that exact generation is still current and then reloads
the cell's current snapshot. Alias-qualified calls bypass the cache because an
alias may be retargeted independently. Both variants were compiled from one
temporary build-time switch, removed after acceptance.

The focused public workload repeatedly executes one canonical qualified word
from one quotation. ReleaseSafe timings below are 101 repetitions on macOS
arm64 (Apple M4 Max), Zig 0.16.0; times are wall-clock milliseconds.

| Workers | Calls | Control p50 | Guarded-cache p50 | Reduction | Control resumes | Guarded-cache resumes | Hits / misses |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 32 | 0.087 | 0.069 | 20.2% | 66 | 35 | 31 / 1 |
| 1 | 1,024 | 1.161 | 0.554 | 52.3% | 2,050 | 1,027 | 1,023 / 1 |
| 1 | 65,536 | 71.372 | 32.391 | 54.6% | 131,074 | 65,539 | 65,535 / 1 |
| 8 | 32 | 0.088 | 0.069 | 21.6% | 66 | 35 | 31 / 1 |
| 8 | 1,024 | 1.136 | 0.551 | 51.5% | 2,050 | 1,027 | 1,023 / 1 |
| 8 | 65,536 | 71.794 | 32.678 | 54.5% | 131,074 | 65,539 | 65,535 / 1 |

The one-call cold case was unchanged in the first comparison and within 1.8%
in the reversed comparison. The reversed 101-repetition run reproduced the
65,536-call result at 54.5% with one worker and 55.1% with eight. Allocation
count (33), peak temporary bytes (83,081), logical transitions (196,611),
application resumes (65,536), and scheduler handoffs (65,728) are identical;
the cache removes exactly one driver resume and poll per hit. The unrelated
mixed short-task and cancellation medians showed no treatment regression.

Public behavior counterfactuals reuse a call site across canonical reload,
alias retarget, and module removal. They prove that reload observes the new
generation, aliases remain late-bound, and removal heals to `undefined-word`
rather than executing a retained generation. Fixed capacity bounds retained
code, generations, and cells per Fiber; collisions affect performance only.
The accepted path retains no experimental or legacy control branch, while the
focused workload and hit/miss/heal counters remain in schema
`ecl.workdrivers.*.v6`.

## Same-image module-local call-site cache A/B — 2026-08-28

The fifth intervention tested a plain word whose stamped scope is exactly the
module root the running activation already owns. The control retained the
canonical-qualified cache but drove the module environment's generic direct
lookup on every local call. The treatment stores that direct lookup's stable
binding cell in the same fixed 16-entry per-Fiber cache. It also arranges those
entries as eight two-way sets: an initial direct-mapped treatment showed one
timing repetition where the caller's qualified site and callee's local site
continually evicted each other. Two ways removed that collision without raising
the entry bound.

A local hit requires one nominal context that holds the exact non-recycled scope
id and current activation home. The factory produces it only when the word's
stamp equals the running resolution scope and that scope is a module root. The
activation is therefore the image-liveness proof; child scopes and escaped
foreign quotations bypass the cache. The entry stores no home, environment, or
binding payload and reloads its cell on every hit.

ReleaseSafe timings below are 101 repetitions on macOS arm64 (Apple M4 Max),
Zig 0.16.0; times are wall-clock milliseconds.

| Workers | Calls | Control p50 | Local-cache p50 | Reduction | Control resumes | Local-cache resumes | Hits / misses |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 1,024 | 0.747 | 0.598 | 19.9% | 2,051 | 1,028 | 1,023 / 1 |
| 1 | 65,536 | 44.527 | 35.126 | 21.1% | 131,075 | 65,540 | 65,535 / 1 |
| 8 | 1,024 | 0.745 | 0.601 | 19.3% | 2,051 | 1,028 | 1,023 / 1 |
| 8 | 65,536 | 44.815 | 35.044 | 21.8% | 131,075 | 65,540 | 65,535 / 1 |

The reversed focused run reproduced 22.3% with one worker and 21.3% with
eight. Allocation count (33), peak temporary bytes (83,089), logical
transitions (262,147), application resumes (65,536), and scheduler handoffs
(65,792) are identical; the cache removes exactly one driver resume and poll
per warm local hit. The one-call cold case stayed within 0.7%.

A second focused case repeatedly resolves core `+` from a module body, so every
local probe misses. At 65,536 calls its medians moved 47.521 to 47.558 ms with
one worker and 48.030 to 47.788 ms with eight, demonstrating no material miss
tax. Reversed qualified-cache and unrelated latency safeguards changed
direction across orderings while retaining identical deterministic counters.

The public counterfactual warms a private local state call, escapes the exact
quotation, and invokes it from another module. It still receives the ordinary
registration-less foreign-home domain error rather than authority over the
caller. Existing double-registration behavior also continues deriving state
authority from the registration used for each invocation. The accepted path
retains one two-way cache implementation with no experimental or legacy
control branch; the two focused cases and local hit/miss counters remain in
schema `ecl.workdrivers.*.v6`.

## Call-site caches through unbound child scopes — 2026-09-28

A combinator body runs each element in an isolated child scope that creates no
scope cell, while its words hold the stamp of the scope that read them. The
plain and module-local fast paths compared those two ids for equality, so every
word in a generic `each`, `fold`, or `scan` body missed both caches without
consulting them and took a full `DispatchDriver` resume and resolution walk.

`executeWord` now resolves the stamp through the running chain: the stamped
scope is accepted when the running scope is it, or reaches it only through
scopes that have no environment. Such a scope contributes no lookup, so
resolving from the child is resolving in the stamped ancestor, and the guard
that a cache entry holds already records each empty position and revalidates it on
every hit. The walk runs on every dispatch, because `set` in a body
materializes the child between one word and the next; from that word on the
element takes the general path exactly as before. Foreign stamps, materialized
children, and chains deeper than the guard's eight positions never use the
cache.

Counters over 10,000 float elements, one worker, instrumented ReleaseSafe:

| Body | Driver resumes before | after | Plain hits before | after |
|---|---:|---:|---:|---:|
| `(dup *) each` | 20,009 | 13 | 0 | 19,996 |
| `(1 + 1 +) each` | 20,009 | 13 | 0 | 19,996 |
| `(sq) each`, `sq` a source word | 10,015 | 17 | 19,996 | 29,994 |
| `((1 +) apply dup *) each` | 30,009 | 17 | 0 | 39,992 |
| `(\|x\| x x *) each` | 50,009 | 40,011 | 0 | 9,998 |
| ``(dup `k set k *) each`` | 170,013 | 170,013 | 0 | 19,996 |

Allocations, transitions, application resumes, and handoffs are unchanged.
At this measurement stage, the locals body kept four resumes per element for
its unscoped `_ll`-style words, which have no stamp and never enter a cache;
the later locals backend change below removes those resumes. The binding body
keeps its cost by design: `set` materializes the child, and every later word in
that element resolves generally.

ReleaseFast on macOS arm64, five interleaved runs each, medians of ten passes
over 100,000 floats, internal milliseconds:

| Body | master | branch |
|---|---:|---:|
| `(dup *) each` | 731 | 283 |
| `(1 + 1 +) each` | 741 | 327 |
| `() each` | 173 | 171 |
| ``(dup `k set k *) each`` | 7,480 | 6,678 |

## Locals backend words bind without resolution — 2026-09-28

The reader lowers `|a b|` into the three reserved words `_ll`, `_gl`, and
`_dl`, emitted with no scope stamp. An unstamped word takes the general path:
a `DispatchDriver` resume, a resolution walk through the running chain to
core, and no cache entry, ever, because the `.core` result has no guard
context. A locals body therefore paid one full resolution per local read and
two more per activation, on top of its body words. The lowered `(|x| x x *)`
is `1 _ll 0 _gl 0 _gl * 1 _dl`: four resolutions per element.

Because only core may publish those names, in every scope they can mean only
their core primitives. `dispatch` now compares the word's interned name with
the three ids the environment created at construction and calls the primitive
directly, under the same trace word and failure translation a resolved core
builtin gets. Reflection, direct calls such as `0 _gl`, the reservation on
`def`/`set`/`unset`, and every blamed word are unchanged.

Counters over 10,000 float elements, one worker, instrumented ReleaseSafe:

| Body | Driver resumes before | after | Polls before | after |
|---|---:|---:|---:|---:|
| `(\|x\| x) each` | 30,009 | 9 | 40,066 | 10,066 |
| `(\|x\| x x *) each` | 50,009 | 10,009 | 60,095 | 20,095 |
| `(\|x y\| y x +) zip-with` | 50,009 | 10,009 | 60,095 | 20,095 |
| `(\|x\| x 1 +) times` | 30,005 | 5 | 40,082 | 10,082 |

The one resume per element that remains in the `each` and `zip-with` rows is
the body word `*` or `+` in the child scope, which the separate child-scope
cache change removes. Allocations, transitions, application resumes, and
handoffs are unchanged.

ReleaseFast on macOS arm64, five interleaved runs each, medians, internal
milliseconds:

| Workload | master | branch |
|---|---:|---:|
| `(\|x\| x) each`, 100k floats ×10 | 1,846 | 264 |
| `(\|x\| x x *) each`, 100k floats ×10 | 1,776 | 495 |
| `(\|x y\| y x +) zip-with`, 100k ×10 | 1,800 | 559 |
| `1000000 (\|x\| x 1 +) times` | 1,145 | 249 |
| `1000000 (1 +) times`, control | 308 | 290 |
| `() each`, 100k ×10, control | 172 | 168 |

## Application continuations spend fuel — 2026-09-28

Every finished application continuation (`each`, `times`, `fold`, `scan`,
`dip`, `linrec`, `stencil`, dictionary `each`, `dict.merge-with`) used to mark
the fiber as yielded, so the machine loop ended its slice and the scheduler took
one handoff per element or iteration. The marker predated any measurement. The
continuation now charges one unit of dispatch fuel instead, the same charge a
fetched form pays, and the loop's exhaustion check runs before an exhausted
`Eval` is retired so a body that dispatches no form still reaches that safe
point once per fuel quantum. Backpressure admission, driver-owned tails, and
the frame protocol are unchanged.

The new `-- --application-only` selection times an unrecognized `each` body
(`(dup *)`), an empty `times` body, and a two-word `times` body. ReleaseSafe on
macOS arm64 (Apple Silicon), Zig 0.16.0, 101 repetitions, one worker; wall
p50 in microseconds, counters from the instrumented pass.

| Case | Size | Control p50 | Fuel-charge p50 | Control handoffs | Fuel-charge handoffs | Control polls | Fuel-charge polls |
|---|---:|---:|---:|---:|---:|---:|---:|
| generic-each-body | 1,024 | 841 | 708 | 1,026 | 4 | 3,079 | 2,056 |
| generic-each-body | 65,536 | 52,612 | 42,224 | 65,665 | 194 | 196,742 | 131,270 |
| empty-times-body | 1,024 | 213 | 94 | 1,024 | 1 | 1,025 | 2 |
| empty-times-body | 65,536 | 10,239 | 2,713 | 65,536 | 64 | 65,537 | 65 |
| counting-times-body | 1,024 | 291 | 169 | 1,026 | 3 | 1,029 | 6 |
| counting-times-body | 65,536 | 15,193 | 7,513 | 65,664 | 192 | 65,667 | 195 |

Allocations, logical transitions, driver resumes, and application resumes are
identical in both variants. The empty body's 65 polls and 64 handoffs at 65,536
iterations are the fuel quantum doing its job: the slice bound survives without
a per-iteration handoff. The remaining generic-`each` cost is the body's two
`DispatchDriver` resumes per element, which miss every call-site cache because
the isolated child scope has no scope-cell id; that is a separate contributor.

Four alternating `--latency-only` passes (treatment, control, treatment,
control) left the mixed short-task and cancellation p50 values within 6% in
both directions at one and eight workers. Eight-worker cancellation p95/p99
tails above 500 µs appeared once on each side and did not reproduce.

## Standard streams, masks, and `where at` — 2026-10-26

Eight changes measured together on one input, the Benchmarks Game fasta
output for N = 25,000,000 (254 MB of ASCII), Zig 0.17.0 ReleaseFast
`-Dcpu=native`, Apple M4 Max, instructions retired per process
(`/usr/bin/time -l`), control master `75b6503`.

1. The standard streams are port endpoints (`stream.in`, `stream.out`, `stream.err`),
   so a program reads and writes bytes without decoding. `io.stdin bytes`
   decoded 254 MB to codepoints and encoded it back: 55.8 G instructions.
   `stream.in stream.read-all` is 0.44 G; reading and writing the whole stream back
   is 0.55 G.
2. `Utf8Materializer` and `StringEncoder` take ASCII runs sixteen bytes at a
   time and charge the budget per byte instead of per codepoint. `io.read`
   31.6 G → 0.90 G; `fs.read-text` 31.3 G → 0.71 G; `chars` 31.5 G → 0.75 G;
   `bytes` 24.1 G → 0.37 G; `io.prin` 24.0 G → 0.36 G.
3. `cut` copies a typed leaf's pieces as ranges of the same kind, so `chunk`
   over bytes is 24.3 G → 5.0 G and `cut` into three pieces ~22 G → 6.4 G.
4. A 0/1 result is a byte leaf: `10 =` over the input is 3.56 G and 2,430 MiB
   → 2.09 G and 491 MiB. Every integral operand pair takes the int SIMD
   loops with byte lanes widened, and a byte row folds into an int
   accumulator in one pass, read from the result lattice as the column fold
   reads it.
5. `where` continued by `at` is one pass that never builds the index list:
   `dup 10 not= where at` over the input is 6.72 G and 2,399 MiB → 4.84 G and
   730 MiB.
6. Chars are codepoints in every numeric word and leave as ints; `char` over
   a list of codepoints is the way back. The character kernel, its plan
   table, and the `Character` class are gone, so a char operand takes the
   int loops: `1 +` over a 1,000,000-char string 30.9 M → 5.5 M
   instructions, `\b =` over it 8.9 M → 2.1 M. `char` over an int leaf
   validates each block by its minimum and maximum, 12.5 instructions per
   element, so `str.upper` (now `... 32 * - char`) is 72 M → 35 M per
   1,000,000 chars.
7. The byte-stream words are one module: `stream.read`/`stream.write` replace
   `port.read`/`port.write`, process pipes and files opened with
   `fs.open-reader` are endpoints like the devices, and `stream.read-line` keeps
   its read-ahead on the endpoint value. `stream.in io.lines` over the input is
   10.6 G against 41.0 G for `io.stdin "\n" split`; a streaming
   `fs.open-reader` read in 1 MiB chunks is 0.14 G and 9 MiB against 0.37 G
   and 491 MiB for `fs.read-bytes`. `proc.run` validates its `` `stdin `` with
   the native `fd.bytes?` instead of a prelude predicate per element: a 4 MB
   stdin is 26.3 G → 0.43 G.
8. `split` of a one-byte-wide string at a one-byte-wide separator is two
   passes with no bounds table: a vectorized count of the separators sizes
   the spine, and a fill finds each separator again and copies the part into
   a one-byte-wide leaf. The general kernel kept one 24-byte record per text
   position, profiled every part's widest codepoint, and wrote parts through
   a codepoint writer. `"\n" split` of the 254 MB input into 4.17 M lines:
   3.57 G → 2.75 G, of which the scan is under 0.1 G; `stream.in io.lines` 10.6 G
   → 4.06 G. What remains is about 530 instructions per part, independent
   of its length: on macOS the system malloc behind the session heap costs
   about 500 instructions per allocation (`sample` puts 62% of the split in
   `_xzm_malloc_tc` and its callees). Routing blocks of 2 KB and under to
   `std.heap.smp_allocator` took the split to 2.61 G and every suite program
   down 0 to 8%, but revcomp's peak RSS went 3.4 GB → 5.9 GB with one worker,
   so the heap stays on malloc; a session-owned small-object allocator that
   returns memory is the next step for part-heavy programs. Views over a
   parent leaf were considered and measured out: they keep the allocation,
   which is the cost, and save only the copy, about 20 instructions.

Whole programs, same input, validated against the C references:

| Program | Control | Treatment | growler/k |
|---|---:|---:|---:|
| k-nucleotide, N = 25M | 79.3 G, 2,988 MiB | 21.7 G, 994 MiB | 13.4 G |
| reverse-complement, N = 25M | 184.1 G, 3,892 MiB | 32.1 G, 3,397 MiB | 19.3 G |
| fasta, N = 25M | 125.8 G | 86.6 G | 264.6 G |

The rest of the suite in one interleaved round: fannkuch-vector +4%
(byte masks summed into int rows and the fused `where at` replacing a typed
gather), mandelbrot +1%, fft +1%, the others unchanged.

## Quotations passed to combinators match from the call-site cache — 2026-10-18

Each application of a combinator to a user quotation, such as `(+) fold1` once
per matrix row, checked the quotation against the idiom registry from scratch:

- **Linear registry scan.** A driver visited every entry, one budget step each,
  to find the few of the right context and length. Entries are now indexed by
  context and pattern length when the registry is built.
- **Fresh resolution.** Each pattern word was resolved by walking the scope
  chain. It now goes through the plain call-site cache `executeWord` uses,
  keyed by the quotation and the word's position.
- **Prelude words never cached.** A word written in core was never
  plain-cached, so `cons` cost one full resolution per row. Core is sealed
  before any fiber runs, so a core-stamped word now caches as well, from no
  starting scope.
- **A 728-byte driver.** It held a resolution cursor inline and was zeroed
  and copied on every application. Matching is bounded by the registry's
  shape, so it now runs where the combinator applies; a driver starts only
  when a pattern word misses the cache.

Callgrind, row dots (`a u (* (+) fold1) cons each`) over a 1,000 × 1,000
float matrix, net of setup, Zig 0.16.0 ReleaseFast `-Dcpu=native`, x86_64
Linux (Intel Core Ultra 5 125U), control `723314c`: 35,964 → 25,904
instructions per row. Native medians of classic `spectralnorm`, whole process,
pinned to one P-core, nine interleaved runs:

| Case | Control | Treatment |
|---|---:|---:|
| `1000 spectralnorm`, ms | 134.9 | 117.5 |
| `2000 spectralnorm`, ms | 451.7 | 412.8 |

## Float reductions test each block once — 2026-10-18

A typed `fold`, `fold1`, or `scan` with a float accumulator ran the checked
scalar step on every element: an add, then a NaN test and an overflow test. For
`+`, `-`, and `*` a non-finite value cannot become finite again: NaN is sticky,
and an infinity stays infinite or becomes NaN. A block now runs unchecked and
tests its final accumulator once. A finite result proves that no step faulted.
A non-finite one, whether a fault or a legitimate infinity carried from an
input, replays that block through the checked scalar, which reports exactly
what it did before.

Callgrind, row dots (`a u (* (+) fold1) cons each`) over a 1,000 × 1,000
float matrix, net of setup, Zig 0.16.0 ReleaseFast `-Dcpu=native`, x86_64
Linux (Intel Core Ultra 5 125U), control `723314c`: the reduction falls from
16.4 to 4.4 instructions per element, and row dots overall from 36.0 to 24.0.

Wall time moves less than the instruction count. An ordered float sum waits on
each add's latency, and the removed tests mostly ran in its shadow. Native
medians, pinned to one P-core, nine interleaved runs, at N=2,000:

| Case | Control | Treatment |
|---|---:|---:|
| 20 × row dots, net of setup, ms | 224 | 198 |
| Classic `2000 spectralnorm`, whole process, ms | 466 | 440 |

## Trusted idioms are recognized when core or a module is sealed — 2026-10-18

A prelude or standard-library definition that matched an idiom used to be
matched again on every application: each pattern word was resolved through
the running scope chain to confirm it still resolved to the trusted binding. The
words inside a trusted body are stamped with their defining scope and resolve
there regardless of later user definitions, and that scope is immutable once
it is sealed. Recognition is now decided once, when core finishes or a module
image seals, by looking up only the registry's pattern names; the binding
records the result, and dispatch reads it. User quotations passed to a
combinator, such as `(+) fold1` written in user code, are still checked per application. `distinct`
became a builtin over the kernel its idiom already called, because its
prelude body reached through the replaceable `dict` registration and so could
not be decided when core was sealed.

Callgrind, `a u (* (+) fold1) cons each` row dots over a 250 × 250 float
matrix, net of setup, Zig 0.16.0 ReleaseFast `-Dcpu=native`, x86_64 Linux
(Intel Core Ultra 5 125U), control `ebeec93`: 80,065 → 22,463 instructions per
row. The remainder is the user quotation's context check (two resolutions of
`+` per row), the arithmetic, and dispatch. Whole process, pinned to one
P-core, median of five runs after a warmup:

| Case | Control | Treatment |
|---|---:|---:|
| `1000 spectralnorm`, row dots and weighted rows, ms | 223 | 135 |
| `1000 spectralnorm`, weighted columns, ms | 90 | 91 |

## Short-spine `cons` in place, and `cons apply` / `cons dip` phrases — 2026-11-08

Partial application written at run time, `x (q) cons apply`, paid for a list
the next word consumed at once. Each spine `cons` allocated a scratch value
array, ran the copy driver, then the materializer's profiling pass and a
second allocation for the header: about 0.15 µs against a refcount bump for
pushing the same quotation as a pre-nested literal. Two changes:

- **Short spines in place.** A `cons` whose head no leaf can hold (a list,
  symbol, dict, ...) decides the representation by itself, so with a tail of
  at most 16 elements it fills one header where the word runs, with no
  driver, scratch array, or profiling pass. Longer tails keep the budgeted
  copy.
- **`cons apply` and `cons dip` phrases.** `x (q) cons apply` runs `q` with `x`
  on the stack, which is what calling `(x q...)` does, and `x (q) cons dip`
  protects the value beneath `x` and does the same; neither builds the list.
  A symbol head would become a word of the built quotation, so it runs the
  words as written. `cons` moved into the sequence kernel family to head the
  phrases; the following words are checked against the live bindings like
  every phrase's.
- **`partial` was folded into `cons`.** As a prelude word,
  `(swap literal swap cons)`, it paid a definition call and three words over
  `cons`, and its `cons` ended the body, so `partial apply` in the caller's
  code never fused. It was first made a builtin with its own phrases
  (measured below), and then `cons` itself took on storing its head as data,
  which made `partial` the same word: the `partial` rows now describe
  `cons`, and `cons apply` / `cons dip` fuse for every head.

A 3-local loop of 300,000 iterations, ReleaseFast `-Dcpu=native`, x86_64 Linux
(Intel Core Ultra 5 125U), one P-core, internal ms net of the 41 ms loop that
pushes a literal and pops it; control `f15e191`:

| Body | Control | Treatment |
|---|---:|---:|
| `(1 -) (dip) cons pop` | 44 | 31 |
| `(1 -) (dip) cons dip` | 89 | 52 |
| `(1 -) (dip) cons (dip) cons apply` | 143 | 88 |
| `(1 -) (dip) partial pop` | 62 | 32 |
| `(1 -) (dip) partial dip` | 108 | 53 |
| `(1 -) (dip) partial apply` | 94 | 36 |
| `(((1 -) dip) dip) apply` (pre-nested) | 55 | 55 |

Fused `cons dip` now costs what calling the pre-nested literal costs. The
double-cons form
still builds its inner list, since the outer `apply` consumes it as a value. `tak(22,16,8)` on top of the native `cleave-n` branch,
whole process: the `(1 -) (dip) cons dip` form 400 → 364 ms, level with the
pre-nested 363 ms; the double-cons form 442 → 396 ms.

## Scalar programs write their result leaf directly — 2026-11-07

One compiler and one executor now serve `each`-family quotations and
straight-line arithmetic chains (`xs 2 * 1 + 3 * 7 -`), which compile to the
same scalar program. The executor used to compute every element into a
full-length staging array and copy it into a builder in a second phase, so it
could narrow an all-byte int result to bytes; a planned program now stores each
block into its result leaf, which may take over a uniquely held input. Before
that change a fused chain was about twice as slow as its words run one at a
time: the staging allocation, its safe-mode fill, and the copy outweighed the
passes fusion saved.

Zig 0.17.0 ReleaseSafe, native x86_64 Linux (Intel Core Ultra 5 125U, kernel
7.1.13-2-MANJARO), whole process, median of seven runs, each workload 50
passes over `1000000 range`. The unfused control wraps each word after the
first in `(…) apply`, which no chain crosses.

| Workload | Two-phase executor, ms | Direct leaf, ms | Words one at a time, ms |
|---|---:|---:|---:|
| int chain, `2 * 1 + 3 * 7 -` | 306 | 166 | 175 |
| int chain, `2 * 1 +` | 256 | 126 | 121 |
| `(2 * 1 + 3 * 7 -) each` | 301 | 177 | — |
| float chain, `2.0 * 1.0 + 3.0 * 7.0 -` | — | 130 | 172 |

The int chains are bound by the overflow-checked multiply, which costs the
same fused or not (39% of samples under `perf`), and by allocating and
releasing the result, which both routes pay.

## Nested typed gathers, and aggregates without `reduce-groups` — 2026-11-07

`table.aggregate` reducers are now only quotations, applied by `each` to each
group's slice, which `at` gathers through the group index lists in one call.
The fixed-symbol `reduce-groups` builtin is gone. A nested selector used to
walk one boxed element per index-cursor frame, even when the selector and the
source were both typed leaves. Such a pair now runs the same typed gather
kernel a flat index vector does, as one frame of the cursor.

Zig 0.17.0 ReleaseSafe, native x86_64 Linux (Intel Core Ultra 5 125U, kernel
7.1.13-2-MANJARO). Each figure is the fastest of five in-process runs after a
warmup, in milliseconds. The table has 1,000,000 int rows, keyed by row number
modulo the group count. The control is the tree before this change.
`reduce-groups` is that control's `` `sum ``, `` `count ``, and `` `min ``
symbol reducers, and the quotations are `(sum)`, `(len)`, and `((min) fold1)`.
Grouping alone takes about 105 ms at 100 groups and 208 ms at 200,000.

| Groups | Reducer | `reduce-groups` | Quotation, control | Quotation, now |
|---:|---|---:|---:|---:|
| 100 | sum | 115 | 252 | 120 |
| 100 | count | 114 | 268 | 119 |
| 100 | min | 116 | 277 | 142 |
| 200,000 | sum | 221 | 1,679 | 367 |
| 200,000 | count | 233 | 1,078 | 305 |
| 200,000 | min | 242 | 2,248 | 399 |

The parts at 200,000 groups, now: the gather takes 72 ms (290 before),
`(sum) each` 75, `((min) fold1) each` 101, and the recognized `(len) each` 4.
At 100 groups the gather takes 11 ms, against 130 before. What still separates
the quotation path from the removed builtin at many groups is a list
allocated per group and generic per-group application of the reducer.

## Reference-free objects skip the retirement queue — 2026-10-18

Every object whose count reached zero went through the retirement queue: an
enqueue under the queue mutex, a later pop under the same mutex, then the
free. Graph destruction also released one child per step and requeued its
parent after each one, so a result spine of N rows was pushed and popped N
times. A leaf list without code provenance owns no references and has no
retirement hook, so its final release now destroys it directly; and an object
being destroyed now stays with the drainer, one budget unit per edge, until it
is finished or the budget is spent. The queues alternate per object instead of
per edge.

Callgrind, `t v *` over a 250 × 250 float matrix, net of setup, Zig 0.16.0
ReleaseFast `-Dcpu=native`, x86_64 Linux (Intel Core Ultra 5 125U), control
`d8804e9`: 2,208 → 2,093 instructions per row. The wall-time effect is larger
than the instruction count, since each removed step was a mutex round trip.
Native medians, pinned to one P-core, seven to nine interleaved runs:

| Case | Control | Treatment |
|---|---:|---:|
| `t v *`, 100 × 100, ns per element | 3.15 | 2.30 |
| `t v *`, 250 × 250, ns per element | 1.88 | 1.65 |
| `t v *`, 1,000 × 1,000, ns per element | 0.95 | 0.90 |
| 2,000 × string `split`/`cat`/`join`, ms | 13 | 9 |
| 100 × building and dropping 500 rows of 100, ms | 27 | 22 |
| `1000 spectralnorm`, whole process, ms | 94.3 | 90.2 |
| `2000 spectralnorm`, whole process, ms | 341.4 | 334.2 |

## Pervasion children start where they are found — 2026-10-18

A pervasion child (one element pair of a list or dictionary, or the whole
operation) used to be pushed as a node frame, popped, and started; a typed leaf
it built was pushed again and popped to run. Children now start in place: one
either finishes at once, leaving its value for the parent, or leaves exactly one
frame (a container or a suspended typed leaf). The `binary` and `unary` frame
variants are gone. Each child is still charged the units its node frame and its
parent's return visit cost, so turn lengths are unchanged.

Callgrind, `t v *` over a 250 × 250 float matrix, net of setup, Zig 0.16.0
ReleaseFast `-Dcpu=native`, x86_64 Linux (Intel Core Ultra 5 125U), control
`fd796bf`: 2,359 → 2,208 instructions per row; `w (+) fold1`, 2,181 → 2,133.
Native wall time is within run-to-run variation on the matrix probes and on
whole spectralnorm. The remaining per-row cost is the arithmetic, allocating
and reclaiming result rows, and typed-state setup.

## Lists are one allocation — 2026-10-18

Every list was two allocations, an `Object` header and a separately allocated
payload, so that a payload could be reallocated behind its header (growth) or
swapped between headers (representation adoption). Both served only an
in-place `list.append` that nothing in the runtime called; the language's
`append` builds a new list. With that path removed, capacity is fixed at
allocation, a list's elements follow its header in the same block, and the
payload address is derived from the block rather than loaded. Allocating and
freeing a list is one allocator call each.

Callgrind, Zig 0.16.0 ReleaseFast `-Dcpu=native`, x86_64 Linux (Intel Core
Ultra 5 125U), control `c1ccb3f`: `t v *` over a 250 × 250 float matrix,
2,915 → 2,500 instructions per row; `1000 spectralnorm`, 0.628 → 0.585 G
instructions. Native medians, pinned to one P-core, seven interleaved runs:

| Case | Control | Treatment |
|---|---:|---:|
| `t v *`, 100 × 100, ns per element | 3.60 | 3.48 |
| `t v *`, 250 × 250, ns per element | 2.23 | 1.98 |
| `t v *`, 1,000 × 1,000, ns per element | 0.97 | 0.97 |
| 200 × nested `range`/`each`/`sum`, ms | 40 | 39 |
| 2,000 × string `split`/`cat`/`join`, ms | 17 | 13 |
| `1000 spectralnorm`, whole process, ms | 102 | 96 |
| `2000 spectralnorm`, whole process, ms | 364 | 350 |

Many short lists gain the most, since allocator calls are a larger share of
their cost.
## Pervasion frames advance in place — 2026-10-18

The pervasion cursor popped its top frame to advance it and, on almost every
path, pushed it back: sixteen push-backs across list and dictionary frames, one
for a suspended typed frame, and an error path in each that tore down the frame
it had popped. List and dictionary frames also kept a `result` field, and
dictionaries a `release` phase, only so a finished frame could be pushed back
and popped once more to hand its result over. Frames are now advanced where they
lie on the stack, which never moves an entry, and popped only when finished;
the stack owns every frame until then, so an error leaves it to the cursor's
`deinit` like any other. The push-backs, the popped-frame error paths, both
`result` fields, and the `release` phase are gone.

An inline path that ran typed rows inside the list frame was measured against
this and removed: with frames in place it saved about 160 instructions per row
but no consistent wall time.

Callgrind, `t v *` over a 250 × 250 float matrix, net of setup, Zig 0.16.0
ReleaseFast `-Dcpu=native`, x86_64 Linux (Intel Core Ultra 5 125U), control
`78c135e`: 2,915 → 2,764 instructions per row. Native medians, pinned to one
P-core, seven interleaved runs, ns per element:

| Matrix | Control | Treatment |
|---|---:|---:|
| 100 × 100 | 3.92 | 3.50 |
| 250 × 250 | 2.33 | 2.17 |
| 1,000 × 1,000 | 1.08 | 1.00 |

The rest of a row's fixed cost is spread across allocating the result row,
reclaiming the previous one, and preparing the typed state. Swapping glibc
`malloc` for Zig's `smp_allocator` removed about 590 instructions per row but
did not change wall time at these sizes and slowed whole spectralnorm.

## Table-driven numeric plan selection — 2026-10-18

Every typed leaf operation, including each row of a spine, selected its plan
through a chain of comparisons over every left class, right class, and shape,
and nested rows first ran the character-kernel classification, which a numeric
row always fails. Selection is now one indexed load from a comptime table whose
index order is checked at compile time, and the numeric builder runs first; the
two builders accept disjoint operands, so the order changes no result.

Callgrind, `t v *` over a 250 × 250 float matrix, net of setup, Zig 0.16.0
ReleaseFast `-Dcpu=native`, x86_64 Linux (Intel Core Ultra 5 125U), control
`eb4c73f`: 3,129 → 2,915 instructions per row. Native medians, pinned to one
P-core, seven interleaved runs: 3.67 → 3.60 ns per element at 100 × 100,
2.30 → 2.20 at 250 × 250, and 1.00 → 0.97 at 1,000 × 1,000.

## Checked vector blocks: one fault test, no fresh staging — 2026-10-17

Four costs sat around the arithmetic of a checked vector operation:

- **Two fault tests per vector.** The loop reduced and branched on a fault mask
  for every vector: `@reduce(.And, finite)` inside the float body to choose its
  exact path, then `@reduce(.Or, faults)` to stop early. It now ORs each
  vector's mask into a block accumulator and tests it once. The float body's
  mask is the cheap non-finite test; a nominated block reruns the exact mask
  before it is declared faulted.
- **Masks crossing the body boundary.** Carried as `@Vector(lanes, bool)`, a
  mask was packed to a bitmask and re-expanded on every vector, which at first
  made the block test slower than the per-vector one. Masks are now lane-width
  integers, the shape a vector compare produces.
- **Staging fresh outputs.** Every block was computed into a staging array and
  copied out with `memcpy`, even when the output was freshly allocated. A fresh
  output's range is now written in place, as one block per charged range. Only
  a claimed input buffer still stages, bounded by the staging array.
- **Loop control.** `while (index + lanes <= end) : (index += lanes)` kept two
  induction variables and cost more than the arithmetic. Counting whole vectors
  lets LLVM keep one and unroll by four.

Separately, `PervadeCursor.Frame` was 816 bytes because its dictionary variant
holds a match cursor and a materializer inline; the list, binary and typed
variants a row actually moves are 64–224 bytes. Every pop and push copied the
full union. Dictionary frames now live behind a pointer.

Callgrind, net of setup, 20 calls at N=2,000 (80 M elements), Zig 0.16.0
ReleaseFast `-Dcpu=native`, x86_64 Linux (Intel Core Ultra 5 125U), control
`ca195af`:

| Operation | Control Ir/element | Treatment Ir/element |
|---|---:|---:|
| `t v *` (rows times broadcast scalars, fresh rows) | 7.83 | 2.82 |
| `w (+) fold1` (row-wise adds into an adopted accumulator) | 7.30 | 3.74 |

Native medians, same builds, on AC power, pinned to one P-core, 7–9
interleaved runs; internal milliseconds unless marked whole process:

| Case | Control ReleaseFast | Treatment ReleaseFast | Control ReleaseSafe | Treatment ReleaseSafe |
|---|---:|---:|---:|---:|
| 10 × `t v *`, N=2,000 | 55 | 46 | 132 | 126 |
| 10 × `w (+) fold1`, N=2,000 | 26 | 23 | 38 | 35 |
| 20 × `v v *` over 1M floats | 24 | 19 | 67 | 63 |
| 20 × `v v +` over 1M floats | 24 | 19 | 67 | 63 |
| `2000 spectralnorm` iteration | 302 | 261 | 689 | 651 |
| `2000 spectralnorm`, whole process | 413 | 370 | 867 | 831 |

Peak RSS is unchanged. Instructions fell further than time: at N=2,000 the
multiply streams a 32 MB matrix and writes a 32 MB result, and its per-element
cost now sits within 1.3× of K's. At small N the gap is per row, not per
element: at N=250 a row costs about 3,100 instructions, of which about 250 are
arithmetic. Most of the rest is allocating the result row (glibc `malloc` on a
size its per-thread cache does not hold), reclaiming the previous one, and
selecting and preparing the typed plan. ReleaseSafe gains less because its
safety checks, not the fault test, dominate its kernels.

## Empty markers without payload clears — 2026-10-17

Zig 0.16 lowers an assignment of `null` to `?T`, or of a void variant to a
`union(enum)`, as a store of the whole constant, including the payload bytes
that are logically undefined. LLVM turns that into `memset(dest, 0, @sizeOf)`,
and on Linux the linked `memset` is compiler-rt's byte-at-a-time loop rather
than glibc's. Three such stores ran once per element on every generic
pervasion step: `ChunkStack.pop` emptying its inline `union(enum) { empty,
item: Frame }` element (824 bytes, introduced by the inline-first A/B above),
`Owned(PervadeCursor)` emptying its `?PervadeCursor` (944 bytes), and
`ReductionDriver` setting its `?Owned(PervadeCursor)` to `null` (952 bytes).
`ChunkStack` now pairs an undefined element with a `first_full` flag, `Owned`
pairs its payload with a `present` flag, and `ReductionDriver` holds a
non-optional `Owned` that starts as `.none`. Emptying is a one-byte store.

Callgrind instruction counts, Zig 0.16.0 ReleaseFast `-Dcpu=native`, x86_64
Linux (Intel Core Ultra 5 125U), control `026ef29`:

| Workload | Control Ir | Treatment Ir | Control memset share | Treatment memset share |
|---|---:|---:|---:|---:|
| 300 `0.0 (+) fold`s over a mixed 1,000-element vector | 1.81 G | 0.35 G | 81.0% | <0.1% |
| `1000 spectralnorm` (weighted columns) | 1.30 G | 1.02 G | 22.5% | <0.1% |

Native wall-clock medians, same build, pinned to one P-core, 7–9 shuffled
runs; internal milliseconds unless marked as whole process:

| Case | Control | Treatment |
|---|---:|---:|
| 1,000 mixed `sum`s of 1,000 elements | 499 | 76 |
| 1,000 nested `[0.0] (+) fold`s of 1,000 elements | 686 | 177 |
| 1,000 mixed `v v +` | 257 | 183 |
| 10 row-wise `(+) fold1` over 2,000×2,000 floats | 38 | 26 |
| `2000 spectralnorm`, whole process | 474 | 418 |
| `1000 spectralnorm`, whole process | 144 | 119 |

Typed kernels, transpose, and peak RSS are unchanged. The compiler-rt routine
itself is left alone: with these stores gone it is under 0.1% of both profiles,
and arm64 macOS already links the platform `memset`. Other large optional or
union clears remain outside per-element paths, chiefly in port and native-module
setup. The generic path's largest remaining cost is `memcpy` of the cursor and
its frames by value, about 320 instructions per element.

## CSV and table primitives — 2026-09-10

Baseline is the committed columnar implementation `05454f6`; updated is the
ABI 7 implementation with forward construction, cached CSV conversions,
shared hash grouping, and whole-key dictionary batches. Both executables use
Zig 0.16.0 ReleaseSafe on macOS 26.6.2 arm64, with `ECL_WORKERS=1`.
Each workload has one warmup and three measured runs. Values below are medians;
peak memory is the median process maximum RSS from `/usr/bin/time -l`, including
input, output, and runtime memory. Stage clocks have millisecond resolution.
Baseline and updated use identical fixed input files, verified by SHA-256.

The final benchmark exited 0. Completed baseline runs were
retained while updated runs were repeated after compacting CSV descriptors;
failed benchmark setup runs are excluded. No builds or tests ran concurrently
with measured workloads.

### CSV stages

All times are milliseconds, rates are input MiB/s during parsing, and memory
is MiB. Each cell shows **baseline → updated**. `bytes` uses `fs.read-bytes`;
`text` uses `fs.read-text`. Parsing uses automatic inference and headers, then
`dict.from-lists table.from-columns` constructs the table. File reading and
UTF-8 decoding are included in the read stage, separately from parsing.

| Workload | Input | Read ms | Parse ms | Table ms | Parse MiB/s | Peak MiB |
|---|---|---:|---:|---:|---:|---:|
| all_bands_discography | bytes | 6 → 7 | 1376 → 899 | 21 → 13 | 19.3 → 29.5 | 432.6 → 499.4 |
| all_bands_discography | text | 306 → 307 | 1526 → 936 | 22 → 14 | 17.4 → 28.3 | 528.6 → 595.4 |
| complete_roster | bytes | 24 → 22 | 3063 → 1783 | 24 → 20 | 23.6 → 40.6 | 826.9 → 915.8 |
| complete_roster | text | 853 → 842 | 3801 → 2224 | 28 → 26 | 19.1 → 32.6 | 1210.9 → 1299.8 |
| escaped | bytes | 3 → 3 | 316 → 188 | 6 → 6 | 31.1 → 52.2 | 74.4 → 79.9 |
| labels_roster | bytes | 5 → 5 | 795 → 512 | 14 → 10 | 20.9 → 32.5 | 254.3 → 287.0 |
| labels_roster | text | 197 → 192 | 865 → 528 | 13 → 10 | 19.2 → 31.5 | 286.4 → 319.0 |
| late-mismatch | bytes | 0 → 0 | 90 → 60 | 6 → 6 | 19.8 → 29.7 | 30.3 → 35.4 |
| metal_bands | bytes | 7 → 7 | 1061 → 602 | 11 → 9 | 27.5 → 48.5 | 230.8 → 252.0 |
| metal_bands | text | 338 → 334 | 1428 → 674 | 12 → 11 | 20.5 → 43.4 | 326.9 → 348.1 |
| metal_bands_roster | bytes | 8 → 8 | 1184 → 676 | 12 → 10 | 26.5 → 46.4 | 264.9 → 290.6 |
| metal_bands_roster | text | 357 → 361 | 1503 → 764 | 14 → 11 | 20.9 → 41.0 | 360.9 → 386.6 |
| numeric | bytes | 1 → 1 | 281 → 172 | 9 → 8 | 20.2 → 33.1 | 52.9 → 65.7 |

The five real workloads are the metal datasets listed above. The synthetic
numeric workload has 100,000 rows and eight columns; escaped has 100,000 rows
and three columns with quotes, Unicode, and embedded newlines; late-mismatch
has 100,000 rows and three columns ending in a spelling-preserving text fallback.

### Grouping, joins, and reduction

Setup constructs the input before the measured operation. Rates are rows/s;
all pairs again show baseline → updated. Composite baseline is `flip group`;
updated is `group-columns`. Aggregation compares gathered `(sum)` / `(len)`
quotations with fixed `` `sum `` / `` `count `` reducers on the same data.

| Workload | Rows | Setup ms | Operation ms | Rows/s | Peak MiB |
|---|---:|---:|---:|---:|---:|
| group-low | 100,000 | 0 → 0 | 3 → 4 | 33333333 → 25000000 | 15.9 → 17.0 |
| group-low-large | 1,000,000 | 2 → 2 | 26 → 41 | 38461538 → 24390244 | 112.1 → 120.5 |
| group-high | 20,000 | 0 → 0 | 512 → 17 | 39062 → 1176471 | 10.3 → 10.7 |
| composite-low | 50,000 | 0 → 0 | 3625 → 4 | 13793 → 12500000 | 16.8 → 12.2 |
| composite-high | 3,000 | 0 → 0 | 2509 → 3 | 1196 → 1000000 | 6.0 → 6.0 |
| join | 3,000 | 0 → 0 | 2570 → 25 | 1167 → 120000 | 8.7 → 9.4 |
| aggregate | 100,000 | 0 → 0 | 44 → 19 | 2272727 → 5263158 | 22.2 → 20.1 |

Low-cardinality scalar grouping repeats eight integer keys; high-cardinality
uses distinct integers. Composite-low combines row indices modulo 32 and 7
(224 groups); composite-high repeats the distinct row index in two columns.
Join matches 3,000 distinct keys, with two columns on each side. Aggregation
has 100 groups and computes sum and count over 100,000 values.

### Regressions and limits

Real CSV parsing improves approximately 1.5–2.1× in this run. CSV memory remains
higher: preserving original spans and cached numeric bits adds staging storage,
and staged chains remain transaction-owned during output construction. The
first measured implementation used seven words per descriptor. Packing scalar
metadata reduces this to five without narrowing offsets, lengths, or numeric
bits; the final table includes that reduction. Numeric synthetic peak RSS is
52.9 → 65.7 MiB, and real byte-input increases range from about 9% to 15%.
This is an explicit memory-for-repeated-conversion tradeoff, not a memory win.

The eight-key scalar workload regresses from 3 to 4 ms. Increasing it tenfold
confirms a repeatable regression, 26 → 41 ms, rather than only clock rounding.
The shared hash path replaces short typed linear searches with per-row hashing
and a row-sized index initialization; it removes quadratic discovery cost but
has higher overhead at very low cardinality. High-cardinality, composite,
join, and aggregate workloads improve. Very small timings and unusually large
speedup ratios should not be treated as portable constants.

### Verification

The final `zig build precommit test-ecl test-native-acceptance test-snapshots
-Doptimize=ReleaseSafe -j4` run exited 0. Focused cancellation/session-reuse tests
for the column primitives exited 0. Initialized-Session allocation-failure
sweeps for CSV, dictionary operations, tables, and column primitives exited 0;
the CSV sweep was repeated after descriptor compaction. Commands used closed
stdin and bounded timeouts.

The independent Python CSV oracle compared every one of 13,644,293 real data
fields, headers, and inferred column types, plus generated text and numeric
cases; the final binary passed (exit 0). Public tests cover whole string and
composite dictionary keys, defaults, duplicates, assignment ordering, malformed
selectors, reducers, and mixed quotation/symbol aggregates. Standalone SDK
fixtures cover staging direction and sealing, budget retries, initialized
prefixes, chunk boundaries, UTF-8, and partial text construction. Deliberately
incorrect grouped-reduction and SDK assertions each failed their intended
selected test before being restored.

## Shared string identity and length-map idiom — 2026-09-10

This comparison isolates the changes in `cc41a0d` against `18be833`: shared string
hash/equality traversal over typed character buffers, and guarded recognition
of `(len) each` on list inputs. Both executables are Zig 0.16.0 ReleaseSafe on
macOS 26.6.2 arm64 with `ECL_WORKERS=1`. Each version has one warmup and three
measured runs on the same files; the table reports median milliseconds.

The inputs are `metal_bands.csv` (183,397 rows) and
`all_bands_discography.csv` (636,801 rows). Parsing happens before table timers.
The Band ID join returns 638,937 rows and 12 columns in both versions. Stage
measurements use public operations matching the table implementation and
retain intermediate values; their sum need not equal the full join, which
includes validation and has different temporary lifetimes. Millisecond clocks
limit precision for short stages.

| Operation | Before | After |
|---|---:|---:|
| country grouping | 256 | 26 |
| composite grouping | 538 | 44 |
| symbol aggregate | 258 | 31 |
| quotation aggregate | 278 | 43 |
| join left grouping | 173 | 176 |
| join right grouping | 203 | 203 |
| join distinct lookup | 160 | 158 |
| join group lengths | 160 | 1 |
| join match lengths | 134 | 1 |
| join left gather | 217 | 217 |
| join right gather | 152 | 151 |
| whole join | 1336 | 1036 |

Country grouping improves about 9.8× and country/status composite grouping
about 12.2×. The two interpreted length passes fall from 294 ms combined to
about 2 ms; the complete join improves from 1,336 to 1,036 ms (about 22% less
time). Numeric join grouping and output gathering remain essentially unchanged.
String grouping and map dispatch were the intended targets of these changes;
this comparison does not attribute any improvement to CSV parsing itself.

The optimized string cursors keep the generic per-codepoint hash semantics
across character widths and generic character lists. Charged ranges contain
at most 256 characters. The idiom checks the trusted built-in binding on each
application, retains generic execution for dictionary inputs, and preserves
errors for non-list elements.

Each measurement process exited 0; no builds or tests ran alongside the
measurements. This document retains the methodology, rationale, and results;
transient benchmark artifacts are not maintained in the repository.

Verification passed with `zig build precommit differential test-ports
-Dport-test-filter="native: column primitives" -Doptimize=ReleaseSafe -j4`
(exit 0), plus the table language tests and the initialized-Session column
primitive allocation-failure sweep (exit 0). Deliberately incorrect string-hash
and idiom-hit assertions failed their intended selected suites and were restored.
Cancellation tests cover active string hashing, mixed-width string comparison,
and the recognized length map, followed by Session reuse. The complete grouped
aggregate and 144,226,682-byte serialized join result have identical SHA-256
hashes before and after.

### Boolean reductions, generic gathers, and join keys — 2026-09-10

Compared against `cc41a0d`, using Zig 0.16.0 ReleaseSafe on macOS 26.6.2
arm64 with `ECL_WORKERS=1`. The fixed inputs remain `metal_bands.csv`
(183,397 rows, seven columns) and `all_bands_discography.csv` (636,801 rows,
six columns). Each workload used one warmup process and three measured
processes. No builds or tests ran alongside timing measurements; every
measurement process exited 0. Parsing precedes the stage timers.

A standalone join, without the stage experiment's retained intermediate
structures, produces 638,937 rows and twelve columns:

| Standalone join | Before | After |
|---|---:|---:|
| Median join time | 661 ms | 241 ms |
| Output throughput | 0.97 million rows/s | 2.65 million rows/s |
| Median process peak RSS | 1,009 MiB | 801 MiB |

The join is about 2.74× faster with 21% lower peak RSS. Measured times were
658/661/662 ms before and 241/241/242 ms after. RSS comes from `/usr/bin/time
-l` and includes CSV loading, the retained result, and process teardown;
the join timer excludes CSV loading and final teardown. These times are not
directly interchangeable with the earlier retained-intermediate stage runs.

Repeating the previous hotspot stage script gives these medians:

| Stage | Before (ms) | After (ms) |
|---|---:|---:|
| Composite numeric left grouping | 166 | 81 |
| Composite numeric right grouping | 206 | 99 |
| Composite numeric dictionary lookup | 158 | 20 |
| Individual generic/text output column gather | 35–37 | 4–6 |
| Individual numeric output column gather | 0–1 | 1 |
| Standalone boolean mask fold | 695 | <1 |
| Filter gather | 32 | 4 |
| Complete `table.where` | 534 | 14 |
| Country grouping | 32 | 20 |
| Country/status grouping | 54 | 38 |

The composite-key rows deliberately retain the old key shape to exercise
shared cursor improvements. Production single-column joins now use scalar
keys. Filtering selects even Band IDs. Sub-millisecond stage values are
below the timer's resolution; stage times are not additive because intermediate
lifetimes differ. The retained-intermediate whole-join samples were more
variable, so the standalone join above is the primary end-to-end comparison.

Recognized reductions over eight million elements, with ten reductions per
measurement batch, use the same typed loop for `fold` and `fold1`:

| Reducer | `fold` median per reduction | `fold1` median per reduction |
|---|---:|---:|
| `and`, alternating 0/1 bytes | 6.7 ms | 5.8 ms |
| `or`, alternating 0/1 bytes | 8.5 ms | 6.9 ms |
| `+`, integer range | 18.2 ms | 18.2 ms |

`fold1` does not copy the input tail. Boolean reductions still validate every
operand, including values after a determining zero or one. Generic gathers
transfer completed generic storage directly; the shared materializer retains
narrowing behavior for selected scalar values.

`zig build precommit -Doptimize=ReleaseSafe -j4`, the differential suite,
`test-ecl`, `test-snapshots`, focused column-primitive cancellation/session
reuse, and initialized-Session column-primitive OOM coverage passed. The
standalone scalar-composite cursor test also passed in ReleaseSafe with
allocation disabled and an exhausted shared work budget. Deliberately wrong
boolean-idiom and list-key join assertions failed their selected differential
and language suites; both were restored before final verification.

The complete grouped aggregate (23,295 bytes) and serialized join
(144,226,682 bytes) match the baseline byte-for-byte.
