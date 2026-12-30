# Every code point Python's str.strip() removes, i.e. every one whose
# str.isspace() is true: the Unicode White_Space property plus the C0
# information separators U+001C-U+001F. test_querying.py pins this same list
# against str.strip() itself, so the two engines are held to one definition.
STRIPPED <- c(0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x1C, 0x1D, 0x1E, 0x1F, 0x20,
              0x85, 0xA0, 0x1680, 0x2000:0x200A, 0x2028, 0x2029, 0x202F,
              0x205F, 0x3000)
# Format characters, not whitespace: a zero-width space, a Mongolian vowel
# separator and a word joiner must survive in both engines.
KEPT <- c(0x200B, 0x180E, 0x2060)

# The lexicon fixtures carry non-ASCII, so write the bytes rather than trusting
# the session's native encoding to render them (Windows).
write_utf8 <- function(text, path) {
  con <- file(path, open = "wb")
  on.exit(close(con), add = TRUE)
  writeBin(charToRaw(enc2utf8(text)), con)
}

test_that(".trim_invariant strips exactly the whitespace Python strips", {
  padded <- vapply(STRIPPED, function(cp) paste0(intToUtf8(cp), "x", intToUtf8(cp)),
                   character(1))
  expect_identical(.trim_invariant(padded), rep("x", length(STRIPPED)))

  kept <- vapply(KEPT, function(cp) paste0(intToUtf8(cp), "x", intToUtf8(cp)),
                 character(1))
  expect_identical(.trim_invariant(kept), kept)

  expect_identical(.trim_invariant(NA_character_), NA_character_)
  expect_identical(.trim_invariant("  "), "")
})

test_that("load_lexicon validates and computes basic dimensions", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  path <- system.file("extdata", "en_example.csv", package = "lexsync")
  lex <- load_lexicon(path, schema, language = "english")
  expect_true(all(c("word", "freq_zipf", "length", "frequency", "id") %in% names(lex)))
  expect_equal(lex$length, nchar(lex$word))
  expect_false(any(duplicated(lex$word)))
})

# Pins the same contract as test_load_lexicon_needs_word_and_the_frequency_column in the
# Python engine's test_querying.py. This engine stopped at a lexicon without the frequency
# column with an empty message, and the Python engine raised a bare KeyError.
test_that("load_lexicon needs word and the frequency column the schema names", {
  load <- function(header, schema) {
    path <- tempfile(fileext = ".csv")
    writeLines(c(header, "cat,4.5,noun"), path)
    load_lexicon(path, yaml::yaml.load(schema))
  }
  missing <- "lexsync: lexicon is missing required column(s): %s"
  other <- "dimensions: {frequency: {column: zipf_us}}"
  expect_error(load("form,freq,pos", "seed: 1"), sprintf(missing, "'word', 'freq_zipf'"),
               fixed = TRUE)
  expect_error(load("form,zipf_us,pos", other), sprintf(missing, "'word'"), fixed = TRUE)
  expect_error(load("word,freq_zipf,pos", other), sprintf(missing, "'zipf_us'"), fixed = TRUE)
  # What the schema lists comes first, and the two are required beside it.
  expect_error(load("word,freq,pos", "lexicon_schema: {required: [aoa, word]}"),
               sprintf(missing, "'aoa', 'freq_zipf'"), fixed = TRUE)
  expect_error(load("word,freq_zipf,pos", "lexicon_schema: {required: aoa}"),
               sprintf(missing, "'aoa'"), fixed = TRUE)
  # A lexicon under another frequency column needs no freq_zipf.
  expect_identical(load("word,zipf_us,pos", other)$frequency, 4.5)
})

test_that("add_neighbourhood computes Coltheart's N and OLD20", {
  df <- data.frame(word = c("cat", "car", "cap", "dog"), stringsAsFactors = FALSE)
  out <- add_neighbourhood(df, reference = df$word, n_old = 2)
  # 'cat' differs from 'car' and 'cap' by a single substitution -> N = 2
  expect_equal(out$n_density[out$word == "cat"], 2L)
  expect_true(all(out$old20 > 0))
})

test_that("build_pool filters by numeric range and membership", {
  df <- data.frame(word = letters[1:5], frequency = 1:5, pos = "n", stringsAsFactors = FALSE)
  expect_equal(nrow(build_pool(df, list(frequency = c(2, 4)))), 3)
  expect_equal(nrow(build_pool(df, list(pos = "n"))), 5)
})

