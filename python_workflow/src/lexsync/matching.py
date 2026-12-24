"""The multidimensional constraint-matching engine.

Mirrors R_workflow/R/matching.R exactly: a per-dimension tolerance pre-filter
followed by standardised nearest-neighbour assignment with a stable tie-break.
The same standardisation (sample SD), the same even-spread anchor selection and
the same tie-break order are used as in R, so the two engines return matching
selections from identical input.

Cross-engine determinism. ``standardised_euclidean`` (the default) and ``joint``
use no floating-point operation whose last bit differs across
platforms, so the R and Python engines select byte-identical stimuli. The
optional ``mahalanobis`` and ``optimal`` methods are the exception. The last bits
of the inverse of the pool's correlation matrix depend on the LAPACK build behind
the matrix inverse, which can differ between R and NumPy. The two
linear-assignment solvers are given the same costs, rounded to nine decimal
places, but can choose differently among assignments of equal cost. The two
engines therefore agree closely but are not guaranteed byte-for-byte on those two
methods.
"""
from __future__ import annotations

import hashlib

import numpy as np
import pandas as pd

# The z-scoring centre and scale go through the reproducible reductions, not numpy's.
# The difference would not change a selection, for a structural reason: a distance
# is computed between z-VECTORS, so a shift in the centre cancels in the difference, a
# change of scale is a monotone rescaling that cannot reorder candidates, and the
# distances are rounded to nine places on top of that. That argument is weaker than
# identity by construction, which is what the package claims.
from .design import (
    N_DEFAULT_CONTINUOUS,
    N_DEFAULT_MATCHED,
    _check_n_sets,
    _require_match_on,
    _resolve_n,
    _resolve_tolerance_k,
)
from .io_utils import _exact_mean, _exact_sd, _round_dp_vec
from .querying import _require_number_cells, build_pool

# Fixed order, as documented in schema.yaml; not sorted(), because the R mirror's
# sort() on character vectors is locale-collated and the two error messages must agree.
_KNOWN_METHODS = ("standardised_euclidean", "joint", "mahalanobis", "optimal")

# Candidate cap for the pairwise (joint, optimal) matchers. The datasheet reports
# whether the cap fired, so the literal lives in one place per engine.
# Must stay identical to .PAIRWISE_CAP in R_workflow/R/matching.R.
PAIRWISE_CAP = 1200

# The salt of the keyed tie-break, fixed and versioned. It is independent of the
# schema seed, which keys the trial order. A tie key built on the seed would change the
# items whenever a cohort's order was re-randomised, and would let re-seeding shop
# among equally matched sets. Must stay identical to .TIE_SALT in
# R_workflow/R/matching.R.
TIE_SALT = "lexsync-tie-v1"


def _resolve_policy(design, schema, key, default, known):
    """Resolve a matching policy with a design-over-schema-over-default cascade.

    Mirrors how tolerance_k is resolved. Must stay identical to .resolve_policy
    in R_workflow/R/matching.R.
    """
    val = ((design.get("matching") or {}).get(key)
           or (schema.get("matching") or {}).get(key) or default)
    if val not in known:
        raise ValueError(f"lexsync: unknown {key} policy '{val}'. "
                         f"Known policies: {', '.join(known)}.")
    return val


def _resolve_tie_break(design, schema):
    """The rule that breaks exact ties between equally close candidates.

    Read like the other matching policies, design over schema over default. `hash`,
    the default, gives a tie to the smaller tie key (see _tie_keys), and `bytes` to the
    spelling that sorts first, as lexsync 0.1 did, which reproduces its selections.
    Must stay identical to .resolve_tie_break in R_workflow/R/matching.R.
    """
    return _resolve_policy(design, schema, "tie_break", "hash", ("hash", "bytes"))


def _tie_keys(words) -> list:
    """The tie key of each word: the lower-case hex SHA-256 of the salt, a bar and the
    word, in UTF-8.

    A digest favours no part of the alphabet, and hex digits compare the same way as
    strings in both engines. Must stay identical to .tie_keys in R_workflow/R/matching.R.
    """
    return [hashlib.sha256((TIE_SALT + "|" + w).encode("utf-8")).hexdigest() for w in words]


def _tie_sort_keys(words, tie_break) -> list:
    """What orders an exact tie between candidates: the word's UTF-8 bytes under
    `bytes` and its tie key under `hash`, one per candidate."""
    if tie_break == "hash":
        return _tie_keys(words)
    return [w.encode("utf-8") for w in words]


def _check_shortfall(realised, n, policy, continuous=False):
    """Refuse a selection smaller than the design requested, unless allowed.

    A smaller set changes the design that was planned, so it needs the design's
    consent. Under ``shortfall: allow``, the datasheet records the items each condition
    holds, and the Methods text states them beside the request. Must stay identical to
    .check_shortfall in R_workflow/R/matching.R.
    """
    if realised >= n or policy == "allow":
        return
    if continuous:
        raise ValueError(f"lexsync: {n} items were requested but only {realised} could be "
                         f"selected; widen the pool or lower n_per_condition, or set "
                         f"matching: shortfall: allow to accept a smaller set.")
    raise ValueError(f"lexsync: {n} sets per condition were requested but only {realised} "
                     f"could be selected; widen pool_filters/define_by or lower "
                     f"n_per_condition, or set matching: shortfall: allow to accept a "
                     f"smaller set.")


