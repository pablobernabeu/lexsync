# matching.R -- the multidimensional constraint-matching engine. A deterministic
# two-stage procedure: a per-dimension tolerance pre-filter (generalising the
# original workflow's mean +/- k*SD windows) followed by standardised
# nearest-neighbour assignment with a stable tie-break. Because no random number
# generator is used, the R and Python engines return identical selections from
# identical input.
#
# Cross-engine determinism: standardised_euclidean (the default) and joint are
# byte-identical across the R and Python engines. The optional mahalanobis and
# optimal methods are the exception. The last bits of the inverse of the pool's
# correlation matrix depend on the linear-algebra backend, and the two assignment
# solvers, given the same costs rounded to nine decimal places, can choose differently
# among assignments of equal cost. Those two methods agree closely but not
# byte-for-byte.

# Candidate cap for the pairwise (joint, optimal) matchers. The datasheet reports
# whether the cap fired, so the literal lives in one place per engine.
# Must stay identical to PAIRWISE_CAP in python_workflow/src/lexsync/matching.py.
.PAIRWISE_CAP <- 1200L

# The salt of the keyed tie-break, fixed and versioned. It is independent of the
# schema seed, which keys the trial order. A tie key built on the seed would change the
# items whenever a cohort's order was re-randomised, and would let re-seeding shop among
# equally matched sets. Must stay identical to TIE_SALT in
# python_workflow/src/lexsync/matching.py.
.TIE_SALT <- "lexsync-tie-v1"

# Resolve a matching policy key with a design-over-schema-over-default cascade and
# a closed vocabulary, mirroring how tolerance_k is resolved. Must stay identical
# to _resolve_policy in python_workflow/src/lexsync/matching.py.
.resolve_policy <- function(design, schema, key, default, known) {
  val <- design[["matching"]][[key]] %||% schema[["matching"]][[key]] %||% default
  if (!val %in% known) {
    stop(sprintf("lexsync: unknown %s policy '%s'. Known policies: %s.",
                 key, val, paste(known, collapse = ", ")), call. = FALSE)
  }
  val
}

# The rule that breaks exact ties between equally close candidates, read like the other
# matching policies. `hash`, the default, gives a tie to the smaller tie key (see
# .tie_keys), and `bytes` to the spelling that sorts first, as lexsync 0.1 did, which
# reproduces its selections. Must stay identical to _resolve_tie_break in
# python_workflow/src/lexsync/matching.py.
.resolve_tie_break <- function(design, schema) {
  .resolve_policy(design, schema, "tie_break", "hash", c("hash", "bytes"))
}

# The tie key of each word: the lower-case hex SHA-256 of the salt, a bar and the word,
# in UTF-8. A digest favours no part of the alphabet, and radix order compares the hex
# digits as Python compares the strings. The words are made UTF-8 before they are
# pasted, as in hash_unit(), because digest(serialize = FALSE) hashes the stored bytes
# and paste() would turn a latin1 word into escape text under the C locale (see
# .as_utf8). Must stay identical to _tie_keys in python_workflow/src/lexsync/matching.py.
.tie_keys <- function(words) {
  vapply(paste0(.TIE_SALT, "|", .as_utf8(words)),
         function(k) digest::digest(k, algo = "sha256", serialize = FALSE),
         character(1), USE.NAMES = FALSE)
}

# What orders an exact tie between candidates, one per candidate: the word itself under
# `bytes`, which radix order compares byte by byte, and its tie key under `hash`.
.tie_sort_keys <- function(words, tie_break) {
  if (identical(tie_break, "hash")) .tie_keys(words) else words
}

# Keep the `cap` rows nearest the other condition's centroid. A tie in distance goes to
# the earlier row, which in a lexicon sorted by bytes is the earlier spelling, or, when
# `keys` holds the rows' tie keys (tie_break: hash), to the smaller key. The kept rows
# stay in pool order and come back with their keys. Must stay identical to
# _cap_to_overlap in python_workflow/src/lexsync/matching.py.
.cap_to_overlap <- function(df, z, centroid, cap, keys = NULL) {
  if (nrow(df) <= cap) return(list(df = df, z = z, keys = keys))
  d <- .round_dp(sqrt(rowSums(sweep(z, 2, centroid, "-")^2)), 9)
  ord <- if (is.null(keys)) order(d, seq_len(nrow(df)), method = "radix")
         else order(d, keys, seq_len(nrow(df)), method = "radix")
  keep <- sort(ord[seq_len(cap)])
  list(df = df[keep, , drop = FALSE], z = z[keep, , drop = FALSE], keys = keys[keep])
}

# Put a capped subpool in the order of its tie keys under tie_break: hash. The pairwise
# matchers break a tie in cost by row position, so after this a row's position is the
# hash rank of its word. With no keys (tie_break: bytes) the pool order stands. Returns
# the subpool and its z-scores. Must stay identical to _in_tie_key_order in
# python_workflow/src/lexsync/matching.py.
.tie_key_order <- function(df, z, keys) {
  if (is.null(keys)) return(list(df = df, z = z))
  perm <- order(keys, seq_along(keys), method = "radix")
  list(df = df[perm, , drop = FALSE], z = z[perm, , drop = FALSE])
}

# The shortfall contract: a selection that returns fewer sets than the design asked
# for changes the design that was planned. Under the default policy that is an error;
# a design may opt into the shrink with matching: shortfall: allow. The datasheet then
# records the items each condition holds, and the Methods text states them beside the
# request.
# Must stay identical to _check_shortfall in python_workflow/src/lexsync/matching.py.
.check_shortfall <- function(realised, n, policy, continuous = FALSE) {
  if (realised >= n || identical(policy, "allow")) return(invisible(NULL))
  if (continuous) {
    stop(sprintf(paste0("lexsync: %d items were requested but only %d could be selected; ",
                        "widen the pool or lower n_per_condition, or set matching: ",
                        "shortfall: allow to accept a smaller set."),
                 n, realised), call. = FALSE)
  }
  stop(sprintf(paste0("lexsync: %d sets per condition were requested but only %d could be ",
                      "selected; widen pool_filters/define_by or lower n_per_condition, ",
                      "or set matching: shortfall: allow to accept a smaller set."),
               n, realised), call. = FALSE)
}