# Pins the same contract as test_load_lexicon_drops_missing_words in the Python
# engine's test_querying.py: a missing word must be dropped, not coerced to a
# word-like string, or the two engines' ids diverge from this row on.
test_that("load_lexicon drops rows whose word is missing", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("word,freq_zipf", "cat,5.0", ",4.0", "dog,3.0", "NA,2.0", "cow,1.0"), path)
  lex <- load_lexicon(path, schema)
  expect_identical(lex$word, c("cat", "cow", "dog"))
  expect_identical(lex$id, 1:3)
})

# Pins the same contract as test_load_lexicon_strips_unicode_whitespace in the
# Python engine's test_querying.py. The word is the canonical key behind every
# byte-order tie-break, so base R's trimws() -- which leaves a no-break space or
# a form feed in place where Python's str.strip() removes them -- would key,
# sort and number such a lexicon differently from the Python engine.
test_that("load_lexicon strips the whitespace Python strips", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  # A no-break space, a form feed and an ideographic space: none is trimws()'s.
  pad <- intToUtf8(c(0xA0, 0x0C, 0x3000))
  write_utf8(paste0("word,freq_zipf\n",
                    "\"", pad, "dog", pad, "\",5.0\n",
                    "\" cat \",4.0\n"), path)
  lex <- load_lexicon(path, schema)
  expect_identical(lex$word, c("cat", "dog"))
  expect_identical(lex$length, c(3L, 3L))
  expect_identical(lex$id, 1:2)
})

# Pins the same contract as test_load_lexicon_keeps_zero_width_characters: the
# mirror of the above, stopping the Unicode trim from over-reaching.
test_that("load_lexicon keeps zero-width characters", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  zw <- intToUtf8(0x200B)
  write_utf8(paste0("word,freq_zipf\n\"", zw, "dog", zw, "\",5.0\n"), path)
  lex <- load_lexicon(path, schema)
  expect_identical(lex$word, paste0(zw, "dog", zw))
  expect_identical(lex$length, 5L)
})

# Pins the same contract as
# test_load_lexicon_and_load_pool_lower_case_by_the_full_unicode_mapping in the
# Python engine's test_querying.py: a final capital sigma becomes U+03C2 and U+0130
# becomes i + U+0307. Under pandas 3 with pyarrow, the Python engine's pandas case
# fold gave U+03C3 and a bare i, and only a fixture read by both engines shows it.
test_that("load_lexicon and load_pool lower-case by the full Unicode mapping", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  upper <- c(intToUtf8(c(0x39F, 0x394, 0x39F, 0x3A3)), paste0(intToUtf8(0x130), "stanbul"),
             intToUtf8(c(0xC1, 0x52, 0x42, 0x4F, 0x4C)))
  lower <- c(paste0(intToUtf8(c(0x69, 0x307)), "stanbul"),
             intToUtf8(c(0xE1, 0x72, 0x62, 0x6F, 0x6C)),
             intToUtf8(c(0x3BF, 0x3B4, 0x3BF, 0x3C2)))
  write_utf8(paste0("word,freq_zipf\n", paste0(upper, ",4.0\n", collapse = "")), path)
  lex <- load_lexicon(path, schema)
  expect_identical(lex$word, lower)
  expect_identical(lex$length, c(9L, 5L, 4L))
  expect_identical(load_pool(path, schema)$pool$word, lower)
})

# Pins the same contract as test_merge_norms_trims_the_join_key in the Python
# engine's test_querying.py: the join key gets the lexicon's own trim and
# case-fold, so a padded norm table still joins in both engines.
test_that("merge_norms joins on the same cleaned key", {
  nbsp <- intToUtf8(0xA0)
  lex <- data.frame(word = c("cat", "dog"), stringsAsFactors = FALSE)
  norms <- data.frame(word = c(paste0(nbsp, "CAT", nbsp), " dog"),
                      conc = c(1.0, 2.0), stringsAsFactors = FALSE)
  out <- merge_norms(lex, norms)
  expect_identical(out$conc, c(1.0, 2.0))
})

# Pins the same contract as test_load_lexicon_reports_an_empty_lexicon in the
# Python engine's test_querying.py. R used to die on base R's "replacement has 1
# row, data has 0" (from `df$language <- language`) while Python handed back an
# empty frame; both engines now raise the same message, naming the file.
test_that("load_lexicon reports a lexicon left with no rows", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  bodies <- list(
    "header-only"     = "word,freq_zipf",
    "no-words"        = c("word,freq_zipf", ",1.0", "NA,2.0"),
    "no-frequencies"  = c("word,freq_zipf", "cat,")
  )
  for (nm in names(bodies)) {
    path <- tempfile(fileext = ".csv")
    on.exit(unlink(path), add = TRUE)
    writeLines(bodies[[nm]], path)
    expect_error(load_lexicon(path, schema, language = "english"),
                 "has no usable rows", info = nm)
    # The crash was reachable only with `language`; the error must not be.
    expect_error(load_lexicon(path, schema), "has no usable rows", info = nm)
  }
})

