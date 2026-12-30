# The Python engine pins LF to match readr's always-LF output; test_io_utils.py
# pins these same bytes and this same digest.
expected_bytes <- charToRaw("word,condition\ncat,high\ndog,low\n")
expected_sha256 <- "8084f4888fa65455ee56e7eca2954b07b114f5b962bb78c6e8c73c9928e66ad5"

make_frame <- function() {
  data.frame(
    word = c("cat", "dog"), condition = c("high", "low"),
    stringsAsFactors = FALSE
  )
}

test_that("write_csv_utf8 pins LF on every platform", {
  path <- file.path(tempfile("lexsync"), "s.csv")
  write_csv_utf8(make_frame(), path)
  expect_identical(readBin(path, "raw", file.size(path)), expected_bytes)
})

test_that("write_csv_utf8 digest is platform-independent", {
  # The datasheet advertises this digest as provenance, so it must be fixed by
  # the content alone -- not by the line terminator of the host platform.
  path <- file.path(tempfile("lexsync"), "s.csv")
  write_csv_utf8(make_frame(), path)
  expect_identical(sha256_file(path), expected_sha256)
})

test_that("write_csv_utf8 round-trips through read_csv_utf8", {
  path <- file.path(tempfile("lexsync"), "nested", "s.csv")
  write_csv_utf8(make_frame(), path)
  expect_equal(as.data.frame(read_csv_utf8(path)), make_frame())
})

# The CSV-reading fixture, built row by row exactly as test_io_utils.py builds it.
# 1,200 rows, so that a reader guessing types from the first 1,000 sees only numbers
# in `late` and misses the 'n/a' at row 1,101.
csv_fixture <- function() {
  i <- seq_len(1200L)
  pick <- function(map, default) {
    out <- rep(default, length(i))
    out[as.integer(names(map))] <- unname(map)
    out
  }
  rows <- paste(
    sprintf("w%04d", i),
    ifelse(i == 1L, " 3.25 ", "4.5"),
    pick(c("1" = '" NOUN "', "2" = "\tverb\t", "3" = ""), "noun"),
    ifelse(i %% 2L == 1L, "T", "F"),
    ifelse(i == 4L, "", ifelse(i %% 2L == 1L, "TRUE", "False")),
    ifelse(i == 1L, '"1,000"', "2"),
    ifelse(i == 1101L, "n/a", as.character(i)),
    "2026-10-02",
    pick(c("1" = " NA ", "2" = '"NA"'), "1.5"),
    as.character(i),
    pick(c("1" = "+1.5", "2" = ".5", "3" = "5.", "4" = "-2E-2", "5" = "1e3"), "0"),
    ifelse(i == 1L, "Inf", "1"),
    sep = ",")
  header <- "word , freq_zipf,pos,tf,flag,grouped,late,date,miss,n,num,inf"
  charToRaw(paste0(paste(c(header, rows), collapse = "\n"), "\n"))
}

# A column's type as the cross-engine contract names it. R has no separate integer
# type here: an integer column is a double whose every value is whole, which readr and
# Python's int64 both write as "3".
csv_kind <- function(col) {
  if (is.logical(col)) return("logical")
  if (is.double(col)) {
    v <- col[!is.na(col)]
    return(if (!anyNA(col) && length(v) && all(v == trunc(v))) "integer" else "number")
  }
  "text"
}

write_fixture <- function(bytes) {
  path <- tempfile("lexsync", fileext = ".csv")
  writeBin(bytes, path)
  path
}

# The same fixture, types and values are pinned by
# test_one_csv_fixture_reads_the_same_in_both_engines in test_io_utils.py.
test_that("one CSV fixture reads the same in both engines", {
  out <- as.data.frame(read_csv_utf8(write_fixture(csv_fixture())))
  expect_identical(names(out), c("word", "freq_zipf", "pos", "tf", "flag", "grouped",
                                 "late", "date", "miss", "n", "num", "inf"))
  expect_identical(vapply(out, csv_kind, ""), c(
    word = "text", freq_zipf = "number", pos = "text", tf = "text",
    flag = "logical", grouped = "text", late = "text", date = "text",
    miss = "number", n = "integer", num = "number", inf = "text"))
  expect_identical(nrow(out), 1200L)
  expect_identical(out$freq_zipf[1:2], c(3.25, 4.5))
  expect_identical(out$pos[1:4], c("NOUN", "verb", NA, "noun"))
  expect_identical(out$tf[1:2], c("T", "F"))
  expect_identical(out$flag[1:5], c(TRUE, FALSE, TRUE, NA, TRUE))
  expect_identical(out$grouped[1:2], c("1,000", "2"))
  expect_identical(out$late[c(1L, 1101L)], c("1", "n/a"))
  expect_identical(out$date[1], "2026-10-02")
  expect_identical(out$miss[1:3], c(NA, NA, 1.5))
  expect_identical(out$n, as.numeric(1:1200))
  expect_identical(out$num[1:6], c(1.5, 0.5, 5, -0.02, 1000, 0))
  expect_identical(out$inf[1:2], c("Inf", "1"))
})

test_that("read_csv_utf8 keeps as_character columns as trimmed text", {
  out <- read_csv_utf8(write_fixture(csv_fixture()),
                       as_character = c("n", "flag", "freq_zipf", "absent"))
  expect_identical(out$n[1:2], c("1", "2"))
  expect_identical(out$flag[1:4], c("TRUE", "False", "TRUE", NA))
  expect_identical(out$freq_zipf[1:2], c("3.25", "4.5"))
  expect_false("absent" %in% names(out))
})

