"""Balance-aware list assignment (`counterbalance.optimise`).

The factorial recipe deals item sets to lists by rank, which balances nothing: any
dimension that varies smoothly across set ids is dealt out unevenly, and where each
list goes to a different group of participants that unevenness is confounded with the
group. `balance_lists` searches for an assignment whose lists are equated instead.

Two properties have to hold, and each is pinned here.

The search must be identical in the two engines, so the objective is all-integer.
Cohen's d was measured to differ between R and Python by around 3e-16, which at nine
decimal places leaves roughly a one-in-three chance over a full run of a candidate
comparison resolving differently -- and the failure would be silent and total,
different words rather than different last bits. The assignment asserted below is
pinned character for character against test-balance.R.

It must be off by default. Switching it on changes which items a participant sees, so
a design that does not ask for it has to be unaffected.

test-balance.R asserts the same properties.
"""
import copy
import re

import pandas as pd
import pytest
from helper_repo import repo_path

from lexsync.counterbalancing import (
    _quantise_dim,
    balance_lists,
    counterbalance,
    counterbalance_factorial,
)

SCHEMA = {"seed": 2026}


def mk(n_sets=16):
    """Sets whose properties vary smoothly with set id, which is the case the rank
    deal handles worst: it hands every Nth set to the same list."""
    s = [i for i in range(1, n_sets + 1) for _ in range(2)]
    return pd.DataFrame({
        "word": ["w%03d%s" % (si, c) for si, c in zip(s, ["a", "b"] * n_sets, strict=True)],
        "set": s,
        "condition": ["hi", "lo"] * n_sets,
        "frequency": [2.0 + 0.31 * si for si in s],
        "length": [12 - (si % 7) for si in s],
        "old20": [1.0 + 0.07 * ((si * 5) % 11) for si in s],
    })


DESIGN = {"name": "b", "language": "english",
          "match_on": ["frequency", "length", "old20"],
          "counterbalance": {"lists": 4, "optimise": True}}


def _spread(stim, assign, dim):
    tot = {}
    for a, v in zip(assign, stim[dim], strict=True):
        tot[a] = tot.get(a, 0) + v
    return max(tot.values()) - min(tot.values())


def test_the_assignment_is_pinned_across_engines():
    res = balance_lists(mk(), DESIGN, SCHEMA)
    assert list(res["list_of_set"].values()) == [1, 2, 3, 4, 3, 2, 1, 4,
                                                 4, 3, 2, 4, 1, 2, 3, 1]
    assert res["report"]["cost_before"] == 88128
    assert res["report"]["cost_after"] == 33440
    assert res["report"]["n_swaps"] == 3
    assert res["report"]["max_passes_reached"] is False
    # Integers, not floats: a float cost is what would let the engines diverge.
    assert isinstance(res["report"]["cost_before"], int)
    assert isinstance(res["report"]["cost_after"], int)


def test_every_balanced_dimension_improves_on_the_rank_deal():
    stim = mk()
    res = balance_lists(stim, DESIGN, SCHEMA)
    sets = sorted(stim["set"].unique())
    deal = {s: (i % 4) + 1 for i, s in enumerate(sets)}
    before = [deal[s] for s in stim["set"]]
    after = [res["list_of_set"][s] for s in stim["set"]]
    for dim in ("frequency", "length", "old20"):
        assert _spread(stim, after, dim) < _spread(stim, before, dim), dim


def test_the_search_is_repeatable_and_preserves_list_sizes():
    a = balance_lists(mk(), DESIGN, SCHEMA)["list_of_set"]
    b = balance_lists(mk(), DESIGN, SCHEMA)["list_of_set"]
    assert a == b
    sizes = {}
    for v in a.values():
        sizes[v] = sizes.get(v, 0) + 1
    # A swap exchanges one set for another, so the rank deal's sizes are invariant.
    assert sorted(sizes.values()) == [4, 4, 4, 4]


def test_the_cost_never_increases():
    res = balance_lists(mk(), DESIGN, SCHEMA)
    assert res["report"]["cost_after"] <= res["report"]["cost_before"]


def test_optimise_is_refused_where_it_does_not_apply():
    # A Latin square already puts every item in every list, so there is nothing to
    # balance; saying so beats silently doing nothing.
    with pytest.raises(ValueError, match="Latin-square"):
        balance_lists(mk(), {"paradigm": "priming", "match_on": ["frequency"],
                             "counterbalance": {"lists": 2}}, SCHEMA)
    with pytest.raises(ValueError, match="2 or more"):
        balance_lists(mk(), {"match_on": ["frequency"],
                             "counterbalance": {"lists": 1}}, SCHEMA)
    with pytest.raises(ValueError, match="no dimensions to balance"):
        balance_lists(mk(), {"counterbalance": {"lists": 2}}, SCHEMA)
    with pytest.raises(ValueError, match="do not have: 'nope'"):
        balance_lists(mk(), {"match_on": ["nope"],
                             "counterbalance": {"lists": 2}}, SCHEMA)