# Pins the same contract as
# test_load_lexicon_refuses_a_frequency_column_that_is_not_numeric in
# test_querying.py. A thousands separator makes the column text under the shared
# reading rule. This engine had read "1,000" as 1000, and the Python engine failed
# inside pandas' float conversion.
test_that("load_lexicon refuses a frequency column that is not numeric", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("word,freq_zipf", "cat,\"1,000\"", "dog,2"), path)
  expect_error(load_lexicon(path, schema, language = "english"),
               paste("lexsync: lexicon column 'freq_zipf' must hold plain decimal numbers,",
                     "but it holds '1,000'."), fixed = TRUE)
})

# Pins the same contract as test_load_lexicon_refuses_zipf_values_outside_0_to_9 in
# test_querying.py. Frequencies per million saved as freq_zipf were read as Zipf
# values, so a filter on [3.8, 7] selected different words with nothing said. A log
# count such as SUBTLEX-US's Lg10WF stays within the range, and no check on the values
# can catch it.
test_that("load_lexicon refuses Zipf values outside 0 to 9", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("word,freq_zipf", "the,29449.18", "dog,192.76"), path)
  expect_error(load_lexicon(path, schema, language = "english"),
               paste("lexsync: freq_zipf values reach 29449.2, which looks like frequencies",
                     "per million; convert with Zipf = log10(per million) + 3 or use",
                     "normalise_lexicon()."), fixed = TRUE)
  writeLines(c("word,freq_zipf", "the,7.5", "dog,-0.25"), path)
  expect_error(load_lexicon(path, schema, language = "english"),
               "freq_zipf values fall to -0.25, below 0", fixed = TRUE)
  # The ends of the scale are Zipf values, and a log count passes.
  writeLines(c("word,freq_zipf", "the,9", "dog,0", "cat,6.1766"), path)
  expect_identical(nrow(load_lexicon(path, schema, language = "english")), 3L)
})

test_that(".lower_invariant reproduces Unicode default casing whatever the locale", {
  # Written as code points so the source stays ASCII (CRAN), and so the expected
  # Greek final sigma (U+03C2) and dotted-I expansion are unambiguous.
  upper <- c(intToUtf8(c(0xC1, 0x52, 0x42, 0x4F, 0x4C)),   # ARBOL, A acute
             intToUtf8(c(0x39F, 0x394, 0x39F, 0x3A3)),     # ODOS, Greek
             intToUtf8(0x130))                             # I with dot above
  lower <- c(intToUtf8(c(0xE1, 0x72, 0x62, 0x6F, 0x6C)),
             intToUtf8(c(0x3BF, 0x3B4, 0x3BF, 0x3C2)),
             intToUtf8(c(0x69, 0x307)))
  expect_identical(.lower_invariant(upper), lower)
  expect_identical(.lower_invariant(NA_character_), NA_character_)

  # The restore is registered before the switch, so a switch that changes the
  # locale without reporting exactly "C" (and so skips) cannot leak into later tests.
  old <- Sys.getlocale("LC_CTYPE")
  on.exit(Sys.setlocale("LC_CTYPE", old), add = TRUE)
  skip_if(!isTRUE(suppressWarnings(Sys.setlocale("LC_CTYPE", "C")) == "C"),
          "cannot switch to the C locale on this platform")
  expect_identical(.lower_invariant(upper), lower)
})

# Pins the same contract as test_load_items_trims_ascii_whitespace in the Python
# engine's test_querying.py. Both engines' readers trim every field, so the same
# padded table gives the same stimulus text, set ids and condition labels in each.
test_that("load_items trims the ASCII whitespace readr trims", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("item,condition,target",
               "\"  i2  \",\"  related  \",\"  padded target  \"",
               "\"\ti1\t\",\"\tunrelated\t\",\"\ttab padded\t\""), path)
  items <- load_items(path, "target")
  expect_identical(items$target, c("padded target", "tab padded"))
  expect_identical(items$condition, c("related", "unrelated"))
  # The set id is byte order over the trimmed item, so the padding must not
  # decide it: trimmed, 'i1' sorts before 'i2'.
  expect_identical(items$set, c(2L, 1L))
})

# Pins the same contract as test_load_items_keeps_non_ascii_whitespace: a
# no-break space is not ASCII whitespace, neither reader touches it, so the
# engines agree without trimming it. This is the boundary of the trim above.
test_that("load_items keeps non-ASCII whitespace", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  nbsp <- intToUtf8(0xA0)
  write_utf8(paste0("item,condition,target\ni1,related,\"", nbsp, "cat", nbsp, "\"\n"), path)
  items <- load_items(path, "target")
  expect_identical(items$target, paste0(nbsp, "cat", nbsp))
})