test_that("read_csv_utf8 refuses a column name given twice", {
  # Trimming the header can make two names one, and either engine's reader would then
  # rename one of them by its own rule, so neither would know which is `word`.
  path <- write_fixture(charToRaw("word,freq_zipf,word \ncat,4,dog\n"))
  expect_error(read_csv_utf8(path), "names column 'word' more than once", fixed = TRUE)
})

test_that("read_csv_utf8 names an empty header cell by its position", {
  out <- read_csv_utf8(write_fixture(charToRaw("word,,freq_zipf,\ncat,x,4,\n")))
  expect_identical(names(out), c("word", "...2", "freq_zipf", "...4"))
})

# Pins the same contract as test_read_csv_utf8_refuses_a_row_it_cannot_place in
# test_io_utils.py. readr puts the extra cells of an overlong row into its last column
# and the rest of the file into a cell whose quotation mark is never closed, with a
# warning that names neither the file nor the row, so an unquoted comma in an item table
# moved every later cell of the row one column along.
test_that("read_csv_utf8 refuses a row it cannot place", {
  refused <- function(lines, message, delim = ",") {
    path <- write_fixture(charToRaw(paste0(lines, collapse = "\n")))
    expect_no_warning(expect_error(read_csv_utf8(path, delim = delim),
                                   sprintf(message, path), fixed = TRUE))
  }
  hint <- paste(" Put a cell that holds a comma in quotation marks, and double any",
                "quotation mark inside it.")
  long <- "lexsync: row %d of '%%s', counting the header, has %d cells, but the header has %d."
  unclosed <- paste("lexsync: row %d of '%%s', counting the header, has a quotation mark that",
                    "is never closed.")
  items <- c("item,condition,prime,target", "1,a,doctor,nurse", "1,b,doctor, MD,nurse", "2,a,b,c,d,e")
  refused(items, paste0(sprintf(long, 3L, 5L, 4L), hint))
  # A trailing comma makes a cell too, and a header with one column is a header.
  refused(c("a,b", "1,2,", "3,4"), paste0(sprintf(long, 2L, 3L, 2L), hint))
  refused(c("a", "1", "2,3"), paste0(sprintf(long, 3L, 2L, 1L), hint))
  # A quoted line break does not end a row, and an empty line is not one.
  refused(c("a,b", '"x', 'y",2', "", "3,4,5"), paste0(sprintf(long, 3L, 3L, 2L), hint))
  refused(c("a,b", "1,2", '3,"4', "5,6", ""), sprintf(unclosed, 3L))
  refused(c("a,b", '1,"2'), sprintf(unclosed, 2L))
  refused(c("a,b", "1,2", '"'), sprintf(unclosed, 3L))
  # The first bad row is the one named, and an unclosed mark before a surplus of cells,
  # wherever it stands, because the marks are looked at before the rows are read.
  refused(c("a,b", "1,2,3", "4,5,6"), paste0(sprintf(long, 2L, 3L, 2L), hint))
  refused(c("a,b", "1,2,3", '4,"5', "6,7"), sprintf(unclosed, 3L))
  refused(c("a,b", '1,2,"3', "4,5"), sprintf(unclosed, 2L))
  # A tab-separated file is read with no quoting, so there is no hint about it.
  refused(c("a\tb", '1\t"2', "3\t4\t5"), paste0(sprintf(long, 3L, 3L, 2L)), delim = "\t")
  # The count is given when readr reports a zero byte in the same row.
  path <- write_fixture(c(charToRaw("a,b\n1"), as.raw(0L), charToRaw(",2,3\n")))
  expect_error(suppressWarnings(read_csv_utf8(path)), sprintf(sprintf(long, 2L, 3L, 2L), path),
               fixed = TRUE)
})

# Pins the same files as test_read_csv_utf8_refuses_a_misplaced_quotation_mark in
# test_io_utils.py. A cell without its closing mark ran on to the next mark, in whatever row
# that stood, so the rows in between became one and a word took the values of another, with
# no message. A mark left open in the header ended the R session, and one inside an unquoted
# column name made column names of the whole file.
test_that("read_csv_utf8 refuses a misplaced quotation mark", {
  refused <- function(text, message) {
    path <- write_fixture(charToRaw(text))
    expect_no_warning(expect_error(read_csv_utf8(path), sprintf(message, path), fixed = TRUE))
  }
  text_after <- paste("lexsync: row %d of '%%s', counting the header, has a quoted cell with",
                      "text after its closing quotation mark. Close each cell that a",
                      "quotation mark opens, and double any quotation mark inside it.")
  unclosed <- paste("lexsync: row %d of '%%s', counting the header, has a quotation mark that",
                    "is never closed.")
  header <- paste("lexsync: the header of '%s' has a quotation mark inside an unquoted cell.",
                  "Put the column name in quotation marks, with no space before the first, and",
                  "double the mark inside it.")
  for (eol in c("\n", "\r\n", "\r")) {
    file <- function(...) paste0(paste(c(...), collapse = eol), eol)
    refused(file("word,note,aoa", 'dog,"a pet, tame,3.1', 'cat,"a pet",3.4',
                 'cow,"farm animal",4.0', "pig,farm animal,4.2"), sprintf(text_after, 2L))
    refused(file("word,note,aoa", 'dog,"a pet,3.1', 'cat,"a pet,3.4', "cow,farm animal,4.0"),
            sprintf(text_after, 2L))
    # The row named is the one the cell opens in, past a quoted line break and blank lines.
    refused(file("a,b", '"x', 'y",2', "", " ", '3,"a "b""', "4,5"), sprintf(text_after, 3L))
    # A doubled mark does not close a cell.
    refused(file("a,b", '1,"x""', "2,y"), sprintf(unclosed, 2L))
    # The header.
    refused(file('a,"b,c', "1,2,3"), sprintf(unclosed, 1L))
    refused(file('"a,b', "1,2"), sprintf(unclosed, 1L))
    refused(file('word,"note,aoa', 'dog,"x",3.1'), sprintf(text_after, 1L))
    refused(file('word,height 5",aoa', "dog,1,3.1", "cat,2,3.4"), header)
    refused(file("", 'word, "aoa"', "dog,3.1"), header)
    refused(file("\ufeff", 'wo"rd,"aoa', "dog,3.1"), header)
  }
})

