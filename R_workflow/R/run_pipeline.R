# run_pipeline.R -- the orchestrator. For each design it loads a lexicon, builds
# the candidate pool, computes any missing dimensions, matches stimuli across
# conditions, counterbalances, writes the stimuli file, the descriptives and
# comparisons reports, the materials datasheet and the run log, and exports the
# PsychoPy, OpenSesame and jsPsych experiments. run_all() loops over every design
# configuration, automating the work across languages and designs.

# The dimensions lexsync derives from the forms when a lexicon lacks them, in the
# order add_neighbourhood() and add_bigram_frequency() add them.
.DERIVED_DIMS <- c("n_density", "old20", "bigram_freq")

# The dimensions a corpus or pool design's realised-control report covers whenever the
# stimuli carry them, ahead of the ones the design names. A report of match_on alone
# would leave uncontrolled confounds unreported: en_ndensity's dense words have fewer
# estimated syllables than its sparse ones (d = -0.53).
.REPORT_DIMS <- c("length", "frequency", "n_density", "old20", "n_syllables", "bigram_freq")

# A generated lexical decision's report: length, which every pseudoword shares with its
# base word, and three dimensions the generator does not hold. Its pseudowords are more
# bigram-typical than their words (d about -1.0 in en_lexdec).
.LEXDEC_REPORT_DIMS <- c("length", "bigram_freq", "n_density", "old20")

# The dimensions a corpus or pool design's report covers, in first-mention order:
# .REPORT_DIMS, then match_on, every condition's define_by keys and every joined norm
# column. The report leaves out those the stimuli lack and those with no numeric value
# (see match_report()). Mirrors _report_dims in run_pipeline.py.
.report_dims <- function(design, norms) {
  names_ <- c(.REPORT_DIMS, as.character(unlist(design[["match_on"]], use.names = FALSE)))
  for (cond in design[["conditions"]] %||% list()) {
    if (is.list(cond) && is.list(cond[["define_by"]])) {
      names_ <- c(names_, names(cond[["define_by"]]))
    }
  }
  for (rec in norms %||% list()) {
    names_ <- c(names_, vapply(rec[["columns"]], function(cl) as.character(cl[["column"]]),
                               character(1)))
  }
  unique(names_)
}

# The derived dimensions the run must compute, in .DERIVED_DIMS order: those the
# design refers to and the lexicon lacks. With a supplied reference (`override`) also
# n_density and old20, which every report shows, and bigram_freq when the lexicon
# carries it, since the lexicon's columns were computed against a different
# reference. Mirrors _dims_to_derive in run_pipeline.py.
.dims_to_derive <- function(design, columns, override) {
  referenced <- .referenced_dimensions(design)
  keep <- vapply(.DERIVED_DIMS, function(d) {
    (d %in% referenced && !(d %in% columns)) ||
      (override && (d != "bigram_freq" || d %in% columns || d %in% referenced))
  }, logical(1))
  .DERIVED_DIMS[keep]
}

# Compute the named derived dimensions on `frame` against `reference`. N and OLD20
# come from one pass and are computed together. A recomputation against a supplied
# reference overwrites the lexicon's columns in place and is logged as one step
# naming them.
.derive_dims <- function(frame, dims, reference, log, n_supplied = NULL) {
  if (!length(dims)) return(list(frame = frame, log = log))
  if (!is.null(n_supplied)) {
    log <- log_step(log, sprintf("recomputed %s against a supplied reference of %d words",
                                 paste(dims, collapse = ", "), n_supplied))
  }
  if (any(c("n_density", "old20") %in% dims)) {
    if (is.null(n_supplied)) {
      log <- log_step(log, "computing orthographic neighbourhood (N, OLD20)")
    }
    frame <- add_neighbourhood(frame, reference = reference)
  }
  if ("bigram_freq" %in% dims) {
    if (is.null(n_supplied)) {
      log <- log_step(log, "computing bigram frequency (phonotactic-probability proxy)")
    }
    frame <- add_bigram_frequency(frame, reference = reference)
  }
  list(frame = frame, log = log)
}

# Refuse a design that refers to n_syllables while a pool word lacks it.
# count_syllables() gives NA for a word outside Latin script. The selectors would
# drop such words as incomplete candidates and a filter would drop them without a
# word, neither saying that the dimension does not apply to the script, so the run
# stops here and says so. Mirrors _require_syllables in run_pipeline.py.
.require_syllables <- function(pool, design) {
  if (!("n_syllables" %in% .referenced_dimensions(design)) ||
      !("n_syllables" %in% names(pool))) return(invisible(NULL))
  n <- sum(is.na(pool$n_syllables))
  if (n) {
    stop(sprintf(paste("lexsync: n_syllables is not available for %d word(s) in the pool:",
                       "it counts Latin vowel letters, so it is undefined for other",
                       "scripts. Remove it from the design or filter those words out."),
                 n), call. = FALSE)
  }
  invisible(NULL)
}