# A word selected for two conditions is a confound, not a match. The anchored and
# joint paths prevent it structurally; the optimal path can only be steered away by
# a finite penalty, so the invariant is asserted on every path's output. A word
# repeated within one condition breaks the no-reuse rule every method keeps, so it is
# reported as an internal error of the matcher.
# Must stay identical to _assert_distinct_words in python_workflow/src/lexsync/matching.py.
.assert_distinct_words <- function(out) {
  for (cond in unique(out$condition)) {
    words <- out$word[out$condition == cond]
    repeated <- words[duplicated(words)]
    if (length(repeated)) {
      stop(sprintf(paste0("lexsync: internal error: condition '%s' selected the word '%s' ",
                          "more than once; please report this."), cond, repeated[1]),
           call. = FALSE)
    }
  }
  dup <- out$word[duplicated(out$word)]
  if (length(dup)) {
    stop(sprintf(paste0("lexsync: overlapping conditions selected the word '%s' in more ",
                        "than one condition; make the conditions disjoint or lower ",
                        "n_per_condition."), dup[1]), call. = FALSE)
  }
  invisible(NULL)
}

# Record the relaxed windows and the excluded candidates on the result. The pipeline
# reads the record immediately after the call, before any reshaping can lose it. A
# selection with nothing to record carries no audit at all, as before. R keeps
# attributes through a row subset, and rbind keeps its first part's. pandas carries
# attrs through a row subset, and through pd.concat when every part holds the same.
# An audit already on the pool would therefore reach the result as if this selection
# had made it, so both engines clear it here first. `windows` (the continuous
# selector's) are recorded as `control_windows`, one list(dimension, low, high, pool_sd)
# per control, for the realised-control report. Must stay identical to _attach_audit in
# python_workflow/src/lexsync/matching.py.
.attach_audit <- function(out, relaxations, incomplete, windows = list()) {
  attr(out, "audit") <- NULL
  audit <- list()
  if (length(relaxations)) audit[["window_relaxations"]] <- relaxations
  if (length(incomplete)) audit[["incomplete_dropped"]] <- incomplete
  if (length(windows)) audit[["control_windows"]] <- windows
  if (length(audit)) attr(out, "audit") <- audit
  out
}