test_that("missing required columns raise an informative error", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  bad <- tempfile(fileext = ".csv")
  utils::write.csv(data.frame(notword = "x"), bad, row.names = FALSE)
  expect_error(load_lexicon(bad, schema), "required column")
})

# Pins the same contract as test_load_items_refuses_missing_cells in the Python
# engine's test_querying.py. An NA used to flow into cryptic downstream failures
# here, while Python stringified it to the literal 'nan' and carried on. Both
# readers read a blank, 'NA' or all-whitespace cell as missing, and the message is
# the same.
test_that("load_items refuses missing or blank cells", {
  cases <- list(
    "blank-item"           = list(body = c("item,condition,target", ",related,cat"),
                                  col = "item"),
    "blank-condition"      = list(body = c("item,condition,target", "i1,,cat"),
                                  col = "condition"),
    "blank-target"         = list(body = c("item,condition,target", "i1,related,"),
                                  col = "target"),
    "whitespace-condition" = list(body = c("item,condition,target", "i1,\"   \",cat"),
                                  col = "condition"),
    "literal-NA"           = list(body = c("item,condition,target", "i1,NA,cat"),
                                  col = "condition")
  )
  for (nm in names(cases)) {
    path <- tempfile(fileext = ".csv")
    on.exit(unlink(path), add = TRUE)
    writeLines(cases[[nm]]$body, path)
    expect_error(load_items(path, "target"),
                 sprintf(paste("lexsync: the items table has missing value(s) in column '%s';",
                               "every item, condition and presented field must be filled."),
                         cases[[nm]]$col),
                 fixed = TRUE, info = nm)
  }
})

# The boundary of the refusal above: both readers treat only '' and 'NA' as
# missing, so a literal 'nan' is a kept value and must stay one.
test_that("load_items keeps a literal 'nan' label", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("item,condition,target", "i1,nan,cat"), path)
  items <- load_items(path, "target")
  expect_identical(items$condition, "nan")
})

# Pins the same contract as test_load_items_refuses_a_duplicate_item_condition_pair
# in the Python engine's test_querying.py: it is the pair that must be unique, so
# the same item under another condition passes.
test_that("load_items refuses a duplicate item and condition pair", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("item,condition,target",
               "i1,related,cat", "i1,unrelated,dog", "i1,related,cow"), path)
  expect_error(load_items(path, "target"),
               paste("lexsync: the items table repeats item 'i1' for condition 'related';",
                     "each item and condition pair may appear once."),
               fixed = TRUE)
})

# Pins the same contract as test_load_items_keeps_numeric_ids_as_written in the
# Python engine's test_querying.py. `item` is now read as text: left to
# inference, both readers number-parsed '01' down to 1 (and pandas
# float-promoted the whole column to '1.0' ids whenever any cell was missing),
# so ids must survive exactly as written.
test_that("load_items keeps numeric ids as written", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("item,condition,target", "01,related,cat", "2,related,dog"), path)
  items <- load_items(path, "target")
  expect_identical(items$item, c("01", "2"))
  expect_identical(items$set, c(1L, 2L))
})

# Spanish words written once with a precomposed accent (NFC) and once with the base
# letter and a combining acute (NFD), as code points so the source stays ASCII.
# test_querying.py builds the same strings.
nfc_words <- c(intToUtf8(c(0x61, 0x76, 0x69, 0xF3, 0x6E)),          # avion, o acute
               intToUtf8(c(0x6C, 0x69, 0x6D, 0xF3, 0x6E)),          # limon
               intToUtf8(c(0x63, 0x61, 0x66, 0xE9)),                # cafe, e acute
               intToUtf8(c(0xE1, 0x72, 0x62, 0x6F, 0x6C)))          # arbol, a acute
nfd_words <- c(intToUtf8(c(0x61, 0x76, 0x69, 0x6F, 0x301, 0x6E)),
               intToUtf8(c(0x6C, 0x69, 0x6D, 0x6F, 0x301, 0x6E)),
               intToUtf8(c(0x63, 0x61, 0x66, 0x65, 0x301)),
               intToUtf8(c(0x61, 0x301, 0x72, 0x62, 0x6F, 0x6C)))

