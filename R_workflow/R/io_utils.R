# io_utils.R -- robust UTF-8 input/output and provenance helpers.
# Centralising these guards against the encoding pitfalls that arise with
# multilingual stimuli on Windows, and provides the hashing used by the run log.

#' Null-coalescing operator
#'
#' Returns `a` unless it is `NULL`, in which case it returns `b`.
#' @param a,b Values. `a` is returned unless it is `NULL`.
#' @return `a` or `b`.
#' @name grapes-or-or-grapes
#' @keywords internal
`%||%` <- function(a, b) if (is.null(a)) b else a

# ---- One CSV reading rule, shared by both engines ----------------------------
#
# readr and pandas each guess a column's type by their own heuristics, and the two
# disagree on ordinary input. readr trims fields and headers and pandas trims nothing,
# so a padded category would make the Python engine refuse a design this engine runs.
# readr guesses types from the first 1,000 rows and reads T and F as logical, "1,000"
# as a number and ISO dates as dates, so a pass-through column would be written
# `FALSE` here and `F` by the Python engine. Both engines therefore read every cell as
# text and convert it here, by one rule written out in each. Must stay identical to
# read_csv_utf8 and _type_column in python_workflow/src/lexsync/io_utils.py.
#
# The characters trimmed from every header name and cell: the ASCII whitespace readr's
# trim_ws removed. A no-break space is data in both engines.
.CSV_TRIM <- "^[ \t\r\n]+|[ \t\r\n]+$"
# A plain decimal number: an optional sign, digits with an optional point, and an
# optional exponent. No thousands separators and no Inf or NaN. \z and not $, for the
# reason given beside .PORT_SHAPE below.
.NUMERIC_CELL <- "^[+-]?([0-9]+([.][0-9]*)?|[.][0-9]+)([eE][+-]?[0-9]+)?\\z"
# Not T and F, which readr took as logical: a design coding its two response keys as
# f and t had them turned into FALSE and TRUE (see NEWS for 0.1.0).
.LOGICAL_TRUE <- c("TRUE", "true", "True")
.LOGICAL_FALSE <- c("FALSE", "false", "False")
# 10^0 to 10^22, each built by an exact multiplication: every one of them is a double.
.POW10 <- Reduce(function(p, i) p * 10, seq_len(22L), accumulate = TRUE, 1)

# Trimmed cells, with "" and "NA" (quoted or not) as NA.
.csv_cells <- function(x) {
  x <- gsub(.CSV_TRIM, "", x)
  x[is.na(x) | x %in% c("", "NA")] <- NA_character_
  x
}

# Trimmed header names. An empty name is named by its position, as readr names it
# ("...3"), and a name given twice is refused: each reader would otherwise rename one
# copy by its own rule, and neither would know which of them is `word`.
.csv_names <- function(header, path) {
  nm <- gsub(.CSV_TRIM, "", header)
  nm[is.na(nm)] <- ""
  empty <- !nzchar(nm)
  nm[empty] <- paste0("...", which(empty))
  dup <- nm[duplicated(nm)]
  if (length(dup)) {
    stop(sprintf(paste("lexsync: the header of '%s' names column '%s' more than once",
                       "(after trimming whitespace); each column name may appear",
                       "once."), path, dup[1]), call. = FALSE)
  }
  nm
}

#' Parse plain decimal numbers to the correctly rounded double
#'
#' Python's `float()` returns the double nearest the decimal, and neither of R's own
#' parsers does in every case: measured over 200,000 random decimals, readr's
#' `parse_double()` missed by one unit in the last place on 26,706 and `as.numeric()`
#' on 35, among them `0.586135918132` and `2.91e-11`. A value with at most 15
#' significant digits and a power of ten within 10^22 is therefore computed as one
#' exact integer times or divided by one exact power of ten. That is a single IEEE-754
#' operation, which is correctly rounded, so both engines reach the same double. Every
#' value in the shipped lexica is of that kind. Any other value is rounded by exact
#' integer arithmetic (`.decimal_to_double()`). `as.numeric()` is not used there,
#' because it accumulates the digits in `long double`. Where that type is wider than a
#' double, as on x86-64, it missed the nearest double on 25 of 60,008 such values.
#' Where it is no wider, as on Apple Silicon, it misses far more often. R CMD check on
#' macOS read `0.12345678901234567` one unit away, and an emulation of the parser in
#' double precision missed on about one in ten of the values Python's `repr()` writes
#' for computed doubles. readr's parser missed on 21,644 of the 60,008, and it read
#' `1e400` as 1e307 and `1e-400` as 1e-307, where `float()` gives `Inf` and 0. A
#' negative zero is read as zero, because the two engines' writers would print it as
#' `-0` and `0`.
#'
#' @param x A character vector whose non-missing values match `.NUMERIC_CELL`.
#' @return A double vector.
#' @keywords internal
.parse_decimal <- function(x) {
  out <- rep(NA_real_, length(x))
  ok <- which(!is.na(x))
  if (!length(ok)) return(out)
  s <- x[ok]
  neg <- startsWith(s, "-")
  body <- sub("^[+-]", "", s)
  has_exp <- grepl("[eE]", body)
  mant <- sub("[eE].*$", "", body)
  ex <- rep(0, length(s))
  ex[has_exp] <- as.numeric(sub("^[^eE]*[eE]", "", body[has_exp]))
  has_point <- grepl(".", mant, fixed = TRUE)
  frac <- ifelse(has_point, sub("^[^.]*[.]", "", mant), "")
  digits <- sub("^0+", "", paste0(sub("[.].*$", "", mant), frac))
  # Trailing zeros move into the exponent, so 1.50000000000000000 is 15 times 10^-1.
  kept <- sub("0+$", "", digits)
  e10 <- ex - nchar(frac) + (nchar(digits) - nchar(kept))
  fast <- nzchar(kept) & nchar(kept) <= 15L & abs(e10) <= 22
  slow <- nzchar(kept) & !fast
  v <- numeric(length(s))
  m <- as.numeric(kept[fast])
  p <- e10[fast]
  v[fast] <- ifelse(p >= 0, m * .POW10[pmax(p, 0) + 1], m / .POW10[pmax(-p, 0) + 1])
  if (any(slow)) v[slow] <- .decimal_to_double(kept[slow], e10[slow])
  v[neg] <- -v[neg]
  v[which(v == 0)] <- 0
  out[ok] <- v
  out
}

# The limbs .decimal_to_double() works in: base 2^24, least significant first, one row
# per value. A limb times a multiplier or divisor below 2^24, plus a carry, stays below
# 2^49, so every intermediate is an integer that a double holds exactly, on any
# platform and whatever the width of its long double.
.LIMB <- 16777216
# The multipliers and divisors within that bound, 2^0 to 2^23 and 5^0 to 5^10, and
# every power of two a double holds, 2^-1074 to 2^1023 at index k + 1075. Each is built
# by exact multiplication or halving, as .POW10 is, because R's `^` hands any power
# but a square to the C library's pow().
.POW2_LIMB <- cumprod(c(1, rep(2, 23)))
.POW5_LIMB <- cumprod(c(1, rep(5, 10)))
.POW2 <- c(rev(Reduce(function(p, i) p / 2, seq_len(1074L), accumulate = TRUE, 1)),
           Reduce(function(p, i) p * 2, seq_len(1023L), accumulate = TRUE, 1)[-1L])

# Each row of N times its m, plus its add. The caller sizes N so that nothing carries
# out of the top limb. The carry is a quotient by a power of two, so floor() is exact.
.limbs_mul <- function(N, m, add = 0) {
  carry <- add
  for (j in seq_len(ncol(N))) {
    t <- N[, j] * m + carry
    carry <- floor(t / .LIMB)
    N[, j] <- t - carry * .LIMB
  }
  N
}

# Each row of N divided by its d, from the top limb down: the floor, and the remainder,
# which is non-zero where the division discarded something.
.limbs_div <- function(N, d) {
  r <- numeric(nrow(N))
  for (j in rev(seq_len(ncol(N)))) {
    t <- r * .LIMB + N[, j]
    q <- t %/% d
    r <- t - q * d
    N[, j] <- q
  }
  list(N = N, rest = r)
}