#' Match stimuli across conditions on several lexical dimensions
#'
#' Under the default method, the first condition is the anchor. Its items are chosen
#' by an even spread across the sorted candidate subpool. Every other condition is
#' then matched to the anchor item by item, on the `match_on` dimensions, using
#' standardised Euclidean distance under a tolerance window derived from the anchor.
#'
#' `method`, read from the design's `matching` block with the schema as fallback,
#' chooses the matcher. `"standardised_euclidean"` (the default) is the anchored
#' procedure above. `"mahalanobis"` is the same procedure with distances weighted by
#' the inverse of the pool's correlation matrix, which, with two or more matched
#' dimensions, needs at least k + 2 pool rows complete on the k dimensions.
#' `"joint"` and `"optimal"` need exactly two conditions. They drop the anchor and
#' pair the two conditions' candidates directly: `joint` takes the cheapest disjoint
#' pairs first, and `optimal` takes the `n` pairs of least summed distance (exactly so
#' for disjoint conditions) and needs the 'clue' package. Neither consults
#' `tolerance_k` or `on_insufficient_tolerance`, and each first keeps at most 1,200
#' candidates per condition, those nearest the other condition's centroid.
#' The Python package selects the same stimuli under `standardised_euclidean` and
#' `joint`. Under `mahalanobis` and `optimal`, the two agree closely but not byte for
#' byte, and `optimal` may return a different set of pairs with the same summed
#' distance.
#'
#' Two policies, each read from the design's `matching` block with the schema as
#' fallback, govern a selection that cannot be made in full. Under `shortfall`,
#' `"error"`, the default, refuses to return fewer sets than requested, and `"allow"`
#' accepts fewer. Under `on_insufficient_tolerance`, `"relax"`, the default, widens an
#' undersupplied tolerance window to the full condition subpool and records the
#' relaxation in an `"audit"` attribute, and `"error"` refuses instead.
#'
#' A candidate missing any `match_on` dimension cannot be scored, so every method
#' excludes it before selecting, and the number excluded per condition is recorded
#' in the `"audit"` attribute's `incomplete_dropped` entry. The shortfall policy
#' then applies to what remains, and a condition left with no complete candidate
#' is refused.
#'
#' `tie_break`, read in the same way, decides between candidates at exactly the same
#' rounded distance, which integer dimensions make common: `"hash"`, the default,
#' prefers the smaller SHA-256 of `lexsync-tie-v1|` followed by the word, which
#' favours no part of the alphabet, and `"bytes"` prefers the spelling that sorts first
#' and reproduces lexsync 0.1. The rule also orders the tied pairs of `joint` and
#' `optimal` and the tied rows at their candidate cap. The anchor's even spread keeps
#' its byte-order tie-break under both rules.
#'
#' @param pool A lexicon or pool with every `match_on` dimension present (see
#'   [add_neighbourhood()]) and holding numbers. A dimension that holds text is refused.
#' @param design A parsed design configuration (conditions, `match_on` and
#'   `n_per_condition` or `n_per_cell`). `match_on` must name at least one
#'   dimension. The number of items must be a whole number of at least 1 and is 20
#'   when neither key is given.
#' @param schema The parsed global schema, which holds the tolerances.
#' @param verbose Whether to report tolerance relaxations and an anchor set smaller
#'   than requested.
#' @return A data frame of selected stimuli with a `condition` label and a `set`
#'   index pairing matched items across conditions.
#' @export
match_stimuli <- function(pool, design, schema, verbose = FALSE) {
  conditions <- design[["conditions"]]
  if (is.null(conditions) || length(conditions) == 0) {
    # Without this, the anchor lookup below dies with a bare subscript error in R
    # and a KeyError in Python, two different messages for the same mistake.
    stop("lexsync: the design has no conditions; a matched design needs a conditions list.",
         call. = FALSE)
  }
  # Refused here as well as in validate_design(), for a direct call: without a
  # dimension every distance is zero and the tie-break alone would pick the words.
  match_on <- .require_match_on(design)
  n <- .resolve_n(design, .N_DEFAULT_MATCHED)
  # Tolerance window k per dimension (window = anchor mean +/- k * SD). A design
  # may override the schema defaults per dimension, e.g. to reproduce a published
  # study's exact windows (Gonzalez Alonso et al. used SD/9 for frequency).
  tol_k <- .resolve_tolerance_k(design, schema)
  shortfall <- .resolve_policy(design, schema, "shortfall", "error", c("error", "allow"))
  on_tol <- .resolve_policy(design, schema, "on_insufficient_tolerance", "relax",
                            c("relax", "error"))
  tie_break <- .resolve_tie_break(design, schema)

  for (d in match_on) {
    if (!d %in% names(pool)) {
      stop(sprintf("lexsync: dimension '%s' is absent from the pool.", d), call. = FALSE)
    }
    .require_number_cells(pool[[d]], d)
    k <- tol_k[[d]] %||% 2
    if (is.numeric(k) && k < 0) {
      # A negative k inverts the window (upper bound below the lower), which empties
      # the candidate set and silently relaxes to the full pool, which is never
      # intended.
      stop(sprintf("lexsync: tolerance_k for dimension '%s' is negative; tolerances must be zero or positive.",
                   d), call. = FALSE)
    }
  }
  cnames <- vapply(conditions, function(cd) cd[["name"]], character(1))
  dup_name <- cnames[duplicated(cnames)]
  if (length(dup_name)) {
    stop(sprintf("lexsync: condition name '%s' appears more than once; condition names must be unique.",
                 dup_name[1]), call. = FALSE)
  }
  for (cd in conditions) {
    for (d in names(cd[["define_by"]])) {
      # build_pool skips a column it does not recognise, so a misspelt define_by
      # key would silently hand the condition the whole pool as its subpool and
      # the manipulated contrast would vanish while matching proceeds.
      if (!d %in% names(pool)) {
        stop(sprintf("lexsync: dimension '%s' in condition '%s' is absent from the pool.",
                     d, cd[["name"]]), call. = FALSE)
      }
    }
  }

  # Standardisation statistics taken from the whole pool, so scaling is stable
  # and identical across conditions.
  center <- vapply(match_on, function(d) .exact_mean(pool[[d]][!is.na(pool[[d]])]), numeric(1))
  scale_ <- vapply(match_on, function(d) .exact_sd(pool[[d]][!is.na(pool[[d]])]), numeric(1))
  scale_[is.na(scale_) | scale_ == 0] <- 1
  zmat <- function(df) {
    m <- as.matrix(df[, match_on, drop = FALSE])
    sweep(sweep(m, 2, center, "-"), 2, scale_, "/")
  }

  subpools <- lapply(conditions, function(cd) build_pool(pool, cd[["define_by"]]))
  cond_names <- vapply(conditions, function(cd) cd[["name"]], character(1))

  method <- design[["matching"]][["method"]] %||% schema[["matching"]][["method"]] %||%
    "standardised_euclidean"
  # Fixed order, as documented in schema.yaml; not sort(), which is locale-collated
  # on character vectors and would drift from the Python engine's message.
  known_methods <- c("standardised_euclidean", "joint", "mahalanobis", "optimal")
  if (!method %in% known_methods) {
    stop(sprintf("lexsync: unknown matching method '%s'. Known methods: %s.",
                 method, paste(known_methods, collapse = ", ")), call. = FALSE)
  }
  if (method %in% c("joint", "optimal") && length(conditions) != 2L) {
    # Both are pairwise matchers; falling back to the anchor matcher here would make
    # the datasheet's recorded method differ from the one actually used.
    stop(sprintf("lexsync: matching method '%s' requires exactly two conditions, got %d.",
                 method, length(conditions)), call. = FALSE)
  }

  # A candidate missing a matched dimension has no distance to any counterpart, so
  # the match would not decide what happens to it. The anchored path would pair such
  # an anchor with the first candidate in tie-break order, joint matching would take
  # it once the complete pairs ran out, and optimal matching would hand the missing
  # cost to a solver that refuses it. Every method therefore starts from the rows
  # complete on match_on, and the count excluded per condition goes into the audit
  # for the run log and the datasheet.
  incomplete <- list()
  for (i in seq_along(subpools)) {
    sp <- subpools[[i]]
    complete <- stats::complete.cases(sp[, match_on, drop = FALSE])
    n_drop <- sum(!complete)
    if (!n_drop) next
    if (!any(complete)) {
      stop(sprintf(paste0("lexsync: condition '%s' has no candidates complete on the ",
                          "matched dimensions (%d lacked a value)."),
                   cond_names[i], n_drop), call. = FALSE)
    }
    if (verbose) {
      message(sprintf("lexsync: dropped %d candidate(s) of condition '%s' missing a matched dimension.",
                      n_drop, cond_names[i]))
    }
    incomplete[[length(incomplete) + 1L]] <- list(condition = cond_names[i], n = n_drop)
    subpools[[i]] <- sp[complete, , drop = FALSE]
  }

  if (identical(method, "joint") && length(conditions) == 2L) {
    out <- match_joint(subpools, cond_names, match_on, center, scale_, n,
                       tie_break = tie_break)
    .check_shortfall(length(unique(out$set)), n, shortfall)
    .assert_distinct_words(out)
    return(.attach_audit(out, list(), incomplete))
  }
  if (identical(method, "optimal") && length(conditions) == 2L) {
    out <- match_optimal(subpools, cond_names, match_on, center, scale_, n,
                         tie_break = tie_break)
    .check_shortfall(length(unique(out$set)), n, shortfall)
    .assert_distinct_words(out)
    return(.attach_audit(out, list(), incomplete))
  }
  # A covariance-aware metric for Mahalanobis matching (NULL -> plain Euclidean).
  metric <- if (identical(method, "mahalanobis")) .maha_metric(zmat(pool)) else NULL

  # --- Anchor condition: deterministic even spread -------------------------
  anchor_pool <- subpools[[1]]
  if (nrow(anchor_pool) == 0) {
    stop(sprintf("lexsync: anchor condition '%s' has no candidates.", cond_names[1]), call. = FALSE)
  }
  ord_dim <- names(conditions[[1]][["define_by"]])[1]
  if (is.null(ord_dim) || !ord_dim %in% names(anchor_pool)) ord_dim <- "frequency"
  anchor_pool <- anchor_pool[order(anchor_pool[[ord_dim]], anchor_pool$word, method = "radix"), , drop = FALSE]
  n_take <- min(n, nrow(anchor_pool))
  idx <- unique(round(seq(1, nrow(anchor_pool), length.out = n_take)))
  anchor <- anchor_pool[idx, , drop = FALSE]
  anchor$condition <- cond_names[1]
  n_take <- nrow(anchor)
  .check_shortfall(n_take, n, shortfall)
  if (verbose && n_take < n) {
    message(sprintf("lexsync: anchor condition '%s' yields only %d items; n_per_condition is %d.",
                    cond_names[1], n_take, n))
  }
  z_anchor <- zmat(anchor)

  # Tolerance windows from the anchor distribution (Stage 1 pre-filter).
  win <- lapply(match_on, function(d) {
    m <- .exact_mean(anchor[[d]][!is.na(anchor[[d]])])
    s <- .exact_sd(anchor[[d]][!is.na(anchor[[d]])])
    k <- tol_k[[d]] %||% 2
    c(m - k * s, m + k * s)
  })
  names(win) <- match_on

  selected <- list(anchor)
  used_words <- anchor$word
  relaxations <- list()

  for (ci in seq_along(conditions)[-1]) {
    cname <- cond_names[ci]
    cand <- subpools[[ci]]
    cand <- cand[!cand$word %in% used_words, , drop = FALSE]
    if (nrow(cand) == 0) {
      stop(sprintf("lexsync: condition '%s' has no candidates left to match.", cname), call. = FALSE)
    }
    # Stage 1: tolerance pre-filter.
    keep <- rep(TRUE, nrow(cand))
    # Drop a row missing a matched dimension, as the Python engine does: NA >= x is
    # NA, and cand[NA, ] injects an all-NA filler row that would inflate the count
    # the relaxation guard below tests. The window itself can also be NA (an anchor
    # of one item has sd = NA), which makes `keep` NA even where the candidate is
    # present, so resolve NA to FALSE. The !is.na() conjunct alone does not cover it.
    for (d in match_on) keep <- keep & !is.na(cand[[d]]) & cand[[d]] >= win[[d]][1] & cand[[d]] <= win[[d]][2]
    keep[is.na(keep)] <- FALSE            # NaN comparisons are FALSE in the Python engine
    cand_f <- cand[keep, , drop = FALSE]
    if (nrow(cand_f) < n_take) {
      if (identical(on_tol, "error")) {
        stop(sprintf(paste0("lexsync: condition '%s' has %d candidates within tolerance but %d ",
                            "are needed; raise tolerance_k or set matching: ",
                            "on_insufficient_tolerance: relax to widen the window."),
                     cname, nrow(cand_f), n_take), call. = FALSE)
      }
      if (verbose) {
        message(sprintf("lexsync: condition '%s' has %d candidates within tolerance (< %d needed); relaxing the window.",
                        cname, nrow(cand_f), n_take))
      }
      # The relaxation changes what "matched" means for this condition, so it is
      # recorded on the result for the run log and datasheet, where a console message
      # would leave no trace.
      relaxations[[length(relaxations) + 1L]] <-
        list(condition = cname, n_within_tolerance = nrow(cand_f), n_needed = n_take)
      cand_f <- cand
    }
    if (nrow(cand_f) < n_take) {
      # The assignment below gives every anchor item an unused candidate, which an
      # exhausted pool cannot supply.
      stop(sprintf(paste0("lexsync: condition '%s' has only %d candidate(s) but %d are needed; ",
                          "widen pool_filters/define_by or lower n_per_condition."),
                   cname, nrow(cand_f), n_take), call. = FALSE)
    }
    # The subpools hold only rows complete on match_on (see the exclusion above), so
    # this repeats the guard before it. It stays as the assignment's precondition: a
    # candidate whose distance is missing cannot be matched, so n_take complete unused
    # candidates must remain however the subpool was built.
    usable <- sum(stats::complete.cases(cand_f[, match_on, drop = FALSE]))
    if (usable < n_take) {
      stop(sprintf(paste0("lexsync: condition '%s' has only %d usable candidate(s) complete on the ",
                          "matched dimensions but %d are needed; widen pool_filters/define_by or ",
                          "lower n_per_condition."),
                   cname, usable, n_take), call. = FALSE)
    }
    # Stage 2: standardised nearest-neighbour assignment, greedy, no replacement.
    z_cand <- zmat(cand_f)
    # What breaks an exact tie, computed once per candidate (see .tie_sort_keys).
    tie_keys <- .tie_sort_keys(cand_f$word, tie_break)
    used <- rep(FALSE, nrow(cand_f))
    pick <- integer(n_take)
    for (a in seq_len(n_take)) {
      # Rounded to 9 dp through the shared rule so the stable tie-break below is
      # itself reproducible across R and Python. Native round() would pair R's
      # decimal algorithm with numpy's scale-rint-unscale, a pairing io_utils.R
      # documents as disagreeing at boundaries. On the mahalanobis path the
      # inputs already differ in their last bits, so the absorber must be the
      # same function in both engines.
      delta <- sweep(z_cand, 2, z_anchor[a, ], "-")
      if (is.null(metric)) {
        dvec <- .round_dp(sqrt(rowSums(delta^2)), 9)
      } else {
        dvec <- .round_dp(sqrt(pmax(rowSums((delta %*% metric) * delta), 0)), 9)
      }
      # Only unused candidates compete. An infinite distance for a used one would not be
      # enough, because order() ranks a missing distance after infinity, so an anchor
      # without a value could re-pick a used candidate. order()'s na.last default
      # still ranks a missing distance last, as the Python engine does.
      free <- which(!used)
      best <- free[order(dvec[free], tie_keys[free], cand_f$id[free],
                         method = "radix")[1]]  # stable, locale-independent tie-break
      pick[a] <- best
      used[best] <- TRUE
    }
    sel <- cand_f[pick, , drop = FALSE]
    sel$condition <- cname
    used_words <- c(used_words, sel$word)
    selected[[length(selected) + 1]] <- sel
  }

  common <- Reduce(intersect, lapply(selected, names))
  out <- do.call(rbind, lapply(selected, function(x) x[, common, drop = FALSE]))
  out$set <- rep(seq_len(n_take), times = length(conditions))
  rownames(out) <- NULL
  .assert_distinct_words(out)
  .attach_audit(out, relaxations, incomplete)
}