def _assert_distinct_words(out):
    """A word selected for two conditions is a confound, not a match.

    The anchored and joint paths prevent it structurally; the optimal path can
    only be steered away by a finite penalty, so the invariant is asserted on
    every path's output. A word repeated within one condition breaks the no-reuse
    rule every method keeps, so it is reported as an internal error of the matcher.
    Must stay identical to .assert_distinct_words in R_workflow/R/matching.R.
    """
    for cond in dict.fromkeys(out["condition"]):
        words = out.loc[out["condition"] == cond, "word"]
        repeated = words[words.duplicated()]
        if len(repeated):
            raise ValueError(f"lexsync: internal error: condition '{cond}' selected the "
                             f"word '{repeated.iloc[0]}' more than once; please report "
                             f"this.")
    dup = out["word"][out["word"].duplicated()]
    if len(dup):
        raise ValueError(f"lexsync: overlapping conditions selected the word "
                         f"'{dup.iloc[0]}' in more than one condition; make the "
                         f"conditions disjoint or lower n_per_condition.")


def _attach_audit(out, relaxations, incomplete, windows=None):
    """Record the relaxed windows and the excluded candidates on the result.

    The pipeline reads the record immediately after the call, before any reshaping
    can lose it. A selection with nothing to record carries no audit at all, as
    before. pandas carries attrs through a row subset, and through pd.concat when
    every part holds the same. R keeps attributes through a row subset, and rbind
    keeps its first part's. An audit already on the pool would therefore reach the
    result as if this selection had made it, so both engines clear it here first.
    ``windows`` (the continuous selector's) are recorded as ``control_windows``, one
    ``{dimension, low, high, pool_sd}`` per control, for the realised-control report.
    Must stay identical to .attach_audit in R_workflow/R/matching.R.
    """
    out.attrs.pop("audit", None)
    audit = {}
    if relaxations:
        audit["window_relaxations"] = relaxations
    if incomplete:
        audit["incomplete_dropped"] = incomplete
    if windows:
        audit["control_windows"] = windows
    if audit:
        out.attrs["audit"] = audit
    return out


def _zmat(df: pd.DataFrame, match_on, center, scale) -> np.ndarray:
    m = df[match_on].to_numpy(dtype=float)
    return (m - center) / scale


def _exact_colmeans(z):
    """Column means for the overlap-cap centroid, through the compensated reduction
    rather than numpy's. The cap decides which candidates survive into matching, and it
    fires for the shipped en_ndensity and es_ndensity designs, so a centroid that
    differs in the last bits between engines is a selection difference waiting to
    happen, not a rounding curiosity. Mirrors .exact_colmeans in matching.R."""
    return np.array([_exact_mean(z[:, j]) for j in range(z.shape[1])], dtype=float)


def _cap_to_overlap(df, z, other_centroid, cap, keys=None):
    """Keep the `cap` rows nearest the other condition's centroid.

    A tie in distance goes to the earlier row, which in a lexicon sorted by bytes is
    the earlier spelling, or, when `keys` holds the rows' tie keys (tie_break: hash),
    to the smaller key. The kept rows stay in pool order and come back with their keys.
    Must stay identical to .cap_to_overlap in R_workflow/R/matching.R.
    """
    if len(df) <= cap:
        return df.reset_index(drop=True), z, keys
    d = _round_dp_vec(np.sqrt(((z - other_centroid) ** 2).sum(axis=1)), 9)
    if keys is None:
        order = sorted(range(len(df)), key=lambda i: (d[i], i))[:cap]
    else:
        order = sorted(range(len(df)), key=lambda i: (d[i], keys[i], i))[:cap]
    keep = sorted(order)
    return (df.iloc[keep].reset_index(drop=True), z[keep],
            None if keys is None else [keys[i] for i in keep])


def _in_tie_key_order(df, z, keys):
    """Put a capped subpool in the order of its tie keys under tie_break: hash.

    The pairwise matchers break a tie in cost by row position, so after this a row's
    position is the hash rank of its word. With no keys (tie_break: bytes) the pool
    order stands. Must stay identical to .tie_key_order in R_workflow/R/matching.R.
    """
    if keys is None:
        return df, z
    perm = sorted(range(len(df)), key=lambda i: (keys[i], i))
    return df.iloc[perm].reset_index(drop=True), z[perm]


def _match_joint(subpools, cond_names, match_on, center, scale, n, cap=PAIRWISE_CAP,
                 tie_break="bytes"):
    """Select the `n` best-matched pairs jointly across two conditions.

    Rather than fixing one condition and matching the other to it, this scores
    every cross-condition pair on the control dimensions and greedily takes the
    cheapest disjoint pairs. Only items with a good counterpart are kept, so the
    control dimensions are equated even when the manipulation is confounded with
    them (e.g. neighbourhood density with word length). Deterministic and
    identical to the R engine (rounded costs). Pairs of equal cost are taken in row
    order, which under `tie_break` "hash" is the hash rank of each word, and the same
    rule breaks ties at the cap.
    """
    s0 = subpools[0].reset_index(drop=True)
    s1 = subpools[1].reset_index(drop=True)
    if len(s0) == 0 or len(s1) == 0:
        raise ValueError("lexsync: a condition has no candidates for joint matching.")
    z0 = _zmat(s0, match_on, center, scale)
    z1 = _zmat(s1, match_on, center, scale)
    # Each candidate's tie key is computed once, here, and travels with its row.
    k0 = _tie_keys(s0["word"]) if tie_break == "hash" else None
    k1 = _tie_keys(s1["word"]) if tie_break == "hash" else None
    s0, z0, k0 = _cap_to_overlap(s0, z0, _exact_colmeans(z1), cap, k0)
    s1, z1, k1 = _cap_to_overlap(s1, z1, _exact_colmeans(z0), cap, k1)
    s0, z0 = _in_tie_key_order(s0, z0, k0)
    s1, z1 = _in_tie_key_order(s1, z1, k1)
    cost = _round_dp_vec(np.sqrt(((z0[:, None, :] - z1[None, :, :]) ** 2).sum(axis=2)), 9)
    m0, m1 = cost.shape
    rows = np.repeat(np.arange(m0), m1)
    cols = np.tile(np.arange(m1), m0)
    order = np.lexsort((cols, rows, cost.ravel()))   # by cost, then row, then col
    w0 = s0["word"].to_numpy()
    w1 = s1["word"].to_numpy()
    used0 = np.zeros(m0, dtype=bool)
    used1 = np.zeros(m1, dtype=bool)
    # Word-level tracking, as in the anchored matcher: overlapping condition
    # windows can put one word in both subpools, where its self-pair costs
    # exactly 0 and a mirrored re-pick (x with y, then y with x) would reuse
    # both words. For disjoint conditions no word appears twice, so these skips
    # never fire and the selection is unchanged.
    used_words: set = set()
    pi, pj = [], []
    for idx in order:
        i = int(rows[idx]); j = int(cols[idx])
        if used0[i] or used1[j]:
            continue
        if w0[i] == w1[j]:
            continue
        if w0[i] in used_words or w1[j] in used_words:
            continue
        used0[i] = True
        used1[j] = True
        used_words.add(w0[i])
        used_words.add(w1[j])
        pi.append(i)
        pj.append(j)
        if len(pi) >= n:
            break
    a = s0.iloc[pi].copy(); a["condition"] = cond_names[0]
    b = s1.iloc[pj].copy(); b["condition"] = cond_names[1]
    common = [c for c in a.columns if c in b.columns]
    out = pd.concat([a[common], b[common]], ignore_index=True)
    out["set"] = list(range(1, len(pi) + 1)) * 2
    return out