# Each row of N times, or divided by, base^k for its own k, at most 2^23 or 5^10 a step
# so that every factor stays below 2^24. A division also reports, per row, whether
# anything was discarded.
.limbs_pow <- function(N, k, base, divide = FALSE) {
  most <- if (base == 2) 23 else 10
  pow <- if (base == 2) .POW2_LIMB else .POW5_LIMB
  rest <- logical(nrow(N))
  while (any(k > 0)) {
    s <- pmin(k, most)
    if (divide) {
      r <- .limbs_div(N, pow[s + 1])
      N <- r$N
      rest <- rest | r$rest != 0
    } else {
      N <- .limbs_mul(N, pow[s + 1])
    }
    k <- k - s
  }
  list(N = N, rest = rest)
}

# The double nearest each value digits * 10^e10, ties to even, as Python's float()
# rounds. `digits` holds a value's significant digits, the first and the last of them
# non-zero. This is the path .parse_decimal() takes for more than 15 digits or a power
# of ten beyond 10^22. Each value is scaled by a power of two, 2^-q, chosen to leave
# between 2^55 and 2^58, and the integer part is found exactly, with a note of whether
# a fraction was dropped. 53 bits of it are kept, fewer below 2^-1022, and the bits
# dropped decide the rounding. q comes from log2(), whose last bit can differ by
# platform, and a q one or two away from the estimate gives the same double, since it
# moves only where the bits are cut.
.decimal_to_double <- function(digits, e10) {
  n <- nchar(digits)
  # The value lies in [10^(top - 1), 10^top). From 1e309 it is past the largest double
  # by more than half a spacing, and below 1e-324 it is under half of 2^-1074.
  top <- e10 + n
  out <- numeric(length(digits))
  out[top > 309] <- Inf
  live <- which(top > -324 & top <= 309)
  if (!length(live)) return(out)
  d <- digits[live]
  e <- e10[live]
  n <- n[live]
  lead <- as.numeric(substr(d, 1L, 15L))
  q <- floor(log2(lead) + (e + n - pmin(n, 15L)) * log2(10)) - 56
  # Limbs enough for the largest intermediate, digits * 5^e * 2^(e - q). Rows are taken
  # in groups of one width, so a single long or extreme value does not widen them all.
  w <- pmax(ceiling((n * log2(10) + pmax(e, 0) * log2(5) + pmax(e - q, 0)) / 24) + 1, 3)
  v <- numeric(length(d))
  for (g in split(seq_along(d), w)) v[g] <- .decimal_rows(d[g], e[g], q[g], w[g][1L])
  out[live] <- v
  out
}

# .decimal_to_double() for rows whose intermediates fit in w limbs.
.decimal_rows <- function(d, e, q, w) {
  n <- nchar(d)
  N <- matrix(0, length(d), w)
  # The digits seven at a time, the strings padded on the left to one length.
  len <- 7L * ceiling(max(n) / 7)
  padded <- paste0(strrep("0", len - n), d)
  for (s in seq(1L, len, by = 7L)) {
    N <- .limbs_mul(N, 1e7, as.numeric(substr(padded, s, s + 6L)))
  }
  # Every multiplication before any division, which leaves floor(value / 2^q) exactly:
  # floor(floor(x / a) / b) is floor(x / (a * b)).
  N <- .limbs_pow(N, pmax(e, 0), 5)$N
  N <- .limbs_pow(N, pmax(e - q, 0), 2)$N
  by5 <- .limbs_pow(N, pmax(-e, 0), 5, divide = TRUE)
  by2 <- .limbs_pow(by5$N, pmax(q - e, 0), 2, divide = TRUE)
  N <- by2$N
  # At least 2^53, so 54 bits are there to cut, and below 2^72, three limbs.
  if (any(N[, 3L] < 32) || (w > 3L && any(N[, -(1:3)] != 0))) {
    stop("lexsync: internal error: a decimal was scaled outside [2^53, 2^72).",
         call. = FALSE)
  }
  # The bit length: the 48 bits of the two lower limbs and those of the third.
  bits <- 48 + findInterval(N[, 3L], .POW2_LIMB)
  # The power of two of the last bit kept: 53 bits, or fewer where the double is
  # subnormal. The bits below it are dropped, and the highest of them, the guard bit,
  # goes last, since it decides the rounding.
  unit <- pmax(q + bits - 53, -1074)
  cut <- .limbs_pow(N, unit - q - 1, 2, divide = TRUE)
  guard <- cut$N[, 1L] %% 2
  N <- .limbs_div(cut$N, 2)$N
  t <- N[, 1L] + N[, 2L] * .LIMB + N[, 3L] * .LIMB * .LIMB
  # Half to even: up past the half, and at exactly the half when the kept bits are odd.
  inexact <- by5$rest | by2$rest | cut$rest
  t <- t + (guard == 1 & (inexact | t %% 2 == 1))
  t * .POW2[unit + 1075]
}

# The whole number each row holds, below 10^21, in decimal digits.
.limbs_digits <- function(N) {
  d <- character(nrow(N))
  for (i in 1:3) {
    seven <- .limbs_div(N, 1e7)
    d <- paste0(sprintf("%07d", as.integer(seven$rest)), d)
    N <- seven$N
  }
  sub("^0+", "", d)
}

# Each positive double x to n significant digits, as "8.159260604748122e8", ties to
# even, or with `up` to the next such decimal above it. `top` is the power of ten of the
# first digit. This is .decimal_to_double() turned round, in the same limbs, because
# the C library's sprintf() does not round every double to 16 or 17 digits correctly on
# Windows.
.nearest_decimal <- function(x, n, up = FALSE, top = floor(log10(x))) {
  # x is m * 2^q with m a whole number, and a q one below what log2() gives keeps m
  # whole where log2() rounded up. The digits wanted are those of m * 2^q / 10^k.
  q <- pmax(floor(log2(x)) - 53, -1074)
  m <- x / .POW2[q + 1075]
  k <- top - n + 1
  w <- pmax(ceiling((55 + pmax(-k, 0) * log2(5) + pmax(q + 1 - k, 0)) / 24) + 1, 4)
  d <- character(length(x))
  held <- integer(length(x))
  for (g in split(seq_along(x), w)) {
    # Twice the value, so that the last bit of the whole part decides the rounding.
    N <- .limbs_mul(matrix(0, length(g), w[g][1L]), 0, m[g])
    N <- .limbs_pow(N, pmax(-k[g], 0), 5)$N
    N <- .limbs_pow(N, pmax(q[g] + 1 - k[g], 0), 2)$N
    by5 <- .limbs_pow(N, pmax(k[g], 0), 5, divide = TRUE)
    by2 <- .limbs_pow(by5$N, pmax(k[g] - q[g] - 1, 0), 2, divide = TRUE)
    half <- .limbs_div(by2$N, 2)
    inexact <- by5$rest | by2$rest
    more <- if (up) {
      half$rest == 1 | inexact
    } else {
      half$rest == 1 & (inexact | half$N[, 1L] %% 2 == 1)
    }
    held[g] <- nchar(.limbs_digits(half$N))
    d[g] <- .limbs_digits(.limbs_mul(half$N, 1, as.numeric(more)))
  }
  out <- paste0(substr(d, 1L, 1L), ".", substring(d, 2L), "e", k + nchar(d) - 1)
  # Beside a power of ten, log10() can miss `top` by one, and the number then holds one
  # digit too many or too few before it is rounded.
  off <- which(held != n)
  if (length(off)) out[off] <- .nearest_decimal(x[off], n, up, top[off] + held[off] - n)
  out
}

# The shortest decimal that reads back as each positive double x, and among several of
# one length the nearest, in the form "8.159260604748122e8". Python's repr() gives the
# same digits.
.shortest_decimal <- function(x) {
  # Two decimals of up to 15 digits never read back as one double of full precision, so
  # one that does read back is the only one, whatever the C library's rounding. Below
  # 2^-1022 a double holds fewer digits.
  s <- sprintf("%.14e", x)
  tiny <- x < .Machine$double.xmin
  left <- which(tiny | .parse_decimal(s) != x)
  for (n in c(if (any(tiny)) 1:15, 16:17)) {
    now <- if (n < 16L) left[tiny[left]] else left
    if (!length(now)) next
    s[now] <- .nearest_decimal(x[now], n)
    # Under a power of two the doubles are closer together, so the nearest decimal can
    # lie too far below it to read back while the next one above does.
    above <- now[x[now] %in% .POW2 & .parse_decimal(s[now]) != x[now]]
    if (length(above)) s[above] <- .nearest_decimal(x[above], n, up = TRUE)
    left <- setdiff(left, now[.parse_decimal(s[now]) == x[now]])
  }
  s
}