# Column means for the overlap-cap centroid, through the compensated reduction rather
# than colMeans. The cap decides which candidates survive into matching, and it fires
# for the shipped en_ndensity and es_ndensity designs, so a centroid that differs in the
# last bits between engines is a selection difference waiting to happen, not a rounding
# curiosity. Mirrors _exact_colmeans in matching.py.
.exact_colmeans <- function(z) {
  vapply(seq_len(ncol(z)), function(j) .exact_mean(z[, j]), numeric(1))
}

#' Joint nearest-pair matching for a two-condition design
#'
#' Selects the `n` best-matched pairs across the two conditions, keeping only
#' items that have a good counterpart. This equates the control dimensions more
#' tightly than per-anchor matching when the manipulation is confounded with them
#' (for example neighbourhood density with word length). The costs are rounded, so
#' the Python engine selects the same pairs. Pairs of equal cost are taken in
#' row order, which under `tie_break = "hash"` is the hash rank of each word, and the
#' same rule breaks ties at the cap.
#'
#' @keywords internal
match_joint <- function(subpools, cond_names, match_on, center, scale_, n, cap = .PAIRWISE_CAP,
                        tie_break = "bytes") {
  s0 <- subpools[[1]]
  s1 <- subpools[[2]]
  if (nrow(s0) == 0 || nrow(s1) == 0) {
    stop("lexsync: a condition has no candidates for joint matching.", call. = FALSE)
  }
  zof <- function(df) {
    m <- as.matrix(df[, match_on, drop = FALSE])
    sweep(sweep(m, 2, center, "-"), 2, scale_, "/")
  }
  # Each candidate's tie key is computed once, here, and travels with its row.
  hash <- identical(tie_break, "hash")
  k0 <- if (hash) .tie_keys(s0[["word"]])
  k1 <- if (hash) .tie_keys(s1[["word"]])
  z0 <- zof(s0); z1 <- zof(s1)
  o0 <- .cap_to_overlap(s0, z0, .exact_colmeans(z1), cap, k0); s0 <- o0$df; z0 <- o0$z
  o1 <- .cap_to_overlap(s1, z1, .exact_colmeans(z0), cap, k1); s1 <- o1$df; z1 <- o1$z
  o0 <- .tie_key_order(s0, z0, o0$keys); s0 <- o0$df; z0 <- o0$z
  o1 <- .tie_key_order(s1, z1, o1$keys); s1 <- o1$df; z1 <- o1$z
  m0 <- nrow(z0); m1 <- nrow(z1)
  cost <- matrix(0, m0, m1)
  for (d in seq_len(ncol(z0))) cost <- cost + outer(z0[, d], z1[, d], "-")^2
  # .round_dp drops dims (as.numeric traverses column-major), so rebuild the matrix.
  cost <- matrix(.round_dp(sqrt(cost), 9), m0, m1)
  rows <- as.vector(row(cost)); cols <- as.vector(col(cost)); vals <- as.vector(cost)
  ord <- order(vals, rows, cols, method = "radix")
  used0 <- logical(m0); used1 <- logical(m1)
  pick0 <- integer(0); pick1 <- integer(0)
  # Word-level tracking, as in the anchored matcher: overlapping condition windows
  # can put one word in both subpools, where its self-pair costs exactly 0 and a
  # mirrored re-pick (x with y, then y with x) would reuse both words. For
  # disjoint conditions no word appears twice, so these skips never fire and the
  # selection is unchanged.
  used_words <- character(0)
  for (t in ord) {
    i <- rows[t]; j <- cols[t]
    if (used0[i] || used1[j]) next
    if (s0$word[i] == s1$word[j]) next
    if (s0$word[i] %in% used_words || s1$word[j] %in% used_words) next
    used0[i] <- TRUE; used1[j] <- TRUE
    used_words <- c(used_words, s0$word[i], s1$word[j])
    pick0 <- c(pick0, i); pick1 <- c(pick1, j)
    if (length(pick0) >= n) break
  }
  a <- s0[pick0, , drop = FALSE]; a$condition <- cond_names[1]
  b <- s1[pick1, , drop = FALSE]; b$condition <- cond_names[2]
  common <- intersect(names(a), names(b))
  out <- rbind(a[, common, drop = FALSE], b[, common, drop = FALSE])
  out$set <- rep(seq_len(length(pick0)), times = 2)
  rownames(out) <- NULL
  out
}