# Pins the same files as test_read_csv_utf8_reads_a_well_placed_quotation_mark in
# test_io_utils.py.
test_that("read_csv_utf8 reads a well-placed quotation mark", {
  read <- function(text, ...) as.list(read_csv_utf8(write_fixture(charToRaw(text)), ...))
  # Spaces and tabs may follow a closing mark, and a mark inside an unquoted cell is part
  # of it.
  expect_identical(read('w,note,n\ndog,"a, b" ,1\ncat,"c"\t,2\nowl,5" tall,3\nhen, "d",4\n'),
                   list(w = c("dog", "cat", "owl", "hen"),
                        note = c("a, b", "c", '5" tall', '"d"'), n = c(1, 2, 3, 4)))
  expect_identical(read('\ufeff"w","height 5"""\n"a ""b""","" \n"""","2"'),
                   list(w = c('a "b"', '"'), `height 5"` = c(NA, 2)))
  # A tab-separated file has no quoting.
  expect_identical(read('w\ta"b\ndog\t"1\ncat\t2" x\n', delim = "\t"),
                   list(w = c("dog", "cat"), `a"b` = c('"1', '2" x')))
})

# Pins the same files as test_read_csv_utf8_reads_a_compressed_file_by_the_same_rules in
# test_io_utils.py. A mark left open in a compressed file joined rows in the Python engine,
# with no message, and this engine read a blank line as a row when the lines ended in
# carriage returns.
test_that("read_csv_utf8 reads a compressed file by the same rules", {
  text_after <- paste("lexsync: row 2 of '%s', counting the header, has a quoted cell with",
                      "text after its closing quotation mark.")
  long <- "lexsync: row 3 of '%s', counting the header, has 3 cells, but the header has 2."
  open_as <- list(.gz = gzfile, .bz2 = bzfile, .xz = xzfile, .GZ = gzfile)
  for (ending in names(open_as)) {
    packed <- function(text) {
      path <- tempfile(fileext = paste0(".csv", ending))
      con <- open_as[[ending]](path, "wb")
      writeBin(charToRaw(text), con)
      close(con)
      path
    }
    out <- read_csv_utf8(packed(paste0(intToUtf8(0xFEFF), 'w,note\r\rdog,"a, b"\r\r,c\rcat,')))
    expect_identical(as.list(out), list(w = c("dog", NA, "cat"), note = c("a, b", "c", NA)),
                     info = ending)
    path <- packed('w,note\ndog,"a pet\ncat,"a pet"\n')
    expect_error(read_csv_utf8(path), sprintf(text_after, path), fixed = TRUE)
    path <- packed("w,note\ndog,a\ncat,a,b\n")
    expect_no_warning(expect_error(read_csv_utf8(path), sprintf(long, path), fixed = TRUE))
  }
})

test_that("read_csv_utf8 reads a zip archive by the same rules", {
  skip_if_not_installed("zip")
  dir <- tempfile("lexsync")
  dir.create(dir)
  zipped <- function(text) {
    writeBin(charToRaw(text), file.path(dir, "f.csv"))
    path <- tempfile(fileext = ".zip")
    zip::zip(path, "f.csv", root = dir)
    path
  }
  expect_identical(read_csv_utf8(zipped('w,note\r\rdog,"a, b"\r\rcat,c'))$w, c("dog", "cat"))
  expect_error(read_csv_utf8(zipped('w,note\ndog,"a pet\ncat,"a pet"\n')),
               "row 2 of .* has a quoted cell with text after its closing quotation mark")
})

test_that("read_csv_utf8 reads quoted commas and fills a short row", {
  out <- read_csv_utf8(write_fixture(charToRaw(
    'word,gloss,freq\ncat,"small, furry",4\ndog,"a ""best"" friend",5\n')))
  expect_identical(out$gloss, c("small, furry", 'a "best" friend'))
  # The cells a short row lacks are missing, as in the Python engine. readr dropped such
  # a row altogether when it was the last and no line break came after it.
  for (text in c("a,b,c\n3,4,5\n1,2\n", "a,b,c\n3,4,5\n1,2")) {
    out <- suppressWarnings(read_csv_utf8(write_fixture(charToRaw(text))))
    expect_identical(as.data.frame(out), data.frame(a = c(3, 1), b = c(4, 2), c = c(5, NA)))
  }
})

# A carriage return alone ends the lines of a file saved in the old Macintosh format,
# whose last row readr loses when a line feed is put after it. The break to add is the one
# that ends the header, since a quoted cell may hold a break of another kind.
test_that("read_csv_utf8 keeps the last row whichever line break the file uses", {
  for (eol in c("\r", "\n", "\r\n")) for (end in c("", eol, "\n")) {
    for (note in c("small", "\"small\nfurry\"", "\"small\rfurry\"")) for (last in c("4,x", "4")) {
      text <- paste0(paste(c("word,freq,\"a\nnote\"", paste0("cat,1,", note), "dog,2,y",
                             "owl,3,z", paste0("hen,", last)), collapse = eol), end)
      out <- suppressWarnings(read_csv_utf8(write_fixture(charToRaw(text))))
      expect_identical(out$word, c("cat", "dog", "owl", "hen"), info = encodeString(text))
      expect_identical(out$freq, c(1, 2, 3, 4))
      expect_identical(out[[3]], c(gsub("\"", "", note), "y", "z", if (last == "4,x") "x" else NA))
    }
  }
  # A tab-separated file has no quoting, so a quotation mark in its header opens nothing.
  out <- read_csv_utf8(write_fixture(charToRaw("a\"\tb\r1\t2\r3\t4")), delim = "\t")
  expect_identical(out$b, c(2, 4))
})