# Each positive double x to 15 significant digits, ties to even, in the same form. Most
# numbers are decimals of up to 15 digits, which sprintf() writes whatever the C library's
# rounding. Another number is rounded in exact arithmetic, as Python's format() rounds it.
.fifteen_digits <- function(x) {
  s <- sprintf("%.14e", x)
  left <- which(x < .Machine$double.xmin | .parse_decimal(s) != x)
  if (length(left)) s[left] <- .nearest_decimal(x[left], 15L)
  s
}

# The text write_csv_utf8() gives each number of a double column: the shortest decimal
# that reads back as the double, in readr's layout. readr's own formatter gives up on
# about 0.3% of decimals, writes 17 digits for them (0.053900000000000003 for 0.0539)
# and leaves a small one in fixed notation, where Python's repr() has the shortest form
# for every double. The layout is fixed from 1e-3 and scientific below, a whole number
# has no point and a negative zero no sign. A missing value is NA. Must stay identical
# to _readr_cell in python_workflow/src/lexsync/io_utils.py, below the 1e15 from which
# .check_csv_writable() refuses a value. With `fixed`, the text is the one .plain_text()
# describes: a small number is in fixed notation too, and a number that is not whole has
# at most 15 significant digits.
.csv_number <- function(v, fixed = FALSE) {
  out <- rep(NA_character_, length(v))
  out[which(v == 0)] <- "0"
  out[which(is.infinite(v))] <- "Inf"
  rest <- which(is.finite(v) & v != 0)
  if (length(rest)) {
    x <- unique(abs(v[rest]))
    s <- character(length(x))
    short <- fixed & x != trunc(x)
    s[!short] <- .shortest_decimal(x[!short])
    s[short] <- .fifteen_digits(x[short])
    e <- as.integer(sub("^.*e", "", s))
    d <- sub("0+$", "", sub(".", "", sub("e.*$", "", s), fixed = TRUE))
    n <- nchar(d)
    point <- function(at) {
      paste0(substr(d, 1L, at), ifelse(n > at, paste0(".", substring(d, at + 1L)), ""))
    }
    text <- ifelse(x < 1e-3 & !fixed, paste0(point(1L), "e", e),
                   ifelse(e < 0L, paste0("0.", strrep("0", pmax(-e - 1L, 0L)), d),
                          paste0(point(e + 1L), strrep("0", pmax(e + 1L - n, 0L)))))
    out[rest] <- text[match(abs(v[rest]), x)]
  }
  minus <- which(v < 0)
  out[minus] <- paste0("-", out[minus])
  out
}

# The text write_csv_utf8() gives each value of a column, NA for a missing one.
.csv_text <- function(x) {
  if (is.object(x) || !is.numeric(x)) return(as.character(x))
  if (is.double(x)) return(.csv_number(x))
  ifelse(is.na(x), NA_character_, sprintf("%d", x))
}

# The text a cell, a filter value or a join key is compared by, NA for a missing one. A
# whole number is written in full, 100000 where as.character() gives 1e+05. Past 2^53,
# where not every whole number is a double, it is the shortest decimal that reads back as
# the double. Any other number has at most 15 significant digits and no exponent, 0.00001
# where as.character() gives 1e-05, so 0.1 + 0.2 is 0.3 although the two doubles differ.
# Anything else is as as.character() gives it. Must stay identical to _plain_text in
# python_workflow/src/lexsync/querying.py, which differs only in writing an integer past
# 2^53, a type R does not have, digit by digit.
.plain_text <- function(x) {
  if (is.list(x)) return(as.character(unlist(lapply(x, .plain_text), use.names = FALSE)))
  if (is.object(x) || !is.numeric(x)) return(as.character(x))
  .csv_number(as.numeric(x), fixed = TRUE)
}

# The text .plain_text() gives the number that each value is or, for text, writes, and NA
# for any other value. '1e-05' and '0.00001' write one number, and so do '01' and '1'.
# Must stay identical to _number_text in python_workflow/src/lexsync/querying.py.
.number_text <- function(x) {
  if (is.list(x)) return(as.character(unlist(lapply(x, .number_text), use.names = FALSE)))
  if (is.numeric(x) && !is.object(x)) return(.plain_text(x))
  text <- as.character(x)
  text[!grepl(.NUMERIC_CELL, text, perl = TRUE)] <- NA_character_
  .plain_text(.parse_decimal(text))
}

#' Type one column by the rule both engines share
#'
#' Numeric when every non-missing value is a plain decimal number, parsed by
#' [.parse_decimal()]. Logical when every non-missing value is TRUE, FALSE, true,
#' false, True or False. Text otherwise. A column with no values at all is numeric,
#' all missing. Dates are never parsed.
#'
#' @param x A character vector of trimmed cells, `NA` for missing.
#' @return A double, logical or character vector.
#' @keywords internal
.type_column <- function(x) {
  v <- x[!is.na(x)]
  if (all(grepl(.NUMERIC_CELL, v, perl = TRUE))) return(.parse_decimal(x))
  if (all(v %in% c(.LOGICAL_TRUE, .LOGICAL_FALSE))) {
    out <- x %in% .LOGICAL_TRUE
    out[is.na(x)] <- NA
    return(out)
  }
  x
}

# Refuse a file with a row that has more cells than the header. readr puts the surplus
# cells into the last column and says no more than that there were parsing issues. The rows
# are counted with the header and without empty lines. Must stay identical to
# _refuse_misread_row in python_workflow/src/lexsync/io_utils.py.
.refuse_misread_row <- function(raw, path, delim) {
  issues <- readr::problems(raw)
  # The counts of "4 columns" and "5 columns", and NA for an issue of another kind, which
  # the same row may have too.
  cells <- function(x) suppressWarnings(as.integer(sub(" columns$", "", x)))
  long <- which(cells(issues$actual) > cells(issues$expected))
  if (!length(long)) return(invisible(raw))
  first <- long[which.min(issues$row[long])]
  stop(sprintf("lexsync: row %d of '%s', counting the header, has %d cells, but the header has %d.",
               issues$row[first], path, cells(issues$actual[first]), ncol(raw)),
       if (!identical(delim, "\t")) {
         paste(" Put a cell that holds a comma in quotation marks, and double any",
               "quotation mark inside it.")
       }, call. = FALSE)
}

# A UTF-8 file's bytes without the byte-order mark some programs put first.
.without_bom <- function(bytes) {
  bom <- as.raw(c(0xEF, 0xBB, 0xBF))
  if (length(bytes) >= 3L && identical(bytes[1:3], bom)) bytes[-(1:3)] else bytes
}

# The content of a file whose bytes are `stored`: those bytes, or what a compressed file
# holds, so that its quotation marks and line breaks can be seen. A compressed file is known
# by its first bytes, whatever its name, as readr knows it, and of a zip archive the first
# file is read, as readr reads it. The Python engine leaves both to pandas, in _csv_bytes in
# python_workflow/src/lexsync/io_utils.py.
.unpacked <- function(stored, path) {
  begins <- function(...) identical(stored[seq_len(...length())], as.raw(c(...)))
  zipped <- begins(0x50, 0x4B, 0x03, 0x04)
  packed <- zipped || begins(0x1F, 0x8B) || begins(0x42, 0x5A, 0x68) ||
    begins(0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00)
  if (!packed) return(stored)
  con <- if (zipped) {
    unz(path, utils::unzip(path, list = TRUE)$Name[1L], open = "rb")
  } else {
    gzfile(path, open = "rb")
  }
  on.exit(close(con))
  parts <- list()
  while (length(part <- readBin(con, "raw", 2^22))) parts[[length(parts) + 1L]] <- part
  as.raw(unlist(parts))
}

