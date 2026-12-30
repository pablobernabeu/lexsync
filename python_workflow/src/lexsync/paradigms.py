"""Paradigm registry and the trial-event model.

A *paradigm* is a named default sequence of trial *events* plus the trial fields
it requires and a counterbalancing recipe. A design either names a ``paradigm``
(and inherits its event sequence) or supplies an explicit ``events`` list. Every
presentation backend renders the same event list, so adding a paradigm is purely a
matter of configuration.

An *event* is a small dictionary::

    {type, content, duration_frames|duration_ms|duration, trigger, onset_locked, keys,
     timeout_ms, from, case, length_of, sep, advance, critical_region_trigger, answer,
     correct, incorrect, no_response}

``type``     one of fixation | text | mask | blank | region_by_region | response |
             question | feedback
``content``  a literal ("+", "#####") or a field reference ("{target}", "{sentence}"). A
             literal, like a feedback event's messages, may be a number of up to 15
             significant digits, which is shown in full with no exponent, but not a YAML
             boolean: quote 'yes' or 'no'
``duration``  a per-trial duration, {from_column: <column>} or
             {jitter: [low, high], as: <column>}
``trigger``  a whole-number EEG code from 1 to 255, or the token "condition" / "item",
             written on the event's onset flip
``onset_locked``  accepted, but it does not change when the trigger is written
``from``     where a response's window opens: "onset", with the text event before it
             (the default after a text event), or "offset", once that has gone
``case``     a text event's letter case on screen, "upper" or "lower", applied by the
             runners as they show the text
``length_of``  a mask's fields: its one-character content is repeated to the length,
             in characters, of the longest of these fields among the trials
``sep``, ``advance``, ``critical_region_trigger``  a region_by_region event's region
             delimiter ("|"), advance key ("space") and critical-region code, given as
             ``trigger`` is
``answer``, ``correct``, ``incorrect``, ``no_response``  a feedback event's answer
             field and its three messages
``blocks``   restrict the event to the named blocks (see blocks.add_blocks)

This module is pure data and small helpers, identical in the R and Python
engines (see R_workflow/R/paradigms.R), so the two produce the same trial
structure from the same design.
"""
from __future__ import annotations

import re

from .io_utils import _or_default

# Default frame counts (at 60 Hz) of the fixation, the critical word and the blank,
# which a design's `timing` block (fixation_*, word_*, isi_*) overrides.
_FIX = 30
_WORD = 48
_ISI = 15