# Pins the same files as the test of a blank line in test_io_utils.py. This engine read a
# blank line of a file of carriage returns as a row of missing cells, and the Python engine
# moved the row after one a column to the left when its first cell was empty.
test_that("read_csv_utf8 skips a blank line whichever line break the file uses", {
  read <- function(text, ...) as.list(read_csv_utf8(write_fixture(charToRaw(text)), ...))
  for (eol in c("\n", "\r\n", "\r")) for (blank in c("", "  ")) {
    file <- function(...) paste0(paste(c(...), collapse = eol), eol)
    expect_no_warning(out <- read(file(blank, "word,aoa,note", blank, "dog,3.1,x", blank, blank,
                                       ",3.4,\"a\rb\"", "cat,2,5\" tall", blank, "hen,1,\"c\"")))
    expect_identical(out, list(word = c("dog", NA, "cat", "hen"), aoa = c(3.1, 3.4, 2, 1),
                               note = c("x", "a\rb", "5\" tall", "c")), info = encodeString(eol))
    # A line of tabs alone is blank in a tab-separated file.
    expect_identical(read(file("a\tb", "\t", "1\t\"2", "\t", "\t3"), delim = "\t"),
                     list(a = c(1, NA), b = c("\"2", "3")), info = encodeString(eol))
  }
  # A file may mix the breaks.
  expect_identical(read("a,b\r\n1,2\r3,4\n\r,6\r\n"),
                   list(a = c(1, 3, NA), b = c(2, 4, 6)))
})

test_that("read_csv_utf8 keeps every row when readr has several threads", {
  # With a blank line below the header, readr shared even a file of five rows among its
  # threads, and one that began inside a quoted line break lost the row after it.
  old <- options(readr.num_threads = 4L)
  on.exit(options(old))
  out <- read_csv_utf8(write_fixture(charToRaw(
    'a,b\n\n12,rs\nrs,"a, b"\n-0.5,"\r"\n12,TRUE\nx,12\n')))
  expect_identical(out$a, c("12", "rs", "-0.5", "12", "x"))
})

test_that("read_csv_utf8 reads an empty file as no columns", {
  # A file of a byte-order mark alone is empty too.
  for (bytes in list(raw(0), as.raw(c(0xEF, 0xBB, 0xBF)), charToRaw("\r\r"))) {
    out <- read_csv_utf8(write_fixture(bytes))
    expect_identical(dim(out), c(0L, 0L), info = toString(bytes))
  }
})

# Pins the same bits as NUMBER_BITS in test_io_utils.py. R's own parsers miss the
# nearest double on the first five: as.numeric() on the first and third, readr on the
# second, fourth and fifth. The eighth to twelfth defeated the as.numeric() fallback
# this engine once used beyond 15 significant digits, on x86-64, and the fourth
# defeated it on Apple Silicon, where long double is no wider than double. The last
# three are a decimal just above the largest double, which rounds down to it, the next
# 17-digit decimal, which rounds to Inf, and a decimal just above half the smallest
# subnormal, which rounds up to that subnormal. A negative zero is read as zero, which
# both writers print as "0". The bits are compared as hexadecimal text, since a double
# literal in this file would itself go through R's parser.
test_that("read_csv_utf8 parses a number to the double both engines reach", {
  cells <- c("0.586135918132", "50.768212762897100", "2.91e-11",
             "0.12345678901234567", "1e-400", "-0", "-0.00", "4720.053418320736",
             "10e125", "5332246559989354200684", "7.3230939350514581251e+14",
             "1.7976931348623158e308", "1.7976931348623159e308",
             "2.4703282292062328e-324")
  bits <- c("3fe2c1a01cec6975", "40496254cbba81a5", "3dbffeebfc8b81b5",
            "3fbf9add3746f65e", "0000000000000000", "0000000000000000",
            "0000000000000000", "40b2700dacd2b491", "5a17a2ecc414a03f",
            "447210fc94adb741", "4304d0408a1fdbcf", "7fefffffffffffff",
            "7ff0000000000000", "0000000000000001")
  hex <- function(x) vapply(x, function(v) paste(rev(as.character(
    writeBin(v, raw(), endian = "little"))), collapse = ""), "", USE.NAMES = FALSE)
  out <- read_csv_utf8(write_fixture(charToRaw(paste0(
    paste(c("x", cells), collapse = "\n"), "\n"))))
  expect_type(out$x, "double")
  expect_identical(hex(out$x), bits)
  written <- tempfile(fileext = ".csv")
  on.exit(unlink(written), add = TRUE)
  write_csv_utf8(read_csv_utf8(write_fixture(charToRaw("z\n-0.00\n1.5\n"))), written)
  expect_identical(readBin(written, "raw", 100L), charToRaw("z\n0\n1.5\n"))
})