# Where the quoted cells of a comma-separated file lie among its bytes, as the positions
# of their opening and closing marks, or an error for a quotation mark that is out of
# place. A mark opens a cell only at the cell's start, that is, at the start of the file or
# after a comma or a line break. Inside the cell, two marks together stand for one. The
# mark that closes the cell may have spaces and tabs after it, and then a comma, a line
# break or the end of the file. Neither reader reports text there: a cell without its
# closing mark runs on to the next mark, in whatever row that stands, and the rows in
# between become one. The error names the row the cell opens in, counted as
# .refuse_misread_row() counts it. A mark inside an unquoted cell is a character like any
# other, except in the header, where readr then takes the rest of the file for column
# names. An open mark there ends the R session, so this check comes before readr. Only the
# marks are visited. Must refuse what _refuse_misplaced_mark in
# python_workflow/src/lexsync/io_utils.py refuses.
.quoted_cells <- function(bytes, path) {
  code <- as.integer(bytes)
  marks <- which(code == 34L)
  n <- length(marks)
  open <- close <- integer(n)
  around <- c(44L, 10L, 13L)
  starts <- marks == 1L | code[pmax(marks - 1L, 1L)] %in% around
  # Whether the next mark follows at once, and whether the cell could end there.
  double <- c(diff(marks) == 1L, FALSE)
  ends <- c(code, 10L)[marks + 1L] %in% around
  bare <- 0L
  fault <- NULL
  k <- 0L
  i <- 1L
  while (i <= n) {
    if (!starts[i]) {
      if (!bare) bare <- marks[i]
      i <- i + 1L
      next
    }
    k <- k + 1L
    open[k] <- marks[i]
    i <- i + 1L
    while (i <= n && double[i]) i <- i + 2L
    if (i > n) {
      fault <- "a quotation mark that is never closed."
      break
    }
    close[k] <- marks[i]
    after <- marks[i] + 1L
    while (!ends[i] && after <= length(code) && code[after] %in% c(32L, 9L)) {
      after <- after + 1L
      ends[i] <- after > length(code) || code[after] %in% around
    }
    if (!ends[i]) {
      fault <- paste("a quoted cell with text after its closing quotation mark. Close each",
                     "cell that a quotation mark opens, and double any quotation mark",
                     "inside it.")
      break
    }
    i <- i + 1L
  }
  cells <- list(open = open[seq_len(k)], close = close[seq_len(k)])
  row_of <- function(at) {
    code <- code[seq_len(at)]
    breaks <- which(code == 10L | code == 13L)
    breaks <- breaks[.unquoted(breaks, cells)]
    length(unique(findInterval(which(!code %in% c(9L, 10L, 13L, 32L)), breaks)))
  }
  if (bare && row_of(bare) == 1L) {
    stop(sprintf(paste("lexsync: the header of '%s' has a quotation mark inside an",
                       "unquoted cell. Put the column name in quotation marks, with no",
                       "space before the first, and double the mark inside it."), path),
         call. = FALSE)
  }
  if (!is.null(fault)) {
    stop(sprintf("lexsync: row %d of '%s', counting the header, has %s",
                 row_of(open[k]), path, fault), call. = FALSE)
  }
  cells
}

# Whether each position lies outside the quoted cells that .quoted_cells() found.
.unquoted <- function(at, cells) {
  cell <- findInterval(at, cells$open)
  cell == 0L | at > cells$close[pmax(cell, 1L)]
}

# The path of an uncompressed copy of a file whose rows all end in a line feed, or the path
# itself when they do already, or end in a carriage return and a line feed. In a file whose
# lines end in a carriage return alone, the old Macintosh format, readr takes a blank line
# for a row of missing cells, and it drops the last row when a line feed follows it. It also
# drops a last row with no line break after it when the row has fewer cells than the header,
# and the surplus cells of such a row when it has more, and reports neither. A break inside
# a quoted cell is part of the cell and stays as it is.
.with_line_feeds <- function(path, delim = ",") {
  stored <- readBin(path, "raw", file.size(path))
  bytes <- .without_bom(.unpacked(stored, path))
  lf <- as.raw(10L)
  returns <- which(bytes == as.raw(13L))
  if (!identical(delim, "\t")) {
    returns <- returns[.unquoted(returns, .quoted_cells(bytes, path))]
  }
  alone <- c(bytes, as.raw(0L))[returns + 1L] != lf
  if (any(alone)) {
    bytes[returns[alone]] <- lf
    bytes <- bytes[!seq_along(bytes) %in% returns[!alone]]
  }
  # A file that is empty, or was but for a byte-order mark, becomes one blank line.
  if (!identical(bytes[length(bytes)], lf)) bytes <- c(bytes, lf)
  if (identical(bytes, stored)) return(path)
  copy <- tempfile("lexsync_", fileext = ".csv")
  writeBin(bytes, copy)
  copy
}

#' Read a UTF-8 CSV file by the rule both engines share
#'
#' Every header name and cell is trimmed of spaces, tabs, carriage returns and line
#' feeds. After trimming, an empty cell and `NA` (quoted or not) are missing, and
#' every other word, `null`, `nan` and `none` included, is a value. Each column not
#' named in `as_character` then takes its type from all of its values: numeric when every value
#' is a plain decimal number (no thousands separators), logical when every value is
#' TRUE or FALSE in upper, lower or title case, and text otherwise. Dates are never
#' parsed. A UTF-8 byte-order mark is ignored, a line may end in a line feed, a carriage
#' return or both, and a blank line is skipped.
#'
#' A row with more cells than the header is refused, and the error names the file and the
#' row. A comma inside a cell needs quotation marks round the cell. The cells that a short
#' row lacks are missing.
#'
#' A quotation mark at the start of a cell opens it, and one inside it is doubled. A mark
#' that is never closed is refused, as is any text but spaces and tabs between the closing
#' mark and the end of the cell, which shows that a mark was left open or not doubled. The
#' error names the file and the row in which the cell opens. A mark elsewhere in an unquoted
#' cell, as in `5" tall`, is part of the cell, but in the header it is refused. A mark left
#' open that the next mark happens to close at the end of a cell cannot be told from a
#' quoted cell that holds a line break.
#'
#' A file compressed as `.gz`, `.bz2`, `.xz` or `.zip` is unpacked and read by the same
#' rules.
#'
#' @param path Path to a CSV file.
#' @param as_character Character vector of column names that stay text, trimmed. A
#'   name the file's header does not carry is ignored, and `TRUE` keeps every column
#'   as text.
#' @param delim `","`, or a tab character for a tab-separated file, which is read with
#'   no quoting, as tab-separated corpora such as SUBTLEX-US and Lexique are written: a
#'   quotation mark there is part of the cell.
#' @return A data frame (a tibble). An empty file gives one with no columns.
#' @importFrom readr read_csv read_delim locale
#' @keywords internal
read_csv_utf8 <- function(path, as_character = character(0), delim = ",") {
  if (!file.exists(path)) {
    stop(sprintf("lexsync: file not found: '%s'", path), call. = FALSE)
  }
  # The header row is read as data, so that the names are seen before readr repairs a
  # duplicate, and every cell as text with nothing trimmed or treated as missing, so
  # that the rule below is the only one applied. One thread, because readr with several
  # lost a row, with no message, of some small files that have a blank line below the header
  # and a line break inside a quoted cell.
  options <- list(
    col_names = FALSE,
    col_types = readr::cols(.default = readr::col_character()),
    na = character(0),
    trim_ws = FALSE,
    show_col_types = FALSE,
    progress = FALSE,
    lazy = FALSE,
    num_threads = 1L,
    locale = readr::locale(encoding = "UTF-8")
  )
  source <- .with_line_feeds(path, delim)
  if (!identical(source, path)) on.exit(unlink(source), add = TRUE)
  # readr warns about any row that does not fit the header. The warning is held back, so
  # that a refused file gives its error alone, and given again for a file that is read.
  issue <- NULL
  raw <- withCallingHandlers(
    if (identical(delim, "\t")) {
      do.call(readr::read_delim, c(list(source, delim = "\t", quote = "", escape_double = FALSE),
                                   options))
    } else {
      do.call(readr::read_csv, c(list(source), options))
    },
    vroom_parse_issue = function(w) {
      issue <<- w
      invokeRestart("muffleWarning")
    }
  )
  if (!nrow(raw)) return(raw)
  .refuse_misread_row(raw, path, delim)
  if (!is.null(issue)) warning(issue)
  nm <- .csv_names(unlist(raw[1L, ], use.names = FALSE), path)
  out <- raw[-1L, , drop = FALSE]
  names(out) <- nm
  every <- isTRUE(as_character)
  for (j in seq_along(nm)) {
    cells <- .csv_cells(out[[j]])
    out[[j]] <- if (every || nm[j] %in% as_character) cells else .type_column(cells)
  }
  out
}

