# Build an experimental candidate pool by filtering a lexicon

A filter naming a column the frame does not have is silently skipped,
because the same function filters lexica, supplied pools and pair
tables, and those carry different columns. The cost is that a misspelt
key silently widens a selection, so every caller that takes its filters
from a design checks the names against the frame first:
[`run_pipeline()`](https://pablobernabeu.github.io/lexsync/r/reference/run_pipeline.md)
for `pool_filters`,
[`match_stimuli()`](https://pablobernabeu.github.io/lexsync/r/reference/match_stimuli.md)
for a condition's `define_by`, and the pair selector for both.

## Usage

``` r
build_pool(lexicon, filters = NULL)
```

## Arguments

- lexicon:

  A lexicon data frame.

- filters:

  A named list mapping columns to filters. A numeric vector of two
  values is an inclusive range, `c(min, max)`, and any other vector a
  set of permitted values, compared as the details describe. To permit
  exactly two numbers, write them as text, as in `c("1", "3")`. A list
  is read element by element, as a design's YAML gives it: `list(1, 3)`
  is a range, and `list(TRUE, 2.5)` permits two values, since a boolean
  is not a number. Such a mixture needs
  [`list()`](https://rdrr.io/r/base/list.html), because `c(TRUE, 2.5)`
  is already the numbers 1 and 2.5.

## Value

The filtered lexicon, with row names dropped. A row missing the filtered
column is dropped under either kind of filter, and a range with a
reversed or non-finite bound is an error rather than an empty pool. So
is a range on a column that holds text, as one cell such as `n/a` makes
a column read from a CSV file.

## Details

The cells and the permitted values of a set are compared as text. A
whole number is written in full, `100000` and not `1e+05`, and any other
number to 15 significant digits without an exponent, so the computed
value `0.1 + 0.2` matches 0.3. Where one of the two is a number and the
other is text, text that writes a number counts as that number, so
`1e-5`, `"1e-05"` and `"0.00001"` permit the same cells of a numeric
column. Two texts match only when they are the same text. A whole number
past 2^53 is compared as the double nearest it, which it may share with
its neighbours, so an identifier that long is better given a letter,
which makes it text.

## Examples

``` r
schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
lex <- load_lexicon(system.file("extdata", "en_example.csv", package = "lexsync"),
                    schema)
nrow(build_pool(lex, list(length = c(4, 6), frequency = c(4, 6))))
#> [1] 440
```
