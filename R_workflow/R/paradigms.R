# paradigms.R -- the paradigm registry and the trial-event model. A paradigm is a
# named default sequence of trial events plus the fields it requires and a
# counterbalancing recipe. A design names a paradigm (and inherits its events) or
# supplies an explicit `events` list; every presentation backend renders the same
# event list, so adding a paradigm is purely a matter of configuration.
# Identical in structure to python_workflow/src/lexsync/paradigms.py.

#' The paradigm registry: default event sequences and required fields
#'
#' Each event is a list with a `type` (`fixation`, `text`, `mask`, `blank`,
#' `region_by_region`, `response`, `question` or `feedback`) and the keys its type
#' reads.
#' `content` is a literal or a `{field}` reference. A literal, like a feedback event's
#' texts, may be a number of up to 15 significant digits, which is shown in full with no
#' exponent, but not a YAML boolean: quote `'yes'` or `'no'`. An event's length, where it has
#' one, is `duration_ms`, or `duration_frames` converted at the schema's
#' `presentation.assumed_refresh_hz`, and a fixation, text, mask or blank event may
#' instead take a per-trial `duration` block (`from_column`, or `jitter` with an
#' optional `as`, as [resolve_trial_timing()] describes). A fixation, text or mask
#' event takes an optional `trigger` (a whole-number EEG code from 1 to 255 or the
#' token `condition` or `item`). A response takes `keys`, `timeout_ms` and `from`
#' (where its window opens: `onset`, with the text event before it, which is the
#' default after a text event, or `offset`, once that has gone), and a question takes
#' `keys` and `timeout_ms`. A text event takes `case` (`upper` or `lower`, which the
#' experiments apply as they show the text), and a mask takes `length_of` (the fields whose longest text,
#' in characters, sets how often its one-character content is repeated). A
#' region-by-region event takes `sep` (the region separator in its content, `"|"` by
#' default), `advance` (the key that shows the next region, `"space"` by default) and
#' `critical_region_trigger` (a code as for `trigger`, sent at the region the item's
#' `critical_region` names). A feedback event takes `answer` (the field holding the
#' correct key, `"answer"` by default) and its texts `correct`, `incorrect` and
#' `no_response`. Any event may take `blocks`, restricting it to named blocks. Every
#' event's `trigger` is written on that event's onset flip, and `onset_locked`, which
#' the built-in paradigms set, is accepted but does not change this.
#'
#' `priming` is backward-masked: a 50 ms prime, a 33 ms `#####` mask and the target,
#' with no forward mask and the item table's letter case. `masked_priming` has the
#' arrangement of Forster and Davis (1984): a forward mask of hash marks, a brief
#' lower-case prime and an upper-case target. Its defaults show the mask for 500 ms, the
#' prime for three frames and the target until the response or for 2,000 ms.
#'
#' @references Forster, K. I., & Davis, C. (1984). Repetition priming and frequency
#'   attenuation in lexical access. *Journal of Experimental Psychology: Learning,
#'   Memory, and Cognition, 10*(4), 680-698. \doi{10.1037/0278-7393.10.4.680}
#'
#' @format A named list with one entry per paradigm (`factorial`,
#'   `lexical_decision`, `priming`, `masked_priming`, `categorisation` and
#'   `self_paced_reading`), each holding `stimulus_fields`, a `counterbalance`
#'   recipe and an `events` list.
#' @return A plain named list of the built-in paradigm specifications, with no class
#'   of its own. In each element, `stimulus_fields` is a character vector naming the
#'   required item-table fields, `counterbalance` is a character scalar naming the
#'   counterbalancing recipe and `events` is an ordered list of event
#'   specifications. A design that names a paradigm inherits its trial sequence,
#'   required item fields and counterbalancing rule from that entry.
#' @export
PARADIGMS <- list(
  factorial = list(
    stimulus_fields = c("word"),
    counterbalance = "factorial",
    events = list(
      list(type = "fixation", content = "+", duration_frames = 30L),
      list(type = "text", content = "{word}", duration_frames = 48L,
           trigger = "condition", onset_locked = TRUE),
      list(type = "response", keys = c("left", "right"), timeout_ms = 2000L),
      list(type = "blank", duration_frames = 15L)
    )
  ),
  lexical_decision = list(
    stimulus_fields = c("target"),
    counterbalance = "factorial",
    events = list(
      list(type = "fixation", content = "+", duration_frames = 30L),
      list(type = "text", content = "{target}", duration_frames = 48L,
           trigger = "condition", onset_locked = TRUE),
      list(type = "response", keys = c("left", "right"), timeout_ms = 2000L),
      list(type = "blank", duration_frames = 15L)
    )
  ),
  # Priming, backward pattern-masked: the prime for 3 frames (50 ms at 60 Hz), a
  # '#####' mask for 2 frames (33 ms), then the target, so the SOA is 83 ms at
  # 60 Hz. There is no forward mask, and prime and target keep the item table's
  # letter case. The prime onset carries a fixed marker and the target onset the
  # condition marker.
  priming = list(
    stimulus_fields = c("prime", "target"),
    counterbalance = "latin_square_target",
    events = list(
      list(type = "fixation", content = "+", duration_frames = 30L),
      list(type = "text", content = "{prime}", duration_frames = 3L,
           trigger = 20L, onset_locked = TRUE),
      list(type = "mask", content = "#####", duration_frames = 2L),
      list(type = "text", content = "{target}", duration_frames = 48L,
           trigger = "condition", onset_locked = TRUE),
      list(type = "response", keys = c("left", "right"), timeout_ms = 2000L),
      list(type = "blank", duration_frames = 15L)
    )
  ),
  # Masked priming in the arrangement of Forster and Davis (1984): a forward mask of
  # hash marks, a brief prime in lower case and the target in upper case, which masks
  # the prime. The durations are lexsync's defaults: the mask for 500 ms, the prime for
  # 3 frames (50 ms at 60 Hz) and the target until the response or for 2,000 ms.
  # Without the forward mask, a prime this brief is usually visible. The mask
  # has as many marks as the longest prime or target has characters, counted when the
  # experiments are written. The runners apply the case as they show the text, since
  # R's toupper() leaves the German sharp s as it is and Python's gives "SS". The
  # target's response is collected from its onset, and its display lasts the whole
  # window, so the timeout after the display is 0.
  masked_priming = list(
    stimulus_fields = c("prime", "target"),
    counterbalance = "latin_square_target",
    events = list(
      list(type = "mask", content = "#", length_of = c("prime", "target"),
           duration_ms = 500L),
      list(type = "text", content = "{prime}", duration_frames = 3L,
           trigger = 20L, onset_locked = TRUE, case = "lower"),
      list(type = "text", content = "{target}", duration_ms = 2000L,
           trigger = "condition", onset_locked = TRUE, case = "upper"),
      list(type = "response", keys = c("left", "right"), timeout_ms = 0L),
      list(type = "blank", duration_ms = 250L)
    )
  ),
  # Cued semantic categorisation: a category question, then the word to judge against
  # it. The cue is what distinguishes this from lexical decision, and it is a separate
  # event rather than instructions shown once, because a category that varies by trial
  # is what the paradigm is for. Crossing the same words with different cues is
  # how a categorisation study separates a property of the word from the demands of the
  # task (a robin is a bird quickly and an animal slowly).
  #
  # `answer` holds the KEY that is correct for the trial, not a label, so scoring is a
  # string comparison against the recorded response with nothing to look up. It is a
  # field of the item table like any other, and the paradigm requires it. The PsychoPy
  # and OpenSesame targets score each response against it, and the jsPsych data rows
  # carry it beside the response.
  categorisation = list(
    stimulus_fields = c("target", "category", "answer"),
    # latin_square_target, not factorial. Each item carries both cues, so the factorial
    # recipe would give a participant the same target twice -- and the second
    # presentation would be a repetition-priming trial, not a categorisation trial. The
    # rotation gives each target once per list, under one cue.
    counterbalance = "latin_square_target",
    events = list(
      list(type = "fixation", content = "+", duration_ms = 500L),
      list(type = "text", content = "{category}", duration_ms = 750L),
      list(type = "text", content = "{target}", duration_ms = 800L,
           trigger = "condition", onset_locked = TRUE),
      list(type = "response", keys = c("f", "j"), timeout_ms = 2500L),
      list(type = "blank", duration_ms = 250L)
    )
  ),
  self_paced_reading = list(
    stimulus_fields = c("sentence", "question"),
    counterbalance = "latin_square_target",
    events = list(
      list(type = "fixation", content = "+", duration_frames = 30L),
      list(type = "region_by_region", content = "{sentence}", advance = "space",
           critical_region_trigger = "condition"),
      list(type = "question", content = "{question}", keys = c("f", "j"),
           timeout_ms = 5000L),
      list(type = "blank", duration_frames = 15L)
    )
  )
)