# Where readr leaves fixed notation. Beyond it readr's layout could not be reproduced
# in Python: it writes 1.5e16 as "15e15", the largest double as "17976931348623157e292",
# and the double nearest 5e22 as "4.9999999999999996e+22", and no single rule fits all
# three. Above 2^49 consecutive doubles are more than 0.1 apart, so two different
# one-decimal strings can round-trip to the same double and the engines print different
# ones: readr writes 1000000000000000.25 as "...0.3" where Python gives "...0.2".
.READR_BIG <- 1e15
.READR_TIE <- 2^49

#' Refuse a value the two engines could not write identically
#'
#' A double column (an integer column passes) is refused, naming the column and the
#' value, when a finite value's magnitude is 1e15 or more, where readr's number layout
#' cannot be reproduced in Python, or when a value that is not a whole number lies
#' between 2^49 and 1e15 and has two equally short decimal forms, of which the two
#' writers pick opposite ones.
#'
#' Nothing lexsync computes reaches these magnitudes (frequencies are Zipf values under
#' 8, counts and durations under 1e6), but a joined norm table, a supplied pool
#' or an item table may carry any column the user likes, and those columns go straight
#' into the stimuli CSV. Both engines apply this check, so that each refuses the same
#' design, since one engine accepting what the other rejects would be a difference of
#' its own.
#'
#' @param x A data frame about to be written.
#' @return `x`, invisibly, or an error.
#' @keywords internal
.check_csv_writable <- function(x) {
  for (nm in names(x)) {
    col <- x[[nm]]
    if (!is.numeric(col) || is.integer(col)) next
    v <- col[is.finite(col)]
    if (!length(v)) next
    big <- v[abs(v) >= .READR_BIG]
    if (length(big)) {
      stop(sprintf(paste("lexsync: column '%s' holds %s, which is too large to write",
                         "identically from both engines. Above 1e15 readr's number",
                         "format could not be reproduced in Python, so the R and Python",
                         "CSVs would differ with nothing to signal it. Scale the column,",
                         "or carry it as text."), nm, format(big[1], digits = 17)),
           call. = FALSE)
    }
    # The shortest decimal is unique below 2^49, so only this band needs the check.
    tie <- v[abs(v) >= .READR_TIE & v != trunc(v)]
    for (t in tie) {
      a <- abs(t)
      # Between 2^49 and 1e15 consecutive doubles are exactly 0.125 apart, so a
      # non-integral double's shortest round-tripping decimal has exactly one
      # fractional digit, and the form is ambiguous precisely when two neighbouring
      # one-decimal strings parse back to the same double. `ip + d/10` IS that
      # parse: ip is an exact double (below 2^53), the error of d/10 is under
      # 2^-56, and no candidate sits nearer a rounding boundary than 1/80, so the
      # sum rounds to the same double the decimal string does. Must refuse exactly
      # what _shortest_digits_ambiguous refuses in io_utils.py.
      ip <- trunc(a)
      if (sum(ip + (1:9) / 10 == a) >= 2L) {
        stop(sprintf(paste("lexsync: column '%s' holds %s, which has more than one",
                           "shortest decimal form. The R and Python engines print",
                           "different ones, so the two CSVs would differ with nothing to",
                           "signal it. Round the column, or carry it as text."),
                     nm, format(t, digits = 16)), call. = FALSE)
      }
    }
  }
  invisible(x)
}

#' Write a data frame to a BOM-free UTF-8 CSV file
#'
#' @param x A data frame.
#' @param path Output path. Parent directories are created as needed.
#' @return `path`, invisibly.
#' @details A number is written as the shortest decimal that reads back as the same
#'   double, in fixed notation from 0.001 and in scientific notation below.
#'
#'   A value the two engines cannot render alike is refused, naming the column:
#'   a magnitude at or above 1e15, where readr has three incompatible layouts and no
#'   rule fits all of them, and a value with two equally short decimal forms, where the
#'   two writers pick opposite ones.
#' @importFrom readr write_csv
#' @keywords internal
write_csv_utf8 <- function(x, path) {
  .check_csv_writable(x)
  double <- vapply(x, function(col) is.double(col) && !is.object(col), logical(1))
  x[double] <- lapply(x[double], .csv_number)
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  readr::write_csv(x, path, na = "")
  invisible(path)
}

#' Write text to a file with LF line endings on every platform
#'
#' `writeLines(x, path)` opens the path in text mode, so on Windows R turns every
#' newline into CRLF. The generated experiment scripts are compared against the
#' Python engine's byte for byte, and their checksums are published in the
#' materials datasheet, so their bytes must not record which operating system
#' produced them. A binary connection writes the string as given.
#'
#' @param x A character vector of lines.
#' @param path Output path. Parent directories are created as needed.
#' @return `path`, invisibly.
#' @keywords internal
write_lines_lf <- function(x, path) {
  dir.create(dirname(path), recursive = TRUE, showWarnings = FALSE)
  con <- file(path, open = "wb")
  on.exit(close(con), add = TRUE)
  writeLines(x, con, useBytes = TRUE, sep = "\n")
  invisible(path)
}

# ---- Reproducible reductions -----------------------------------------------
# A sum, mean, variance and median that give the same bits in the R and Python
# engines.
#
# This is not pedantry. R's mean() uses a two-pass long-double algorithm while numpy
# sums pairwise, so a mean whose true value sits on a rounding boundary can differ
# between the engines in the last decimal place the descriptives publish (1.448 against
# 1.447).
# Summing 20000 identical doubles was measured to give three different answers across
# R's sum(), math.fsum, numpy's pairwise sum and a naive loop, so no language's
# built-in reduction can be relied on for a cross-engine artefact.
#
# Neumaier compensated summation is used instead, written out in plain double
# arithmetic in both engines. Every operation is +, -, abs or a comparison, and
# IEEE-754 requires + and - to be correctly rounded, so the two engines execute the
# same sequence of exactly-specified operations and cannot disagree. That is an
# argument. Relying on R's long-double accumulator would amount only to a measurement.
# Mirrors io_utils.py.

#' @keywords internal
.exact_sum <- function(x) {
  x <- as.numeric(x)
  # A missing value propagates, which is the contract the Python engine keeps: there
  # `abs(s) >= abs(v)` on a NaN is False and the sum comes back NaN, while here the
  # same comparison is NA and R would stop. The mean, variance and standard deviation
  # are built on this sum and inherit the contract. The median is the deliberate
  # exception, dropping missing values before it sorts.
  if (anyNA(x)) return(NA_real_)
  s <- 0; comp <- 0
  for (v in x) {
    t <- s + v
    # The larger magnitude keeps its low bits; the smaller one's are what get lost, so
    # the correction is computed from whichever term is smaller. Opposite infinities
    # make the running sum NaN, and isTRUE() then takes the branch Python's False
    # takes, where a bare comparison would be NA and stop.
    comp <- comp + if (isTRUE(abs(s) >= abs(v))) ((s - t) + v) else ((v - t) + s)
    s <- t
  }
  s + comp
}

#' @keywords internal
.exact_mean <- function(x) {
  x <- as.numeric(x)
  if (!length(x)) return(NA_real_)
  # The mean of a constant is the constant. The sum over n can miss it by one unit in
  # the last place, as (0.1 + 0.1 + 0.1) / 3 does, and the variance is then not zero.
  # Adding 0 turns a negative zero into zero, as the sum does.
  if (!anyNA(x) && all(x == x[1L])) return(x[1L] + 0)
  .exact_sum(x) / length(x)
}

# Two-pass variance: the mean first, then the compensated sum of squared deviations.
# The textbook one-pass form (sum of squares minus n times the squared mean) is
# catastrophically cancelling for data far from zero and would differ between engines
# by far more than a last bit.
#' @keywords internal
.exact_var <- function(x) {
  x <- as.numeric(x)
  n <- length(x)
  if (n < 2L) return(NA_real_)
  d <- x - .exact_mean(x)
  .exact_sum(d * d) / (n - 1L)
}

