# Package data APIs

These modules ship with the package application, which finds them by module
search in its own directory. They are ordinary ECL sources, available within
that application.

## pkg.data

Pure structural helpers shared by the package-format modules.

### assert-inert-entry
`( pair -- )` — Discard an inert dict entry, or raise `` `domain `` with its key
when its value recursively contains an executable word.

### read-one
`( text -- form )` — Parse exactly one form without evaluating it. Raises
`` `parse `` when the text cannot be read, and `` `shape `` when it holds zero
forms or more than one form.

#### Examples

```ecl
"[1 2]" pkg.data.read-one
# => [1 2]
```

### sorted-entries
`( dict -- pairs )` — Return a dict's entries in ascending key order.

## pkg.name

### valid?
`( value -- bool )` — Test the canonical dot-joined lowercase package-name
grammar without raising.

### hash?
`( value -- bool )` — Test for `sha256-` followed by exactly 64 lowercase
hexadecimal digits.

### url?
`( value -- bool )` — Test for a nonempty HTTPS URL without credentials.

### commit?
`( value -- bool )` — Test for a full 40-digit lowercase hexadecimal Git commit ID.

### owns?
`( package-name module-name -- bool )` — Return 1 when a package owns a module
name: the name itself, or a name continuing after a `.` boundary. `foo` owns
`foo.bar` and does not own `foobar`. Raises `` `type `` for an operand that
is not a string, and `` `domain `` for a malformed canonical name.

#### Examples

```ecl
"foo" "foo.bar" pkg.name.owns?
# => 1
```

### collides?
`( names -- bool )` — Return 1 when any two canonical names overlap under
`pkg.name.owns?`.

## pkg.version

### validate
`( candidate -- parts )` — Validate a package version and return its core
fields and prerelease identifiers. Raises `` `type `` for a candidate that is
not a string, and `` `domain `` for a spelling outside the supported SemVer
grammar.

### less?
`( left right -- bool )` — Return 1 when the left version precedes the right
under Semantic Versioning 2.0.0 §11. Both operands are validated.

#### Examples

```ecl
"1.2.0" "1.10.0" pkg.version.less?
# => 1
```

### max
`( versions -- version )` — Return the greatest member of a nonempty list of
version strings. Every member is validated before any comparison. Raises
`` `shape `` for the empty list, and `` `type `` for an operand that is not a
list or a member that is not a string.

## pkg.manifest

### validate-source
`( source -- source )` — Validate an exact archive source (kind, url) or
Git source (kind, url, commit). A URL must use HTTPS without credentials, and
a commit must contain exactly 40 lowercase hexadecimal digits.

### write-source
`( source -- text )` — Render a validated source in canonical field order.

### validate-requirement
`( requirement -- requirement )` — Validate and return one exact target
package, minimum version, tagged source, and hash declaration.

### validate
`( candidate -- manifest )` — Return a valid manifest unchanged, or raise.
Raises `` `type `` for a candidate that is not a dict. Raises `` `domain `` for
an undeclared key, an unsupported format, a malformed name, version, hash, or
URL, a requirement on the package itself, an ownership collision, or a value
that contains an executable word. Sources must be distinct, safe, portable
glob strings. Requirement keys are local aliases, and they do not rewrite
module names.

### read
`( text -- manifest )` — Parse one form with `pkg.data.read-one`, validate it,
and never evaluate it.

### write
`( manifest -- text )` — Validate a manifest and render its stable one-line
form with a terminal newline, preserving requirement dictionary insertion
order.