def _maha_metric(z_pool: np.ndarray, ridge: float = 1e-6) -> np.ndarray:
    """The metric matrix for Mahalanobis distance in standardised space.

    Returns the inverse of the pool's correlation matrix (the covariance of the
    z-scored dimensions), so the distance down-weights correlated dimensions
    instead of double-counting the variance they share (Rubin, 1980; Stuart,
    2010). The correlations are estimated from the pool rows complete on every
    matched dimension, and a pool with fewer than k + 2 such rows for k dimensions
    is refused. A small ridge keeps the matrix invertible when dimensions are
    nearly collinear. This inverse is a linear-algebra operation, so its last
    bits, and hence occasionally a matched item under a near-tie, may differ from
    the R engine (see the module note).
    """
    if z_pool.shape[1] == 1:
        return np.array([[1.0]])
    # np.corrcoef returns NaN for every pair involving a column with a missing
    # value, and zeroing that NaN would drop the dimension's whole row and column,
    # entering a partially covering norm in the distance as an independent term. The
    # rows complete on every dimension are the cases the matcher can score at all,
    # since match_stimuli excludes the others before it selects. Below k + 1 rows the
    # k-by-k sample correlation matrix is singular, and the guard asks for one row
    # more, so the metric never rests on the bare minimum.
    k = z_pool.shape[1]
    complete = z_pool[~np.isnan(z_pool).any(axis=1)]
    if len(complete) < k + 2:
        raise ValueError(f"lexsync: mahalanobis matching needs at least {k + 2} items "
                         f"complete on the matched dimensions to estimate their "
                         f"correlations, but the pool has {len(complete)}.")
    c = np.atleast_2d(np.corrcoef(complete, rowvar=False))
    # A constant dimension has no correlation to estimate, which corrcoef reports as
    # NaN, and zero is the right reading of it.
    # Must stay identical to .maha_metric in R_workflow/R/matching.R.
    c = np.nan_to_num(c, nan=0.0)
    np.fill_diagonal(c, 1.0)
    c = c + ridge * np.eye(c.shape[0])
    return np.linalg.inv(c)


def _in_tie_sort_order(df, z, keys):
    """Put a capped subpool in tie-break order: by tie key under tie_break: hash, and
    by the UTF-8 bytes of the word under bytes.

    Unlike _in_tie_key_order, this sorts under bytes as well, so the order does not
    depend on how the rows arrived. Must stay identical to .tie_sort_order in
    R_workflow/R/matching.R.
    """
    if keys is None:
        keys = _tie_sort_keys(df["word"], "bytes")
    perm = sorted(range(len(df)), key=lambda i: (keys[i], i))
    return df.iloc[perm].reset_index(drop=True), z[perm]


def _k_cardinality_pairs(cost, same, n):
    """The real pairs of the cheapest set of `n` pairs in `cost`, as row and column
    indices, leaving out any pair of a word with itself.

    Selecting n disjoint pairs at least total cost is the k-cardinality assignment
    problem, solved here by the padding transformation of Volgenant (2004). With
    n_e = min(n, m0, m1), the square problem of size N = m0 + m1 - n_e has N - m0 dummy
    rows and N - m1 dummy columns, so a solution pairs at least n_e real rows with real
    columns. A real row may go to a dummy column at no cost, and a dummy row to a real
    column likewise. Every dummy row paired with a dummy column costs `big`, and adding
    one would force a further real pair, so the optimum takes exactly n_e real pairs.
    `big` exceeds the summed cost of any n_e real pairs, so a self-pair, which costs
    `big` too, is used only when no n_e pairs exist without one. scipy's
    linear_sum_assignment and clue's solve_LSAP both reject Inf, so the penalty is
    finite. Must stay identical to .k_cardinality_pairs in R_workflow/R/matching.R.
    """
    from scipy.optimize import linear_sum_assignment
    m0, m1 = cost.shape
    n_e = min(n, m0, m1)
    big = n_e * float(cost.max()) + 1.0
    size = m0 + m1 - n_e
    padded = np.zeros((size, size))
    padded[:m0, :m1] = np.where(same, big, cost)
    padded[m0:, m1:] = big
    row_ind, col_ind = linear_sum_assignment(padded)
    real = (row_ind < m0) & (col_ind < m1)
    row_ind, col_ind = row_ind[real], col_ind[real]
    keep = ~same[row_ind, col_ind]
    return row_ind[keep], col_ind[keep]