# The metric matrix for Mahalanobis distance in standardised space: the inverse of
# the pool's correlation matrix, so the distance down-weights correlated dimensions
# instead of double-counting their shared variance (Rubin, 1980; Stuart, 2010). The
# correlations are estimated from the pool rows complete on every matched dimension,
# and a pool with fewer than k + 2 such rows for k dimensions is refused. A small
# ridge keeps it invertible under near collinearity. Uses a matrix inverse, so not
# byte-identical to the Python engine (see the file header).
.maha_metric <- function(z_pool, ridge = 1e-6) {
  if (ncol(z_pool) == 1L) return(matrix(1, 1, 1))
  # cor() under its default use = "everything" returns NA for every pair involving a
  # column with a missing value, and zeroing that NA would drop the dimension's
  # whole row and column, entering a partially covering norm in the distance as an
  # independent term. The rows complete on every dimension are the cases the matcher
  # can score at all, since match_stimuli excludes the others before it selects.
  # Below k + 1 rows the k-by-k sample correlation matrix is singular, and the guard
  # asks for one row more, so the metric never rests on the bare minimum.
  k <- ncol(z_pool)
  complete <- z_pool[stats::complete.cases(z_pool), , drop = FALSE]
  if (nrow(complete) < k + 2L) {
    stop(sprintf(paste0("lexsync: mahalanobis matching needs at least %d items complete ",
                        "on the matched dimensions to estimate their correlations, but the ",
                        "pool has %d."), k + 2L, nrow(complete)), call. = FALSE)
  }
  cmat <- stats::cor(complete)
  # A constant dimension has no correlation to estimate, which cor() reports as NA,
  # and zero is the right reading of it.
  # Must stay identical to _maha_metric in python_workflow/src/lexsync/matching.py.
  cmat[is.na(cmat)] <- 0
  diag(cmat) <- 1
  solve(cmat + ridge * diag(ncol(cmat)))
}

# Put a capped subpool in tie-break order: by tie key under tie_break: hash, and by the
# bytes of the word under bytes, which radix order compares byte by byte. Unlike
# .tie_key_order, this sorts under bytes as well, so the order does not depend on how
# the rows arrived. Must stay identical to _in_tie_sort_order in
# python_workflow/src/lexsync/matching.py.
.tie_sort_order <- function(df, z, keys) {
  if (is.null(keys)) keys <- .tie_sort_keys(.as_utf8(df[["word"]]), "bytes")
  perm <- order(keys, seq_along(keys), method = "radix")
  list(df = df[perm, , drop = FALSE], z = z[perm, , drop = FALSE])
}