def test_a_missing_dimension_value_is_refused():
    # Treating a missing value as zero would bias the objective silently.
    bad = mk()
    bad.loc[2, "frequency"] = float("nan")
    with pytest.raises(ValueError, match="missing values"):
        balance_lists(bad, DESIGN, SCHEMA)
    # The same holds in a column whose numbers are text.
    bad["frequency"] = [None if v != v else str(v) for v in bad["frequency"]]
    with pytest.raises(ValueError, match="missing values"):
        balance_lists(bad, DESIGN, SCHEMA)


@pytest.mark.parametrize("scale", ["mean", "mad"])
def test_a_balance_dimension_that_holds_text_is_refused_by_name(scale):
    """One cell such as 'n/a' stopped this engine with a float conversion error and the R
    engine with 'missing value where TRUE/FALSE needed', and neither named the column.
    test-balance.R asserts the same."""
    design = dict(DESIGN, counterbalance={"lists": 4, "optimise": True, "scale": scale})
    bad = mk()
    bad["frequency"] = [str(v) for v in bad["frequency"]]
    bad.loc[2, "frequency"] = "n/a"
    message = ("lexsync: column 'frequency' is needed as numbers, but it holds the text 'n/a'. "
               "Write every value as a plain number and leave a missing one empty.")
    with pytest.raises(ValueError, match=re.escape(message)):
        balance_lists(bad, design, SCHEMA)
    # A column that another item's cell left as text balances as its numbers do, when the
    # stimuli hold no such cell.
    want = balance_lists(mk(), design, SCHEMA)["list_of_set"]
    text = mk()
    written = pd.Series(["%.2f" % v for v in text["frequency"]])
    # Padded numbers were refused.
    for cells in (written, written.astype("category"), " " + written + " "):
        text["frequency"] = cells
        assert balance_lists(text, design, SCHEMA)["list_of_set"] == want


def test_balance_on_defaults_to_match_on():
    explicit = dict(DESIGN)
    explicit["counterbalance"] = {"lists": 4, "optimise": True,
                                  "balance_on": ["frequency", "length", "old20"]}
    assert (balance_lists(mk(), explicit, SCHEMA)["list_of_set"]
            == balance_lists(mk(), DESIGN, SCHEMA)["list_of_set"])


def test_counterbalance_uses_the_supplied_assignment():
    stim = mk()
    res = balance_lists(stim, DESIGN, SCHEMA)
    out = counterbalance(stim, DESIGN, SCHEMA, res["list_of_set"])
    for s, l in zip(out["set"], out["list"], strict=True):
        assert l == res["list_of_set"][s]


def test_an_assignment_that_misses_a_set_is_an_error():
    # Silently defaulting the uncovered sets to list 1 would unbalance the very thing
    # the caller asked to balance.
    stim = mk()
    partial = {s: 1 for s in sorted(stim["set"].unique())[:-1]}
    with pytest.raises(ValueError, match="does not cover set"):
        counterbalance_factorial(stim, DESIGN, SCHEMA, partial)


def test_a_design_without_optimise_is_dealt_by_rank():
    # The default must be untouched: enabling the optimiser changes which items a
    # participant sees, so it cannot happen to a design on upgrade.
    stim = mk()
    plain = {"name": "b", "language": "english", "match_on": ["frequency"],
             "counterbalance": {"lists": 4}}
    out = counterbalance(stim, plain, SCHEMA)
    sets = sorted(stim["set"].unique())
    deal = {s: (i % 4) + 1 for i, s in enumerate(sets)}
    for s, l in zip(out["set"], out["list"], strict=True):
        assert l == deal[s]


# ---- counterbalance.scale ---------------------------------------------------
#
# The mean scale divides each dimension by its mean, so a dimension's weight in the
# objective is proportional to SD / mean and depends on where its scale starts. On
# en_balanced_lists, Zipf frequency (SD / mean 0.17) counts for least, and writing it
# as Zipf - 3 moves 22 of the 40 sets to another list. The mad scale quantises each
# dimension's deviations from its mean in units of its mean absolute deviation, which a
# constant shift on the hundredths grid leaves exactly as they were.

EN_BALANCED = {"name": "en_balanced_lists", "language": "english",
               "match_on": ["length", "n_density", "old20"],
               "counterbalance": {"lists": 4, "optimise": True,
                                  "balance_on": ["length", "n_density", "old20",
                                                 "frequency"]}}

MEAN_COST_UNIT = ("summed absolute deviation of each list's dimension total from its "
                  "fair share, in milli-units of the dimension's mean, scaled by the "
                  "number of item sets")


def _en_balanced_stimuli():
    """The committed en_balanced_lists stimuli, whose `list` column the default scale
    dealt."""
    return pd.read_csv(repo_path("output", "stimuli",
                                 "en_balanced_lists_english_stimuli_R.csv"))


def _with_scale(design, scale):
    out = copy.deepcopy(design)
    out["counterbalance"]["scale"] = scale
    return out