def _match_optimal(subpools, cond_names, match_on, center, scale, n, cap=PAIRWISE_CAP,
                   tie_break="bytes"):
    """Optimal pairing for a two-condition design: the `n` pairs of least summed distance.

    Selecting n disjoint pairs from two pools at least total cost is the k-cardinality
    assignment problem. It is solved exactly by padding the cost matrix to a square
    assignment problem whose optimum uses exactly n real pairs (Volgenant, 2004).
    Greedy ``joint`` matching takes the cheapest disjoint pair at each step, so it can
    spend a hard item's only good counterpart on an item that had alternatives. Pair
    matching of every item in one condition is a different problem, for which optimal
    matching was no better than greedy at balancing the controls (Gu & Rosenbaum,
    1993).

    Both capped subpools are first put in tie-break order (see _in_tie_sort_order), so
    the solver's preferences among equal costs follow that order and not the spelling
    or the arrival order of the rows. Which of several equally cheap sets of pairs the
    solver returns differs between SciPy's ``linear_sum_assignment`` and
    ``clue::solve_LSAP``, so the two engines agree on the summed distance but not
    necessarily on the items. The pairs are numbered by cost, then by the tie-break
    rank of each word.

    When the conditions overlap, a word can sit in both subpools, and the solve may pair
    it with itself or use one pair in both directions (x with y and y with x). Those
    pairs are dropped, and the places left are filled by solving again over the words
    not yet used, until n pairs are found or no further pair exists. The selection is
    then no longer guaranteed to have the least summed distance. For disjoint
    conditions, one solve suffices.
    """
    s0 = subpools[0].reset_index(drop=True)
    s1 = subpools[1].reset_index(drop=True)
    if len(s0) == 0 or len(s1) == 0:
        raise ValueError("lexsync: a condition has no candidates for optimal matching.")
    z0 = _zmat(s0, match_on, center, scale)
    z1 = _zmat(s1, match_on, center, scale)
    k0 = _tie_keys(s0["word"]) if tie_break == "hash" else None
    k1 = _tie_keys(s1["word"]) if tie_break == "hash" else None
    s0, z0, k0 = _cap_to_overlap(s0, z0, _exact_colmeans(z1), cap, k0)
    s1, z1, k1 = _cap_to_overlap(s1, z1, _exact_colmeans(z0), cap, k1)
    s0, z0 = _in_tie_sort_order(s0, z0, k0)
    s1, z1 = _in_tie_sort_order(s1, z1, k1)
    cost = _round_dp_vec(np.sqrt(((z0[:, None, :] - z1[None, :, :]) ** 2).sum(axis=2)), 9)
    m0, m1 = cost.shape
    n_e = min(n, m0, m1)
    w0 = s0["word"].to_numpy()
    w1 = s1["word"].to_numpy()
    same = w0[:, None] == w1[None, :]
    # Each round solves over the words not yet used and keeps its pairs in order of
    # cost, skipping any that reuse a word. For disjoint conditions, no word appears
    # twice, so the first round keeps all n_e pairs. A round that keeps nothing ends
    # the search, and the caller's shortfall policy decides. Must stay identical to
    # match_optimal in R_workflow/R/matching.R.
    used_words: set = set()
    pi, pj = [], []
    while len(pi) < n_e:
        rows = np.array([i for i in range(m0) if w0[i] not in used_words], dtype=int)
        cols = np.array([j for j in range(m1) if w1[j] not in used_words], dtype=int)
        if len(rows) == 0 or len(cols) == 0:
            break
        r, c = _k_cardinality_pairs(cost[np.ix_(rows, cols)], same[np.ix_(rows, cols)],
                                    n_e - len(pi))
        ri, ci = rows[r], cols[c]
        pair_cost = cost[ri, ci]
        order = sorted(range(len(ri)), key=lambda t: (pair_cost[t], int(ri[t]), int(ci[t])))
        kept = 0
        for t in order:
            wi = w0[ri[t]]; wj = w1[ci[t]]
            if wi in used_words or wj in used_words:
                continue
            used_words.add(wi)
            used_words.add(wj)
            pi.append(int(ri[t]))
            pj.append(int(ci[t]))
            kept += 1
            if len(pi) >= n_e:
                break
        if kept == 0:
            break
    # A later round can find pairs cheaper than an earlier round's, so the sets are
    # numbered over all rounds together.
    final = sorted(range(len(pi)), key=lambda t: (cost[pi[t], pj[t]], pi[t], pj[t]))
    pi = [pi[t] for t in final]
    pj = [pj[t] for t in final]
    a = s0.iloc[pi].copy(); a["condition"] = cond_names[0]
    b = s1.iloc[pj].copy(); b["condition"] = cond_names[1]
    common = [c for c in a.columns if c in b.columns]
    out = pd.concat([a[common], b[common]], ignore_index=True)
    out["set"] = list(range(1, len(pi) + 1)) * 2
    return out