# Every artefact-writing path must pin LF, not just the CSV one. write_datasheet and
# write_run_log used bare writeLines(), whose connection is opened in TEXT mode, so on
# Windows all three of their outputs came out CRLF while the Python engine's twins were
# LF: measured 109 CRLF against 0 in one datasheet. The datasheet is the provenance
# artefact of the whole package, so its bytes are the last that should depend on which
# machine happened to build it. The .jsonl run log was already binary and is included
# here so the whole set is covered by one assertion.
test_that("the datasheet and run log pin LF like every other artefact", {
  dir <- tempfile("lf"); dir.create(dir)
  # Fixtures are local: testthat runs each file in its own environment, so the ones in
  # test-datasheet.R are not in scope here.
  schema <- yaml::read_yaml(system.file("extdata", "schema.yaml", package = "lexsync"))
  stim <- data.frame(word = c("cat", "dog"), condition = c("hi", "lo"), set = c(1, 1),
                     length = 3L, frequency = c(6, 3), stringsAsFactors = FALSE)
  design <- list(name = "lf", language = "english", match_on = list("length"),
                 n_per_condition = 1L, counterbalance = list(lists = 1))
  ds <- build_datasheet(design, schema, NULL, stim, "x.csv",
                        list(stimuli = NULL, experiments = list()), 2026, engine = "R")
  paths <- write_datasheet(ds, file.path(dir, "d.json"), file.path(dir, "d.md"))

  log <- new_run_log("lf", meta = list(design = "lf"))
  log <- log_step(log, "a step", list(n = 1L))
  write_run_log(log, file.path(dir, "log.md"), file.path(dir, "log.jsonl"))

  for (p in c(paths, file.path(dir, c("log.md", "log.jsonl")))) {
    raw <- readBin(p, "raw", file.size(p))
    expect_false(as.raw(13) %in% raw, info = basename(p))
    expect_true(as.raw(10) %in% raw, info = basename(p))
  }
})

test_that("read_config refuses a duplicated mapping key", {
  # The yaml package rejects duplicate map keys by its libyaml parser default;
  # asserting the refusal here pins that default, so a future yaml-package
  # regression is caught rather than silently reopening the gap. The Python
  # engine's yaml.safe_load kept the last value, so read_config there now refuses
  # too (test_read_config_refuses_a_duplicated_mapping_key in test_io_utils.py).
  # The messages differ because this one comes from the C parser; behavioural
  # parity -- both engines refuse -- is the contract.
  path <- file.path(tempdir(), "dup.yaml")
  writeLines(c("name: a", "name: b"), path)
  expect_error(read_config(path), "Duplicate map key", fixed = TRUE)
  # A key repeated in a NESTED mapping must be caught too, not just at the top.
  writeLines(c("items:", "  source: table", "  source: pool"), path)
  expect_error(read_config(path), "Duplicate map key", fixed = TRUE)
  # And an ordinary config still loads.
  writeLines(c("name: a", "items:", "  source: pool"), path)
  expect_identical(read_config(path), list(name = "a", items = list(source = "pool")))
})

# Pins the same values as test_read_config_reads_a_signed_or_a_large_number in
# test_io_utils.py. PyYAML read a signed decimal with no digit before its point as text,
# and yaml::yaml.load() a whole number past 2147483647 as NA with a warning, so a seed
# such as a date and time stopped the run at its first trial order.
test_that("read_config_reads_a_signed_or_a_large_number", {
  path <- tempfile(fileext = ".yaml")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("range: [-.5, +.5]", "powers: [-.5e+1, -.25E-1]", "text: [-.5e1, '-.5', -.a]",
               "seed: 20261224001", "bounds: [-3000000000, 3000000000]",
               "small: [3, -4, 0x10, 2147483647]", "mixed: [1, a, 3000000000]",
               "100000: key"), path)
  expect_no_warning(cfg <- read_config(path))
  expect_identical(cfg, list(
    range = c(-0.5, 0.5), powers = c(-5, -0.025), text = c("-.5e1", "-.5", "-.a"),
    seed = 20261224001, bounds = c(-3e9, 3e9), small = c(3L, -4L, 16L, .Machine$integer.max),
    mixed = list(1L, "a", 3e9), `100000` = "key"))
  stim <- data.frame(word = c("a", "b", "c"), condition = "x", set = 1:3)
  expect_identical(counterbalance(stim, list(name = "t"), cfg["seed"])$word, c("b", "a", "c"))
})

test_that("read_config_reads_an_unquoted_y_and_n_as_text", {
  # YAML 1.1 lists y, Y, n and N among its booleans. yaml::read_yaml() read them as
  # TRUE and FALSE, and PyYAML keeps them as text, so `keys: [y, n]` gave this engine
  # experiments waiting for keys named TRUE and FALSE. Both engines now read them as
  # text, a mapping key `n:` included, and the other boolean spellings stay booleans
  # in both. Pinned identically in test_io_utils.py.
  path <- file.path(tempdir(), "bools.yaml")
  writeLines(c("keys: [y, n]", "upper: [Y, N]", "n: 1", "y: 2",
               "long: [yes, no, on, off, true, false]"), path)
  expect_identical(read_config(path),
                   list(keys = c("y", "n"), upper = c("Y", "N"), n = 1L, y = 2L,
                        long = c(TRUE, FALSE, TRUE, FALSE, TRUE, FALSE)))
})