# The real pairs of the cheapest set of `n` pairs in `cost`, as row and column indices,
# leaving out any pair of a word with itself. Selecting n disjoint pairs at least total
# cost is the k-cardinality assignment problem, solved here by the padding
# transformation of Volgenant (2004). With n_e = min(n, m0, m1), the square problem of
# size N = m0 + m1 - n_e has N - m0 dummy rows and N - m1 dummy columns, so a solution
# pairs at least n_e real rows with real columns. A real row may go to a dummy column at
# no cost, and a dummy row to a real column likewise. Every dummy row paired with a
# dummy column costs `big`, and adding one would force a further real pair, so the
# optimum takes exactly n_e real pairs. `big` exceeds the summed cost of any n_e real
# pairs, so a self-pair, which costs `big` too, is used only when no n_e pairs exist
# without one. clue's solve_LSAP and scipy's linear_sum_assignment both reject Inf, so
# the penalty is finite. The matrix is square, so no transpose is needed.
# Must stay identical to _k_cardinality_pairs in python_workflow/src/lexsync/matching.py.
.k_cardinality_pairs <- function(cost, same, n) {
  m0 <- nrow(cost); m1 <- ncol(cost)
  n_e <- min(n, m0, m1)
  big <- n_e * max(cost) + 1
  size <- m0 + m1 - n_e
  padded <- matrix(0, size, size)
  padded[seq_len(m0), seq_len(m1)] <- ifelse(same, big, cost)
  if (size > m0 && size > m1) padded[(m0 + 1L):size, (m1 + 1L):size] <- big
  asg <- as.integer(clue::solve_LSAP(padded))
  ri <- seq_len(m0)[asg[seq_len(m0)] <= m1]
  ci <- asg[ri]
  keep <- !same[cbind(ri, ci)]
  list(ri = ri[keep], ci = ci[keep])
}

#' Optimal pairing for a two-condition design: the `n` pairs of least summed distance
#'
#' Selecting n disjoint pairs from two pools at least total cost is the
#' k-cardinality assignment problem. It is solved exactly by padding the cost matrix
#' to a square assignment problem whose optimum uses exactly n real pairs
#' (Volgenant, 2004). Greedy `joint` matching takes the cheapest disjoint pair at
#' each step, so it can spend a hard item's only good counterpart on an item that
#' had alternatives. Pair matching of every item in one condition is a different
#' problem, for which optimal matching was no better than greedy at balancing the
#' controls (Gu & Rosenbaum, 1993). Needs the 'clue' package.
#'
#' Both capped subpools are first put in tie-break order (see `.tie_sort_order`), so
#' the solver's preferences among equal costs follow that order and not the spelling
#' or the arrival order of the rows. Which of several equally cheap sets of pairs the
#' solver returns differs between `clue::solve_LSAP()` and SciPy's
#' `linear_sum_assignment()`, so the two engines agree on the summed distance but not
#' necessarily on the items. The pairs are numbered by cost, then by the tie-break
#' rank of each word.
#'
#' When the conditions overlap, a word can be in both subpools, and the solve may
#' pair it with itself or use one pair in both directions (x with y and y with x).
#' Those pairs are dropped, and the places left are filled by solving again over the
#' words not yet used, until `n` pairs are found or no further pair exists. The
#' selection is then no longer guaranteed to have the least summed distance. For
#' disjoint conditions, one solve suffices.
#'
#' @references Gu, X. S., & Rosenbaum, P. R. (1993). Comparison of multivariate
#'   matching methods: Structures, distances, and algorithms. *Journal of
#'   Computational and Graphical Statistics, 2*(4), 405-420.
#'   \doi{10.1080/10618600.1993.10474623}
#'
#'   Volgenant, A. (2004). Solving the *k*-cardinality assignment problem by
#'   transformation. *European Journal of Operational Research, 157*(2), 322-331.
#'   \doi{10.1016/S0377-2217(03)00205-4}
#'
#' @keywords internal
match_optimal <- function(subpools, cond_names, match_on, center, scale_, n, cap = .PAIRWISE_CAP,
                          tie_break = "bytes") {
  if (!requireNamespace("clue", quietly = TRUE)) {
    stop("lexsync: matching method 'optimal' needs the 'clue' package (install.packages('clue')).",
         call. = FALSE)
  }
  s0 <- subpools[[1]]; s1 <- subpools[[2]]
  if (nrow(s0) == 0 || nrow(s1) == 0) {
    stop("lexsync: a condition has no candidates for optimal matching.", call. = FALSE)
  }
  zof <- function(df) {
    m <- as.matrix(df[, match_on, drop = FALSE])
    sweep(sweep(m, 2, center, "-"), 2, scale_, "/")
  }
  hash <- identical(tie_break, "hash")
  k0 <- if (hash) .tie_keys(s0[["word"]])
  k1 <- if (hash) .tie_keys(s1[["word"]])
  z0 <- zof(s0); z1 <- zof(s1)
  o0 <- .cap_to_overlap(s0, z0, .exact_colmeans(z1), cap, k0); s0 <- o0$df; z0 <- o0$z
  o1 <- .cap_to_overlap(s1, z1, .exact_colmeans(z0), cap, k1); s1 <- o1$df; z1 <- o1$z
  o0 <- .tie_sort_order(s0, z0, o0$keys); s0 <- o0$df; z0 <- o0$z
  o1 <- .tie_sort_order(s1, z1, o1$keys); s1 <- o1$df; z1 <- o1$z
  m0 <- nrow(z0); m1 <- nrow(z1)
  cost <- matrix(0, m0, m1)
  for (d in seq_len(ncol(z0))) cost <- cost + outer(z0[, d], z1[, d], "-")^2
  cost <- matrix(.round_dp(sqrt(cost), 9), m0, m1)
  n_e <- min(n, m0, m1)
  w0 <- s0$word; w1 <- s1$word
  same <- outer(w0, w1, "==")
  # Each round solves over the words not yet used and keeps its pairs in order of cost,
  # skipping any that reuse a word. For disjoint conditions, no word appears twice, so
  # the first round keeps all n_e pairs. A round that keeps nothing ends the search, and
  # the caller's shortfall policy decides. Must stay identical to _match_optimal in
  # python_workflow/src/lexsync/matching.py.
  used_words <- character(0)
  pi <- integer(0); pj <- integer(0)
  while (length(pi) < n_e) {
    rows <- which(!(w0 %in% used_words)); cols <- which(!(w1 %in% used_words))
    if (length(rows) == 0L || length(cols) == 0L) break
    sol <- .k_cardinality_pairs(cost[rows, cols, drop = FALSE],
                                same[rows, cols, drop = FALSE], n_e - length(pi))
    ri <- rows[sol$ri]; ci <- cols[sol$ci]
    pair_cost <- cost[cbind(ri, ci)]
    kept <- 0L
    for (t in order(pair_cost, ri, ci, method = "radix")) {
      wi <- w0[ri[t]]; wj <- w1[ci[t]]
      if (wi %in% used_words || wj %in% used_words) next
      used_words <- c(used_words, wi, wj)
      pi <- c(pi, ri[t]); pj <- c(pj, ci[t])
      kept <- kept + 1L
      if (length(pi) >= n_e) break
    }
    if (kept == 0L) break
  }
  # A later round can find pairs cheaper than an earlier round's, so the sets are
  # numbered over all rounds together.
  final <- order(cost[cbind(pi, pj)], pi, pj, method = "radix")
  pi <- pi[final]; pj <- pj[final]
  a <- s0[pi, , drop = FALSE]; a$condition <- cond_names[1]
  b <- s1[pj, , drop = FALSE]; b$condition <- cond_names[2]
  common <- intersect(names(a), names(b))
  out <- rbind(a[, common, drop = FALSE], b[, common, drop = FALSE])
  out$set <- rep(seq_len(length(pi)), times = 2)
  rownames(out) <- NULL
  out
}