def match_stimuli(pool: pd.DataFrame, design: dict, schema: dict, verbose: bool = False) -> pd.DataFrame:
    """Match stimuli across conditions on the ``match_on`` dimensions.

    Two policies, each read from the design's ``matching`` block with the schema as
    fallback, govern a selection that cannot be made in full. Under ``shortfall``,
    ``"error"``, the default, refuses to return fewer sets than requested, and
    ``"allow"`` accepts fewer. Under ``on_insufficient_tolerance``, ``"relax"``, the
    default, widens an undersupplied tolerance window to the full condition subpool and
    records the relaxation in ``out.attrs["audit"]``, and ``"error"`` refuses instead.

    ``match_on`` must name at least one dimension, and a dimension that holds text is
    refused. The number of items per condition is ``n_per_condition``, or else
    ``n_per_cell``, or else 20, and must be a whole number of at least 1. A ``null``
    tolerance in the design deletes the schema's value for that dimension, which then
    takes k = 2.

    A candidate missing any ``match_on`` dimension cannot be scored, so every
    method excludes it before selecting, and the number excluded per condition is
    recorded in ``out.attrs["audit"]["incomplete_dropped"]``. The shortfall policy
    then applies to what remains, and a condition left with no complete candidate
    is refused.

    ``tie_break``, read in the same way, decides between candidates at exactly the same
    rounded distance, which integer dimensions make common: ``"hash"``, the default,
    prefers the smaller SHA-256 of ``TIE_SALT``, a bar and the word, which favours no
    part of the alphabet, and ``"bytes"`` prefers the spelling that sorts first and
    reproduces lexsync 0.1. The rule also orders the tied pairs of ``joint`` and
    ``optimal`` and the tied rows at their candidate cap. The anchor's even spread
    keeps its byte-order tie-break under both rules.

    ``matching.method``, read in the same way and ``standardised_euclidean`` by
    default, is one of ``standardised_euclidean``, ``joint``, ``mahalanobis`` and
    ``optimal`` (see the guide Matching and designs). ``joint`` and ``optimal`` need
    exactly two conditions, and any other method name raises ValueError. ``verbose``
    prints how many candidates each condition drops for a missing dimension, an anchor
    condition that yields fewer items than requested and each tolerance window relaxed.

    Returns the selected rows of ``pool`` with a ``condition`` column and a ``set``
    column that numbers the matched sets from 1, each condition holding one row per
    set, with ``attrs["audit"]`` when a window was relaxed or a candidate dropped.
    """
    conditions = design.get("conditions")
    if not conditions:
        # Without this, the anchor lookup below dies with a KeyError here and a
        # bare subscript error in R, two different messages for the same mistake.
        raise ValueError("lexsync: the design has no conditions; a matched design "
                         "needs a conditions list.")
    # Refused here as well as in validate_design, for a direct call: without a
    # dimension every distance is zero and the tie-break alone would pick the words.
    match_on = _require_match_on(design)
    n = _resolve_n(design, N_DEFAULT_MATCHED)
    # Tolerance window k per dimension (window = anchor mean +/- k * SD). A design
    # may override the schema defaults per dimension, e.g. to reproduce a published
    # study's exact windows (Gonzalez Alonso et al. used SD/9 for frequency).
    tol_k = _resolve_tolerance_k(design, schema)
    shortfall = _resolve_policy(design, schema, "shortfall", "error", ("error", "allow"))
    on_tol = _resolve_policy(design, schema, "on_insufficient_tolerance", "relax",
                             ("relax", "error"))
    tie_break = _resolve_tie_break(design, schema)

    for d in match_on:
        if d not in pool.columns:
            raise ValueError(f"lexsync: dimension '{d}' is absent from the pool.")
        _require_number_cells(pool[d], d)
        k = tol_k.get(d, 2)
        if isinstance(k, (int, float)) and k < 0:
            # A negative k inverts the window (upper bound below the lower), which
            # empties the candidate set and silently relaxes to the full pool,
            # which is never intended.
            raise ValueError(f"lexsync: tolerance_k for dimension '{d}' is negative; "
                             f"tolerances must be zero or positive.")
    cnames = [c["name"] for c in conditions]
    dup_name = [x for x in cnames if cnames.count(x) > 1]
    if dup_name:
        raise ValueError(f"lexsync: condition name '{dup_name[0]}' appears more than "
                         f"once; condition names must be unique.")
    for c in conditions:
        for d in (c.get("define_by") or {}):
            # build_pool skips a column it does not recognise, so a misspelt
            # define_by key would silently hand the condition the whole pool as
            # its subpool and the manipulated contrast would vanish while
            # matching proceeds.
            if d not in pool.columns:
                raise ValueError(f"lexsync: dimension '{d}' in condition '{c['name']}' "
                                 f"is absent from the pool.")

    center = np.array([_exact_mean(pool[d].dropna()) for d in match_on], dtype=float)
    scale = np.array([_exact_sd(pool[d].dropna()) for d in match_on], dtype=float)
    scale[np.isnan(scale) | (scale == 0)] = 1.0

    # .get, not ["define_by"]: a condition without define_by draws on the whole
    # pool, as the R engine's NULL does through build_pool.
    subpools = [build_pool(pool, c.get("define_by")) for c in conditions]
    cond_names = [c["name"] for c in conditions]

    method = ((design.get("matching") or {}).get("method")
              or (schema.get("matching") or {}).get("method") or "standardised_euclidean")
    if method not in _KNOWN_METHODS:
        raise ValueError(f"lexsync: unknown matching method '{method}'. "
                         f"Known methods: {', '.join(_KNOWN_METHODS)}.")
    if method in ("joint", "optimal") and len(conditions) != 2:
        # Both are pairwise matchers; falling back to the anchor matcher here would
        # make the datasheet's recorded method differ from the one actually used.
        raise ValueError(f"lexsync: matching method '{method}' requires exactly two "
                         f"conditions, got {len(conditions)}.")

    # A candidate missing a matched dimension has no distance to any counterpart, so
    # the match would not decide what happens to it. The anchored path would pair such
    # an anchor with the first candidate in tie-break order, joint matching would take
    # it once the complete pairs ran out, and optimal matching would hand the missing
    # cost to a solver that refuses it. Every method therefore starts from the rows
    # complete on match_on, and the count excluded per condition goes into the audit
    # for the run log and the datasheet.
    incomplete = []
    for i, sp in enumerate(subpools):
        complete = sp[match_on].notna().all(axis=1).to_numpy()
        n_drop = int((~complete).sum())
        if not n_drop:
            continue
        if not complete.any():
            raise ValueError(f"lexsync: condition '{cond_names[i]}' has no candidates "
                             f"complete on the matched dimensions ({n_drop} lacked a "
                             f"value).")
        if verbose:
            print(f"lexsync: dropped {n_drop} candidate(s) of condition "
                  f"'{cond_names[i]}' missing a matched dimension.")
        incomplete.append({"condition": cond_names[i], "n": n_drop})
        subpools[i] = sp[complete]

    if method == "joint" and len(conditions) == 2:
        out = _match_joint(subpools, cond_names, match_on, center, scale, n,
                           tie_break=tie_break)
        _check_shortfall(out["set"].nunique(), n, shortfall)
        _assert_distinct_words(out)
        return _attach_audit(out, [], incomplete)
    if method == "optimal" and len(conditions) == 2:
        out = _match_optimal(subpools, cond_names, match_on, center, scale, n,
                             tie_break=tie_break)
        _check_shortfall(out["set"].nunique(), n, shortfall)
        _assert_distinct_words(out)
        return _attach_audit(out, [], incomplete)
    # A covariance-aware metric for Mahalanobis matching (None -> plain Euclidean).
    metric = _maha_metric(_zmat(pool, match_on, center, scale)) if method == "mahalanobis" else None

    anchor_pool = subpools[0]
    if len(anchor_pool) == 0:
        raise ValueError(f"lexsync: anchor condition '{cond_names[0]}' has no candidates.")
    # An anchor without define_by orders by the default dimension, as the R
    # engine's names(NULL)[1] falls back to "frequency".
    ord_keys = list((conditions[0].get("define_by") or {}).keys())
    ord_dim = ord_keys[0] if ord_keys else "frequency"
    if ord_dim not in anchor_pool.columns:
        ord_dim = "frequency"
    anchor_pool = (anchor_pool.assign(_k=anchor_pool["word"].map(lambda w: w.encode("utf-8")))
                   .sort_values([ord_dim, "_k"], kind="mergesort").drop(columns="_k").reset_index(drop=True))
    n_take = min(n, len(anchor_pool))
    idx1 = np.unique(np.round(np.linspace(1, len(anchor_pool), n_take)).astype(int))
    anchor = anchor_pool.iloc[idx1 - 1].copy()
    anchor["condition"] = cond_names[0]
    n_take = len(anchor)
    _check_shortfall(n_take, n, shortfall)
    if verbose and n_take < n:
        print(f"lexsync: anchor condition '{cond_names[0]}' yields only {n_take} items; "
              f"n_per_condition is {n}.")
    z_anchor = _zmat(anchor, match_on, center, scale)

    win = {}
    for d in match_on:
        m = _exact_mean(anchor[d].dropna())
        s = _exact_sd(anchor[d].dropna())
        k = tol_k.get(d, 2)
        win[d] = (m - k * s, m + k * s)

    selected = [anchor]
    used_words = set(anchor["word"])
    relaxations = []

    for ci in range(1, len(conditions)):
        cname = cond_names[ci]
        cand = subpools[ci]
        cand = cand[~cand["word"].isin(used_words)]
        if len(cand) == 0:
            raise ValueError(f"lexsync: condition '{cname}' has no candidates left to match.")
        keep = np.ones(len(cand), dtype=bool)
        for d in match_on:
            col = cand[d].to_numpy()
            keep &= (col >= win[d][0]) & (col <= win[d][1])
        cand_f = cand[keep]
        if len(cand_f) < n_take:
            if on_tol == "error":
                raise ValueError(f"lexsync: condition '{cname}' has {len(cand_f)} candidates "
                                 f"within tolerance but {n_take} are needed; raise tolerance_k "
                                 f"or set matching: on_insufficient_tolerance: relax to widen "
                                 f"the window.")
            if verbose:
                print(f"lexsync: condition '{cname}' has {len(cand_f)} candidates within tolerance "
                      f"(< {n_take} needed); relaxing the window.")
            # The relaxation changes what "matched" means for this condition, so it
            # is recorded on the result for the run log and datasheet, where a
            # console message would leave no trace.
            relaxations.append({"condition": cname,
                                "n_within_tolerance": int(len(cand_f)),
                                "n_needed": int(n_take)})
            cand_f = cand
        if len(cand_f) < n_take:
            # The assignment below gives every anchor item an unused candidate, which
            # an exhausted pool cannot supply.
            raise ValueError(f"lexsync: condition '{cname}' has only {len(cand_f)} candidate(s) "
                             f"but {n_take} are needed; widen pool_filters/define_by or lower "
                             f"n_per_condition.")
        # The subpools hold only rows complete on match_on (see the exclusion above), so
        # this repeats the guard before it. It stays as the assignment's precondition: a
        # candidate whose distance is missing cannot be matched, so n_take complete
        # unused candidates must remain however the subpool was built.
        usable = int(cand_f[match_on].notna().all(axis=1).sum())
        if usable < n_take:
            raise ValueError(f"lexsync: condition '{cname}' has only {usable} usable candidate(s) "
                             f"complete on the matched dimensions but {n_take} are needed; widen "
                             f"pool_filters/define_by or lower n_per_condition.")
        cand_f = cand_f.reset_index(drop=True)
        z_cand = _zmat(cand_f, match_on, center, scale)
        # What breaks an exact tie, computed once per candidate (see _tie_sort_keys).
        tie_keys = _tie_sort_keys(cand_f["word"], tie_break)
        ids = cand_f["id"].to_numpy()
        used = np.zeros(len(cand_f), dtype=bool)
        pick = np.empty(n_take, dtype=int)
        for a in range(n_take):
            # Rounded to 9 dp through the shared rule so the stable tie-break below
            # is itself reproducible across R and Python. np.round would pair
            # numpy's scale-rint-unscale with R's decimal algorithm, a pairing
            # io_utils documents as disagreeing at boundaries. On the mahalanobis
            # path the inputs already differ in their last bits, so the absorber
            # must be the same function in both engines.
            delta = z_cand - z_anchor[a]
            if metric is None:
                dvec = _round_dp_vec(np.sqrt((delta ** 2).sum(axis=1)), 9)
            else:
                dvec = _round_dp_vec(np.sqrt(np.maximum((delta @ metric * delta).sum(axis=1), 0.0)), 9)
            # Only unused candidates compete. An infinite distance for a used one would
            # not be enough, because a missing distance ranks after infinity, so an
            # anchor without a value could re-pick a used candidate.
            free = np.flatnonzero(~used)
            # A NaN distance still ranks last, as R's order(na.last = TRUE) ranks it: a
            # bare min() over NaN keeps whichever row it saw first, which would make the
            # selection depend on pool row order and diverge from the R engine.
            nan_last = np.isnan(dvec)
            best = min(free,
                       key=lambda j: (bool(nan_last[j]), 0.0 if nan_last[j] else dvec[j],
                                      tie_keys[j], int(ids[j])))
            pick[a] = best
            used[best] = True
        sel = cand_f.iloc[pick].copy()
        sel["condition"] = cname
        used_words |= set(sel["word"])
        selected.append(sel)

    common = [c for c in selected[0].columns if all(c in s.columns for s in selected)]
    out = pd.concat([s[common] for s in selected], ignore_index=True)
    out["set"] = list(range(1, n_take + 1)) * len(conditions)
    _assert_distinct_words(out)
    return _attach_audit(out, relaxations, incomplete)