#' @keywords internal
.exact_sd <- function(x) {
  v <- .exact_var(x)
  # sqrt is correctly rounded under IEEE-754, so it adds no divergence.
  if (is.na(v)) NA_real_ else sqrt(v)
}

# Median via a sort and the exact middle. stats::median averages the two middle
# values through mean(), whose long-double accumulator is platform-dependent;
# (a + b) / 2 in plain double arithmetic is one correctly-rounded IEEE addition
# and one exact halving, so both engines compute the same double from the same
# input. Must stay identical to _exact_median in
# python_workflow/src/lexsync/io_utils.py.
#' @keywords internal
.exact_median <- function(x) {
  x <- as.numeric(x)
  x <- x[!is.na(x)]
  n <- length(x)
  if (!n) return(NA_real_)
  x <- sort(x, method = "radix")
  if (n %% 2L == 1L) return(x[(n + 1L) %/% 2L])
  (x[n %/% 2L] + x[n %/% 2L + 1L]) / 2
}

# ---- One decimal rounder, shared by both engines ---------------------------
#
# No pairing of built-ins works. Measured over 210,000 values including every 3-dp
# halfway case in range: R's round() disagrees with Python's builtin round(), Python's
# builtin disagrees with numpy's round(), and even R's sprintf("%.3f") disagrees with
# Python's "%.3f" on 274 of them, because R's delegates to the platform C library while
# Python's is correctly rounded. No value rounded for an artefact can safely be handed
# to any language's own rounder.
#
# This one is defined by its arithmetic instead: scale, truncate toward zero, then step
# away from zero when the remainder reaches a half. Every operation is *, -, /, trunc,
# abs or a comparison, all of which IEEE-754 either mandates correctly rounded or makes
# exact, so both engines compute the same double from the same input by construction.
#
# It rounds the SCALED double. For a tie that is not exactly representable, the true
# decimal value would give a different answer, so this is a choice the package makes
# and arithmetic does not force. It is the same trade-off the balance optimiser's
# quantisation already makes, and it is the right way
# round: reproducible across engines matters more here than agreeing with what a
# calculator would say about a value that was never exactly a half.
# Must stay identical to _round_dp in python_workflow/src/lexsync/io_utils.py. This
# function is already vectorised, so it is also the twin of the Python engine's
# _round_dp_vec, which applies the same arithmetic over a whole numpy array; a
# change here must land in both of them.
#' @keywords internal
.round_dp <- function(x, dp) {
  y <- as.numeric(x) * 10^dp
  out <- .round_dp_scaled(y) / 10^dp
  out[!is.finite(y)] <- as.numeric(x)[!is.finite(y)]
  out
}

# The integer .round_dp divides back down: y = x * 10^dp, truncated toward zero and
# stepped away from zero at a remainder of a half. Shared with .fmt_dp, so a printed
# number and a rounded one cannot disagree. Twin of _round_dp_scaled in io_utils.py.
.round_dp_scaled <- function(y) {
  t <- trunc(y)
  r <- y - t
  # sign(y), because a negative value must step away from zero too.
  t + ifelse(is.finite(r) & abs(r) >= 0.5, sign(y), 0)
}

# ---- One number formatter, shared by both engines --------------------------
#
# sprintf("%.3f") hands the rounding to the platform's C library, which is the
# disagreement described above: R 4.6.1 on Windows prints 0.0825 as "0.082" where
# Python prints "0.083". Every number shown in the Markdown datasheet and the
# Methods paragraph therefore comes from here. It takes the scaled integer from
# .round_dp's own arithmetic, prints that integer's digits and places the decimal
# point by string operations. sprintf("%.0f") of an integer-valued double involves
# no rounding and is exact below 2^53, far beyond any statistic shown at four places.
# The sign is taken from the rounded integer, so a value that rounds to zero prints
# without a minus sign. Missing values print `na`, and infinities print as "Inf" and
# "-Inf". It is vectorised, and must stay identical to _fmt_dp in
# python_workflow/src/lexsync/io_utils.py.
#' @keywords internal
.fmt_dp <- function(x, dp, na = "--") {
  if (is.null(x) || !length(x)) return(na)
  x <- as.numeric(x)
  y <- x * 10^dp
  t <- .round_dp_scaled(y)
  digits <- sprintf("%.0f", abs(t))
  short <- nchar(digits) < dp + 1L
  digits[short] <- paste0(strrep("0", dp + 1L - nchar(digits[short])), digits[short])
  n <- nchar(digits)
  out <- if (dp > 0)
    paste0(substr(digits, 1L, n - dp), ".", substr(digits, n - dp + 1L, n))
  else digits
  out <- paste0(ifelse(t < 0, "-", ""), out)
  # An infinite scaled value, from an infinite input or one too large to scale.
  out[is.infinite(y)] <- ifelse(y[is.infinite(y)] > 0, "Inf", "-Inf")
  out[is.na(x)] <- na
  out
}

# A setting as the datasheet prints it: an alpha, a bound, a tolerance k, or the
# confidence level an alpha gives. The shared rounder takes the value to six places
# first, so the floating-point error in 1 - 2 * 0.05 cannot reach the text, and %g then
# drops the trailing zeros: 90, 0.05, 1.5. A setting needs no fixed number of places,
# and a bound that YAML reads as 1.0 in Python and 1 in R prints as 1 in both. Six
# significant digits leave %g nothing to round in a setting written by hand. Must stay
# identical to _fmt_g in python_workflow/src/lexsync/io_utils.py.
#' @keywords internal
.fmt_g <- function(x) sprintf("%g", .round_dp(as.numeric(x), 6))

#' MD5 digest of a file, for provenance logging
#'
#' MD5 (from base \pkg{tools}) is used as a lightweight content fingerprint. It is
#' a provenance aid, not a security measure. The Python package uses the same
#' algorithm, so the run logs of the two engines can be compared.
#'
#' @param path File path.
#' @return A hex digest string, or `NA` when the file is absent.
#' @importFrom tools md5sum
#' @keywords internal
hash_file <- function(path) {
  if (!file.exists(path)) return(NA_character_)
  unname(tools::md5sum(path))
}

#' SHA-256 digest of a file, the stronger fingerprint used by the datasheet
#'
#' @param path File path.
#' @return A hex digest string, or `NA` when the file is absent.
#' @importFrom digest digest
#' @keywords internal
sha256_file <- function(path) {
  if (is.null(path) || is.na(path) || !file.exists(path)) return(NA_character_)
  digest::digest(file = path, algo = "sha256")
}

# Is this design a continuous (non-dichotomised) selection?
#
# One predicate for every caller in this engine, mirrored by _is_continuous in the
# Python engine, so a `continuous:` block cannot be honoured in one place and silently
# inert in another. `pool` belongs in the allowed set because run_pipeline's
# corpus/pool branch handles continuous selection generically; leaving it out would
# send a continuous design over a supplied pool to the conditions matcher. `generate`
# is refused deliberately: a continuous block there would push a word/pseudoword
# frame into the selector.
# Must stay identical to _is_continuous in python_workflow/src/lexsync/io_utils.py.
#' @keywords internal
.is_continuous <- function(design) {
  src <- (design[["items"]][["source"]] %||% "corpus")
  if (!is.null(design[["continuous"]]) && identical(src, "generate")) {
    stop("lexsync: a 'continuous' block cannot be combined with items.source 'generate'.",
         call. = FALSE)
  }
  !is.null(design[["continuous"]]) && src %in% c("corpus", "pool", "table")
}

# Text as UTF-8-marked strings, whatever its encoding mark and the session locale.
# digest(serialize = FALSE) hashes the stored bytes, and what R stores depends on both:
# a latin1-marked string holds one byte for an accented letter, paste() turns it into
# the escape text "<e9>" under the C locale, and enc2utf8() reads an unmarked string as
# being in the session's encoding, so under the C locale the bytes of an accented letter
# become the escape text "<c3><a9>". A Python str carries no mark and is always hashed
# as the UTF-8 of its code points. An unmarked string that is valid UTF-8 is therefore
# taken to be UTF-8, the encoding lexsync reads every input in, and anything else is
# converted from its mark or from the session's encoding.
#' @keywords internal
.as_utf8 <- function(x) {
  x <- as.character(x)
  unmarked <- Encoding(x) == "unknown" & validUTF8(x)
  Encoding(x)[unmarked] <- "UTF-8"
  enc2utf8(x)
}