# Pins the same contract as test_nfc_and_nfd_spellings_are_one_word in the Python
# engine's test_querying.py. The two spellings used to be two words of different
# lengths, so a matcher could put one in each condition of a single matched set.
# After trimming and case-folding, every word is normalised to NFC, and the first row
# in file order wins.
test_that("NFC and NFD spellings are one word", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  rows <- "word,grp,freq_zipf"
  # Interleaved, so the row kept for a word is sometimes the NFD one.
  for (i in seq_along(nfc_words)) {
    pair <- if (i %% 2L == 1L) c(nfc_words[i], nfd_words[i]) else c(nfd_words[i], nfc_words[i])
    rows <- c(rows, sprintf("%s,a,%d", pair[1], 3L + i),
              sprintf("%s,b,%d", stringi::stri_trans_toupper(pair[2], locale = "und"), 3L + i))
  }
  write_utf8(paste0(paste(rows, collapse = "\n"), "\n"), path)

  for (frame in list(load_pool(path, schema)$pool, load_lexicon(path, schema))) {
    expect_identical(nrow(frame), length(nfc_words))
    expect_true(all(stringi::stri_trans_isnfc(frame$word)))
    expect_identical(sort(frame$word, method = "radix"), sort(nfc_words, method = "radix"))
    expect_identical(frame$length, nchar(frame$word))
    # The first row in file order is kept, which is grp a for every word.
    expect_identical(unique(frame$grp), "a")
    # One of each word's two rows is NFD after case-folding, which keeps the accent
    # decomposed or composed as written. So four forms changed under NFC, and eight
    # distinct keys became four.
    expect_identical(attr(frame, "input_normalisation"),
                     list(changed = 4L, collapsed = 4L))
  }
})

# Clean input carries no normalisation record, so no shipped datasheet changes.
test_that("NFC input carries no normalisation record", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  lex <- load_lexicon(system.file("extdata", "en_example.csv", package = "lexsync"), schema)
  expect_null(attr(lex, "input_normalisation"))
})

# Pins the same contract as test_an_nfd_norm_key_joins_an_nfc_lexicon in the Python
# engine's test_querying.py. The key used to miss, and the dimension was silently NA.
test_that("an NFD norm key joins an NFC lexicon", {
  lex <- data.frame(word = nfc_words, stringsAsFactors = FALSE)
  norms <- data.frame(word = nfd_words, conc = c(1, 2, 3, 4), stringsAsFactors = FALSE)
  expect_identical(merge_norms(lex, norms)$conc, c(1, 2, 3, 4))
})

# Pins the same contract as test_load_items_stores_its_text_in_nfc in the Python
# engine's test_querying.py: the item id, the condition and every presented field.
test_that("load_items stores its text in NFC", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  write_utf8(paste0("item,condition,target\n",
                    nfd_words[1], ",", nfd_words[2], ",", nfd_words[3], "\n",
                    nfc_words[1], ",x,", nfc_words[4], "\n"), path)
  items <- load_items(path, "target")
  expect_identical(items$item, rep(nfc_words[1], 2L))
  expect_identical(items$condition, c(nfc_words[2], "x"))
  expect_identical(items$target, c(nfc_words[3], nfc_words[4]))
  # One item in NFC and NFD is one item, so both rows share a set.
  expect_identical(items$set, c(1L, 1L))
  expect_identical(attr(items, "input_normalisation"), list(changed = 3L, collapsed = 0L))
})

# Pins the same contract as test_build_pool_refuses_a_reversed_range in the
# Python engine's test_querying.py: c(7, 3) used to empty the pool without a word.
test_that("build_pool refuses a reversed range", {
  df <- data.frame(word = letters[1:5], frequency = 1:5, stringsAsFactors = FALSE)
  expect_error(build_pool(df, list(frequency = c(7, 3))),
               "lexsync: filter 'frequency' has a reversed range; give it as [low, high].",
               fixed = TRUE)
})

# Pins the same contract as test_build_pool_refuses_a_non_finite_bound in the
# Python engine's test_querying.py: YAML's .nan/.inf used to drop every row silently.
test_that("build_pool refuses a non-finite bound", {
  df <- data.frame(word = letters[1:5], frequency = 1:5, stringsAsFactors = FALSE)
  for (bad in list(c(NaN, 4), c(2, Inf))) {
    expect_error(build_pool(df, list(frequency = bad)),
                 "lexsync: filter 'frequency' has a non-finite bound; ranges need finite numbers.",
                 fixed = TRUE)
  }
})

# Equal bounds are a point, not a reversal: the zh design filters with [2, 2].
test_that("build_pool keeps a degenerate range", {
  df <- data.frame(word = letters[1:5], frequency = 1:5, stringsAsFactors = FALSE)
  expect_identical(build_pool(df, list(frequency = c(2, 2)))$word, "b")
})

# The error for a text column where numbers are needed, the same in both engines.
text_column <- function(name, held) {
  sprintf(paste("lexsync: column '%s' is needed as numbers, but it holds the text '%s'.",
                "Write every value as a plain number and leave a missing one empty."),
          name, held)
}