PARADIGMS = {
    # The original word-list factorial design: fixation, critical word (onset-
    # locked condition marker), response, blank.
    "factorial": {
        "stimulus_fields": ["word"],
        "counterbalance": "factorial",
        "events": [
            {"type": "fixation", "content": "+", "duration_frames": _FIX},
            {"type": "text", "content": "{word}", "duration_frames": _WORD,
             "trigger": "condition", "onset_locked": True},
            {"type": "response", "keys": ["left", "right"], "timeout_ms": 2000},
            {"type": "blank", "duration_frames": _ISI},
        ],
    },
    # Lexical decision: a single target (real word or pseudoword); word/nonword
    # response. Same trial shape as factorial but the target field is generic.
    "lexical_decision": {
        "stimulus_fields": ["target"],
        "counterbalance": "factorial",
        "events": [
            {"type": "fixation", "content": "+", "duration_frames": _FIX},
            {"type": "text", "content": "{target}", "duration_frames": _WORD,
             "trigger": "condition", "onset_locked": True},
            {"type": "response", "keys": ["left", "right"], "timeout_ms": 2000},
            {"type": "blank", "duration_frames": _ISI},
        ],
    },
    # Priming, backward pattern-masked: the prime for 3 frames (50 ms at 60 Hz), a
    # '#####' mask for 2 frames (33 ms), then the target, so the SOA is 83 ms at
    # 60 Hz. There is no forward mask, and prime and target keep the item table's
    # letter case. The prime onset carries a fixed marker and the target onset the
    # condition marker.
    "priming": {
        "stimulus_fields": ["prime", "target"],
        "counterbalance": "latin_square_target",
        "events": [
            {"type": "fixation", "content": "+", "duration_frames": _FIX},
            {"type": "text", "content": "{prime}", "duration_frames": 3,
             "trigger": 20, "onset_locked": True},
            {"type": "mask", "content": "#####", "duration_frames": 2},
            {"type": "text", "content": "{target}", "duration_frames": _WORD,
             "trigger": "condition", "onset_locked": True},
            {"type": "response", "keys": ["left", "right"], "timeout_ms": 2000},
            {"type": "blank", "duration_frames": _ISI},
        ],
    },
    # Masked priming in the arrangement of Forster and Davis (1984): a forward mask of
    # hash marks, a brief prime in lower case and the target in upper case, which masks
    # the prime. The durations are lexsync's defaults: the mask for 500 ms, the prime for
    # 3 frames (50 ms at 60 Hz) and the target until the response or for 2,000 ms.
    # Without the forward mask, a prime this brief is usually visible. The mask has as
    # many marks as the longest prime or target has characters, counted when the
    # experiments are written. The runners apply the case as they show the
    # text, since R's toupper() leaves the German sharp s as it is and Python's gives
    # "SS". The target's response is collected from its onset, and its display lasts the
    # whole window, so the timeout after the display is 0.
    "masked_priming": {
        "stimulus_fields": ["prime", "target"],
        "counterbalance": "latin_square_target",
        "events": [
            {"type": "mask", "content": "#", "length_of": ["prime", "target"],
             "duration_ms": 500},
            {"type": "text", "content": "{prime}", "duration_frames": 3,
             "trigger": 20, "onset_locked": True, "case": "lower"},
            {"type": "text", "content": "{target}", "duration_ms": 2000,
             "trigger": "condition", "onset_locked": True, "case": "upper"},
            {"type": "response", "keys": ["left", "right"], "timeout_ms": 0},
            {"type": "blank", "duration_ms": 250},
        ],
    },
    # Cued semantic categorisation: a category question, then the word to judge against
    # it. The cue is what distinguishes this from lexical decision, and it is a separate
    # event rather than instructions shown once, because a category that varies by
    # trial is what the paradigm is for. Crossing the same words with different cues is
    # how a categorisation study separates a property of the word from the demands of
    # the task (a robin is a bird quickly and an animal slowly).
    #
    # `answer` holds the KEY that is correct for the trial, not a label, so scoring is a
    # string comparison against the recorded response with nothing to look up. It is a
    # field of the item table like any other, and the paradigm requires it. The PsychoPy
    # and OpenSesame targets score each response against it, and the jsPsych data rows
    # carry it beside the response.
    "categorisation": {
        "stimulus_fields": ["target", "category", "answer"],
        # latin_square_target, not factorial. Each item carries both cues, so the
        # factorial recipe would give a participant the same target twice -- and the
        # second presentation would be a repetition-priming trial, not a categorisation
        # trial. The rotation gives each target once per list, under one cue.
        "counterbalance": "latin_square_target",
        "events": [
            {"type": "fixation", "content": "+", "duration_ms": 500},
            {"type": "text", "content": "{category}", "duration_ms": 750},
            {"type": "text", "content": "{target}", "duration_ms": 800,
             "trigger": "condition", "onset_locked": True},
            {"type": "response", "keys": ["f", "j"], "timeout_ms": 2500},
            {"type": "blank", "duration_ms": 250},
        ],
    },
    # Self-paced reading: a sentence presented region by region (space-advanced),
    # with the critical region carrying the condition marker, then a yes/no
    # comprehension question.
    "self_paced_reading": {
        "stimulus_fields": ["sentence", "question"],
        "counterbalance": "latin_square_target",
        "events": [
            {"type": "fixation", "content": "+", "duration_frames": _FIX},
            {"type": "region_by_region", "content": "{sentence}", "advance": "space",
             "critical_region_trigger": "condition"},
            {"type": "question", "content": "{question}", "keys": ["f", "j"],
             "timeout_ms": 5000},
            {"type": "blank", "duration_frames": _ISI},
        ],
    },
}
"""The registered paradigms, keyed by name: ``factorial``, ``lexical_decision``,
``priming``, ``masked_priming``, ``categorisation`` and ``self_paced_reading``.

Each entry holds three keys. ``stimulus_fields`` lists the trial fields the paradigm
requires, which ``required_fields`` returns with any field the design's events add.
``counterbalance`` is the recipe, ``factorial`` or ``latin_square_target``, that
``counterbalance`` applies unless the design names ``counterbalance.recipe``.
``events`` is the default trial-event sequence that ``resolve_events`` returns when the
design gives no ``events``. The guide Experiments and triggers describes the event keys
and each paradigm's trial.
"""

_FIELD_RE = re.compile(r"\{([A-Za-z_][A-Za-z0-9_]*)\}")


def get_paradigm(name: str) -> dict:
    if name not in PARADIGMS:
        known = ", ".join(sorted(PARADIGMS))
        raise ValueError(f"lexsync: unknown paradigm '{name}'. Known paradigms: {known}.")
    return PARADIGMS[name]


def resolve_events(design: dict) -> list:
    """Return the event list for a design: explicit ``events`` or paradigm default."""
    if design.get("events"):
        return [dict(e) for e in design["events"]]
    name = _or_default(design.get("paradigm"), "factorial")
    return [dict(e) for e in get_paradigm(name)["events"]]


def content_field(content) -> str | None:
    """If ``content`` is a single field reference like "{target}", return the field."""
    if not isinstance(content, str):
        return None
    m = _FIELD_RE.fullmatch(content.strip())
    return m.group(1) if m else None


def referenced_fields(events: list) -> list:
    """The ordered, unique trial fields referenced by an event list's content."""
    fields = []
    for ev in events:
        f = content_field(ev.get("content"))
        if f and f not in fields:
            fields.append(f)
    return fields


def required_fields(design: dict) -> list:
    """The item fields a design needs, from its paradigm and its events."""
    name = _or_default(design.get("paradigm"), "factorial")
    base = list(get_paradigm(name)["stimulus_fields"]) if name in PARADIGMS else []
    for f in referenced_fields(resolve_events(design)):
        if f not in base:
            base.append(f)
    return base
