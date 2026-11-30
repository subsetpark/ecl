# RFC 4180 parsing and canonical emission over a corpus that holds CRLF and LF
# records, empty fields, a first row that looks like a header, leading-zero
# text, a semicolon, an embedded comma, an embedded newline, and an escaped
# quote.
`cwd "test/acceptance/csv-corpus.csv" fs.read-text `corpus set

# Every record is a row of text fields; nothing is converted.
corpus csv.parse `rows set
rows io.pp
rows len io.pp
rows (len) each io.pp
rows 1 at first io.pp
rows 4 at first io.pp

# Canonical emission is CRLF-terminated and quotes exactly what must be quoted.
rows csv.emit io.pp

# Emission is the inverse of parsing on its own canonical output.
rows csv.emit csv.parse rows match? io.pp

# Empty input maps to no rows, and back to the empty string.
"" csv.parse len io.pp
"" csv.parse csv.emit len io.pp

# Malformed quoting raises `parse, and invalid rows raise `type or `shape.
("\"unclosed" csv.parse) @attempt `err at `kind at io.pp
("a\"b" csv.parse) @attempt `err at `kind at io.pp
(5 csv.parse) @attempt `err at `kind at io.pp
((5) wrap csv.emit) @attempt `err at `kind at io.pp
(5 wrap csv.emit) @attempt `err at `kind at io.pp
([] wrap csv.emit) @attempt `err at `kind at io.pp

# Ragged records raise `shape, and a blank record is one empty field.
("a,b\nc" csv.parse) @attempt `err at `kind at io.pp
("a,b\n\n" csv.parse) @attempt `err at `kind at io.pp
"a\n\n" csv.parse io.pp