# Pins the same contract as test_build_pool_refuses_a_range_on_a_text_column in the
# Python engine's test_querying.py. One 'n/a' cell leaves a norm column text, and the
# bounds were then compared as text here: [1, 5] kept a word rated 10.4 and [3, 11]
# kept nothing, with no message.
test_that("build_pool refuses a range on a text column", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("word,aoa,rated,code,none", "cat,3.1,TRUE,,", "dog,4.2,FALSE,,",
               "tax,10.4,TRUE,,", "law,9.8,,,", "oat,n/a,TRUE,,"), path)
  lex <- merge_norms(data.frame(word = c("cat", "dog", "tax", "law", "oat")), path)
  expect_error(build_pool(lex, list(aoa = c(1, 5))), text_column("aoa", "n/a"), fixed = TRUE)
  expect_error(build_pool(lex, list(aoa = c(3, 11))), text_column("aoa", "n/a"), fixed = TRUE)
  # The cell is named even where an earlier filter has already dropped its row.
  expect_error(build_pool(lex, list(word = c("cat", "dog"), aoa = c(1, 5))),
               text_column("aoa", "n/a"), fixed = TRUE)
  # Numbers held as text are text too, and a factor is judged by its labels.
  lex$code <- c("3", "4", "10", "9", NA)
  expect_error(build_pool(lex, list(code = c(1, 5))), text_column("code", "3"), fixed = TRUE)
  lex$code <- factor(lex$code)
  expect_error(build_pool(lex, list(code = c(1, 5))), text_column("code", "3"), fixed = TRUE)
  # A set of values is compared as text, a logical column counts as 0 and 1, and a
  # column with no values at all is numeric and keeps no row.
  expect_identical(build_pool(lex, list(aoa = c("3.1", "n/a")))$word, c("cat", "oat"))
  expect_identical(build_pool(lex, list(rated = c(1, 5)))$word, c("cat", "tax", "oat"))
  expect_identical(nrow(build_pool(lex, list(none = c(1, 5)))), 0L)
  lex$none <- NA_character_
  expect_identical(nrow(build_pool(lex, list(none = c(1, 5)))), 0L)
})

# The lexicon of the four tests below, which test_querying.py writes row for row. Four
# words lack `animate` and one lacks `n_morph`, so the Python reader holds both columns
# as floats. `is_noun` is logical, and `is_noun01` holds the same codes as 0 and 1.
coded_lexicon <- function() {
  i <- 0:39
  noun <- i %% 3L != 0L
  rows <- sprintf("w%02d,%d,%s,%s,%s,%d", i, 3L + i %% 4L,
                  ifelse(i %% 10L == 9L, "", as.character(i %% 2L)),
                  ifelse(i == 0L, "", as.character(1L + i %% 3L)),
                  ifelse(noun, "TRUE", "FALSE"), as.integer(noun))
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("word,freq_zipf,animate,n_morph,is_noun,is_noun01", rows), path)
  load_lexicon(path, yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync")))
}

# The rows build_pool() keeps under a filter written as a design writes it.
n_selected <- function(lex, text) nrow(build_pool(lex, yaml::yaml.load(text)))

# Pins the same contract as test_a_zero_one_norm_with_blanks_filters_categorically in
# the Python engine's test_querying.py. One missing value made that engine hold the
# column as floats and compare '1.0' with '1', so it selected nothing where this
# engine selected.
test_that("a 0/1 norm with blanks filters categorically", {
  lex <- coded_lexicon()
  expect_identical(sum(is.na(lex$animate)), 4L)
  expect_identical(n_selected(lex, "{animate: 1}"), 16L)
  expect_identical(n_selected(lex, "{animate: 0}"), 20L)
  expect_identical(n_selected(lex, "{animate: [1]}"), 16L)
  # A quoted code is text, compared with the cell's text, which is '1'.
  expect_identical(n_selected(lex, "{animate: '1'}"), 16L)
})

# Pins the same contract as test_a_float_column_filters_on_whole_values in the Python
# engine's test_querying.py.
test_that("a float column filters on whole values", {
  lex <- coded_lexicon()
  expect_identical(n_selected(lex, "{n_morph: [1, 2, 3]}"), 39L)
  expect_identical(n_selected(lex, "{n_morph: [1.0, 2.0, 3.0]}"), 39L)
  # Beside text, a number is text too, written without a decimal point.
  expect_identical(n_selected(lex, "{n_morph: [1, a]}"), 13L)
})