#' Run the lexsync pipeline for one design
#'
#' A design may refer to a derived dimension (`n_density`, `old20` or `bigram_freq`)
#' in `match_on`, `pool_filters`, `counterbalance.balance_on`, a condition's
#' `define_by` or a continuous predictor or control. When the lexicon lacks it, the pipeline
#' computes it on the pool against the neighbourhood reference, after the filters the
#' lexicon can answer and before those on the derived dimension.
#'
#' A design that refers to `n_syllables` in any of those places is refused when a
#' word that passes the other filters the lexicon can answer has no syllable
#' estimate, which is the case for every word outside the Latin script (see
#' [count_syllables()]).
#'
#' A corpus, pool or generate design may list words to leave out under
#' `exclude_words`, or name a file of them with `exclude_words: {path: ...}`. They are
#' removed from the candidates after any `norms:` join and before the pool filters, and
#' the datasheet records the list with its checksum. The neighbourhood reference, and
#' the words a generated pseudoword must not equal, keep them.
#'
#' The run log notes a design in a language other than English that gives no
#' `instructions`, since lexsync's own are in English, and a design whose response keys
#' lexsync's instructions only name, such as a factorial or priming design. It also
#' notes every practice or filler answer that the response mapping contradicts. A
#' `response_mapping` that would leave a trial without an answer is refused before
#' anything is written.
#'
#' @param design_path Path to a design configuration (YAML).
#' @param schema_path Path to the global schema (YAML), or `NULL` (the default)
#'   to resolve it: `config/schema.yaml` in the working directory, then
#'   `schema.yaml` beside the design, then the copy bundled with the package,
#'   `system.file("extdata", "schema.yaml", package = "lexsync")`. A message names
#'   the file chosen. A named schema that does not exist is an error. The path used
#'   is recorded in the run log and in the datasheet's
#'   `reproducibility$schema_path`.
#' @param outdir Output directory, in which the subdirectories `stimuli`, `reports`
#'   and `experiments` are created. It must be supplied, as lexsync does not choose
#'   a default output location.
#' @param reference_words Optional character vector of words to compute the derived
#'   dimensions against. By default, they are computed against the lexicon, or
#'   against its rows marked 1 in a `reference_member` column. For a corpus or pool
#'   design, a supplied list recomputes `n_density` and `old20`, and `bigram_freq`
#'   when the lexicon carries it or the design refers to it, overriding the
#'   lexicon's columns. The datasheet then records the list's size and checksum and
#'   the columns it was applied to. A generate or table design does not use it, and
#'   the run log says so. A list that is empty or holds a missing value is refused.
#'   Its words are trimmed, lower-cased and normalised to Unicode NFC before use, as a
#'   lexicon's words are.
#' @param verbose Whether to print progress.
#' @return Invisibly, a named list. `stimuli` is the path of
#'   `stimuli/<stem>_stimuli_R.csv` under `outdir`. `descriptives` and `comparisons`
#'   are the paths of `reports/<stem>_descriptives_R.csv` and
#'   `reports/<stem>_comparisons_R.csv`, both `NULL` for an item table without a
#'   continuous selection, which has no match report. `experiments` is the list
#'   [export_experiments()] returns, and `log` is the path of
#'   `reports/<stem>_run_log_R.md`. The run also writes the JSON Lines log
#'   `reports/<stem>_run_log_R.jsonl` and the datasheet `reports/<stem>_datasheet_R.json`
#'   and `reports/<stem>_datasheet_R.md`, which the list does not name. `<stem>` is
#'   [design_stem()] of the design.
#' @export
run_pipeline <- function(design_path, schema_path = NULL,
                         outdir = NULL, reference_words = NULL, verbose = TRUE) {
  if (is.null(outdir) || !is.character(outdir) || length(outdir) != 1L ||
      is.na(outdir) || !nzchar(outdir)) {
    stop("lexsync: outdir must be supplied; no output directory is chosen by default.",
         call. = FALSE)
  }
  # An exported function must not leave the session changed, so the narration gate
  # is restored on every exit path, error included. Mirrors the Python twin, where
  # the gate is module state restored by a decorator.
  old_opts <- options(lexsync.verbose = verbose)
  on.exit(options(old_opts), add = TRUE)
  # The design first, so a mistyped design path is reported on its own and not after
  # a message announcing which schema the run would have used.
  design <- read_config(design_path)
  schema_path <- .resolve_schema(schema_path, design_path = design_path)$path
  schema <- read_config(schema_path)
  # Everything a design can be refused for without reading its lexicon is checked
  # here, before the output directory is touched: the keys, the name and language,
  # n_per_condition, the metadata written into the experiments, the events, the
  # condition names and match_on. Unknown keys come back as notes for the run log.
  key_notes <- validate_design(design, schema)
  items_cfg <- design[["items"]] %||% list()
  source <- items_cfg[["source"]] %||% "corpus"
  paradigm <- design[["paradigm"]] %||% "factorial"
  is_continuous <- .is_continuous(design)
  if (is_continuous && identical(source, "table") &&
      !length(unlist(items_cfg[["members"]] %||% list(), use.names = FALSE))) {
    # Without members the table branch loads the rows and never selects, while the
    # log and datasheet would still record continuous mode, which is a provenance lie.
    stop("lexsync: a 'continuous' block with items.source 'table' requires items.members.",
         call. = FALSE)
  }
  if (identical(source, "table") && !is_continuous && !is.null(design[["pool_filters"]])) {
    # Only the continuous pairs selector consumes pool_filters on the table path; a
    # curated item table is the researcher's selection, so a stray filter here is
    # always a mistake rather than a request to drop rows.
    stop(paste0("lexsync: pool_filters have no effect for items.source 'table' without ",
                "a 'continuous' block; remove them or use a continuous design."),
         call. = FALSE)
  }
  # counterbalance.recipe and counterbalance.incomplete take closed sets of values, so
  # a misspelt one is refused here, before any lexicon is read or file written.
  recipe <- .cb_recipe(design)
  incomplete_policy <- .cb_incomplete_policy(design, schema)
  # An empty list would set every word's N to 0 and its OLD20 to NA, and the selection
  # would go ahead on those values. Mirrors the Python twin.
  if (!is.null(reference_words) && (!length(reference_words) || anyNA(reference_words))) {
    stop("lexsync: reference_words must hold at least one word and no missing value.",
         call. = FALSE)
  }
  # The words the design takes out of its candidates, read now, so that a list that
  # cannot be read is refused before any lexicon is loaded or file written.
  exclude <- .exclude_words(design)
  excluded <- if (is.null(exclude)) NULL else .read_exclude_words(exclude)

  # The seed the counterbalancing falls back on, so the record states the one used.
  seed <- schema[["seed"]] %||% 1L
  log <- new_run_log(design[["name"]], meta = list(
    design = design[["name"]], language = design[["language"]],
    paradigm = paradigm, source = source, seed = seed,
    mode = if (is_continuous) "continuous" else "conditions",
    schema_path = .posix_path(schema_path)
  ))
  for (note in key_notes) log <- log_step(log, note)
  # What the experiments' instructions leave unsaid: lexsync's own are in English, and
  # for a task lexsync cannot describe they name the keys without saying what each means.
  for (note in .instruction_notes(design)) log <- log_step(log, note)
  # Only a corpus or a supplied pool has derived dimensions to compute. Elsewhere the
  # argument changes nothing, so it is said here and kept out of the datasheet.
  override <- !is.null(reference_words) && source %in% c("corpus", "pool")
  if (!is.null(reference_words) && !override) {
    log <- log_step(log, sprintf("reference_words is not used by items.source '%s' and was ignored",
                                 source))
  }

  report <- NULL
  pair_eligible <- NULL
  generation_exclude <- NULL
  exclusions <- NULL
  zipf_derivation <- NULL
  norms <- list()
  selection_audit <- NULL
  # What NFC normalisation did to the inputs this run read (see .nfc_count), summed
  # for the run log and the datasheet.
  nfc_total <- c(changed = 0L, collapsed = 0L)
  tally <- function(record) {
    if (!is.null(record))
      nfc_total <<- nfc_total + c(record$changed %||% 0L, record$collapsed %||% 0L)
  }

  # Read the matcher's audit attribute straight off the returned frame (rbind and
  # pd.concat drop attributes) and put any excluded candidates and window relaxations
  # on the run log, in the order the matcher met them. The datasheet records both too.
  # Returns the frame unchanged.
  take_audit <- function(stim) {
    selection_audit <<- attr(stim, "audit")
    for (dx in selection_audit[["incomplete_dropped"]] %||% list()) {
      msg <- if (is_continuous) {
        sprintf("dropped %d candidate(s) missing the predictor or a control", dx[["n"]])
      } else {
        sprintf("dropped %d candidate(s) of condition '%s' missing a matched dimension",
                dx[["n"]], dx[["condition"]])
      }
      log <<- log_step(log, msg, list(condition = dx[["condition"]], n = dx[["n"]]))
    }
    for (rx in selection_audit$window_relaxations %||% list()) {
      log <<- log_step(log, sprintf("tolerance window relaxed for condition '%s' (%d within tolerance, %d needed)",
                                    rx$condition, rx$n_within_tolerance, rx$n_needed),
                       list(condition = rx$condition,
                            n_within_tolerance = rx$n_within_tolerance,
                            n_needed = rx$n_needed))
    }
    stim
  }

  # A lexicon carrying freq_permillion, as normalise_lexicon() writes one, gets a
  # record of how many of its rates put Zipf within 1e-9 of a rounding boundary, the
  # one place the two engines' log10 could have derived a different value. Every
  # lexicon lexsync ships lacks the column, so their runs log and record nothing here.
  note_zipf_derivation <- function(frame, log) {
    record <- .zipf_derivation(frame)
    zipf_derivation <<- record
    if (is.null(record)) return(log)
    log_step(log, sprintf("freq_permillion: %d of %d value(s) put Zipf within 1e-9 of a rounding boundary",
                          record$near_boundary, record$n_values), record)
  }

  # The design's `norms:` tables are joined onto the lexicon before the pool is
  # built, so a filter, a matched dimension or a continuous predictor may name a
  # semantic dimension lexsync does not compute. The records come back with the
  # lexicon and go into the datasheet: a norm table can carry the manipulated
  # variable itself, so the run is not reproducible from a record that does not name
  # the file and its checksum.
  join_norms <- function(lex, log) {
    joined <- .apply_norms(lex, design)
    tally(joined$normalisation)
    norms <<- joined$provenance
    # A bare `on:` that was read as the join key, which the design should spell
    # `join_on:`.
    for (note in joined$notes) log <- log_step(log, note)
    for (rec in joined$provenance) {
      log <- log_step(log, sprintf("joined %d norm column(s) from '%s'",
                                   length(rec$columns), rec$path),
                      list(norms = rec$path, sha256 = rec$sha256))
    }
    list(lexicon = joined$lexicon, log = log)
  }

  # A supplied reference list is a set of word keys like any other, so it is trimmed,
  # lower-cased and put in NFC too, and a word given twice counts once, before any derived
  # dimension is computed against it. The datasheet's checksum below stays that of the list
  # as supplied.
  ref_supplied <- NULL
  if (!is.null(reference_words)) {
    nf <- .nfc_count(.lower_invariant(.trim_invariant(reference_words)))
    ref_supplied <- unique(nf$value)
    tally(nf)
  }

  ref_words <- NULL
  derived <- character(0)
  if (source %in% c("corpus", "generate", "pool")) {
    if (identical(source, "pool")) {
      # A supplied word list, given the matcher's dimensions rather than dressed up as
      # a corpus lexicon. `reference` comes back separately because the neighbourhood
      # dimensions are properties of the language, not of the supplied list.
      pool_path <- items_cfg[["path"]]
      lexicon <- items_cfg[["lexicon"]] %||% design[["lexicon"]]
      log <- log_step(log, sprintf("loading supplied pool '%s'", pool_path))
      lp <- load_pool(pool_path, schema, lexicon = lexicon, language = design[["language"]])
      lex <- lp$pool
      tally(attr(lex, "input_normalisation"))
      ref_words <- lp$reference
      log <- log_step(log, sprintf("supplied pool: %d words%s", nrow(lex),
                                   if (is.null(lexicon)) ""
                                   else sprintf(" (dimensions from '%s')", lexicon)),
                      list(words = nrow(lex), lexicon = lexicon %||% NA_character_))
      log <- note_zipf_derivation(lex, log)
    } else {
      lexicon <- items_cfg[["lexicon"]] %||% design[["lexicon"]]
      log <- log_step(log, sprintf("loading lexicon '%s'", lexicon))
      lex <- load_lexicon(lexicon, schema, language = design[["language"]])
      tally(attr(lex, "input_normalisation"))
      log <- log_step(log, sprintf("lexicon loaded: %d words", nrow(lex)), list(words = nrow(lex)))
      log <- note_zipf_derivation(lex, log)
      ref_words <- .neighbourhood_reference(lex)
    }
    jn <- join_norms(lex, log); lex <- jn$lexicon; log <- jn$log
    # The design's exclude_words leave the candidates here, after the norms join and
    # before the pool filters. `lex` keeps them, because an excluded word is still a word
    # of the language: the neighbourhood reference came from it above, and a generated
    # design's pseudowords are checked against it below.
    candidates <- lex
    if (!is.null(excluded)) {
      candidates <- .apply_exclude_words(lex, excluded$words)
      exclusions <- c(excluded$record, list(n_removed = nrow(lex) - nrow(candidates)))
      log <- log_step(log, sprintf(paste("exclude_words: removed %d of the %d listed word(s)",
                                         "from the candidates (%s)"),
                                   exclusions$n_removed, exclusions$n_listed, exclusions$path),
                      list(exclude_words = exclusions$path, sha256 = exclusions$sha256,
                           n_removed = exclusions$n_removed))
    }
    filters <- design[["pool_filters"]] %||% list()
    derived <- .dims_to_derive(design, names(lex), override)
    reference <- if (override) ref_supplied else ref_words
    n_supplied <- if (override) length(reference_words) else NULL
    # A filter on a dimension still to be derived waits until it is: the other filters
    # run first and the derivation, quadratic in the reference, then runs on the
    # smaller frame. The values do not depend on which rows carry them, because every
    # word is measured against the whole reference.
    deferred <- intersect(names(filters), derived)
    # build_pool skips a filter column it does not recognise, so a misspelt key
    # would silently leave the pool unfiltered; the pair path carries the same
    # guard. Checked after the norms join, which legitimately adds filterable
    # columns.
    unknown <- setdiff(names(filters), c(names(lex), deferred))
    if (length(unknown)) {
      stop(sprintf("lexsync: pool_filters name column(s) the lexicon does not have: %s.",
                   paste(unknown, collapse = ", ")), call. = FALSE)
    }
    early <- setdiff(names(filters), deferred)
    # The syllable check sees the words that the other filters on lexicon columns
    # keep (a filter on a dimension still to be derived runs later), and its own
    # filter runs after it: a filter drops the rows missing its column, so a filter on
    # n_syllables over Chinese would otherwise leave an empty pool and an error far
    # from the cause. Filters commute, so the rows are those of one pass.
    pool <- build_pool(candidates, filters[setdiff(early, "n_syllables")])
    .require_syllables(pool, design)
    pool <- build_pool(pool, filters[intersect(early, "n_syllables")])
    pending <- derived
    if (length(deferred)) {
      dd <- .derive_dims(pool, derived, reference, log, n_supplied)
      pool <- build_pool(dd$frame, filters[deferred]); log <- dd$log
      pending <- character(0)
    }
    log <- log_step(log, sprintf("pool after filters: %d words", nrow(pool)), list(pool = nrow(pool)))
  }

  if (source %in% c("corpus", "pool")) {
    dd <- .derive_dims(pool, pending, reference, log, n_supplied)
    pool <- dd$frame; log <- dd$log
    if (is_continuous) {
      predictor <- design[["continuous"]][["predictor"]]
      controls <- unlist(design[["continuous"]][["controls"]], use.names = FALSE)
      stim <- take_audit(select_continuous_stimuli(pool, design, schema, verbose = verbose))
      log <- log_step(log, sprintf("selected %d items spanning '%s' (continuous design)",
                                   nrow(stim), predictor), list(predictor = predictor))
      report <- match_report_continuous(stim, predictor, controls, schema)
    } else {
      resample <- .resample_block(design)
      if (!is.null(resample)) {
        # resample_stimuli records the first replicate's exclusions, which are the
        # whole pool's. A window relaxation inside a replicate reaches only the
        # console, via verbose.
        stim <- take_audit(resample_stimuli(pool, design, schema,
                                            resample[["n_sets"]] %||% 2L,
                                            verbose = verbose))
        log <- log_step(log, sprintf("resampled %d disjoint matched sets (%d items total)",
                                     length(unique(stim$replicate)), nrow(stim)),
                        list(conditions = paste(unique(stim$condition), collapse = ", ")))
      } else {
        stim <- take_audit(match_stimuli(pool, design, schema, verbose = verbose))
        log <- log_step(log, sprintf("matched %d items across %d conditions",
                                     nrow(stim), length(unique(stim$condition))),
                        list(conditions = paste(unique(stim$condition), collapse = ", ")))
      }
      # Bigram frequency is reported for every design, computed against the run's
      # reference on a copy when the stimuli lack it, so the stimuli file and the
      # selection stay as they were.
      report_stim <- if ("bigram_freq" %in% names(stim)) stim
                     else add_bigram_frequency(stim, reference = reference)
      # First-occurrence order, through unique() in .report_dims(): sort() would give
      # a locale-collated order that drifts from the Python engine. A joined norm the
      # design matches on or defines its conditions by then reaches the descriptives,
      # comparisons and realised-control record, and not only the stimuli file.
      dims <- .report_dims(design, norms)
      dims <- dims[dims %in% names(report_stim)]
      report <- match_report(report_stim, dims, schema,
                             roles = .comparison_roles(design, .controlled_dims(design, source)))
    }
  } else if (source == "generate") {
    n <- .resolve_n(design, .N_DEFAULT_GENERATED)
    gen_cfg <- items_cfg[["generation"]] %||% list()
    gen_method <- gen_cfg[["method"]] %||% "letter_substitution"
    # Further known word forms a pseudoword must not equal. The lexicon stops at its
    # frequency floor, so on its own it lets real low-frequency words through.
    exclude <- NULL
    if (!is.null(gen_cfg[["exclude"]])) {
      known <- .read_known_forms(gen_cfg[["exclude"]])
      exclude <- known$forms
      generation_exclude <- known$records
      for (rec in generation_exclude) {
        log <- log_step(log, sprintf("pseudowords checked against %d known word form(s) from '%s'",
                                     rec$n_forms, rec$source),
                        list(exclude = rec$source, sha256 = rec$sha256))
      }
    }
    stim <- build_lexdec_stimuli(pool, n, reference_words = lex$word, method = gen_method,
                                 exclude = exclude)
    sf <- .resolve_policy(design, schema, "shortfall", "error", c("error", "allow"))
    realised <- length(unique(stim$set))
    if (realised < n && !identical(sf, "allow")) {
      # build_lexdec_stimuli keeps only the words written in letters the lexicon attests
      # before selecting, so the eligible pool can be smaller than the request without
      # any pool_filters.
      stop(sprintf(paste0("lexsync: %d sets per condition were requested but only %d could ",
                          "be generated; the eligible pool is smaller than the request, ",
                          "so lower n_per_condition or supply more words, or set matching: ",
                          "shortfall: allow to accept a smaller set."),
                   n, realised), call. = FALSE)
    }
    log <- log_step(log, sprintf("generated %d items (words + pseudowords, %s)", nrow(stim), gen_method),
                    list(conditions = paste(unique(stim$condition), collapse = ", ")))
    # Words and pseudowords share their length by construction, so the report also sets
    # them against each other on the dimensions the generator does not hold, computed
    # against the lexicon's reference on a copy of the stimuli.
    report_stim <- add_bigram_frequency(add_neighbourhood(stim, reference = ref_words),
                                        reference = ref_words)
    report <- match_report(report_stim, .LEXDEC_REPORT_DIMS, schema,
                           roles = .comparison_roles(design, .controlled_dims(design, source)))
  } else if (source == "table") {
    path <- items_cfg[["path"]]
    log <- log_step(log, sprintf("loading items '%s'", path))
    stim <- load_items(path, required_fields(design))
    tally(attr(stim, "input_normalisation"))
    log <- log_step(log, sprintf("loaded %d items across %d conditions",
                                 length(unique(stim$set)), length(unique(stim$condition))),
                    list(conditions = paste(unique(stim$condition), collapse = ", ")))
    members <- unlist(items_cfg[["members"]] %||% list(), use.names = FALSE)
    if (length(members)) {
      # Load the member lexicon here rather than inside .join_member_norms, so the
      # design's `norms:` block reaches the members too: a semantic predictor such as
      # `target.concreteness` needs the norm columns present before they are prefixed.
      mem_lexicon <- .member_lexicon_path(items_cfg, design)
      log <- log_step(log, sprintf("loading member lexicon '%s'", mem_lexicon))
      mem_lex <- load_lexicon(mem_lexicon, schema, language = design[["language"]])
      tally(attr(mem_lex, "input_normalisation"))
      log <- note_zipf_derivation(mem_lex, log)
      jn <- join_norms(mem_lex, log); mem_lex <- jn$lexicon; log <- jn$log
      stim <- .join_member_norms(stim, members, items_cfg, design, schema, lex = mem_lex)
      log <- log_step(log, sprintf("joined word-level norms onto %s", paste(members, collapse = " and ")))
      if (all(c("prime", "target") %in% members)) {
        # The columns by name, not members[1]/members[2]: a member listed before
        # prime/target would silently redirect the overlap to the wrong pair.
        stim <- add_pair_overlap(stim, "prime", "target")
        log <- log_step(log, "computed relational dimensions (pair.lev, pair.overlap)")
      }
      if (is_continuous) {
        res <- .select_continuous_pairs(stim, items_cfg, design, schema, verbose)
        stim <- take_audit(res$stim); report <- res$report; pair_eligible <- res$n_eligible
        log <- log_step(log, sprintf("selected %d pairs spanning '%s' (%d eligible)",
                                     length(unique(stim$set)),
                                     design[["continuous"]][["predictor"]], res$n_eligible),
                        list(sets = length(unique(stim$set)), eligible = res$n_eligible))
      }
    }
  } else {
    stop(sprintf("lexsync: unknown item source '%s'. Known sources: corpus, pool, generate, table.",
                 source), call. = FALSE)
  }

  if (!is.null(report)) {
    for (msg in balance_check(stim, "condition")) log <- log_step(log, paste("balance:", msg))
    if (is_continuous) {
      for (i in seq_len(nrow(report$comparisons))) {
        cr <- report$comparisons[i, ]
        if (identical(cr$role, "control"))
          log <- log_step(log, sprintf("continuous: '%s' correlation with the predictor r = %s",
                                       cr$dimension, format(cr$pearson_r)))
      }
    } else {
      for (i in seq_len(nrow(report$comparisons))) {
        cr <- report$comparisons[i, ]
        ci <- if (!is.na(cr$d_ci_low) && !is.na(cr$d_ci_high))
          sprintf(" [%.2f, %.2f]", cr$d_ci_low, cr$d_ci_high) else ""
        log <- log_step(log, sprintf("equivalence %s vs %s on '%s': d = %.2f%s, TOST p = %.3f (%s)",
                                     cr$condition, cr$reference, cr$dimension, cr$cohens_d, ci, cr$tost_p,
                                     if (isTRUE(cr$equivalent)) "equivalent" else "not shown equivalent"))
      }
    }
  }

  # Balance-aware list assignment, when the design asks for it. Off by default,
  # because it changes which items a participant sees. The Latin-square recipe
  # rejects it: there every item is in every list already.
  list_of_set <- NULL
  balance <- NULL
  if (isTRUE(design[["counterbalance"]][["optimise"]])) {
    bl <- balance_lists(stim, design, schema)
    list_of_set <- bl$list_of_set
    balance <- bl$report
    log <- log_step(log, sprintf(
      "balanced %d item sets across %d lists on %s: cost %s -> %s in %d swap(s)",
      length(unlist(list_of_set)), design[["counterbalance"]][["lists"]] %||% 1L,
      paste(unlist(balance$dimensions), collapse = ", "),
      format(balance$cost_before, scientific = FALSE),
      format(balance$cost_after, scientific = FALSE), balance$n_swaps),
      list(cost_before = balance$cost_before, cost_after = balance$cost_after,
           swaps = balance$n_swaps))
    if (isTRUE(balance$max_passes_reached)) {
      log <- log_step(log, paste("balance: the pass bound was reached, so the search",
                                 "stopped before it ran out of improving swaps"))
    }
  }
  # The trigger codes follow the design's conditions, then any other condition in
  # the order the item source lists it (a generated lexical decision's words
  # before its pseudowords, an item table's own order). Taken here, before the
  # shuffle, because the order of first appearance after it depends on the seed.
  condition_order <- unique(c(.design_condition_names(design),
                              as.character(unique(stim$condition))))
  # The conditions the table holds before it is dealt, which a Latin square with fewer
  # item sets than conditions can leave out of every list.
  cb_conditions <- unique(as.character(stim$condition))
  stim <- counterbalance(stim, design, schema, list_of_set)
  # An incomplete rotation is a design decision the researcher may accept, so under
  # the default policy it is reported, in the run log here and in the datasheet, and
  # only counterbalance.incomplete: error refuses it.
  cb_check <- .counterbalance_check(stim, design, recipe, conditions = cb_conditions)
  for (issue in cb_check$issues) log <- log_step(log, paste0("counterbalancing: ", issue))
  .check_incomplete(cb_check, incomplete_policy)
  # Practice and filler trials are presented but not analysed, so the frame splits here:
  # the experiment is generated from every presented trial, the stimuli file and the
  # reports from the main ones. A design declaring neither block is unaffected, down to
  # not gaining a `block` column.
  blk <- .add_blocks(stim, design, schema)
  blocks <- blk$report
  tally(blk$normalisation)
  # Logged here, once the practice and filler tables have been read too, and only when
  # normalising changed something, so a run over NFC input, every shipped design
  # included, logs no normalisation step and records no input_normalisation.
  input_normalisation <- .nfc_record(nfc_total[["changed"]], nfc_total[["collapsed"]])
  if (!is.null(input_normalisation)) {
    log <- log_step(log, sprintf("normalised %d word form(s) to NFC; %d duplicate(s) removed",
                                 input_normalisation$changed, input_normalisation$collapsed),
                    input_normalisation)
  }
  # Realise any per-trial duration before the stimuli are written, so a jittered
  # or item-driven interval is recorded as a variable rather than living only
  # inside the generated script. Run on the presented set, so practice and filler
  # trials get their own realised durations too.
  presented <- resolve_trial_timing(blk$presented, design, schema)
  # Fractional milliseconds read from the items are rounded once, and the run log says
  # how many. The record is read straight off the frame and dropped, so no table
  # written later carries it.
  for (note in attr(presented, "duration_rounding") %||% list()) {
    log <- log_step(log, sprintf("rounded %d fractional duration(s) in column '%s' to whole milliseconds",
                                 note$n_rounded, note$column), note)
  }
  attr(presented, "duration_rounding") <- NULL
  # A design whose item codes cannot be kept apart from its other trigger codes is
  # refused here, before any file is written. export_experiments() allocates the same
  # codes again and reports on them.
  .allocate_codes(presented, condition_order, resolve_events(design), schema)
  stim <- if (is.null(blocks)) presented
          else presented[presented$block == .BLOCK_MAIN, , drop = FALSE]
  rownames(stim) <- NULL
  if (!is.null(blocks)) {
    for (b in blocks$blocks) {
      log <- log_step(log, sprintf("block '%s': %d trial(s) per list%s", b$block,
                                   b$n_per_list,
                                   if (is.null(b$placement)) "" else paste0(", ", b$placement)),
                      list(block = b$block, n_per_list = b$n_per_list))
    }
    log <- log_step(log, sprintf("presented %d trial(s); %d analysed",
                                 nrow(presented), nrow(stim)))
  }
  # The trial orders and the run limit, logged only when the design sets them.
  order_record <- .trial_order_record(presented, design)
  if (!is.null(order_record$orders)) {
    log <- log_step(log, sprintf("trial orders: %d per list", as.integer(order_record$orders)))
  }
  if (!is.null(order_record$max_run)) {
    limit <- order_record$max_run
    longest <- max(0L, vapply(limit$longest, function(r) as.integer(r$longest_run), integer(1)))
    log <- log_step(log, sprintf("runs of '%s' limited to %d trial(s); longest realised %d",
                                 limit$run_on, as.integer(limit$k), as.integer(longest)))
  }
  # The answers the experiments will carry, derived as export_experiments() derives them:
  # checked here, so a mapping that leaves trials unscored, or feedback that reads a
  # column the trials lack, is refused before anything is written. A practice or filler
  # answer the mapping contradicts is noted, and so is feedback without an answer.
  answered <- .assign_answers(presented, design)
  for (note in c(answered$notes, .feedback_notes(answered$stimuli, design))) {
    log <- log_step(log, note)
  }

  base <- design_stem(design)
  for (sub in c("stimuli", "reports", "experiments")) {
    dir.create(file.path(outdir, sub), recursive = TRUE, showWarnings = FALSE)
  }

  stim_path <- file.path(outdir, "stimuli", paste0(base, "_stimuli_R.csv"))
  write_csv_utf8(stim, stim_path); log <- log_artefact(log, stim_path, nrow(stim))

  desc_path <- comp_path <- NULL
  if (!is.null(report)) {
    desc_path <- file.path(outdir, "reports", paste0(base, "_descriptives_R.csv"))
    write_csv_utf8(report$descriptives, desc_path); log <- log_artefact(log, desc_path, nrow(report$descriptives))
    comp_path <- file.path(outdir, "reports", paste0(base, "_comparisons_R.csv"))
    write_csv_utf8(report$comparisons, comp_path); log <- log_artefact(log, comp_path, nrow(report$comparisons))
  }

  # Generated from the PRESENTED set: the experiment runs the practice and filler
  # trials too, even though they are absent from the stimuli file above.
  exps <- export_experiments(presented, design, schema, file.path(outdir, "experiments"), base,
                             conditions = condition_order)
  # Every file, the loop and text tables included: they hold the trial order and the
  # trigger codes the experiments present, and the scripts alone did not record them.
  for (p in exps[["files"]]) log <- log_artefact(log, p)

  # A materials datasheet (machine + human readable) and a pre-registration
  # template: a shareable provenance record, as the reproducibility literature
  # recommends sharing materials (Bochynska et al., 2023) and reporting analytic
  # decisions transparently (Roettger, 2019).
  source_path <- items_cfg[["path"]] %||% items_cfg[["lexicon"]] %||% design[["lexicon"]]
  artifacts <- list(stimuli = stim_path, descriptives = desc_path,
                    comparisons = comp_path, experiments = exps)
  candidate_pool <- NULL
  if (is_continuous && identical(source, "table")) {
    # A pair design has no word pool. Its candidates are the item sets that passed
    # the filters on every one of their rows, counted at set granularity.
    candidate_pool <- list(list(condition = "eligible pairs",
                                n_candidates = pair_eligible %||% NA_integer_))
  } else if (is_continuous) {
    candidate_pool <- list(list(condition = "continuous", n_candidates = nrow(pool)))
  } else if (source %in% c("corpus", "pool")) {
    candidate_pool <- lapply(design[["conditions"]], function(cnd)
      list(condition = cnd[["name"]], n_candidates = nrow(build_pool(pool, cnd[["define_by"]]))))
  } else if (identical(source, "generate")) {
    # The words the generator can use, which build_lexdec_stimuli() draws from: the
    # band after the letter filter, not before it.
    candidate_pool <- list(list(condition = "words in band",
                                n_candidates = nrow(.lexdec_eligible(pool, lex$word))))
  }
  # The neighbourhood reference is provenance: overriding it changes n_density,
  # old20 and bigram_freq without touching any input file the datasheet hashes. It is
  # recorded only when a recomputation ran, with the columns it was applied to.
  nref <- NULL
  if (override && length(derived)) {
    nref <- list(source = "user-supplied", n_words = length(reference_words),
                 sha256 = digest::digest(paste(enc2utf8(reference_words), collapse = "\n"),
                                         algo = "sha256", serialize = FALSE),
                 applied_to = as.list(derived))
  }
  ds <- build_datasheet(design, schema, report, stim, source_path, artifacts,
                        seed, engine = "R", candidate_pool = candidate_pool,
                        norms = norms, balance = balance, blocks = blocks,
                        design_path = design_path, schema_path = schema_path,
                        selection_audit = selection_audit,
                        neighbourhood_reference = nref, counterbalance_check = cb_check,
                        input_normalisation = input_normalisation,
                        generation_exclude = generation_exclude, exclusions = exclusions,
                        zipf_derivation = zipf_derivation, trial_order = order_record)
  ds_json <- file.path(outdir, "reports", paste0(base, "_datasheet_R.json"))
  ds_md <- file.path(outdir, "reports", paste0(base, "_datasheet_R.md"))
  write_datasheet(ds, ds_json, ds_md)
  log <- log_artefact(log, ds_json); log <- log_artefact(log, ds_md)

  log_md <- file.path(outdir, "reports", paste0(base, "_run_log_R.md"))
  write_run_log(log, log_md, file.path(outdir, "reports", paste0(base, "_run_log_R.jsonl")))

  if (verbose) cat(sprintf("[lexsync] design '%s' complete.\n", base))
  invisible(list(stimuli = stim_path, descriptives = desc_path, comparisons = comp_path,
                 experiments = exps, log = log_md))
}