# Render one component of a hash key. Never interpolate a number directly: R
# prints 42.0 as "42" and Python as "42.0", and a pandas column silently promoted
# to float64 by a single missing value would otherwise change every digest and so
# every realised duration. Integral values go through %d in both engines.
# Must stay identical to _key_part in python_workflow/src/lexsync/io_utils.py, except
# that text comes back UTF-8-marked (.as_utf8), a step a Python str does not need. A
# key pasted from such parts is then UTF-8 in any locale.
#' @keywords internal
.key_part <- function(x) {
  # A component that cannot be rendered identically in both engines must never be
  # silently hashed. Measured: a missing value rendered "NA" here and "nan" in Python,
  # TRUE/FALSE against True/False, Inf against inf. A blank `condition` cell is a
  # routine data error that neither reader rejects, and it produced a DIFFERENT trial
  # order in each engine, reproducibly and with nothing to signal it.
  #
  # Raising beats picking a spelling. A missing condition, set or list is always a data
  # error, and a reproducible order computed over a meaningless key is worse than a
  # stop. Booleans do get a pinned spelling, because they are legitimate: R's
  # as.character gives "TRUE" and Python's str gives "True", so the spelling is fixed
  # here, so neither language chooses it.
  # Must stay identical to _key_part in python_workflow/src/lexsync/io_utils.py.
  if (anyNA(x)) {
    stop(paste("lexsync: a hash-key component is missing, so the trial order cannot be",
               "made identical across engines. Check the items table for a blank",
               "condition, set or list cell."), call. = FALSE)
  }
  if (is.logical(x)) return(ifelse(x, "TRUE", "FALSE"))
  if (is.numeric(x)) {
    if (any(!is.finite(x))) {
      stop("lexsync: a hash-key component is not finite, so it cannot be keyed.",
           call. = FALSE)
    }
    # The integer bound matters: as.integer() beyond it yields NA with a warning, which
    # would put an empty component into the key.
    ok <- x == floor(x) & abs(x) <= .Machine$integer.max
    out <- character(length(x))
    out[ok] <- sprintf("%d", as.integer(x[ok]))
    out[!ok] <- sprintf("%.17g", x[!ok])
    return(out)
  }
  .as_utf8(x)
}

# A uniform variate in [0, 1) derived from a keyed SHA-256 digest.
#
# This is how lexsync gets anything that looks stochastic without a generator:
# jittered durations, and any future search that needs a candidate order. The
# scheme is chosen for exact reproducibility across the two engines, and every
# step of it is there for a reason.
#
# Thirteen hex digits give a 52-bit integer, which a double represents exactly;
# dividing by 2^52 is exact because the divisor is a power of two. The result is
# therefore identical bits in R and Python, to the last one. Fourteen
# digits or more would round up to exactly 1.0, and `lo + floor(u * n)` would
# then silently return `hi + 1`. R needs two chunks because `strtoi` returns NA
# above 2^31 - 1.
#
# Only +, -, * and / are used downstream. IEEE-754 mandates those to be
# correctly rounded, so they agree on any conforming platform; `exp`, `log` and
# `^` do not, and were measured to differ between R and Python by one unit in
# the last place. Must stay identical to hash_unit() in
# python_workflow/src/lexsync/io_utils.py.
#' @importFrom digest digest
#' @keywords internal
hash_unit <- function(key) {
  # digest(serialize = FALSE) hashes the stored bytes, so the key is made UTF-8 first,
  # in any locale (see .as_utf8).
  h <- vapply(.as_utf8(key),
              function(k) digest::digest(k, algo = "sha256", serialize = FALSE),
              character(1), USE.NAMES = FALSE)
  (strtoi(substr(h, 1L, 7L), 16L) * 16777216 + strtoi(substr(h, 8L, 13L), 16L)) /
    4503599627370496
}

# A uniform integer in [lo, hi], both ends included, from a keyed digest.
#' @keywords internal
hash_int_range <- function(key, lo, hi) {
  lo <- as.integer(lo); hi <- as.integer(hi)
  if (any(hi < lo)) stop("lexsync: jitter range must have hi >= lo.", call. = FALSE)
  as.integer(lo + floor(hash_unit(key) * (hi - lo + 1)))
}

#' Build a filesystem-safe slug
#'
#' Joins the fragments with underscores, turns every run of characters other than
#' ASCII letters and digits into one underscore, trims underscores from both ends and
#' lower-cases the result without regard to the locale. The slug carries no spaces or
#' punctuation, but its length is not limited: long fragments give a long slug.
#'
#' @param ... Character fragments to join.
#' @return A lower-case, underscore-separated slug of ASCII letters and digits, empty
#'   when the fragments hold none.
#' @keywords internal
slugify <- function(...) {
  s <- paste(c(...), collapse = "_")
  s <- gsub("[^A-Za-z0-9]+", "_", s)
  s <- gsub("_+", "_", s)
  # Reducing to ASCII first does not make base `tolower()` safe here: under a
  # Turkish or Azeri locale it maps "I" to the dotless i (U+0131), so the slug
  # would leave ASCII and this design's artefacts would be written under a name
  # the Python engine never produces. Case-fold as [.lower_invariant()] does.
  .lower_invariant(gsub("^_|_$", "", s))
}

# YAML 1.1 lists y, Y, n and N among its booleans. yaml::read_yaml() follows it, while
# PyYAML, the Python engine's reader, keeps the four as text. `keys: [y, n]` would
# therefore give this engine the keys TRUE and FALSE and the Python engine y and n, and
# a mapping key `n:` would become the name "FALSE". These handlers keep the four as
# text. The other spellings yaml resolves to a boolean, such as yes, off and True, stay
# booleans to both readers. A whole number past R's largest integer, 2147483647, is read
# as a double, where yaml::read_yaml() gives NA with a warning: a seed that is a date and
# a time is such a number. Mirrors read_config in io_utils.py.
.YAML_HANDLERS <- list(
  "bool#yes" = function(x) if (x %in% c("y", "Y")) x else TRUE,
  "bool#no" = function(x) if (x %in% c("n", "N")) x else FALSE,
  "int" = function(x) {
    n <- suppressWarnings(as.integer(x))
    if (is.na(n)) as.numeric(x) else n
  }
)

# Parse a YAML file as UTF-8 whatever the session locale. yaml::read_yaml() reads
# through a connection that converts the text to the session's encoding, which under
# the C locale is ASCII, so the text would end at the first accented letter: a design
# would come back holding the keys before it, with a warning, and the bundled registry,
# whose citations carry accents, would fail to parse. A file that is not UTF-8 would be
# cut short in the same way in any locale, where the Python engine refuses it. The bytes
# are read as they are, as .read_utf8_lines() reads a word list, so the locale plays no
# part: a byte-order mark is dropped, and text that is not UTF-8 or holds a NUL is
# refused. libyaml takes LF, CRLF and CR as line breaks, and a block scalar that ends
# the file keeps its final line break, as PyYAML keeps it and read_yaml() does not,
# since it joins the lines without the last line feed. The parser is the one read_yaml()
# calls, so a repeated mapping key is still refused. `...` goes to yaml::yaml.load(),
# as `handlers` from read_config().
#' @importFrom yaml yaml.load
#' @keywords internal
.read_yaml_utf8 <- function(path, ...) {
  bytes <- .without_bom(readBin(path, "raw", file.info(path)$size))
  text <- if (any(bytes == as.raw(0L))) NA_character_ else rawToChar(bytes)
  if (is.na(text) || !validUTF8(text)) {
    stop(sprintf("lexsync: '%s' is not UTF-8 text.", path), call. = FALSE)
  }
  Encoding(text) <- "UTF-8"
  yaml::yaml.load(text, error.label = path, ...)
}

#' Read a YAML configuration file
#'
#' An unquoted `y`, `Y`, `n` or `N` is read as text, as the Python engine reads it,
#' though YAML 1.1 lists them among its booleans. The other boolean spellings (`yes`,
#' `no`, `true`, `false`, `on` and `off`) are booleans in both engines. A whole number
#' past 2147483647, such as a seed that is a date and a time, is read as a double. The
#' file is read as UTF-8 whatever the session locale, and a file that is not UTF-8 is
#' refused.
#'
#' @param path Path to a YAML file.
#' @return A named list.
#' @keywords internal
read_config <- function(path) {
  if (!file.exists(path)) {
    stop(sprintf("lexsync: configuration not found: '%s'", path), call. = FALSE)
  }
  .read_yaml_utf8(path, handlers = .YAML_HANDLERS)
}