def select_continuous_stimuli(pool: pd.DataFrame, design: dict, schema: dict,
                              verbose: bool = False, key: str = "word",
                              label: str | None = "continuous",
                              renumber_sets: bool = True) -> pd.DataFrame:
    """Select a set spread over a continuous predictor, with windows on the controls.

    Instead of dichotomising the predictor into conditions and matching, items are
    spread evenly over the predictor's ranks in the pool, so the selection follows
    the pool's distribution of the predictor and does not cover its range evenly.
    The control dimensions are held within a tolerance band, which trims their
    tails without holding them constant, so read each control's correlation with
    the predictor in ``match_report_continuous`` before relying on it. Tightening
    ``tolerance_k`` does not reliably lower those correlations. The set is meant for
    analysis by regression or mixed models, not by contrasts between conditions, which
    avoids the loss of power and the selection artefacts of matched dichotomies
    (Kuperman, 2015; Liben-Nowell et al., 2019).

    The selection takes two deterministic passes of the matcher's even spread. An even
    spread over the predictor defines a tolerance window on each control, and the pool
    is filtered to those windows. A second even spread over the filtered pool is the
    selection. There is no per-item matching and no random number generator.

    The number of items is ``n_per_condition``, or else ``n_per_cell``, and either must be
    a whole number of at least 1. It is 60 when neither key is given. ``tolerance_k``,
    ``shortfall`` and ``on_insufficient_tolerance`` are read from the design's
    ``matching`` block with the schema as fallback, as for ``match_stimuli``, and a
    relaxed window widens to the whole complete pool.

    The design is checked before anything is selected, so a design that cannot be
    honoured raises ``ValueError`` outright. ``continuous.controls`` must be non-empty
    and must not name the predictor, ``match_on`` must name exactly the same dimensions
    as ``continuous.controls``, every dimension named and the ``key`` column must be
    present in the pool, no dimension may hold text, no ``tolerance_k`` may be negative,
    and the pool must not be empty.

    A row missing the predictor or a control is excluded before the first pass, and
    the number excluded is recorded in ``attrs["audit"]["incomplete_dropped"]`` under
    the condition ``continuous``. A pool with no complete row is refused.

    ``attrs["audit"]["control_windows"]`` records, for each control, the window the
    first pass set (``low``, ``high``) and the SD of the complete pool (``pool_sd``),
    which ``match_report_continuous`` sets the realised SD against. A relaxed
    window is recorded as computed, and the relaxation in ``window_relaxations``.

    Returns the selected stimuli. Unless ``label`` is ``None``, the ``condition``
    column is set to it (``continuous`` by default), and unless ``renumber_sets`` is
    ``False``, the ``set`` column is renumbered ``1..n``.
    """
    cfg = design["continuous"]
    predictor = cfg["predictor"]
    controls = list(cfg.get("controls") or [])
    match_on = list(design.get("match_on") or [])
    if not controls:
        raise ValueError("lexsync: a continuous design needs at least one control "
                         "dimension (continuous.controls must be non-empty).")
    if predictor in controls:
        raise ValueError(f"lexsync: the continuous predictor '{predictor}' must not "
                         "also appear in continuous.controls.")
    if sorted(match_on) != sorted(controls):
        raise ValueError("lexsync: for a continuous design, match_on must equal "
                         "continuous.controls.")
    for d in [predictor] + controls:
        if d not in pool.columns:
            raise ValueError(f"lexsync: dimension '{d}' is absent from the pool.")
        _require_number_cells(pool[d], d)
    if key not in pool.columns:
        raise ValueError(
            "lexsync: the continuous tie-break column '%s' is absent from the pool." % key)
    n = _resolve_n(design, N_DEFAULT_CONTINUOUS)
    tol_k = _resolve_tolerance_k(design, schema)
    shortfall = _resolve_policy(design, schema, "shortfall", "error", ("error", "allow"))
    on_tol = _resolve_policy(design, schema, "on_insufficient_tolerance", "relax",
                             ("relax", "error"))
    for d in controls:
        k = tol_k.get(d, 2)
        if isinstance(k, (int, float)) and k < 0:
            raise ValueError(f"lexsync: tolerance_k for dimension '{d}' is negative; "
                             f"tolerances must be zero or positive.")

    # A row missing the predictor sorts last and the even spread always takes the
    # last row, so such rows would be selected and then analysed without their
    # predictor. A row missing a control would fail every window but come back when
    # the window relaxes to the whole pool. Both are excluded before the first pass.
    complete = pool[[predictor] + controls].notna().all(axis=1).to_numpy()
    n_drop = int((~complete).sum())
    incomplete = []
    if n_drop:
        if not complete.any():
            raise ValueError(f"lexsync: no item in the pool is complete on the predictor "
                             f"and the controls ({n_drop} lacked a value).")
        if verbose:
            print(f"lexsync: dropped {n_drop} candidate(s) missing the predictor or a "
                  f"control.")
        incomplete.append({"condition": "continuous", "n": n_drop})
        pool = pool[complete]

    def even_spread(df):
        # `key` is the deterministic tie-break when two rows share a predictor
        # value: `word` for a corpus pool, `set` for a collapsed pair table where
        # no `word` column exists. A text key is compared as UTF-8 BYTES, which is
        # what R's radix sort does; a numeric key is compared numerically in both.
        k = df[key]
        if pd.api.types.is_object_dtype(k) or pd.api.types.is_string_dtype(k):
            k = k.map(lambda w: str(w).encode("utf-8"))
        df = (df.assign(_k=k)
              .sort_values([predictor, "_k"], kind="mergesort")
              .drop(columns="_k").reset_index(drop=True))
        if len(df) == 0:
            return df
        n_take = min(n, len(df))
        idx = np.unique(np.round(np.linspace(1, len(df), n_take)).astype(int))
        return df.iloc[idx - 1].reset_index(drop=True)

    # Pass 1: an even spread over the whole pool defines the control windows.
    spread = even_spread(pool)
    if len(spread) == 0:
        raise ValueError("lexsync: the pool is empty for the continuous design.")
    win = {}
    for d in controls:
        m = _exact_mean(spread[d].dropna())
        s = _exact_sd(spread[d].dropna())
        k = tol_k.get(d, 2)
        win[d] = (m - k * s, m + k * s)
    # The windows and the pool's spread, which the realised-control report sets the
    # selection's spread against.
    windows = [{"dimension": d, "low": win[d][0], "high": win[d][1],
                "pool_sd": _exact_sd(pool[d].dropna())} for d in controls]
    keep = np.ones(len(pool), dtype=bool)
    for d in controls:
        col = pool[d].to_numpy()
        keep &= (col >= win[d][0]) & (col <= win[d][1])
    filtered = pool[keep]
    relaxations = []
    if len(filtered) < n:
        if on_tol == "error":
            raise ValueError(f"lexsync: {len(filtered)} items lie within the control windows "
                             f"but {n} are needed; raise tolerance_k or set matching: "
                             f"on_insufficient_tolerance: relax to widen the window.")
        if verbose:
            print(f"lexsync: {len(filtered)} items within the control windows "
                  f"(< {n} needed); relaxing to the full pool.")
        relaxations.append({"condition": "continuous",
                            "n_within_tolerance": int(len(filtered)),
                            "n_needed": int(n)})
        filtered = pool
    # Pass 2: an even spread over the filtered pool is the selection.
    sel = even_spread(filtered).copy()
    _check_shortfall(len(sel), n, shortfall, continuous=True)
    # A pair table already carries its own `condition` and `set`, which the Latin
    # square and the trial-order digest depend on, so the pair path passes
    # label=None and renumber_sets=False to leave both alone.
    if label is not None:
        sel["condition"] = label
    if renumber_sets:
        sel["set"] = list(range(1, len(sel) + 1))
    return _attach_audit(sel, relaxations, incomplete, windows)