# yaml::read_yaml() reads through a connection that converts the file to the session's
# character type, so under the C locale the first accented letter ended the text: this
# design came back as list(name = "caf") with two warnings, and the bundled registry,
# whose citations carry accents, failed to parse, which list_corpora() reported as a
# scanner error and the datasheet's citation lookup swallowed. The Python engine reads
# both files as UTF-8 on every platform.
test_that("YAML is read as UTF-8 whatever the session locale", {
  path <- tempfile(fileext = ".yaml")
  on.exit(unlink(path), add = TRUE)
  writeBin(charToRaw(enc2utf8(paste0("name: café study\n",
                                     "description: 'Palabras en español'\n",
                                     "keys: [y, n]\n",
                                     "n_per_condition: 18\n"))), path)
  check <- function() {
    expect_no_warning(cfg <- read_config(path))
    expect_identical(names(cfg), c("name", "description", "keys", "n_per_condition"))
    expect_identical(cfg$name, "café study")
    expect_identical(Encoding(cfg$name), "UTF-8")
    expect_identical(cfg$description, "Palabras en español")
    expect_identical(cfg$keys, c("y", "n"))
    expect_identical(cfg$n_per_condition, 18L)
    reg <- list_corpora()
    expect_match(reg$citation[reg$name == "subtlex_esp"], "González", fixed = TRUE)
    expect_match(lexsync:::.corpus_entry("subtlex_esp")$citation, "Psicológica",
                 fixed = TRUE)
  }
  check()
  in_c_ctype(check)
})

# A design saved in Latin-1 is not UTF-8. read_yaml() warned and kept the text up to
# the first such byte, so the run went ahead on part of the design, while the Python
# engine refuses the file. Both now refuse it.
test_that("a YAML file that is not UTF-8 is refused, not cut short", {
  path <- tempfile(fileext = ".yaml")
  on.exit(unlink(path), add = TRUE)
  writeBin(c(charToRaw("name: caf"), as.raw(0xE9), charToRaw("\nn_per_condition: 18\n")),
           path)
  expect_error(read_config(path), "is not UTF-8 text", fixed = TRUE)
  # A byte-order mark is not part of the text.
  writeBin(c(as.raw(c(0xEF, 0xBB, 0xBF)), charToRaw("name: a\r\nn_per_condition: 18\r\n")),
           path)
  expect_identical(read_config(path), list(name = "a", n_per_condition = 18L))
})

# read_yaml() joined the file's lines without the last line feed, so a literal block
# scalar that ends the file lost its final line break here and kept it in Python.
# Pinned identically in test_io_utils.py.
test_that("a block scalar that ends the file keeps its line break, as in Python", {
  path <- tempfile(fileext = ".yaml")
  on.exit(unlink(path), add = TRUE)
  writeBin(charToRaw("name: a\ninstructions: |\n  Press a key.\n  Then wait.\n"), path)
  expect_identical(read_config(path)$instructions, "Press a key.\nThen wait.\n")
})

test_that("a continuous design over a supplied pool takes the continuous path", {
  # The predicate allowed corpus and table only, so a 'continuous' block over
  # items.source 'pool' fell through to the conditions matcher and failed with a
  # different obscure error in each engine, even though run_pipeline's corpus/pool
  # branch handles continuous selection generically. The Python twin
  # test_a_continuous_design_over_a_supplied_pool_takes_the_continuous_path in
  # test_io_utils.py pins the same outcomes.
  cont <- list(predictor = "frequency", controls = list("length"))
  expect_true(lexsync:::.is_continuous(list(continuous = cont,
                                            items = list(source = "pool"))))
  expect_true(lexsync:::.is_continuous(list(continuous = cont)))  # default: corpus
  expect_false(lexsync:::.is_continuous(list(items = list(source = "pool"))))
  expect_error(lexsync:::.is_continuous(list(continuous = cont,
                                             items = list(source = "generate"))),
               "cannot be combined with items.source 'generate'", fixed = TRUE)
})

# The datasheet's numbers used to go through sprintf(), which hands the rounding to
# the platform's C library. R 4.6.1 on Windows printed 0.0825 at three places as
# "0.082" and 0.165 at two as "0.16", where Python printed "0.083" and "0.17".
# .fmt_dp prints the integer that .round_dp's own arithmetic gives, so no printf
# rounds anything. test_io_utils.py pins the same strings for _fmt_dp.
test_that(".fmt_dp rounds half away from zero without the platform printf", {
  fmt <- lexsync:::.fmt_dp
  expect_identical(fmt(0.0825, 3), "0.083")
  expect_identical(fmt(0.1125, 3), "0.113")
  expect_identical(fmt(0.165, 2), "0.17")
  expect_identical(fmt(0.0005, 4), "0.0005")
  expect_identical(fmt(-0.0825, 3), "-0.083")
  expect_identical(fmt(-0.465, 2), "-0.47")
  expect_identical(fmt(1, 4), "1.0000")
  expect_identical(fmt(3.05, 3), "3.050")
  expect_identical(fmt(12.5, 0), "13")
  # A value that rounds to zero never prints as "-0".
  expect_identical(fmt(-0.0004, 3), "0.000")
  # The stored record keeps four places, so a display at three rounds twice: 0.08249
  # is stored as 0.0825 and shown as 0.083. This is the documented residual.
  expect_identical(fmt(lexsync:::.round_dp(0.08249, 4), 3), "0.083")
  # Missing values print the placeholder, and a vector is formatted elementwise.
  expect_identical(fmt(NULL, 2), "--")
  expect_identical(fmt(NA_real_, 2), "--")
  expect_identical(fmt(NA_real_, 2, na = "n/a"), "n/a")
  expect_identical(fmt(c(0.165, NA, -1.5), 2), c("0.17", "--", "-1.50"))
  expect_identical(fmt(c(Inf, -Inf), 2), c("Inf", "-Inf"))
})

# A setting such as an alpha, a bound or a tolerance k, and the confidence level an
# alpha gives, are printed with %g once the shared rounder has taken them to six
# places, so 1 - 2 * 0.05 prints as 90 and a bound read as 1.0 or 1 prints as 1 in both
# engines. test_io_utils.py pins the same strings for _fmt_g.
test_that(".fmt_g prints a setting without trailing digits", {
  fmt <- lexsync:::.fmt_g
  expect_identical(fmt((1 - 2 * 0.05) * 100), "90")
  expect_identical(fmt((1 - 2 * 0.005) * 100), "99")
  expect_identical(fmt((1 - 2 * 0.001) * 100), "99.8")
  expect_identical(vapply(list(0.05, 0.5, 1.0, 1L, 1.5, 2.0), fmt, character(1)),
                   c("0.05", "0.5", "1", "1", "1.5", "2"))
})

