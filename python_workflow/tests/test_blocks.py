"""Practice and filler blocks, the feedback event, and the per-block event filter.

The property that matters is the split: the experiment runs more trials than the study
analyses. The stimuli file and the reports are written from the main rows; the generated
experiments are written from every presented trial. Getting that backwards would either
put practice items into the realised-control statistics or leave them out of the
experiment entirely.

Three placements are asserted rather than assumed, because each is a methodological
choice and not a convenience:

Practice comes strictly first.

Fillers are INTERLEAVED, not appended. A block of fillers at the end is not a filler --
it is a second block the participant can tell apart. That is why they are merged in
before the order is drawn.

Feedback is restricted to practice, via `blocks:` on the event, because feedback in the
task itself would contaminate the reaction times it is measuring.

A design that declares neither block must be untouched, down to not gaining a `block`
column, so adding this feature moved no existing artefact.

test-blocks.R asserts the same properties.
"""
import os
import re

import pandas as pd
import pytest
import yaml
from helper_repo import REPO

from lexsync.blocks import BLOCK_MAIN, add_blocks
from lexsync.io_utils import _readr_cell
from lexsync.querying import load_items
from lexsync.scripting import _feedback_notes, export_jspsych, loop_table, render_events

# None away from the repository, where the tests that load the design skip. The
# schema is conftest.py's bundled copy, which test_config.py holds byte-identical
# to config/schema.yaml, so the tests that need only a schema run anywhere.
DESIGN_PATH = os.path.join(REPO, "config", "design_en_lexdec_blocks.yaml") if REPO else None


@pytest.fixture()
def design(monkeypatch):
    # The design names its item tables relative to the repository root, which is where
    # the pipeline runs; pytest runs from python_workflow, so the tests that load those
    # tables need the same working directory.
    monkeypatch.chdir(REPO)
    with open(DESIGN_PATH, encoding="utf-8") as h:
        return yaml.safe_load(h)


