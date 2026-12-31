# Validate a lexicon against the schema column contract

A lexicon needs the columns that the schema's `lexicon_schema$required`
lists, and in any case `word` and the frequency column, which
[`load_lexicon()`](https://pablobernabeu.github.io/lexsync/r/reference/load_lexicon.md)
reads. A schema without the block, or with nothing in it, requires those
two alone.

## Usage

``` r
validate_lexicon(df, schema)
```

## Arguments

- df:

  A candidate lexicon data frame.

- schema:

  The parsed schema, such as
  `yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))`.

## Value

`TRUE`, invisibly, or an informative error.