#' Run the lexsync pipeline for every design configuration
#'
#' @param config_dir Directory of `design_*.yaml` configurations.
#' @param schema_path Path to the global schema, or `NULL` (the default) to
#'   resolve it: `schema.yaml` in `config_dir`, then `config/schema.yaml` in the
#'   working directory, then the copy bundled with the package,
#'   `system.file("extdata", "schema.yaml", package = "lexsync")`. A message names
#'   the file chosen. A named schema that does not exist is an error, raised before
#'   any design runs.
#' @param outdir Output directory. It must be supplied, as lexsync does not choose a
#'   default output location.
#' @param verbose Whether to print progress.
#' @return A named list of per-design results, invisibly.
#' @export
run_all <- function(config_dir = "config", schema_path = NULL,
                    outdir = NULL, verbose = TRUE) {
  if (is.null(outdir) || !is.character(outdir) || length(outdir) != 1L ||
      is.na(outdir) || !nzchar(outdir)) {
    stop("lexsync: outdir must be supplied; no output directory is chosen by default.",
         call. = FALSE)
  }
  if (!is.null(schema_path)) schema_path <- .resolve_schema(schema_path)$path
  designs <- list.files(config_dir, pattern = "^design_.*\\.ya?ml$", full.names = TRUE)
  if (!length(designs)) stop(sprintf("lexsync: no design_*.yaml files in '%s'.", config_dir), call. = FALSE)
  # Two designs with one stem write the same files, and the second would overwrite the
  # first's without a word, so every stem is checked before any design runs.
  # `en-lexdec` and `en_lexdec` collide this way. Names differing only outside ASCII
  # do not, since design_stem() gives them a checksum.
  stems <- character(0)
  for (d in designs) {
    stem <- design_stem(read_config(d))
    if (stem %in% stems) {
      stop(sprintf(paste("lexsync: '%s' and '%s' would write the same files ('%s'); give",
                         "the designs distinct names."),
                   basename(names(stems)[match(stem, stems)]), basename(d), stem),
           call. = FALSE)
    }
    stems[d] <- stem
  }
  # Resolved once, after the designs are found, so a folder without designs is
  # reported on its own and every design reads the same file.
  if (is.null(schema_path)) schema_path <- .resolve_schema(config_dir = config_dir)$path
  results <- list()
  for (d in designs) {
    if (verbose) cat(sprintf("\n=== lexsync: design '%s' ===\n", basename(d)))
    results[[basename(d)]] <- run_pipeline(d, schema_path, outdir, verbose = verbose)
  }
  if (verbose) cat(sprintf("\n[lexsync] all %d designs complete.\n", length(designs)))
  invisible(results)
}
