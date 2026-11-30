# Portable package-lock example

This project imports the source-only fixture package `a` and prints `42`. Its
version-controlled manifest and format-3 lock pin the complete dependency graph.
The local alias `smoke` does not rename the module `a`.

Run this workflow from the repository root. The seed script uses the maintained
application's public cache API to store the checked-in deterministic archive.
The illustrative HTTPS URL is never fetched, because every synchronization
below is offline.

```sh
zig build -Doptimize=safe
export ECL_CACHE="$PWD/.zig-cache/pkg-example-cache"
ECL_PATH=apps/pkg ./zig-out/bin/ecl examples/pkg-smoke/seed-cache.ecl
cd examples/pkg-smoke
ECL=../../zig-out/bin/ecl
"$ECL" pkg sync --offline
"$ECL" main.ecl
"$ECL" pkg verify
"$ECL" pkg tree
"$ECL" pkg why a.answer
git diff --exit-code -- ecl.pkg ecl.lock
```

The program prints `42`. Synchronization leaves the portable lock unchanged
and unpacks the dependency beneath `.ecl/packages/`, where module search finds
it. Synchronization writes no other file for the interpreter to read. A fresh
checkout of the manifest and lock reproduces the same graph when its pinned
artifact is available. A dependency change requires `ecl pkg update`, because
ordinary sync never updates a lock silently.