# Pins the same contract as test_a_set_filter_finds_a_round_number in the Python engine's
# test_querying.py. The cell 100000 was compared as as.character() writes it, '1e+05',
# so a filter that permitted 100000 kept no row, without a word.
test_that("a set filter finds a round number", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("word,size", "aa,100000", "bb,300000", "cc,7", "dd,0.00001", "ee,0.5", "ff,"), path)
  lex <- as.data.frame(read_csv_utf8(path))
  kept <- function(text) build_pool(lex, yaml::yaml.load(text))$word
  expect_identical(kept("{size: [100000]}"), "aa")
  expect_identical(kept("{size: 100000}"), "aa")
  expect_identical(kept("{size: [100000, 300000, 7]}"), c("aa", "bb", "cc"))
  # Two numbers are a range, so a set of two is written as text, as the file has them.
  expect_identical(kept("{size: ['100000', '300000']}"), c("aa", "bb"))
  expect_identical(kept("{size: ['0.00001', '0.5']}"), c("dd", "ee"))
  expect_identical(kept("{size: [100000, x]}"), "aa")
  expect_identical(kept("{size: [0.00001, 0.5, x]}"), c("dd", "ee"))
  # A column of whole numbers that R holds as integers.
  lex$size <- as.integer(lex$size)
  expect_identical(kept("{size: ['100000', '300000']}"), c("aa", "bb"))
})

# Pins the same texts as test_a_number_is_compared_by_one_text in the Python engine's
# test_querying.py. The 13th and 14th numbers lie halfway between two decimals of 15
# digits, and the last is the smallest double. Those that R's own parser may miss are read
# by .parse_decimal() or built by exact arithmetic.
test_that("a number is compared by one text", {
  numbers <- c(100000, 1e-5, 0.1 + 0.2, 1 / 3, 3 - 2^-51, -0.5, -0, 2^53,
               .parse_decimal("20261224123456789"), .parse_decimal("1e23"), 1e15,
               123456789012345 + 0.6, 100000000000000 + 0.5, 100000000000001 + 0.5,
               1234567890123456 + 0.5, Inf, .parse_decimal("0.1234567890123455"), 2^-1074)
  texts <- c("100000", "0.00001", "0.3", "0.333333333333333", "3", "-0.5", "0",
             "9007199254740992", "20261224123456788", "100000000000000000000000",
             "1000000000000000", "123456789012346", "100000000000000", "100000000000002",
             "1234567890123460", "Inf", "0.123456789012345",
             paste0("0.", strrep("0", 323), "494065645841247"))
  expect_identical(.plain_text(numbers), texts)
  expect_identical(.number_text(numbers), texts)
  # A text that writes a number has that number's text, and any other text has none.
  expect_identical(.number_text(c("1e+05", "1E-5", "+0.30", ".5", "3.", "01", "-0",
                                  "20261224123456789", "x", "1,000", "1\n", "Inf", "", NA)),
                   c("100000", "0.00001", "0.3", "0.5", "3", "1", "0", "20261224123456788",
                     rep(NA, 6)))
  expect_identical(.number_text(list(1L, "1e1", TRUE, "x")), c("1", "10", NA, NA))
})

# Pins the same contract as test_a_set_filter_matches_a_number_however_it_is_written in
# the Python engine's test_querying.py.
test_that("a set filter matches a number however it is written", {
  # A computed decimal matches the decimal it is meant to be.
  d <- data.frame(word = c("aa", "bb", "cc"), step = c(0.1, 0.1 + 0.2, 0.7 - 0.1))
  expect_identical(build_pool(d, list(step = c(0.3, 0.6, 0.7)))$word, c("bb", "cc"))
  expect_identical(build_pool(d, list(step = 0.3))$word, "bb")
  expect_identical(build_pool(d, list(step = "0.3"))$word, "bb")
  expect_identical(build_pool(d, list(step = c("0.30000000000000004", "x")))$word, "bb")
  # A number given as text, in any form, against numbers.
  d <- data.frame(word = c("aa", "bb", "cc"), size = c(100000, 300000, 1e-5))
  for (set in list(c("1e+05", "x"), c("1e5", "x"), c("100000.0", "x"), list(1e5, "x"))) {
    expect_identical(build_pool(d, list(size = set))$word, "aa")
  }
  for (set in list(c("1e-05", "x"), c("0.00001", "x"), "1E-5", 1e-5)) {
    expect_identical(build_pool(d, list(size = set))$word, "cc")
  }
  # A number against text, as one cell such as 'n/a' leaves a column. Text against text
  # is compared as it stands.
  d <- data.frame(word = c("aa", "bb", "cc", "dd", "ee"),
                  size = c("1e+05", "100000", "1e-05", "n/a", NA))
  expect_identical(build_pool(d, list(size = 100000L))$word, c("aa", "bb"))
  expect_identical(build_pool(d, list(size = 1e-5))$word, "cc")
  expect_identical(build_pool(d, list(size = list(1e-5, "n/a", NA)))$word, c("cc", "dd"))
  expect_identical(build_pool(d, list(size = "100000"))$word, "bb")
  expect_identical(build_pool(d, list(size = NA))$word, character(0))
  # Two whole numbers that agree to 15 digits are two numbers.
  d <- data.frame(word = c("aa", "bb"), id = c(20261224123456789, 20261224123456785))
  expect_identical(build_pool(d, list(id = 20261224123456789))$word, "aa")
  expect_identical(build_pool(d, list(id = "20261224123456785"))$word, "bb")
})