#' Validate a single stimulus value for safe inclusion in generated files
#'
#' Rejects control characters (including tab and newline) and over-long strings, so a
#' crafted item cannot corrupt the generated loop table or experiment scripts.
#' Commas, quotation marks, braces and brackets are allowed. Presented strings are
#' written as data into a properly quoted CSV the experiment reads at run time,
#' never interpolated into generated code, and no target evaluates them.
#' OpenSesame, which evaluates the cells of its loop table, reads stimulus text
#' from a companion table with Python's `csv` module.
#'
#' @param value A value coerced to a single string.
#' @param field Field name, for error messages.
#' @param max_len Maximum permitted length in characters.
#' @return The value as a plain string.
#' @keywords internal
clean_field <- function(value, field = "field", max_len = 1000L) {
  s <- as.character(value)
  # R character strings cannot themselves contain a nul byte, so guarding the
  # remaining C0 controls and DEL covers every reachable case.
  if (grepl("[\x01-\x1f\x7f]", s, perl = TRUE)) {
    stop(sprintf("lexsync: stimulus '%s' contains control characters: %s", field, s),
         call. = FALSE)
  }
  if (nchar(s) > max_len) {
    stop(sprintf("lexsync: stimulus '%s' exceeds %d characters.", field, max_len), call. = FALSE)
  }
  s
}

# Characters that can leave a data position and start a code one. A stimulus may hold
# any of these, because a stimulus is written to a CSV the experiment reads at run time;
# a value INTERPOLATED INTO the generated script or markup may not.
#   ' " \ backtick  end a Python or JavaScript string literal
#   < > &           open a tag or entity in the generated HTML
#   { } ;           end a CSS declaration, or a template placeholder
#   $               begins a JavaScript template substitution
.UNSAFE_META <- "['\"\\\\`<>&{};$]"
# \z and not $: in PCRE (and in Python's re) `$` also matches just BEFORE a final
# newline, so a value ending in one would satisfy a `$`-anchored shape check and carry
# that newline into a line-oriented .osexp, splitting the inline script it landed in.
# Anchoring at end-of-string is the whole guard here.
.PORT_SHAPE <- "^(0[xX][0-9A-Fa-f]{1,8}|[0-9]{1,10})\\z"
.COLUMN_SHAPE <- "^[A-Za-z_][A-Za-z0-9_]*\\z"
# A response key is written into OpenSesame's `set allowed_responses "a;b"`, into a
# PsychoPy key list and into a jsPsych `choices` array. Key names are short tokens.
.KEY_SHAPE <- "^[A-Za-z0-9_ +]{1,20}\\z"
# A serial device name is written into a string literal in the PsychoPy script and the
# OpenSesame setup. COM3, /dev/ttyUSB0, /dev/cu.usbserial-A50285BI and the stable
# aliases under /dev/serial/by-id and by-path need nothing beyond these characters.
.SERIAL_PORT_SHAPE <- "^[A-Za-z0-9_./:-]{1,200}\\z"

#' Validate a metadata value interpolated into generated code or markup
#'
#' A design's name, language label and font are not stimuli. They are not in the loop
#' table the experiment reads at run time. They are substituted straight into the
#' PsychoPy script, the OpenSesame inline Python and the jsPsych HTML, so a quote or an
#' angle bracket there would be read as code, not text. A design file is meant to be
#' shared and re-run by someone else, so an unvalidated one could carry code as well as
#' configuration.
#'
#' Such a value is refused, not escaped. Escaping correctly would need three different
#' escapes for three targets in two engines, six places to get wrong, and it would
#' change the bytes the two engines write. Refusing is one rule that leaves every
#' legitimate value (such as `en_lexdec`, `english`, `Courier New` or `SimHei`)
#' unchanged.
#'
#' @param value A value coerced to a single string.
#' @param field Field name, for error messages.
#' @param max_len Maximum permitted length in characters.
#' @return The value as a plain string.
#' @keywords internal
clean_meta <- function(value, field = "value", max_len = 200L) {
  s <- as.character(value)
  if (grepl("[\x01-\x1f\x7f]", s, perl = TRUE)) {
    stop(sprintf(paste("lexsync: %s contains control characters, and it is written into",
                       "the generated experiment scripts: %s"), field, s), call. = FALSE)
  }
  if (nchar(s) > max_len) {
    stop(sprintf("lexsync: %s exceeds %d characters.", field, max_len), call. = FALSE)
  }
  if (grepl(.UNSAFE_META, s, perl = TRUE)) {
    bad <- regmatches(s, regexpr(.UNSAFE_META, s, perl = TRUE))
    stop(sprintf(paste("lexsync: %s contains '%s', which cannot be written safely into",
                       "the generated PsychoPy, OpenSesame and jsPsych files, because it",
                       "would end a string literal or open a tag there. Use letters,",
                       "digits, spaces and -_.() in a design's name, language and font.",
                       "Offending value: %s"), field, bad, s), call. = FALSE)
  }
  s
}

#' Validate a parallel-port address, which is written into the script unquoted
#'
#' @param value A value coerced to a single string.
#' @param field Field name, for error messages.
#' @return The value as a plain string.
#' @keywords internal
clean_port <- function(value, field = "triggers.parallel_address") {
  s <- as.character(value)
  if (!grepl(.PORT_SHAPE, s, perl = TRUE)) {
    stop(sprintf(paste("lexsync: %s must be a port address such as 0x0378 or 888, not",
                       "'%s'. It is written into the generated experiment as a bare",
                       "number."), field, s), call. = FALSE)
  }
  s
}

#' Validate a serial device name, which is written into the experiments as text
#'
#' The name is not escaped on its way into the generated code, so a quote or a line
#' break in it would end the string it is written into.
#'
#' @param value The device name, such as `"COM3"` or `"/dev/ttyUSB0"`.
#' @param field Field name, for error messages.
#' @return The value as a plain string.
#' @keywords internal
clean_serial_port <- function(value, field = "triggers.serial_port") {
  if (!is.character(value) || length(value) != 1L || is.na(value)) {
    stop(sprintf(paste("lexsync: %s must be text naming a serial device such as COM3 or",
                       "/dev/ttyUSB0."), field), call. = FALSE)
  }
  if (!grepl(.SERIAL_PORT_SHAPE, value, perl = TRUE)) {
    stop(sprintf(paste("lexsync: %s must name a serial device such as COM3 or /dev/ttyUSB0,",
                       "not '%s'. Only letters, digits and . _ - : / are allowed, since the",
                       "name is written into the generated experiments."), field, value),
         call. = FALSE)
  }
  value
}

#' Validate one response key, which is written into the generated experiments
#'
#' OpenSesame takes the keys as `set allowed_responses "a;b"` on one line of a
#' line-oriented format, so a key containing a quote closed the string and a newline
#' ended the line, and the rest of the value became new top-level items in the
#' experiment, including an inline_script whose body runs.
#'
#' @param value A value coerced to a single string.
#' @param field Field name, for error messages.
#' @return The value as a plain string.
#' @keywords internal
clean_key <- function(value, field = "an event's `keys`") {
  s <- as.character(value)
  if (!grepl(.KEY_SHAPE, s, perl = TRUE)) {
    stop(sprintf(paste("lexsync: %s must be a key name such as 'f', 'space' or 'left',",
                       "not '%s'. Keys are written into the generated experiments as an",
                       "allowed-response list."), field, s), call. = FALSE)
  }
  s
}

#' Validate a loop-table column name, which is written into generated code
#'
#' @param value A value coerced to a single string.
#' @param field Field name, for error messages.
#' @return The value as a plain string.
#' @keywords internal
clean_column <- function(value, field = "column") {
  s <- as.character(value)
  if (!grepl(.COLUMN_SHAPE, s, perl = TRUE)) {
    stop(sprintf(paste("lexsync: %s must be a plain column name (letters, digits and",
                       "underscore, not starting with a digit), not '%s'. It is written",
                       "into the generated experiment as a variable reference."),
                 field, s), call. = FALSE)
  }
  s
}