test_that("clean_field rejects control characters but allows commas and quotes", {
  expect_error(clean_field("cat\ndog", "word"), "control characters")
  expect_identical(clean_field('the "big" cat, asleep', "word"), 'the "big" cat, asleep')
})

test_that("slugify is lower-case and path-safe", {
  expect_identical(slugify("En Lexdec", "English!"), "en_lexdec_english")
})

# Pins the same contract as test_slugify_is_locale_invariant in the Python
# engine's test_io_utils.py. Every artefact path in both engines is built from
# slugify(), so a locale-sensitive fold would write this design's files under a
# name the Python engine never produces. Base `tolower()` maps "I" to the
# dotless "i" under a Turkish or Azeri locale, taking the slug out of ASCII --
# and it does so after the reduction to [A-Za-z0-9_], which is why that
# reduction does not make the fold safe by itself.
test_that("slugify folds case whatever the locale", {
  expect_identical(slugify("STUDY_I"), "study_i")

  old <- Sys.getlocale("LC_CTYPE")
  # "Turkish" is the Windows spelling of this locale and resolves nowhere else, so
  # on a Linux runner the test skipped every time and guarded nothing -- which the
  # CI step's zero-skip assertion then reported as a failure. Try each platform's
  # name for the same locale; CI generates tr_TR.UTF-8, so the skip does not fire
  # there and the fold is actually exercised.
  turkish <- ""
  for (nm in c("Turkish", "tr_TR.UTF-8", "tr_TR.utf8", "tr_TR")) {
    turkish <- suppressWarnings(Sys.setlocale("LC_CTYPE", nm))
    if (nzchar(turkish)) break
  }
  skip_if(!nzchar(turkish), "cannot switch to a Turkish locale on this platform")
  on.exit(Sys.setlocale("LC_CTYPE", old), add = TRUE)
  expect_identical(slugify("STUDY_I"), "study_i")
  expect_identical(slugify("En Lexdec", "English!"), "en_lexdec_english")
})

# The two key vocabularies, joined by newlines and hashed. test_io_utils.py pins the
# same digests for DESIGN_KEYS and SCHEMA_KEYS, so a key added to one engine only
# fails both suites.
test_that("the_key_vocabularies_agree_across_engines", {
  digest_of <- function(keys) digest::digest(paste(keys, collapse = "\n"), algo = "sha256",
                                             serialize = FALSE)
  expect_identical(digest_of(.DESIGN_KEYS),
                   "0d3f42421a7f86fcaa4a8c5b68f1809bae54b3ec2b5587834b075b1e114fdead")
  expect_identical(digest_of(.SCHEMA_KEYS),
                   "6fe50b7e1f4cd526cb9a555bf649686c8859b62ec8783d24c6ba073ad1927aa3")
})

valid_design <- function(...) {
  c(list(name = "kt", language = "english",
         conditions = list(list(name = "high", define_by = list(frequency = c(5, 7))),
                           list(name = "low", define_by = list(frequency = c(1, 3)))),
         match_on = list("length")), list(...))
}

test_that("a_response_events_from_is_a_key_lexsync_reads", {
  # `from` on a response event says where its window opens, so it is neither refused
  # nor noted, and a value other than onset or offset is refused before anything is
  # written. Pinned identically in test_io_utils.py.
  text <- list(type = "text", content = "{word}", duration_ms = 800L)
  response <- list(type = "response", keys = c("f", "j"), from = "offset")
  expect_identical(validate_design(valid_design(events = list(text, response)), list()),
                   character(0))
  response$from <- "later"
  expect_error(validate_design(valid_design(events = list(text, response)), list()),
               paste("lexsync: event 2 gives `from: later`, but a response event takes",
                     "from: onset or from: offset."), fixed = TRUE)
})

test_that("a_key_near_a_known_one_is_refused_and_any_other_is_noted", {
  # One edit is a typo for a key of up to five characters and two for a longer one;
  # a transposition counts as one edit. `notes` is two edits from `norms` and so is
  # only noted. Pinned identically in test_io_utils.py.
  refusals <- c(nmae = "'nmae' (did you mean 'name'?)",
                langauge = "'langauge' (did you mean 'language'?)",
                fonts = "'fonts' (did you mean 'font'?)")
  for (key in names(refusals)) {
    d <- valid_design()
    d[[key]] <- "x"
    expect_error(validate_design(d, list()),
                 paste0("lexsync: unknown design key ", refusals[[key]]), fixed = TRUE)
  }
  expect_error(validate_design(valid_design(counterbalance = list(list = 2L)), list()),
               paste("lexsync: unknown design key 'counterbalance.list'",
                     "(did you mean 'counterbalance.lists'?)"), fixed = TRUE)
  expect_error(validate_design(list(name = "kt", language = "english", match_on = list("length"),
                                    conditions = list(list(name = "a"), list(nmae = "b"))),
                               list()),
               paste("lexsync: unknown design key 'conditions[2].nmae'",
                     "(did you mean 'conditions[2].name'?)"), fixed = TRUE)
  expect_error(validate_design(valid_design(), list(matchin = list())),
               "lexsync: unknown schema key 'matchin' (did you mean 'matching'?)",
               fixed = TRUE)
  # The schema may set counterbalance.incomplete, which the counterbalancing reads,
  # so it is neither refused nor noted as ignored.
  expect_identical(validate_design(valid_design(),
                                   list(counterbalance = list(incomplete = "error"))),
                   character(0))
  expect_error(validate_design(valid_design(),
                               list(counterbalance = list(incomplet = "error"))),
               paste("lexsync: unknown schema key 'counterbalance.incomplet'",
                     "(did you mean 'counterbalance.incomplete'?)"), fixed = TRUE)
  notes <- validate_design(
    valid_design(notes = "x", date = "May", x_owner = "pb",
                 events = list(list(type = "blank", duration_ms = 100L, colour = "red"))),
    list(x_site = "Oxford", comment = "y"))
  tail <- paste("is not read by lexsync and is ignored; a later release will refuse it.",
                "Put annotations in `description` or a key beginning `x_`.")
  expect_identical(notes, c(
    sprintf("lexsync: design key '%s' %s", c("notes", "date", "events[1].colour"), tail),
    sprintf("lexsync: schema key 'comment' %s", tail)))
})