#' @keywords internal
get_paradigm <- function(name) {
  if (is.null(PARADIGMS[[name]])) {
    stop(sprintf("lexsync: unknown paradigm '%s'. Known paradigms: %s.",
                 name, paste(sort(names(PARADIGMS)), collapse = ", ")), call. = FALSE)
  }
  PARADIGMS[[name]]
}

#' The trial events of a design: its own `events`, or else its paradigm's
#'
#' @param design A parsed design list.
#' @return The list of trial events the design presents.
#' @examples
#' vapply(resolve_events(list(paradigm = "lexical_decision")),
#'        function(e) e$type, character(1))
#' @export
resolve_events <- function(design) {
  if (!is.null(design[["events"]]) && length(design[["events"]])) return(design[["events"]])
  get_paradigm(design[["paradigm"]] %||% "factorial")$events
}

#' If `content` is a single braced field reference, return the bare field name
#' @keywords internal
content_field <- function(content) {
  if (!is.character(content) || length(content) != 1L) return(NULL)
  m <- regmatches(content, regexec("^\\s*\\{([A-Za-z_][A-Za-z0-9_]*)\\}\\s*$", content))[[1]]
  if (length(m) == 2L) m[2] else NULL
}

#' The ordered, unique trial fields referenced by an event list's content
#' @keywords internal
referenced_fields <- function(events) {
  fields <- character(0)
  for (ev in events) {
    f <- content_field(ev[["content"]])
    if (!is.null(f) && !(f %in% fields)) fields <- c(fields, f)
  }
  fields
}

#' The item fields a design needs, from its paradigm and its events
#'
#' @param design A parsed design list.
#' @return Character vector of the item fields the design's trials reference.
#' @examples
#' required_fields(list(paradigm = "categorisation"))
#' @export
required_fields <- function(design) {
  name <- design[["paradigm"]] %||% "factorial"
  base <- if (!is.null(PARADIGMS[[name]])) PARADIGMS[[name]]$stimulus_fields else character(0)
  for (f in referenced_fields(resolve_events(design))) {
    if (!(f %in% base)) base <- c(base, f)
  }
  base
}
