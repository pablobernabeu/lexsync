# Read a UTF-8 CSV file by the rule both engines share

Every header name and cell is trimmed of spaces, tabs, carriage returns
and line feeds. After trimming, an empty cell and `NA` (quoted or not)
are missing, and every other word, `null`, `nan` and `none` included, is
a value. Each column not named in `as_character` then takes its type
from all of its values: numeric when every value is a plain decimal
number (no thousands separators), logical when every value is TRUE or
FALSE in upper, lower or title case, and text otherwise. Dates are never
parsed. A UTF-8 byte-order mark is ignored, a line may end in a line
feed, a carriage return or both, and a blank line is skipped.

## Usage

``` r
read_csv_utf8(path, as_character = character(0), delim = ",")
```

## Arguments

- path:

  Path to a CSV file.

- as_character:

  Character vector of column names that stay text, trimmed. A name the
  file's header does not carry is ignored, and `TRUE` keeps every column
  as text.

- delim:

  `","`, or a tab character for a tab-separated file, which is read with
  no quoting, as tab-separated corpora such as SUBTLEX-US and Lexique
  are written: a quotation mark there is part of the cell.

## Value

A data frame (a tibble). An empty file gives one with no columns.

## Details

A row with more cells than the header is refused, and the error names
the file and the row. A comma inside a cell needs quotation marks round
the cell. The cells that a short row lacks are missing.

A quotation mark at the start of a cell opens it, and one inside it is
doubled. A mark that is never closed is refused, as is any text but
spaces and tabs between the closing mark and the end of the cell, which
shows that a mark was left open or not doubled. The error names the file
and the row in which the cell opens. A mark elsewhere in an unquoted
cell, as in `5" tall`, is part of the cell, but in the header it is
refused. A mark left open that the next mark happens to close at the end
of a cell cannot be told from a quoted cell that holds a line break.

A file compressed as `.gz`, `.bz2`, `.xz` or `.zip` is unpacked and read
by the same rules.