def _main(n=8):
    return pd.DataFrame({
        "item": list(range(1, n + 1)), "set": list(range(1, n + 1)),
        "condition": ["word", "pseudoword"] * (n // 2),
        "target": ["w%02d" % i for i in range(1, n + 1)],
        "answer": ["f", "j"] * (n // 2),
        "list": 1, "trial": list(range(1, n + 1)),
    })


def test_a_design_without_blocks_is_untouched(schema):
    stim = _main()
    out = add_blocks(stim, {"name": "x"}, schema)
    assert out["report"] is None
    # Not even a block column: adding this feature must move no existing artefact.
    assert "block" not in out["presented"].columns
    assert out["presented"].equals(stim)


@pytest.mark.skipif(REPO is None, reason="repository design absent")
def test_practice_comes_first_and_fillers_interleave(design, schema):
    out = add_blocks(_main(), design, schema)
    order = list(out["presented"].sort_values("trial")["block"])
    first_main = order.index(BLOCK_MAIN)
    assert set(order[:first_main]) == {"practice"}, "practice must be strictly first"
    filler = [i for i, b in enumerate(order) if b == "filler"]
    main = [i for i, b in enumerate(order) if b == BLOCK_MAIN]
    # Mixed through the main trials, not left as a trailing run.
    assert min(filler) < max(main) and max(filler) > min(main)


@pytest.mark.skipif(REPO is None, reason="repository design absent")
def test_block_sets_do_not_collide_with_the_main_ones(design, schema):
    """`set` is part of the key the trial-order shuffle hashes, so two rows sharing one
    would be ordered by a coin the package does not own."""
    out = add_blocks(_main(), design, schema)
    per_block = out["presented"].groupby("block")["set"].apply(set)
    assert not (per_block["practice"] & per_block[BLOCK_MAIN])
    assert not (per_block["filler"] & per_block[BLOCK_MAIN])
    assert not (per_block["practice"] & per_block["filler"])


@pytest.mark.skipif(REPO is None, reason="repository design absent")
def test_the_shuffle_key_columns_keep_their_integer_type(design, schema):
    """pandas promotes an integer column to float the moment a missing value enters it,
    and the shuffle formats an integer set as "3" but a float one as "3.0" -- which would
    change every digest and every trial order with nothing to signal it."""
    out = add_blocks(_main(), design, schema)["presented"]
    for col in ("set", "list", "trial"):
        assert str(out[col].dtype).startswith("int"), (col, out[col].dtype)


@pytest.mark.skipif(REPO is None, reason="repository design absent")
def test_every_block_appears_in_every_list(design, schema):
    stim = _main()
    stim["list"] = [1, 1, 1, 1, 2, 2, 2, 2]
    out = add_blocks(stim, design, schema)["presented"]
    for li, g in out.groupby("list"):
        assert set(g["block"]) == {"practice", "filler", BLOCK_MAIN}, li


@pytest.mark.skipif(REPO is None, reason="repository design absent")
def test_every_block_appears_in_every_version_of_a_resampled_design(design, schema):
    """Each replicate's copy of a list is a presentation version, run by its own
    participants, so each needs the practice block and the fillers. Added per list,
    their rows carried no replicate, and only replicate 1's version presented them.
    test-blocks.R pins the same order, which the seeded hash makes the same in both
    engines."""
    stim = _main()
    stim["trial"] = [1, 2, 3, 4] * 2
    stim["replicate"] = [1] * 4 + [2] * 4
    out = add_blocks(stim, design, schema)
    presented = out["presented"]
    assert str(presented["replicate"].dtype).startswith("int")
    assert sorted(set(zip(presented["replicate"], presented["list"], strict=True))) == [
        (1, 1), (2, 1)]
    for rep, g in presented.groupby("replicate"):
        assert list(g["trial"]) == list(range(1, 21)), rep
        assert list(g["block"][:8]) == ["practice"] * 8, rep
        assert g["block"].value_counts().to_dict() == {"practice": 8, "filler": 8,
                                                       BLOCK_MAIN: 4}, rep
        assert set(g.loc[g["block"] == BLOCK_MAIN, "target"]) == set(
            stim.loc[stim["replicate"] == rep, "target"]), rep
    assert list(presented.loc[presented["replicate"] == 2, "target"]) == [
        "plang", "light", "chair", "plost", "skirn", "clock", "frelt", "brave",
        "strunk", "candle", "vantle", "plimth", "w05", "tundra", "blorge", "w07", "w06",
        "marble", "bridge", "w08"]
    # The main block is counted per version, as the practice and the fillers are.
    assert [b["n_per_list"] for b in out["report"]["blocks"]] == [4, 8, 8]


@pytest.mark.skipif(REPO is None, reason="repository design absent")
def test_the_report_names_the_tables_and_their_checksums(design, schema):
    report = add_blocks(_main(), design, schema)["report"]
    assert report["analysed"] == BLOCK_MAIN
    by = {b["block"]: b for b in report["blocks"]}
    assert set(by) == {"main", "practice", "filler"}
    for name in ("practice", "filler"):
        assert len(by[name]["sha256"]) == 64
        assert by[name]["n_per_list"] == 8
    assert "interleaved" in by["filler"]["placement"]
    assert "before" in by["practice"]["placement"]


def test_a_block_without_a_path_is_refused(schema):
    with pytest.raises(ValueError, match="needs a `path`"):
        add_blocks(_main(), {"practice": {"n": 4}}, schema)


# One column of each kind the item tables hold, by its cells for two items.
CELLS = {"logical": ["TRUE", "FALSE"], "whole": ["100000", "7"],
         "decimal": ["0.0539", "33.6"], "text": ["yes", "n/a"], "blank": ["", ""]}


def _cells_table(tmp_path, kind):
    """An item table whose `extra` column is of one kind, or that has no such column."""
    rows = ["item,condition,target,extra", "1,word,house,%s", "2,pseudoword,blick,%s"]
    text = ("item,condition,target\n1,word,house\n2,pseudoword,blick\n" if kind == "none"
            else "\n".join(rows) % tuple(CELLS[kind]) + "\n")
    path = tmp_path / (kind + ".csv")
    path.write_text(text, encoding="utf-8")
    return str(path)


@pytest.mark.parametrize("block", ["practice", "fillers"])
def test_a_block_leaves_the_cells_of_every_row_as_they_are(block, schema, tmp_path):
    """Each row keeps the cells of its own table, whatever the other block holds.

    A block's column that is blank, or that the block lacks, turned a main TRUE/FALSE
    column into 1 and 0, and so did a numeric one. A text column beside whole numbers
    stopped this engine, and a decimal beside them lost its fraction. test-blocks.R
    asserts the same.
    """
    for main in CELLS:
        for other in [*CELLS, "none"]:
            stim = load_items(_cells_table(tmp_path, main), ["target"])
            stim["list"], stim["trial"] = 1, [1, 2]
            design = {"name": "x", "paradigm": "lexical_decision",
                      block: {"path": _cells_table(tmp_path, other)}}
            out = add_blocks(stim, design, schema)["presented"]
            for name, kind in (("main", main), (block.rstrip("s"), other)):
                rows = out[out["block"] == name].sort_values("set")
                assert [_readr_cell(v) for v in rows["extra"]] == CELLS.get(kind, ["", ""]), (
                    main, other, name)


# --- The feedback event and the per-block filter ------------------------------

def _feedback_design():
    return {"name": "f", "language": "english", "events": [
        {"type": "text", "content": "{target}", "duration_ms": 800},
        {"type": "response", "keys": ["f", "j"], "timeout_ms": 2000},
        {"type": "feedback", "answer": "answer", "duration_ms": 600,
         "blocks": ["practice"]},
    ]}


def test_the_feedback_event_renders_with_its_texts_and_restriction():
    rendered = render_events(_feedback_design()["events"], {}, 60)
    fb = rendered[-1]
    assert fb["type"] == "feedback"
    # `answer` names a loop-table column holding a KEY, so scoring needs no mapping.
    assert fb["answer"] == "answer"
    assert fb["ms"] == 600
    # A timeout is reported separately from a wrong key: on a timed task they mean
    # different things to a participant.
    assert fb["correct"] and fb["incorrect"] and fb["no_response"]
    assert fb["blocks"] == ["practice"]
    # An unrestricted event carries no filter at all, so nothing changes for designs
    # that do not use blocks.
    assert "blocks" not in rendered[0]


def test_block_reaches_the_loop_table():
    """The runners match an event's restriction against it and watch it for a block
    boundary, so it has to travel with the trials rather than stay in the stimuli file."""
    stim = _main()
    stim["block"] = "main"
    tab = loop_table(stim, _feedback_design()["events"])
    assert "block" in tab.columns
    # And it is absent when the design has no blocks, so no existing loop table changes.
    assert "block" not in loop_table(_main(), _feedback_design()["events"]).columns


def test_the_jspsych_export_carries_the_filter_and_the_break(schema, tmp_path):
    stim = _main()
    stim["block"] = ["practice"] * 4 + ["main"] * 4
    d = _feedback_design()
    out = export_jspsych(stim, d, schema, str(tmp_path), "fb")
    html = open(out, encoding="utf-8").read()
    assert '"blocks":["practice"]' in html
    assert "eventApplies" in html            # the per-trial filter
    assert "block_break" in html             # the boundary screen
    assert "lexsync_scored: trialUid" in html   # feedback finds ITS trial's response
    # The counter, not a "last scored row" search. A response event restricted to a
    # block leaves its trial with no scored row of its own, and the old lookup then
    # silently scored the previous trial's keypress.
    assert "lexsync_scored: true" not in html
    assert "const trialUid = ++trialCounter;" in html
    assert "{{" not in html


def test_the_page_shows_a_feedback_text_as_the_design_gives_it(schema, tmp_path):
    """The page fell back on lexsync's own text for an empty one, so feedback that only
    reports a timeout still said 'Incorrect'. test-blocks.R asserts the same, and
    test_jspsych_export.py runs the page."""
    d = _feedback_design()
    d["events"][-1].update(correct="", incorrect="")
    out = export_jspsych(_main(), d, schema, str(tmp_path), "fb")
    html = open(out, encoding="utf-8").read()
    assert '"correct":"","incorrect":"","no_response":"Too slow"' in html
    assert re.search(r"ev\.(no_response|correct|incorrect) *\|\|", html) is None


def test_a_missing_value_drops_the_key_rather_than_emitting_nan():
    """The regression that made the two engines' generated experiments differ.

    A design whose practice items carry an `answer` but whose main items do not leaves
    the main rows missing that value. This engine embedded a bare `NaN` into the JSON --
    which is not valid JSON at all -- while jsonlite dropped the key. Both now drop it,
    which is also the honest rendering: a trial with no correct answer has none.

    test-blocks.R pins the same behaviour on the R side.
    """
    from lexsync.scripting import _json_r
    assert _json_r({"a": 1, "b": float("nan")}) == '{"a":1}'
    assert _json_r({"a": 1, "b": None}) == '{"a":1}'
    assert _json_r([{"a": float("nan")}, {"a": 2}]) == '[{},{"a":2}]'
    # A present value is untouched, including a whole-number float (jsonlite drops the
    # fractional part, so 2.0 must serialise as 2).
    assert _json_r({"a": 2.0, "b": 2.5}) == '{"a":2,"b":2.5}'


def test_the_opensesame_emitter_writes_python_3():
    """str, not unicode: OpenSesame 3.3+ runs inline scripts in a Python 3 workspace and
    does not inject the Python 2 builtin, so the earlier spelling died with NameError on
    the first trial of any design using a feedback event or a blocks restriction. And
    var.get(name, None) is indistinguishable from no default in OpenSesame's var_store,
    which RAISES rather than yielding None.

    The block and the answer are text, so they come from the trial's row of the
    companion table, never from OpenSesame's variable store. The response is read
    without evaluation, and a timeout counts as no response in both versions. 4.x
    stores None and 3.3 the string 'None', and an evaluated read in 4.x turned None
    into 'None' as well, so a timeout was scored as a wrong key."""
    from lexsync.scripting import _osexp_event_block
    ev = render_events(_feedback_design()["events"], {}, 60)
    lines, _ = _osexp_event_block("ev_fb", ev[-1])
    txt = "\n".join(lines)
    assert "if _lexsync_row().get(u'block', u'main') in [u'practice']:" in txt
    assert "_want = str(_lexsync_row().get(u'answer', u'')).strip()" in txt
    assert "_got = var.get(u'response', u'', _eval=False)" in txt
    assert "if _got in (u'', u'None'):" in txt
    assert "unicode(" not in txt
    assert "var.get(u'response', None)" not in txt


def test_a_feedback_event_with_nothing_to_score_is_refused():
    ev = [{"type": "text", "content": "{target}", "duration_ms": 800},
          {"type": "feedback", "answer": "answer", "duration_ms": 600}]
    with pytest.raises(ValueError, match="no response or question event"):
        render_events(ev, {}, 60)
    ok = [ev[0], {"type": "response", "keys": ["f", "j"], "timeout_ms": 2000}, ev[1]]
    # With one, it renders. The response is collected from the text's onset, so the two
    # are one rendered event.
    assert [r["type"] for r in render_events(ok, {}, 60)] == ["text", "feedback"]


# --- The column a feedback event reads its answer from -------------------------

def _named_answer(column="key", **feedback):
    d = _feedback_design()
    d["events"][-1] = {"type": "feedback", "answer": column, "duration_ms": 600, **feedback}
    return d


def _keyed():
    """Trials whose correct keys stand in a column of the design's own."""
    stim = _main()
    stim["key"] = stim.pop("answer")
    return stim


def test_the_loop_table_carries_the_answer_column_a_feedback_event_names():
    """The generated experiments looked the column up in a loop table that left it out,
    so they called every key wrong. test-blocks.R asserts the same."""
    before = ["trial", "list", "set", "condition", "target"]
    tab = loop_table(_keyed(), _named_answer()["events"])
    assert list(tab.columns) == [*before, "key"]
    assert list(tab["key"]) == ["f", "j"] * 4
    # A column the table carries anyway keeps its place, and an event that names none
    # reads `answer`.
    for column in ("condition", "answer", None):
        tab = loop_table(_main(), _named_answer(column)["events"])
        assert list(tab.columns) == [*before, "answer"]


def test_the_loop_table_carries_the_answers_a_feedback_event_reads_as_text():
    """Number keys beside a key such as `space` made the R page hold "1" and this one 1.
    test-blocks.R asserts the same."""
    stim = _keyed()
    stim["key"] = [1, 2, "1", "space", 1.0, True, None, 0.5]
    tab = loop_table(stim, _named_answer()["events"])
    assert list(tab["key"]) == ["1", "2", "1", "space", "1", "TRUE", None, "0.5"]
    stim["key"] = [1.0, 2.0, 1.0, 2.0, 1.0, 2.0, float("nan"), 0.5]
    tab = loop_table(stim, _named_answer()["events"])
    assert list(tab["key"]) == ["1", "2", "1", "2", "1", "2", None, "0.5"]
    # A column the experiments read for another purpose keeps its numbers.
    tab = loop_table(_keyed(), _named_answer("set")["events"])
    assert pd.api.types.is_numeric_dtype(tab["set"])


def test_a_feedback_event_naming_a_column_the_trials_lack_is_refused():
    message = ("lexsync: event 3 is a feedback event that reads its answer from 'kye', a "
               "column the trials do not have.")
    with pytest.raises(ValueError, match=re.escape(message)):
        loop_table(_keyed(), _named_answer("kye")["events"])
    # Feedback that only reports a timeout needs no answer, so a design that names no
    # column is not refused.
    assert "answer" not in loop_table(_keyed(), _named_answer(None)["events"])


def test_trials_without_an_answer_are_noted_for_the_feedback_they_get():
    note = ("lexsync: event 3 is a feedback event, and %d of its trial(s) have no answer in "
            "'%s', so it calls any key pressed there incorrect.")
    assert _feedback_notes(_main(), _feedback_design()) == []
    assert _feedback_notes(_keyed(), _named_answer()) == []
    assert _feedback_notes(_keyed(), _named_answer(None)) == [note % (8, "answer")]
    # Only the trials of the event's own blocks count, and a blank cell is no answer.
    stim = _keyed()
    stim["block"] = ["practice"] * 2 + ["main"] * 6
    stim["key"] = ["f", " ", *[None] * 6]
    assert _feedback_notes(stim, _named_answer(blocks=["practice"])) == [note % (1, "key")]
    assert _feedback_notes(stim, _named_answer(blocks="practice")) == [note % (1, "key")]
    assert _feedback_notes(stim, _named_answer()) == [note % (7, "key")]
    # Nothing to note when the two verdicts read alike, as in feedback for timeouts only.
    for text in ("", " "):
        assert _feedback_notes(stim, _named_answer(correct=text, incorrect=text)) == []