#' Select a set spread over a continuous predictor, with windows on the controls
#'
#' Instead of dichotomising the predictor into conditions and matching, items are
#' spread evenly over the predictor's ranks in the pool, so the selection follows
#' the pool's distribution of the predictor and does not cover its range evenly.
#' The control dimensions are held within a tolerance band, which trims their
#' tails without holding them constant, so read each control's correlation with
#' the predictor in [match_report_continuous()] before relying on it. Tightening
#' `tolerance_k` does not reliably lower those correlations. The set is meant for
#' analysis by regression or mixed models, not by contrasts between conditions
#' (Kuperman, 2015; Liben-Nowell et al., 2019). The selection is made by two
#' deterministic even-spread passes.
#'
#' The design is checked before anything is selected, so a design that cannot be
#' honoured is refused outright. `continuous.controls` must be non-empty and must not
#' name the predictor, `match_on` must name exactly the same dimensions as
#' `continuous.controls`, every dimension named and the `key` column must be present
#' in the pool, no dimension may hold text, no `tolerance_k` may be negative, and the
#' pool must not be empty.
#'
#' A row missing the predictor or a control is excluded before the first pass, and
#' the number excluded is recorded in the `"audit"` attribute's `incomplete_dropped`
#' entry under the condition `continuous`. A pool with no complete row is refused.
#'
#' The `"audit"` attribute's `control_windows` entry records, for each control, the
#' window the first pass set (`low`, `high`) and the SD of the complete pool
#' (`pool_sd`), which [match_report_continuous()] sets the realised SD against. A
#' relaxed window is recorded as computed, and the relaxation in
#' `window_relaxations`.
#'
#' @references Kuperman, V. (2015). Virtual experiments in megastudies: A case study of
#'   language and emotion. *Quarterly Journal of Experimental Psychology, 68*(8),
#'   1693-1710. \doi{10.1080/17470218.2014.989865}
#'
#'   Liben-Nowell, D., Strand, J., Sharp, A., Wexler, T., & Woods, K. (2019). The
#'   danger of testing by selecting controlled subsets, with applications to
#'   spoken-word recognition. *Journal of Cognition, 2*(1), Article 2.
#'   \doi{10.5334/joc.51}
#'
#' @param pool A candidate pool with the predictor and control dimensions present.
#' @param design A parsed design configuration carrying a `continuous` block
#'   (`predictor` and `controls`). The number of items is `n_per_condition`, else
#'   `n_per_cell`, and either must be a whole number of at least 1. It is 60 when
#'   neither key is given. `tolerance_k`, `shortfall` and `on_insufficient_tolerance`
#'   are read from its `matching` block with the schema as fallback, as for
#'   [match_stimuli()], and a relaxed window widens to the whole complete pool.
#' @param schema The parsed global schema, which gives the tolerance windows.
#' @param verbose Whether to report a window relaxation.
#' @param key Column used as the selection unit and the byte-order tie-break, by
#'   default `"word"`. Pair designs pass `"set"`. Once a pair table is collapsed to
#'   one row per item set, there is no `word` column, and `set` is an integer that is
#'   unique per row and already derived deterministically.
#' @param label Value written into the result's `condition` column, or `NULL` to leave
#'   the existing conditions alone. Pair designs pass `NULL`, because their rows
#'   already carry the design's own conditions, and overwriting them would remove the
#'   contrast the design tests.
#' @param renumber_sets Whether to renumber the selected rows `1..n`. Pair designs
#'   pass `FALSE`, because their `set` ids must be kept for the result to be expanded
#'   back to the full pair table.
#' @return A data frame of the selected stimuli. Unless `label` is `NULL`, the
#'   `condition` column is set to it (`"continuous"` by default), and unless
#'   `renumber_sets` is `FALSE`, the `set` column is renumbered `1..n`.
#' @export
select_continuous_stimuli <- function(pool, design, schema, verbose = FALSE,
                                      key = "word", label = "continuous",
                                      renumber_sets = TRUE) {
  cfg <- design[["continuous"]]
  predictor <- cfg[["predictor"]]
  controls <- unlist(cfg[["controls"]], use.names = FALSE)
  match_on <- unlist(design[["match_on"]], use.names = FALSE)
  if (length(controls) == 0) {
    stop("lexsync: a continuous design needs at least one control dimension (continuous.controls must be non-empty).",
         call. = FALSE)
  }
  if (predictor %in% controls) {
    stop(sprintf("lexsync: the continuous predictor '%s' must not also appear in continuous.controls.",
                 predictor), call. = FALSE)
  }
  if (!identical(sort(match_on), sort(controls))) {
    stop("lexsync: for a continuous design, match_on must equal continuous.controls.",
         call. = FALSE)
  }
  for (d in c(predictor, controls)) {
    if (!d %in% names(pool)) {
      stop(sprintf("lexsync: dimension '%s' is absent from the pool.", d), call. = FALSE)
    }
    .require_number_cells(pool[[d]], d)
  }
  n <- .resolve_n(design, .N_DEFAULT_CONTINUOUS)
  tol_k <- .resolve_tolerance_k(design, schema)
  shortfall <- .resolve_policy(design, schema, "shortfall", "error", c("error", "allow"))
  on_tol <- .resolve_policy(design, schema, "on_insufficient_tolerance", "relax",
                            c("relax", "error"))
  for (d in controls) {
    k <- tol_k[[d]] %||% 2
    if (is.numeric(k) && k < 0) {
      stop(sprintf("lexsync: tolerance_k for dimension '%s' is negative; tolerances must be zero or positive.",
                   d), call. = FALSE)
    }
  }
  if (!(key %in% names(pool))) {
    stop(sprintf("lexsync: the continuous tie-break column '%s' is absent from the pool.", key),
         call. = FALSE)
  }
  # A row missing the predictor sorts last and the even spread always takes the last
  # row, so such rows would be selected and then analysed without their predictor. A row
  # missing a control would fail every window but come back when the window relaxes to
  # the whole pool. Both are excluded before the first pass.
  complete <- stats::complete.cases(pool[, c(predictor, controls), drop = FALSE])
  n_drop <- sum(!complete)
  incomplete <- list()
  if (n_drop) {
    if (!any(complete)) {
      stop(sprintf(paste0("lexsync: no item in the pool is complete on the predictor and ",
                          "the controls (%d lacked a value)."), n_drop), call. = FALSE)
    }
    if (verbose) {
      message(sprintf("lexsync: dropped %d candidate(s) missing the predictor or a control.",
                      n_drop))
    }
    incomplete[[1L]] <- list(condition = "continuous", n = n_drop)
    pool <- pool[complete, , drop = FALSE]
  }
  even_spread <- function(df) {
    if (nrow(df) == 0) return(df)
    # `key` is the deterministic tie-break when two rows share a predictor value.
    # It is `word` for a corpus pool and `set` for a collapsed pair table, where no
    # `word` column exists. Note `df[[key]]` rather than `df$word`: `$`
    # partial-matches on a data frame, so a joined `word.frequency` with no bare
    # `word` would silently sort by it in R while Python raised KeyError.
    df <- df[order(df[[predictor]], df[[key]], method = "radix"), , drop = FALSE]
    n_take <- min(n, nrow(df))
    idx <- unique(round(seq(1, nrow(df), length.out = n_take)))
    df[idx, , drop = FALSE]
  }
  # Pass 1: an even spread over the whole pool defines the control windows.
  spread <- even_spread(pool)
  if (nrow(spread) == 0) stop("lexsync: the pool is empty for the continuous design.", call. = FALSE)
  win <- lapply(controls, function(d) {
    m <- .exact_mean(spread[[d]][!is.na(spread[[d]])])
    s <- .exact_sd(spread[[d]][!is.na(spread[[d]])])
    k <- tol_k[[d]] %||% 2
    c(m - k * s, m + k * s)
  })
  names(win) <- controls
  # The windows and the pool's spread, which the realised-control report sets the
  # selection's spread against.
  windows <- lapply(controls, function(d) {
    list(dimension = d, low = win[[d]][1], high = win[[d]][2],
         pool_sd = .exact_sd(pool[[d]][!is.na(pool[[d]])]))
  })
  keep <- rep(TRUE, nrow(pool))
  # As in match_stimuli: an NA on a control must drop the row rather than index an
  # all-NA filler row into `filtered` and inflate the count tested just below. A
  # one-item spread also gives sd = NA, making `keep` NA through the window bounds.
  for (d in controls) keep <- keep & !is.na(pool[[d]]) & pool[[d]] >= win[[d]][1] & pool[[d]] <= win[[d]][2]
  keep[is.na(keep)] <- FALSE            # NaN comparisons are FALSE in the Python engine
  filtered <- pool[keep, , drop = FALSE]
  relaxations <- list()
  if (nrow(filtered) < n) {
    if (identical(on_tol, "error")) {
      stop(sprintf(paste0("lexsync: %d items lie within the control windows but %d are ",
                          "needed; raise tolerance_k or set matching: ",
                          "on_insufficient_tolerance: relax to widen the window."),
                   nrow(filtered), n), call. = FALSE)
    }
    if (verbose) {
      message(sprintf("lexsync: %d items within the control windows (< %d needed); relaxing to the full pool.",
                      nrow(filtered), n))
    }
    relaxations[[1L]] <- list(condition = "continuous",
                              n_within_tolerance = nrow(filtered), n_needed = n)
    filtered <- pool
  }
  # Pass 2: an even spread over the filtered pool is the selection.
  sel <- even_spread(filtered)
  .check_shortfall(nrow(sel), n, shortfall, continuous = TRUE)
  # A pair table already carries its own `condition` and `set`, which the Latin
  # square and the trial-order digest depend on, so the pair path passes
  # label = NULL and renumber_sets = FALSE to leave both alone.
  if (!is.null(label)) sel$condition <- label
  if (isTRUE(renumber_sets)) sel$set <- seq_len(nrow(sel))
  rownames(sel) <- NULL
  .attach_audit(sel, relaxations, incomplete, windows)
}