# Pins the same contract as test_a_boolean_filter_on_a_logical_column in the Python
# engine's test_querying.py, which took [true, false] for a reversed numeric range.
test_that("a boolean filter on a logical column", {
  lex <- coded_lexicon()
  expect_identical(n_selected(lex, "{is_noun: [true, false]}"), 40L)
  expect_identical(n_selected(lex, "{is_noun: [false, true]}"), 40L)
  expect_identical(n_selected(lex, "{is_noun: [true]}"), 26L)
  expect_identical(n_selected(lex, "{is_noun: ['TRUE']}"), 26L)
})

# Pins the same contract as test_a_boolean_filter_on_a_zero_one_column_selects_nothing
# in the Python engine's test_querying.py. A logical is not numeric, and as text it is
# TRUE or FALSE, which no 0/1 cell is.
test_that("a boolean filter on a 0/1 column selects nothing", {
  lex <- coded_lexicon()
  expect_identical(n_selected(lex, "{is_noun01: [true, false]}"), 0L)
  expect_identical(n_selected(lex, "{is_noun01: true}"), 0L)
  expect_identical(n_selected(lex, "{is_noun01: 1}"), 26L)
})

# Pins the same words as test_a_filter_with_a_null_or_a_boolean_is_a_set in the Python
# engine's test_querying.py. This engine dropped the null and read the boolean as 1, so two
# numbers were left and the filter became a range.
test_that("a filter with a null or a boolean is a set", {
  d <- data.frame(word = c("a", "b", "c", "d", "e"), z = c(0.5, 1, 2, 2.5, 3),
                  pos = c("n", "v", "n", NA, "FALSE"))
  kept <- function(text) paste(build_pool(d, yaml::yaml.load(text))$word, collapse = "")
  expect_identical(kept("{z: [1, 3]}"), "bcde")
  expect_identical(kept("{z: [~, 1, 3]}"), "be")
  expect_identical(kept("{z: [3, 0.5, ~]}"), "ae")
  expect_identical(kept("{z: [~, 2]}"), "c")
  expect_identical(kept("{z: [true, 2.5]}"), "d")
  expect_identical(kept("{z: [2.5, false]}"), "d")
  expect_identical(kept("{pos: [1, false]}"), "e")
  # From R, a list is read element by element, and c() has made numbers of the two already.
  expect_identical(build_pool(d, list(z = list(TRUE, 2.5)))$word, "d")
  expect_identical(build_pool(d, list(z = list(1, 2.5)))$word, c("b", "c", "d"))
  expect_identical(build_pool(d, list(z = c(TRUE, 2.5)))$word, c("b", "c", "d"))
})

test_that("load_pool keeps only reference members in the reference", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  dir <- tempfile("lexsync-")
  dir.create(dir)
  lexicon <- file.path(dir, "lexicon.csv")
  writeLines(c("word,freq_zipf,reference_member", "cat,5.0,1", "cap,4.0,0", "cot,4.1,1",
               "dog,5.2,0"), lexicon)
  pool <- file.path(dir, "pool.csv")
  writeLines(c("word", "cat", "dog"), pool)
  res <- load_pool(pool, schema, lexicon = lexicon)
  expect_identical(res$reference, c("cat", "cot"))
})

test_that("a reference_member column must hold zero or one", {
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  dir <- tempfile("lexsync-")
  dir.create(dir)
  lexicon <- file.path(dir, "lexicon.csv")
  pool <- file.path(dir, "pool.csv")
  writeLines(c("word", "cat"), pool)
  writeLines(c("word,freq_zipf,reference_member", "cat,5.0,1", "cap,4.0,2"), lexicon)
  expect_error(load_pool(pool, schema, lexicon = lexicon),
               "lexsync: lexicon column 'reference_member' must hold 0 or 1 for every word.",
               fixed = TRUE)
  writeLines(c("word,freq_zipf,reference_member", "cat,5.0,0", "cap,4.0,0"), lexicon)
  expect_error(load_pool(pool, schema, lexicon = lexicon),
               paste("lexsync: lexicon column 'reference_member' marks no word as a member",
                     "of the neighbourhood reference."), fixed = TRUE)
})