def _shifted(stim):
    """Zipf - 3, a quarter added to OLD20 and two letters off every length: shifts
    that are exact on the hundredths grid."""
    out = stim.copy()
    out["frequency"] = out["frequency"] - 3.0
    out["old20"] = out["old20"] + 0.25
    out["length"] = out["length"] - 2
    return out


def test_under_mad_shifting_a_scale_moves_no_set():
    stim = _en_balanced_stimuli()
    mad = _with_scale(EN_BALANCED, "mad")
    assert (balance_lists(_shifted(stim), mad, SCHEMA)["list_of_set"]
            == balance_lists(stim, mad, SCHEMA)["list_of_set"])
    # The same shifts move sets under the mean scale, which is what mad is for.
    assert (balance_lists(_shifted(stim), EN_BALANCED, SCHEMA)["list_of_set"]
            != balance_lists(stim, EN_BALANCED, SCHEMA)["list_of_set"])


def test_the_engines_agree_on_en_balanced_lists_under_mad():
    # Pinned character for character in test-balance.R.
    res = balance_lists(_en_balanced_stimuli(), _with_scale(EN_BALANCED, "mad"), SCHEMA)
    assert ("".join(str(v) for v in res["list_of_set"].values())
            == "4434123412113234223122143432123411341324")
    assert res["report"]["cost_before"] == 435405140
    assert res["report"]["cost_after"] == 22133820
    assert res["report"]["n_swaps"] == 8
    assert res["report"]["scale"] == "mad"
    assert res["report"]["cost_unit"] == (
        "summed absolute deviation of each list's dimension total from its fair share, "
        "in hundred-thousandths of the dimension's mean absolute deviation about its "
        "mean, scaled by the number of item sets")


def test_the_default_scale_reproduces_the_shipped_lists():
    # Running studies keep their lists: the default, and `mean` named explicitly,
    # deal the committed stimuli exactly as they were dealt, and the report reads as
    # it did.
    stim = _en_balanced_stimuli()
    shipped = {int(s): int(l) for s, l in zip(stim["set"], stim["list"], strict=True)}
    for design in (EN_BALANCED, _with_scale(EN_BALANCED, "mean")):
        res = balance_lists(stim, design, SCHEMA)
        assert res["list_of_set"] == shipped
        assert "scale" not in res["report"]
        assert res["report"]["cost_unit"] == MEAN_COST_UNIT


def test_the_mad_quantiser_arithmetic_is_pinned_across_engines():
    # 0.125 is a tie on the hundredths grid and rounds away from zero. The shared
    # rounder rounds the scaled double: 2.675 is stored a hair below 2.675 but scales
    # to exactly 267.5 and rounds up, and 1.005 scales to 100.49999999999999 and rounds
    # down. The hundredths sum to -59, so the integer mean is the floor, -8, where
    # truncation would give -7. Pinned identically in test-balance.R.
    vals = [-1.5, 0.25, -0.02, 0.125, -0.125, 2.675, 1.005, -3.0]
    assert _quantise_dim(vals, "x", "mad") == [-129090, 30000, 5454, 19090, -4545,
                                               250909, 98181, -265454]
    # A dimension that does not vary contributes nothing, and its unit floors at 1.
    assert _quantise_dim([4, 4, 4], "x", "mad") == [0, 0, 0]
    with pytest.raises(ValueError, match="missing values"):
        _quantise_dim([1.0, float("nan")], "x", "mad")
    for big in (1e10, float("inf")):
        with pytest.raises(ValueError, match="too large to balance on"):
            _quantise_dim([1.0, big], "x", "mad")


def test_an_unknown_scale_is_refused():
    with pytest.raises(ValueError, match=re.escape(
            "lexsync: unknown counterbalance.scale 'range'. Known scales: mean, mad.")):
        balance_lists(mk(), _with_scale(DESIGN, "range"), SCHEMA)


def test_the_datasheet_names_the_scale(schema):
    from lexsync.datasheet import build_datasheet, methods_paragraph, render_datasheet_md
    stim = mk()
    texts = {}
    for scale in ("mean", "mad"):
        design = _with_scale(DESIGN, scale)
        res = balance_lists(stim, design, SCHEMA)
        ds = build_datasheet(design, schema, None,
                             counterbalance(stim, design, SCHEMA, res["list_of_set"]),
                             "x.csv", {"stimuli": None, "experiments": {}}, 2026,
                             balance=res["report"])
        texts[scale] = (ds["counterbalancing"]["optimise"], methods_paragraph(ds),
                        render_datasheet_md(ds))
    record, methods, md = texts["mad"]
    assert record["scale"] == "mad"
    assert ("by a deterministic integer search on each dimension's deviations from its "
            "mean, in units of its mean absolute deviation (") in methods
    assert "- **Cost unit:** " + record["cost_unit"] in md
    # The default's sentence and record read as they did before the option existed.
    record, methods, md = texts["mean"]
    assert "scale" not in record
    assert "by a deterministic integer search (" in methods
    assert "- **Cost unit:** " + MEAN_COST_UNIT in md