test_that("the_tie_break_key_is_read_in_a_design_and_a_schema", {
  # matching.tie_break is a setting in both files, so neither run notes it as ignored.
  # Pinned identically in test_io_utils.py.
  expect_identical(validate_design(valid_design(matching = list(tie_break = "hash")),
                                   list(matching = list(tie_break = "bytes"))),
                   character(0))
})

test_that("counterbalance_optimise_must_be_true_or_false", {
  # This engine read the key with isTRUE() and the Python engine by truthiness, so
  # `optimise: n` or `1` balanced the lists in Python only. Once this engine read y as
  # text, `optimise: y` would have split them in the same way. The values come through
  # read_config(), as a design file gives them. Pinned identically in test_io_utils.py.
  message <- "lexsync: counterbalance.optimise must be true or false."
  path <- file.path(tempdir(), "cb.yaml")
  for (text in c("y", "n", "1", "0", "'true'")) {
    writeLines(sprintf("counterbalance: {lists: 2, optimise: %s}", text), path)
    design <- valid_design(counterbalance = read_config(path)$counterbalance)
    expect_error(validate_design(design, list()), message, fixed = TRUE, info = text)
  }
  for (value in list(TRUE, FALSE, NULL)) {
    design <- valid_design(counterbalance = list(lists = 2L, optimise = value))
    expect_identical(validate_design(design, list()), character(0))
  }
})

test_that("counterbalance_scale_is_mean_or_mad", {
  # counterbalance.scale decides how the balance optimiser weighs its dimensions, so a
  # value it does not know is refused before anything is selected, with one message in
  # both engines. Pinned identically in test_io_utils.py.
  for (value in list("mean", "mad", NULL)) {
    design <- valid_design(counterbalance = list(lists = 2L, scale = value))
    expect_identical(validate_design(design, list()), character(0))
  }
  shown <- list(range = "range", MAD = "MAD", true = TRUE, `1` = 1L)
  for (text in names(shown)) {
    design <- valid_design(counterbalance = list(lists = 2L, scale = shown[[text]]))
    expect_error(validate_design(design, list()),
                 sprintf(paste("lexsync: unknown counterbalance.scale '%s'.",
                               "Known scales: mean, mad."), text), fixed = TRUE)
  }
})

test_that("repeated_and_blank_names_are_judged_alike_in_both_engines", {
  # The first entry that repeats an earlier name is the one reported. Only spaces,
  # tabs and line breaks make a name blank: a no-break space is a name, and a vertical
  # tab is a control character. The Python engine's str.strip() called both blank.
  # Pinned identically in test_io_utils.py.
  expect_error(validate_design(list(name = "kt", language = "english", match_on = list("length"),
                                    conditions = lapply(c("a", "b", "b", "a"),
                                                        function(n) list(name = n))),
                               list()),
               "lexsync: condition name 'b' appears more than once", fixed = TRUE)
  expect_identical(validate_design(list(name = " ", language = "english"), list()),
                   character(0))
  expect_identical(design_stem(list(name = " ", language = "english")),
                   "english_fc0557ea")
  expect_error(validate_design(list(name = "\x0b", language = "english"), list()),
               "lexsync: the design's `name` contains control characters", fixed = TRUE)
  expect_error(validate_design(list(name = " \t\r\n", language = "english"), list()),
               "lexsync: the design has no `name`.", fixed = TRUE)
})

test_that("design_stem_keeps_ascii_names_and_checksums_others", {
  # Two designs with Chinese names and the language 'chinese' both wrote chinese_*,
  # and an all-Chinese name and language wrote files beginning with an underscore or
  # a dot. The suffix is over the NFC form, so canonically equivalent spellings share
  # a stem. Pinned identically in test_io_utils.py.
  expect_identical(design_stem(list(name = "En Lexdec", language = "english")),
                   "en_lexdec_english")
  expect_identical(design_stem(list(name = "\u8bcd\u9891", language = "chinese")),
                   "chinese_14aadfa7")
  expect_identical(design_stem(list(name = "\u7b14\u753b", language = "chinese")),
                   "chinese_444a1c5f")
  expect_identical(design_stem(list(name = "\u9891\u7387", language = "\u4e2d\u6587")),
                   "e525cb84")
  expect_identical(design_stem(list(name = "caf\u00e9", language = "french")),
                   "caf_french_b679d075")
  expect_identical(design_stem(list(name = "cafe\u0301", language = "french")),
                   "caf_french_b679d075")
  expect_error(design_stem(list(name = "!!", language = "--")), "hold no letter or digit")
  expect_error(design_stem(list(language = "english")), "the design has no `name`",
               fixed = TRUE)
})