def resample_stimuli(pool: pd.DataFrame, design: dict, schema: dict,
                     n_sets: int, verbose: bool = False) -> pd.DataFrame:
    """Produce ``n_sets`` disjoint matched item sets (a ``replicate`` column).

    Each replicate is an independent, fully matched set drawn from the pool with
    the items of earlier replicates removed, so no item is reused. This lets a
    study treat its items as a random factor (such as running different item samples
    across participant groups or showing that an effect holds across samples) instead
    of treating them as a fixed set (Clark, 1973; Yarkoni, 2022). The selection is
    deterministic.

    The first replicate draws on the whole pool, so its count of the candidates
    excluded for a missing matched value is the one recorded in
    ``attrs["audit"]["incomplete_dropped"]``, as ``match_stimuli`` records it.
    A relaxed tolerance window inside a replicate is not recorded: it reaches the
    console under ``verbose`` but not the run log or the datasheet.

    ``n_sets`` must be a whole number of at least 1, as ``resample.n_sets`` must.
    """
    n_sets = _check_n_sets(n_sets)
    used: set = set()
    parts = []
    incomplete = []
    for k in range(1, n_sets + 1):
        pk = pool[~pool["word"].isin(used)].reset_index(drop=True)
        sk = match_stimuli(pk, design, schema, verbose=verbose).copy()
        if k == 1:
            incomplete = (sk.attrs.get("audit") or {}).get("incomplete_dropped") or []
        sk["replicate"] = k
        used |= set(sk["word"])
        parts.append(sk)
    # pd.concat keeps an audit only when every replicate holds the same one, and
    # rbind keeps the first replicate's whatever the others hold. The record is
    # therefore set explicitly, and both engines return the same one.
    return _attach_audit(pd.concat(parts, ignore_index=True), [], incomplete)