#' Produce several disjoint matched item sets (items as a random factor)
#'
#' Each replicate is an independent, fully matched set drawn from the pool with the
#' items of earlier replicates removed, so no item is reused. This lets a study
#' treat its items as a random factor (such as running different item samples across
#' participant groups or showing that an effect holds across samples) instead of
#' treating them as a fixed set (Clark, 1973; Yarkoni, 2022). The selection is
#' deterministic.
#'
#' @references Clark, H. H. (1973). The language-as-fixed-effect fallacy: A critique of
#'   language statistics in psychological research. *Journal of Verbal Learning and
#'   Verbal Behavior, 12*(4), 335-359. \doi{10.1016/S0022-5371(73)80014-3}
#'
#'   Yarkoni, T. (2022). The generalizability crisis. *Behavioral and Brain Sciences,
#'   45*, Article e1. \doi{10.1017/S0140525X20001685}
#'
#' @param pool A candidate pool with the `match_on` dimensions present.
#' @param design A parsed design configuration.
#' @param schema The parsed global schema.
#' @param n_sets Number of disjoint matched sets to draw, a whole number of at least 1.
#' @param verbose Passed to [match_stimuli()].
#' @return A data frame of matched stimuli with an added `replicate` column. The
#'   first replicate draws on the whole pool, so its count of the candidates
#'   excluded for a missing matched value is the one recorded in the `"audit"`
#'   attribute's `incomplete_dropped` entry, as [match_stimuli()] records it. A
#'   relaxed tolerance window inside a replicate is not recorded: it reaches the
#'   console under `verbose` but not the run log or the datasheet.
#' @export
resample_stimuli <- function(pool, design, schema, n_sets, verbose = FALSE) {
  n_sets <- .check_n_sets(n_sets)
  used <- character(0)
  parts <- list()
  incomplete <- list()
  for (k in seq_len(n_sets)) {
    pk <- pool[!(pool$word %in% used), , drop = FALSE]
    sk <- match_stimuli(pk, design, schema, verbose = verbose)
    if (k == 1L) incomplete <- attr(sk, "audit")[["incomplete_dropped"]] %||% list()
    sk$replicate <- k
    used <- c(used, sk$word)
    parts[[k]] <- sk
  }
  out <- do.call(rbind, parts)
  rownames(out) <- NULL
  # rbind keeps the first replicate's audit whatever the others hold, and pd.concat
  # keeps one only when every replicate holds the same. The record is therefore set
  # explicitly, and both engines return the same one.
  .attach_audit(out, list(), incomplete)
}
