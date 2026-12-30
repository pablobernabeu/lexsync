"""Load lexica, validate the column contract and compute lexical dimensions.

Mirrors R_workflow/R/querying.R.
"""
from __future__ import annotations

import hashlib
import math
import numbers
import os
import re
import unicodedata
from decimal import Decimal

import numpy as np
import pandas as pd
from rapidfuzz import process
from rapidfuzz.distance import Levenshtein

from .design import _key_name
from .io_utils import (
    _INTEGER_CELL,
    _NUMERIC_CELL,
    _fmt_g,
    _round_dp,
    clean_field,
    read_csv_utf8,
    sha256_file,
)

# The syllable estimate counts maximal runs of Latin vowel letters. A word is first
# decomposed (NFD) and stripped of its combining marks, so every accented vowel counts
# as its base letter. That covers the Latin-1 vowels, those of Latin Extended-A and -B
# (ą ę ě ő ű ă ǎ and the rest) and the Vietnamese vowels of Latin Extended Additional.
# Four vowel letters do not decompose and are named: æ, ø, dotless ı and œ.
#
# The estimate is defined only for words written wholly in Latin script. That is
# taken as four ranges of code points: U+0001-U+024F (ASCII to Latin Extended-B),
# U+02B0-U+036F (spacing modifier letters and combining marks), U+1E00-U+1EFF (Latin
# Extended Additional) and U+2000-U+206F (general punctuation, such as a typographic
# apostrophe). Any other code point makes it missing, so a Chinese, Russian or Greek
# word has no estimate rather than 0 syllables, which would report perfect balance on
# n_syllables. Testing code-point ranges keeps the result independent of the
# engines' Unicode tables, and Unicode's stability policy fixes a character's
# canonical decomposition once it is encoded.
#
# The three patterns name the same code points as .SYLLABLE_SCRIPT, .SYLLABLE_MARKS
# and .SYLLABLE_VOWELS in R_workflow/R/querying.R, escape for escape (\uXXXX here,
# \x{XXXX} there, which ICU reads through stringi), and SYLLABLE_CASES in
# tests/test_dimensions.py and its R twin pin the counts. They also serve the
# subsyllabic segmentation in generation.py.
_SYLLABLE_SCRIPT = re.compile(r"[\u0001-\u024f\u02b0-\u036f\u1e00-\u1eff\u2000-\u206f]*")
_SYLLABLE_MARKS = re.compile(r"[\u0300-\u036f]")
_SYLLABLE_VOWELS = re.compile(r"[aeiouy\u00e6\u00f8\u0131\u0153]+")


def count_syllables(word):
    """An orthographic syllable estimate: the number of maximal vowel runs.

    Counts the maximal runs of Latin vowel letters after decomposing the word and
    setting its diacritics aside, so a vowel counts whatever its accent. The vowels
    of Polish, Czech, Hungarian, Romanian, Turkish, Danish, Norwegian and Vietnamese
    count as those of English, Spanish, French and German do. Hiatus (``idea``
    counts 2) and syllabic consonants such as the Czech l in ``vlk`` and r in ``krk``
    stay undercounted.

    Returns ``None`` for a missing value and for a word holding a character outside
    the Latin script (Chinese, Cyrillic or Greek, for example), where the estimate is
    undefined. ``load_lexicon`` and ``load_pool`` then leave ``n_syllables`` NaN.
    """
    # pd.isna covers None, NaN of any float width, pd.NA and NaT, which str() would
    # otherwise turn into a word ("<NA>" counts one syllable).
    if not isinstance(word, str) and pd.api.types.is_scalar(word) and pd.isna(word):
        return None
    w = unicodedata.normalize("NFD", str(word).lower())
    if not _SYLLABLE_SCRIPT.fullmatch(w):
        return None
    return len(_SYLLABLE_VOWELS.findall(_SYLLABLE_MARKS.sub("", w)))


def _syllable_column(words) -> np.ndarray:
    """``count_syllables`` over a column: integers, or floats with NaN where missing.

    A column without a missing count keeps its integer type, so the lexica and
    selections of Latin-script languages are unchanged. The CSV writer renders whole
    floats as integers and NaN as an empty cell, as readr writes R's integer NA.
    """
    counts = [count_syllables(w) for w in words]
    if any(c is None for c in counts):
        return np.array([np.nan if c is None else c for c in counts], dtype=float)
    return np.array(counts, dtype=np.int64)


def _fold_words(words) -> list:
    """Words trimmed and lower-cased by Python's own str.strip() and str.lower().

    pandas' .str.lower() is avoided because under pandas 3 with pyarrow installed it is
    Arrow's, and Arrow applies Unicode's simple case mapping. A final capital sigma
    became U+03C3 where str.lower() gives U+03C2, and U+0130 a bare i where str.lower()
    gives i + U+0307. The R engine pins .lower_invariant to the full mapping that
    str.lower() applies. Measured over every code point, strip() and len() agree with
    their Arrow counterparts, and lower() differs on 57. The caller has already dropped
    missing words. Mirrors .lower_invariant(.trim_invariant()) in
    R_workflow/R/querying.R.
    """
    return [str(w).strip().lower() for w in words]


def _nfc(s):
    """A text key in Unicode Normalization Form C, with None passing through.

    A precomposed letter such as U+00F3 and the base letter followed by a combining
    accent are canonically equivalent, but they compare unequal and differ in length.
    Unnormalised, the two spellings of one word would be two candidates, which the
    matcher could place in opposite conditions of one matched set, and a norm or member
    join would miss whichever spelling the lexicon did not use. Applied after trimming
    and case-folding, because case mapping does not guarantee normalised output. Mirrors
    .nfc in R_workflow/R/querying.R, which calls ICU through stringi; the two agree on
    every character assigned in both engines' Unicode versions.
    """
    return None if s is None else unicodedata.normalize("NFC", s)


def _nfc_count(values) -> tuple:
    """Normalise a sequence of text keys and say what normalising did.

    Returns the normalised list, the number of values it changed and the number of
    distinct values it merged into another, missing values counting for neither.
    Mirrors .nfc_count in R_workflow/R/querying.R.
    """
    before = [None if v is None or v != v else str(v) for v in values]
    after = [_nfc(v) for v in before]
    present = [i for i, v in enumerate(before) if v is not None]
    changed = sum(before[i] != after[i] for i in present)
    collapsed = len({before[i] for i in present}) - len({after[i] for i in present})
    return after, changed, collapsed


def _nfc_record(changed: int, collapsed: int):
    """The `input_normalisation` record, or None when normalising changed nothing.

    None keeps the record off every frame and datasheet whose input was already NFC,
    which is every shipped one. Mirrors .nfc_record in R_workflow/R/querying.R.
    """
    if not changed and not collapsed:
        return None
    return {"changed": int(changed), "collapsed": int(collapsed)}


def _frequency_column(schema: dict) -> str:
    """The column a schema names for the frequency dimension, ``freq_zipf`` by default.

    `or {}` at every level: an empty `dimensions:` or `frequency:` key parses to None here
    and to NULL in R, where `[[` chains through it to the default. A default argument only
    covers an absent key, so the two engines answered the same schema with a column name
    and an AttributeError. Mirrors .frequency_column in R_workflow/R/querying.R.
    """
    return ((schema.get("dimensions") or {}).get("frequency") or {}).get("column") or "freq_zipf"


def validate_lexicon(df: pd.DataFrame, schema: dict) -> None:
    """Refuse a lexicon without a column it needs, naming every one that is missing.

    It needs the columns that the schema's ``lexicon_schema.required`` lists, and in any
    case ``word`` and the frequency column, which load_lexicon reads. A schema without the
    block, or with nothing in it, requires those two alone. A YAML scalar
    (``required: word``) is one column name, as in R. Mirrors validate_lexicon in
    R_workflow/R/querying.R.
    """
    required = (schema.get("lexicon_schema") or {}).get("required") or []
    required = [required] if isinstance(required, str) else list(required)
    missing = [c for c in dict.fromkeys([*required, "word", _frequency_column(schema)])
               if c not in df.columns]
    if missing:
        cols = ", ".join(f"'{m}'" for m in missing)
        raise ValueError(f"lexsync: lexicon is missing required column(s): {cols}")


def _require_numbers(col: pd.Series, name: str) -> None:
    """Refuse a lexicon column that the shared CSV rule did not read as numbers.

    A value such as "1,000" leaves the whole column text under that rule. pandas' float
    conversion would then fail with its own message here, and the R engine's
    as.numeric() would give NA with a warning, so both engines refuse the column,
    naming the first value that is not a plain decimal number. Mirrors
    .require_numbers in R_workflow/R/querying.R.
    """
    if pd.api.types.is_numeric_dtype(col) and not pd.api.types.is_bool_dtype(col):
        return
    for v in col:
        if isinstance(v, bool):
            bad = "TRUE" if v else "FALSE"
        elif pd.isna(v) or _NUMERIC_CELL.fullmatch(str(v)):
            continue
        else:
            bad = str(v)
        raise ValueError(
            "lexsync: lexicon column '%s' must hold plain decimal numbers, but it holds "
            "'%s'." % (name, bad))


def _require_number_cells(col: pd.Series, name: str, numbers_as_text: bool = False) -> None:
    """Refuse a text column where numbers are needed: under a range, as a matched
    dimension, as the predictor or a control of a continuous design and in list
    balancing.

    One cell such as "n/a" leaves a column text under the shared CSV rule. The R engine
    then compares and sorts its numbers as text, so "10.4" lies between "1" and "5", and
    this engine sorts them in the same way. The cell named is the first that is not a
    plain decimal number, or the first of all when every cell is one. With
    ``numbers_as_text``, a column whose every cell is one passes: list balancing reads the
    numbers of the selected items, and the cell that made the column text may belong to
    another. Blanks around such a number do not count. A missing cell is not text. Mirrors
    .require_number_cells in
    R_workflow/R/querying.R.
    """
    if pd.api.types.is_numeric_dtype(col):
        return
    texts = [v for v in col if isinstance(v, str)]
    held = [v for v in texts
            if not _NUMERIC_CELL.fullmatch(v.strip(" \t\r\n") if numbers_as_text else v)]
    if held or (texts and not numbers_as_text):
        raise ValueError(
            "lexsync: column '%s' is needed as numbers, but it holds the text '%s'. Write "
            "every value as a plain number and leave a missing one empty."
            % (name, (held + texts)[0]))


def _check_zipf_range(values) -> None:
    """Refuse Zipf values outside 0 to 9, naming the likely cause.

    A Zipf value is log10 of a frequency per million plus 3 (van Heuven et al., 2014), so
    9 is a word making up the whole corpus and 0 one in a thousand million words. A
    larger value is almost always a rate per million saved under the wrong name, which
    the frequency filters and the matcher would otherwise read on the wrong scale. A
    log count such as SUBTLEX-US's Lg10WF (at most 6.33) lies inside the range, so this
    check cannot catch it. Mirrors .check_zipf_range in R_workflow/R/querying.R.
    """
    vals = [float(v) for v in values if v == v]
    if not vals:
        return
    if max(vals) > 9:
        raise ValueError(
            "lexsync: freq_zipf values reach %s, which looks like frequencies per million; "
            "convert with Zipf = log10(per million) + 3 or use normalise_lexicon()."
            % _fmt_g(max(vals)))
    if min(vals) < 0:
        raise ValueError(
            "lexsync: freq_zipf values fall to %s, below 0, where no Zipf value lies; check "
            "which of the source's columns was saved as freq_zipf." % _fmt_g(min(vals)))


# How near a rounding boundary a scaled Zipf value may lie before the two engines'
# log10 could round it apart. The engines' log and exp were measured to differ by one
# unit in the last place (see hash_unit in io_utils.py). One unit in the last place of a
# Zipf value times 1000 is under 2e-12, so 1e-9 is a wide margin. Mirrors .ZIPF_BOUNDARY
# in R_workflow/R/querying.R.
_ZIPF_BOUNDARY = 1e-9


def _zipf_from_permillion(values) -> tuple:
    """Zipf = log10(per million) + 3, rounded to three places by the shared rounder.

    Returns the values and the number of them that lay within 1e-9 of a rounding
    boundary once scaled by 1000. log10 is the one operation here that IEEE-754 does not
    require to be correctly rounded, and R and Python call different implementations of
    it. A value that close to a boundary could therefore round one way in one engine and
    the other way in the other. Every other step is a correctly rounded operation. The
    count is expected to be 0. Mirrors .zipf_from_permillion in R_workflow/R/querying.R.
    """
    zipf = []
    near = 0
    for v in values:
        z = math.log10(float(v)) + 3
        y = z * 1000.0
        if abs(abs(y - math.trunc(y)) - 0.5) < _ZIPF_BOUNDARY:
            near += 1
        zipf.append(_round_dp(z, 3))
    return zipf, near


def _zipf_derivation(frame: pd.DataFrame):
    """The rounding-boundary record for a frame carrying ``freq_permillion``, or None.

    ``{"n_values", "near_boundary"}``: how many positive rates per million the frame
    holds, and how many of them put Zipf within 1e-9 of a three-place rounding boundary
    (see _zipf_from_permillion). normalise_lexicon writes the column whenever it derives
    Zipf from it, so run_pipeline records this for the lexicon a run reads. None for a
    frame without the column, which is every lexicon lexsync ships. Mirrors
    .zipf_derivation in R_workflow/R/querying.R.
    """
    if "freq_permillion" not in frame.columns:
        return None
    col = frame["freq_permillion"]
    if not pd.api.types.is_numeric_dtype(col) or pd.api.types.is_bool_dtype(col):
        return None
    vals = [float(v) for v in col if v == v and math.isfinite(float(v)) and v > 0]
    return {"n_values": len(vals), "near_boundary": _zipf_from_permillion(vals)[1]}


def load_lexicon(path: str, schema: dict, language: str | None = None) -> pd.DataFrame:
    """Load a derived lexicon and give it the inexpensive dimensions.

    ``schema`` is the parsed global schema. Its ``dimensions.frequency.column`` names
    the frequency column, ``freq_zipf`` by default, which must hold plain decimal
    numbers. The file must have ``word``, that column and any other that
    ``lexicon_schema.required`` lists. Rows missing a word or a frequency, or whose word
    is blank once trimmed, are dropped, and a lexicon left with no row is refused. The
    rows are sorted by the UTF-8 bytes of ``word`` and gain ``id`` (1 to n in that
    order), ``length`` (in code points), ``n_syllables`` (NaN outside the Latin script,
    see ``count_syllables``), ``frequency`` (the frequency column as floats) and, when
    ``language`` is given, a ``language`` column holding it. Every other column of the
    file is kept.

    ``word`` is trimmed, lower-cased and normalised to Unicode NFC, and duplicates are
    then removed, keeping the first row in file order. When normalisation changed or
    merged any word, ``attrs["input_normalisation"]`` holds ``{"changed",
    "collapsed"}``: the words it rewrote and the duplicate rows it removed.

    A ``freq_zipf`` value outside 0 to 9 is refused: it is almost always a frequency per
    million in the wrong column (convert it with ``normalise_lexicon``). A log count such
    as SUBTLEX-US's ``Lg10WF``, log10(count + 1) and at most 6.33, passes the check and
    must still be converted, since it reads about 1.3 below Zipf.
    """
    df = read_csv_utf8(path)
    validate_lexicon(df, schema)
    freq_col = _frequency_column(schema)
    _require_numbers(df[freq_col], freq_col)
    # Filter before coercing: str() renders a missing word as the literal
    # string "nan", which survives both guards below, whereas the R engine (where
    # as.character(NA) stays NA) drops the row. Coercing first would therefore
    # desynchronise the two engines' row counts and shift every subsequent id.
    df = df[df["word"].notna() & df[freq_col].notna()].copy()
    df["word"] = _fold_words(df["word"])
    df = df[df["word"] != ""].copy()
    # The rows the lexicon keeps, before de-duplication, as the R engine checks them.
    # A lexicon whose schema names another frequency column may have no freq_zipf.
    zipf = df.get("freq_zipf")
    if (zipf is not None and pd.api.types.is_numeric_dtype(zipf)
            and not pd.api.types.is_bool_dtype(zipf)):
        _check_zipf_range(zipf)
    # NFC before de-duplication, so the two spellings of a word are one word and the
    # first row in file order is the one kept.
    df["word"], changed, collapsed = _nfc_count(df["word"])
    df = df.drop_duplicates(subset="word")
    # An empty selection is never what the caller meant, and it fails far from
    # here: pandas would hand back a well-formed frame of nothing, while the R
    # engine dies on base R's "replacement has 1 row, data has 0". Both engines
    # raise this message instead, while the path is still in scope.
    if df.empty:
        raise ValueError(
            f"lexsync: lexicon '{path}' has no usable rows: it is empty, "
            f"or every row is missing 'word' or '{freq_col}'."
        )
    # Sort by UTF-8 byte order so the lexicon order is locale-independent and
    # identical to the R engine (which uses a 'radix' byte-order sort).
    df = (df.assign(_k=df["word"].map(lambda w: w.encode("utf-8")))
            .sort_values("_k").drop(columns="_k").reset_index(drop=True))
    df["id"] = np.arange(1, len(df) + 1)
    df["length"] = df["word"].str.len()
    df["n_syllables"] = _syllable_column(df["word"])
    df["frequency"] = df[freq_col].astype(float)
    if language is not None:
        df["language"] = language
    df = df.reset_index(drop=True)
    # Read by run_pipeline for the run log and the datasheet.
    record = _nfc_record(changed, collapsed)
    if record:
        df.attrs["input_normalisation"] = record
    return df


def _neighbourhood_reference(lex: pd.DataFrame) -> list:
    """The words a lexicon offers as the reference for the derived dimensions.

    Every word, unless the lexicon carries a ``reference_member`` column, in which case
    the rows marked 1. A lexicon that keeps proper names or acronyms for selection can
    so leave them out of the neighbourhoods. The column must hold 0 or 1 in every row
    and mark at least one word. Mirrors .neighbourhood_reference in
    R_workflow/R/querying.R.
    """
    if "reference_member" not in lex.columns:
        return lex["word"].tolist()
    flags = lex["reference_member"]
    valid = flags.map(lambda v: not isinstance(v, str) and v is not None and v == v
                      and v in (0, 1))
    if not valid.all():
        raise ValueError("lexsync: lexicon column 'reference_member' must hold 0 or 1 for "
                         "every word.")
    members = lex.loc[flags == 1, "word"].tolist()
    if not members:
        raise ValueError("lexsync: lexicon column 'reference_member' marks no word as a "
                         "member of the neighbourhood reference.")
    return members


def load_pool(path: str, schema: dict, lexicon=None, language=None) -> dict:
    """Load a supplied candidate pool of words and give it the matcher's dimensions.

    A curated word list, such as one from a previous study, a norming session or a
    colleague, can be matched, validated and documented without first being made into
    a corpus lexicon. This function reads such a list and returns a pool the matcher
    accepts.

    The list needs only a ``word`` column. Length and the syllable estimate are derived
    from the form. Every other dimension is either supplied on the list itself or
    looked up. With ``lexicon`` given, the corpus dimensions (frequency above all) are
    joined for those words, and a word the lexicon does not have is an error rather
    than a NaN, because a word missing a value would be left out of the candidates and
    the pool would then be smaller than the user believes it is.

    The returned ``reference`` matters as much as the pool. ``n_density`` and ``old20``
    describe a word within its language, not within the few words a study uses, so
    computing them against a 200-word supplied list would give meaningless numbers.
    When a lexicon is given, the reference is the lexicon's words. Without one, it is
    the pool itself. A
    ``reference_member`` column on whichever of the two supplies the reference keeps
    only the rows it marks 1.

    A ``path`` with a ``..`` component is refused. Give it from the working directory,
    or as an absolute path.

    Returns ``{"pool": DataFrame, "reference": list}``. Words are trimmed, lower-cased
    and normalised to Unicode NFC as in ``load_lexicon``, and the pool carries the same
    ``attrs["input_normalisation"]`` record when that changed or merged any word of
    the pool or the lexicon.
    """
    if ".." in str(path).replace("\\", "/").split("/"):
        raise ValueError("lexsync: pool path must not contain '..'.")
    df = read_csv_utf8(path)
    if "word" not in df.columns:
        raise ValueError(
            "lexsync: supplied pool '%s' is missing the required 'word' column." % path)
    # The same normalisation load_lexicon applies, for the same reason: `word` is the
    # canonical key behind every byte-order tie-break, so the two engines must fold and
    # trim it identically before anything is sorted or numbered by it.
    df = df[df["word"].notna()].copy()
    df["word"] = _fold_words(df["word"])
    df = df[df["word"] != ""].copy()
    df["word"], changed, collapsed = _nfc_count(df["word"])
    df = df.drop_duplicates(subset="word")
    if df.empty:
        raise ValueError(
            "lexsync: supplied pool '%s' has no usable rows: it is empty, or every row "
            "is missing 'word'." % path)
    df = (df.assign(_k=df["word"].map(lambda w: w.encode("utf-8")))
            .sort_values("_k").drop(columns="_k").reset_index(drop=True))

    reference = None if lexicon else _neighbourhood_reference(df)
    if lexicon:
        lex = load_lexicon(lexicon, schema, language=language)
        # The lexicon's own normalisation is reported with the pool's, since the run
        # read both.
        lex_record = lex.attrs.get("input_normalisation") or {}
        changed += lex_record.get("changed", 0)
        collapsed += lex_record.get("collapsed", 0)
        reference = _neighbourhood_reference(lex)
        # `id` is the lexicon's own row number, meaningless once the pool is a subset.
        dims = [c for c in lex.columns if c not in ("word", "language", "source", "id")]
        clash = sorted((c for c in dims if c in df.columns),
                       key=lambda s: s.encode("utf-8"))
        if clash:
            raise ValueError(
                "lexsync: supplied pool '%s' already has column(s) %s, which the lexicon "
                "would also supply. Rename or drop them, so it is unambiguous which "
                "values the matcher used."
                % (path, ", ".join("'%s'" % c for c in clash)))
        known = set(lex["word"])
        absent = sorted((w for w in df["word"] if w not in known),
                        key=lambda s: s.encode("utf-8"))
        if absent:
            shown = absent[:5]
            raise ValueError(
                "lexsync: %d word(s) of supplied pool '%s' are absent from lexicon "
                "'%s': %s%s." % (len(absent), path, lexicon,
                                 ", ".join("'%s'" % w for w in shown),
                                 ", ..." if len(absent) > len(shown) else ""))
        by_word = lex.set_index("word")
        rows = by_word.loc[df["word"].tolist()]
        for d in dims:
            df[d] = rows[d].to_numpy()
    # Derived after any join, so a lexicon cannot overwrite them with its own copies.
    df["length"] = df["word"].str.len()
    df["n_syllables"] = _syllable_column(df["word"])
    if language is not None:
        df["language"] = language
    df["id"] = np.arange(1, len(df) + 1)
    df = df.reset_index(drop=True)
    record = _nfc_record(changed, collapsed)
    if record:
        df.attrs["input_normalisation"] = record
    return {"pool": df, "reference": reference}


def add_bigram_frequency(df: pd.DataFrame, reference=None) -> pd.DataFrame:
    """Mean bigram probability (type-based, non-positional), a phonotactic-probability proxy.

    Returns a copy of ``df`` with a ``bigram_freq`` column: for each word, the mean over
    its adjacent letter bigrams of the bigram's probability among the words of
    ``reference`` (its count divided by the total bigram count), rounded to nine places,
    and 0 for a word shorter than two characters. ``reference`` defaults to the words of
    ``df``. Pass the full lexicon's words instead. It is computed from integer counts. A
    missing word has no value, and a missing reference word is ignored.
    """
    ref = [str(w) for w in (reference if reference is not None else df["word"].tolist())
           if not pd.isna(w)]
    counts: dict[str, int] = {}
    total = 0
    for w in ref:
        for i in range(len(w) - 1):
            counts[w[i:i + 2]] = counts.get(w[i:i + 2], 0) + 1
            total += 1
    total = total or 1

    def bf(w):
        if pd.isna(w):
            return float("nan")
        w = str(w)
        bgs = [w[i:i + 2] for i in range(len(w) - 1)]
        if not bgs:
            return 0.0
        return _round_dp(sum(counts.get(b, 0) for b in bgs) / len(bgs) / total, 9)

    out = df.copy()
    out["bigram_freq"] = out["word"].map(bf)
    return out


def _norm_key(x) -> pd.Series:
    """The join key, normalised identically on both sides and in both engines.

    Trimmed, case-folded and normalised to NFC, which is what ``load_lexicon`` does
    to ``word``. A numeric key is its plain text, '1' whether the column holds integers
    or, for want of one key, floats (see _plain_text). A missing value stays missing
    rather than becoming the literal string ``"nan"`` that ``astype(str)`` would produce
    and then happily join on.
    """
    values = [None if t is None else _nfc(t.strip().lower()) for t in map(_plain_text, x)]
    return pd.Series(values, index=getattr(x, "index", None), dtype="object")


def _first_rows(own, key) -> list:
    """The position in ``key`` of the first value equal to each value of ``own``, or -1
    where there is none. A missing value (None) equals nothing. R's match()."""
    rows: dict = {}
    for i, k in enumerate(key):
        if k is not None:
            rows.setdefault(k, i)
    return [rows.get(k, -1) for k in own]


def _key_kind(col: pd.Series) -> str:
    """Whether a key column holds whole numbers, other numbers or anything else. R has one
    kind of number."""
    if pd.api.types.is_bool_dtype(col) or not pd.api.types.is_numeric_dtype(col):
        return "text"
    return "whole" if pd.api.types.is_integer_dtype(col) else "number"


def merge_norms(lexicon: pd.DataFrame, norms, on: str = "word", columns=None) -> pd.DataFrame:
    """Left-join a norm table (such as concreteness, age of acquisition or valence).

    ``norms`` is a data frame or the path to a CSV with a word column and one or
    more norm columns. Norm data, such as semantic dimensions, are fetched
    separately, since their licences vary, and joined here so that the matcher can
    equate on them.

    The result is the lexicon itself with the norm columns appended, so no lexicon
    column is moved or renamed and no row is reordered. A norm column whose name the
    lexicon already has is refused.

    ``on`` names the join column, ``word`` by default, which both tables must carry, and
    ``columns`` the norm columns to add, every column but ``on`` when not given. A
    ``columns`` entry the norm table lacks is refused.

    The key is trimmed, case-folded and normalised to NFC on both sides, so a
    lexicon holding ``Dog`` matches a norm row for ``dog``. The lexicon's own spelling
    is preserved rather than folded in place: ``word`` is the byte-order tie-break
    behind every selection, so the join must not rewrite it. A numeric key is compared as
    ``build_pool`` compares the numbers of a set, so 1 joins 1.0 and ``0.1 + 0.2`` joins
    0.3, and integers are compared exactly at any length unless the other table's column
    holds floats. A key that is text in one table and a number in the other joins on the
    number the text writes. A norm row with a missing key is dropped, a key listed twice takes its first
    row, and a word the table lacks gets NaN.
    """
    n = norms if isinstance(norms, pd.DataFrame) else read_csv_utf8(norms)
    if on not in lexicon.columns:
        raise ValueError(
            "lexsync: merge_norms needs join column '%s' on the lexicon." % on)
    if on not in n.columns:
        raise ValueError(
            "lexsync: merge_norms needs join column '%s' on the norm table." % on)
    cols = list(columns) if columns else [c for c in n.columns if c != on]
    absent = [c for c in cols if c not in n.columns]
    if absent:
        raise ValueError("lexsync: the norm table has no column(s): %s."
                         % ", ".join("'%s'" % c for c in absent))
    # Silently renaming the clash, as both merges do, is the worst outcome
    # available: a design matching on `frequency` would find neither `frequency.x`
    # nor `frequency_x` and would fail far from the cause, or match on the norm
    # table's column believing it was the lexicon's.
    clash = [c for c in cols if c in lexicon.columns]
    if clash:
        raise ValueError(
            "lexsync: norm column(s) %s already exist on the lexicon. Rename them "
            "in the norm table, or name the ones you want in `columns`."
            % ", ".join("'%s'" % c for c in clash))
    own, key = _norm_key(lexicon[on]), _norm_key(n[on])
    at = _first_rows(own, key)
    # Where one table holds the key as text and the other as a number, a text such as
    # '1e-05' or '2.0', the plain text of no number, still joins the number it writes. An
    # integer past 2^53 joins the float nearest it, and beside text it is told apart from
    # its neighbours.
    kinds = {_key_kind(lexicon[on]), _key_kind(n[on])}
    if len(kinds) > 1:
        exact = "number" not in kinds
        by_number = _first_rows([_number_text(k, exact) for k in own],
                                [_number_text(k, exact) for k in key])
        at = [by if i < 0 else i for i, by in zip(at, by_number, strict=True)]
    # reindex on the row numbers is a left join: -1, which no row has, yields NaN, as
    # R's match() gives NA.
    joined = n[cols].reset_index(drop=True).reindex(at)
    out = lexicon.copy()
    for c in cols:
        out[c] = joined[c].to_numpy()
    return out


# ---- The design's `norms:` block --------------------------------------------
# A design may name norm tables to be joined onto the lexicon before the pool is
# built, so `pool_filters`, `match_on` and a continuous `predictor` can all refer to
# a semantic dimension lexsync does not compute:
#
#   norms:
#     - path: norms/en_concreteness.csv
#       join_on: word             # optional join key, default 'word'
#       columns: [concreteness]   # optional; default every column but the key
#
# The join itself is merge_norms(). What this adds is provenance, and that is not a
# nicety: a norm table can carry the very variable a design manipulates, so a
# datasheet that did not name the file and its checksum would describe a selection
# over columns whose origin is recorded nowhere. The loader hands the records back
# for build_datasheet() to write down.
#
# Coverage is recorded per column rather than per file, because one table can cover a
# dimension well and another badly, and an unmatched row becomes a NaN that takes the
# word out of any selection that filters, matches or spans on the column.
#
# Mirrors .norm_specs / .apply_norms in R_workflow/R/querying.R.


def _norm_specs(design: dict):
    """The `norms:` entries, accepting a single bare mapping as well as a sequence."""
    specs = design.get("norms") or []
    return [specs] if isinstance(specs, dict) else list(specs)


# The keys a norms entry may hold, as R names them. `on` is the join key's earlier
# name, still read when it is quoted, and TRUE is the name R gives the key True that
# YAML 1.1 makes of a bare `on`. Must list the same names as .NORMS_KEYS in
# R_workflow/R/querying.R.
_NORMS_KEYS = ("path", "join_on", "on", "TRUE", "columns")

_NORMS_ON_NOTE = ("lexsync: read `on:` in a norms entry as the join key; YAML reads a "
                  "bare `on` as true, so write `join_on:`.")


def _norm_join_key(spec: dict) -> tuple:
    """The join key of one norms entry, once the entry's keys are checked.

    YAML 1.1 reads a bare `on` as the boolean true in both engines, so the documented
    `on: lemma` reached the join as a key True, and every join silently used `word`.
    The keys are compared as R names them, True as "TRUE", so both engines judge one
    entry alike. `join_on` is read first, then a quoted 'on', then the key True, which
    comes back with a note for the run log. Any other key is refused, since a misspelt
    `join_on` would fall back to `word` just as silently. Returns (on, note), the note
    None unless the bare `on` gave the key. Must stay identical to .norm_join_key in
    R_workflow/R/querying.R.
    """
    names = {_key_name(k): v for k, v in spec.items()}
    unknown = [k for k in names if k not in _NORMS_KEYS]
    if unknown:
        raise ValueError("lexsync: unknown key '%s' in a norms entry; known keys: path, "
                         "join_on, columns." % unknown[0])
    for key in ("join_on", "on"):
        if names.get(key) is not None:
            return names[key], None
    if names.get("TRUE") is not None:
        return names["TRUE"], _NORMS_ON_NOTE
    return "word", None


def apply_norms(lex: pd.DataFrame, design: dict) -> dict:
    """Join the design's norm tables onto the lexicon, returning it and its record.

    ``normalisation`` in the result counts the norm-table keys that NFC changed and
    the duplicate keys it created, which the join then dropped, summed over the
    tables (see ``_nfc_count``). ``notes`` holds a note for each entry whose join key
    was a bare ``on``, for the run log.
    """
    records = []
    notes = []
    changed = collapsed = 0
    for spec in _norm_specs(design):
        # A bare word or a list here would make the key check and the reads below fail
        # with Python's own error, far from the cause.
        if not isinstance(spec, dict):
            raise ValueError("lexsync: every entry under `norms:` needs a `path`.")
        on, note = _norm_join_key(spec)
        path = spec.get("path")
        if not path:
            raise ValueError("lexsync: every entry under `norms:` needs a `path`.")
        if ".." in str(path).replace("\\", "/").split("/"):
            raise ValueError("lexsync: norms path must not contain '..'.")
        if note:
            notes.append(note)
        cols = list(spec["columns"]) if spec.get("columns") else None
        before = list(lex.columns)
        table = read_csv_utf8(path)
        lex = merge_norms(lex, table, on=on, columns=cols)
        # merge_norms has checked that the key column exists.
        _, n_changed, n_collapsed = _nfc_count(
            [None if t is None else t.strip().lower() for t in map(_plain_text, table[on])])
        changed += n_changed
        collapsed += n_collapsed
        added = [c for c in lex.columns if c not in before]
        records.append({
            "path": path,
            "sha256": sha256_file(path),
            "on": on,
            "columns": [{"column": c, "n_matched": int(lex[c].notna().sum()),
                         "n_total": int(len(lex))} for c in added],
        })
    return {"lexicon": lex, "provenance": records,
            "normalisation": {"changed": changed, "collapsed": collapsed}, "notes": notes}


# ---- The design's `exclude_words` -------------------------------------------
# Words the researcher has decided against, names and offensive words among them. No
# filter on the lexicon's columns can remove them, since a range filter on a norm table
# would also drop every word the table does not cover. A design lists them, or names a
# UTF-8 file with one per line:
#
#   exclude_words: [adams, dubai, espn]
#   exclude_words: {path: config/exclude_en.txt}
#
# run_pipeline removes them from the candidates after the norms join and before
# pool_filters. Only from the candidates: the neighbourhood reference, and a generated
# design's list of real words, keep them, since an excluded word is still a word of the
# language. The datasheet records the list with its checksum.
#
# Mirrors .read_exclude_words / .apply_exclude_words in R_workflow/R/querying.R.

# A line holding one of these is a table row, which would be kept whole as one word and
# match nothing, so the list would exclude nothing while the datasheet counted it.
_EXCLUDE_SEPARATORS = ("\t", ",", ";")


def _read_exclude_words(spec) -> dict:
    """The words of a design's `exclude_words`, as ``design._exclude_words`` returns it.

    ``spec`` is a list of words (a lone string is one word) or ``{"path": path}``,
    naming a UTF-8 file with one word per line, in which blank lines and lines
    beginning '#' are skipped. A file that cannot be read, that is not UTF-8 text, or
    that holds a tab, comma or semicolon in a word is refused. A NUL byte counts as
    not UTF-8 text: it marks a binary file or UTF-16 text saved without a byte-order
    mark, whose words would match nothing here and which R cannot hold in a string.
    Every word is trimmed, lower-cased and put in NFC, as a lexicon's words are.

    Returns ``{"words": [...], "record": {...}}``: the distinct words in UTF-8 byte
    order, and the record the datasheet keeps, ``{"path", "sha256", "n_listed"}``.
    ``path`` is the file's path with '/' separators, or "inline" for a list in the
    design, and ``sha256`` is the file's checksum, or that of the distinct words
    joined by line feeds. Mirrors .read_exclude_words in R_workflow/R/querying.R.
    """
    if isinstance(spec, dict):
        path = spec["path"]
        if not os.path.isfile(path):
            raise ValueError(f"lexsync: exclude_words names '{path}', which is not a "
                             f"readable file.")
        with open(path, "rb") as handle:
            data = handle.read()
        try:
            text = None if b"\x00" in data else data.decode("utf-8")
        except UnicodeDecodeError:
            text = None
        if text is None:
            raise ValueError(f"lexsync: the exclude_words file '{path}' is not UTF-8 "
                             f"text.")
        if text.startswith("\ufeff"):
            text = text[1:]
        words = []
        lines = pd.Series(text.split("\n"), dtype=object)
        for i, v in enumerate(_norm_key(lines), start=1):
            if not v or v.startswith("#"):
                continue
            if any(sep in v for sep in _EXCLUDE_SEPARATORS):
                raise ValueError(
                    f"lexsync: line {i} of the exclude_words file '{path}' holds a tab, "
                    f"comma or semicolon, so the file is a table. List one word per line.")
            words.append(v)
        record = {"path": path.replace("\\", "/"), "sha256": sha256_file(path)}
    else:
        listed = pd.Series([spec] if isinstance(spec, str) else list(spec), dtype=object)
        words = [v for v in _norm_key(listed) if v]
        record = {"path": "inline"}
    distinct = sorted(set(words), key=lambda w: w.encode("utf-8"))
    if "sha256" not in record:
        record["sha256"] = hashlib.sha256("\n".join(distinct).encode("utf-8")).hexdigest()
    record["n_listed"] = len(distinct)
    return {"words": distinct, "record": record}


def _apply_exclude_words(frame: pd.DataFrame, words) -> pd.DataFrame:
    """`frame` without the rows whose word is one of `words`, keyed as ``word`` is.

    The rows keep their order and their ids, as build_pool's filters leave them.
    Mirrors .apply_exclude_words in R_workflow/R/querying.R.
    """
    keep = ~frame["word"].isin(set(words))
    return frame[keep.to_numpy()].reset_index(drop=True)


# Rows of the distance matrix computed at a time: 1,000 rows against a 30,000-word
# reference is a 120 MB block of 32-bit integers.
_NEIGHBOURHOOD_CHUNK = 1000


def add_neighbourhood(df: pd.DataFrame, reference=None, n_old: int = 20) -> pd.DataFrame:
    """Coltheart's N (same-length, single substitution) and OLD20 for each word.

    Returns a copy of ``df`` with ``n_density``, the number of words in ``reference``
    of the same length at Levenshtein distance 1, and ``old20``, the mean Levenshtein
    distance to the ``n_old`` nearest words of ``reference`` other than the word itself.
    With fewer than ``n_old`` such words, it is the mean over those there are, and NaN
    when there are none. The column is named ``old20`` whatever ``n_old`` is.
    ``reference`` defaults to the words of ``df``, and a word it lists twice counts
    once. Pass the full lexicon instead, since a word's neighbours do not stop existing
    because a design excluded them. Distances count code points. A missing word has
    neither value, and a missing reference word is ignored.
    """
    # The Levenshtein distances to the reference come from one rapidfuzz distance
    # matrix per block of rows, which takes 0.9 s for 500 words against the
    # 30,000-word English lexicon where a word-by-word loop takes 19 s. Between two
    # forms of the same length a distance of 1 is a single substitution, so N counts
    # the same-length reference words at distance 1, as the R engine's Hamming distance
    # does. The distances are integers, so N and OLD20 are the values the R engine
    # gives.
    missing = df["word"].isna().to_numpy()
    words = ["" if gone else str(w) for w, gone in zip(df["word"], missing, strict=True)]
    ref = list(dict.fromkeys(str(w) for w in (df["word"] if reference is None else reference)
                             if not pd.isna(w)))
    ref_len = np.array([len(w) for w in ref])
    n_density = np.zeros(len(words), dtype=int)
    old = np.full(len(words), np.nan)
    for start in range(0, len(words) if ref else 0, _NEIGHBOURHOOD_CHUNK):
        chunk = words[start:start + _NEIGHBOURHOOD_CHUNK]
        dist = process.cdist(chunk, ref, scorer=Levenshtein.distance, dtype=np.int32,
                             workers=-1)
        for j, w in enumerate(chunk):
            row = dist[j]
            n_density[start + j] = int(np.sum((row == 1) & (ref_len == len(w))))
            ld = row[row > 0].astype(float)
            if ld.size:
                k = min(n_old, ld.size)
                old[start + j] = float(np.mean(np.partition(ld, k - 1)[:k]))
    if missing.any():
        n_density = np.where(missing, np.nan, n_density)
        old[missing] = np.nan
    out = df.copy()
    out["n_density"] = n_density
    out["old20"] = old
    return out



# Both engines return identical values, and the reasons are worth stating because
# they are the constraints on any future relational dimension. The core is an
# integer edit distance, and rapidfuzz's Levenshtein.distance and
# stringdist(method = "lv") agree exactly, including on decomposed Unicode and
# CJK, which is the same cross-library agreement add_neighbourhood already
# stakes old20 on. Length is counted in code points, len() and R's nchar()
# default, never in bytes. The arithmetic uses only - and /, which IEEE-754
# mandates be correctly rounded, and the result is rounded to nine decimal places,
# the constant used everywhere else in the package. A degenerate pair of two empty
# forms returns 0 rather than 0/0, because a NaN would be sorted and compared and
# would then drop the row from one engine's control window but not the other's.
def add_pair_overlap(df: pd.DataFrame, prime: str = "prime",
                     target: str = "target") -> pd.DataFrame:
    """Orthographic overlap between the two members of each pair.

    Adds two columns. ``pair.lev`` is the Levenshtein distance between the pair's
    two orthographic forms, and ``pair.overlap`` is ``1 - lev / max(len)``, the
    proportion of the longer form the two share. Overlap is the standard confound
    control in a priming design: a related pair that also shares letters confounds
    semantic relatedness with orthographic similarity.

    The forms are trimmed, lower-cased and normalised to Unicode NFC before they are
    compared, as ``load_lexicon`` does to a lexicon's words, so ``Dog`` and ``dog`` are
    at distance 0. Length is counted in code points. ``pair.overlap`` is rounded to nine
    decimal places, and a pair of two empty forms gives 0. A pair with a missing form has
    neither value.
    """
    for col in (prime, target):
        if col not in df.columns:
            raise ValueError("lexsync: add_pair_overlap needs column '%s'." % col)
    pairs = list(zip(_norm_key(df[prime]), _norm_key(df[target]), strict=True))
    missing = [a is None or b is None for a, b in pairs]
    lev = [np.nan if gone else Levenshtein.distance(a, b)
           for (a, b), gone in zip(pairs, missing, strict=True)]
    den = [0 if gone else max(len(a), len(b))
           for (a, b), gone in zip(pairs, missing, strict=True)]
    out = df.copy()
    # An integer column unless a form is missing.
    out["pair.lev"] = np.array(lev, dtype=float if any(missing) else int)
    out["pair.overlap"] = [np.nan if gone else 0.0 if d == 0 else _round_dp(1 - l / d, 9)
                           for l, d, gone in zip(lev, den, missing, strict=True)]
    return out

def load_items(path: str, required_fields) -> pd.DataFrame:
    """Load a paradigm item table (such as prime-target pairs or sentences).

    The table must carry an ``item`` identifier, a ``condition`` label and the
    paradigm's presented fields. Field values are validated (no control characters
    and a bounded length), so a crafted item cannot corrupt the generated loop table
    or scripts. Items are mapped to deterministic integer ``set`` ids in byte order, so
    counterbalancing works as it does for a corpus design.
    The item id, the condition and the presented fields are normalised to Unicode
    NFC. When that changed any cell, ``attrs["input_normalisation"]`` holds
    ``{"changed", "collapsed"}``, with ``collapsed`` always 0 since no row is removed.

    A ``path`` with a ``..`` component is refused. Give it from the working directory,
    or as an absolute path.
    """
    parts = str(path).replace("\\", "/").split("/")
    if ".." in parts:
        raise ValueError("lexsync: items path must not contain '..'.")
    # The item id, the condition label and the paradigm's presented fields stay text.
    # Typed by their values, a column of response keys such as TRUE and FALSE would
    # become logical, and an `item` column of numbers would lose the zero of '01'. The
    # reader trims every cell and reads a blank, all-whitespace or 'NA' cell as
    # missing, in both engines (see read_csv_utf8).
    df = read_csv_utf8(path, as_character=["item", "condition"] + list(required_fields))
    needed = ["item", "condition"] + list(required_fields)
    missing = [c for c in needed if c not in df.columns]
    if missing:
        raise ValueError(f"lexsync: items table '{path}' is missing column(s): {', '.join(missing)}.")
    # Missingness is tested before any string coercion: str() would render a missing
    # cell as the literal 'nan', which a blank condition then carries past the
    # hash-key guard downstream.
    for col in needed:
        if df[col].isna().any():
            raise ValueError(
                f"lexsync: the items table has missing value(s) in column '{col}'; "
                "every item, condition and presented field must be filled.")
    df = df.copy()
    # The item id, the condition and the presented text in NFC, as every other text
    # key is, so one item spelt two ways is one set and its text one string. A merged
    # spelling removes no row here, so only the changed cells are counted.
    changed = 0
    for col in dict.fromkeys(needed):
        df[col], n_changed, _ = _nfc_count(df[col].astype(str))
        changed += n_changed
    item_key = df["item"].astype(str)
    # A repeated item-condition pair is a slip that would silently duplicate a trial
    # in every generated list; the first repeat in file order is reported.
    seen = set()
    for it, cond in zip(item_key, df["condition"], strict=True):
        if (it, cond) in seen:
            raise ValueError(
                f"lexsync: the items table repeats item '{it}' for condition '{cond}'; "
                "each item and condition pair may appear once.")
        seen.add((it, cond))
    for f in [c for c in required_fields if c in df.columns]:
        df[f] = [clean_field(v, f) for v in df[f]]
    items = sorted(item_key.unique(), key=lambda s: s.encode("utf-8"))
    set_map = {it: i + 1 for i, it in enumerate(items)}
    df["set"] = item_key.map(set_map)
    df = df.reset_index(drop=True)
    record = _nfc_record(changed, 0)
    if record:
        df.attrs["input_normalisation"] = record
    return df


def _is_number(v) -> bool:
    """Whether a filter value is a number, as R's is.numeric() judges it.

    Python's bool is a kind of int, but R's logical is not numeric, so a YAML true or
    false is never a number here. A NumPy number is one, although NumPy's integers are
    no kind of int. datasheet.py and matching.py apply the same test to a condition's
    window and to a tolerance.
    """
    return isinstance(v, numbers.Real) and not isinstance(v, bool)


def _filter_values(rng) -> list:
    """The bounds or permitted values a filter gives, as a list: those of a list, a
    tuple, an array or a column, and otherwise the one value it is, as an array of no
    dimensions is too."""
    if isinstance(rng, np.ndarray) and rng.ndim == 0:
        return [rng.item()]
    return list(rng) if isinstance(rng, (list, tuple, np.ndarray, pd.Series)) else [rng]


def _plain_text(v):
    """The text a cell, a filter value or a join key is compared by, or None if missing.

    A whole number is written in full. A 0/1 column that one missing value has made float
    holds 1.0, which is '1' here where str() gives '1.0'. Past 2^53, where not every whole
    number is a double, a float is the shortest decimal that reads back as it, and an
    integer keeps all its digits. Any other number has at most 15 significant digits and
    no exponent, '0.00001' where str() gives '1e-05', so 0.1 + 0.2 is '0.3' although the
    two doubles differ. A boolean is TRUE or FALSE, as the R engine writes it. A missing
    value is None and matches nothing. Must stay identical to .plain_text in
    R_workflow/R/io_utils.R, where every whole number past 2^53 is a double.
    """
    if isinstance(v, (bool, np.bool_)):
        return "TRUE" if v else "FALSE"
    if v is None or (not isinstance(v, str) and pd.api.types.is_scalar(v) and pd.isna(v)):
        return None
    if isinstance(v, numbers.Integral):
        return str(int(v))
    return _number_text(v) if _is_number(v) else str(v)


def _number_text(v, exact: bool = False):
    """The text _plain_text gives the number that a value is or, for text, writes, and
    None for any other value.

    '1e-05' and '0.00001' write one number, and so do '01' and '1'. An integer goes
    through its nearest double, which is what R holds. With ``exact``, it keeps all its
    digits, also when a text writes it, so that two integers past 2^53 are told apart.
    Without it, must stay identical to .number_text in R_workflow/R/io_utils.R.
    """
    if not (_NUMERIC_CELL.fullmatch(v) if isinstance(v, str) else _is_number(v)):
        return None
    if exact and (isinstance(v, numbers.Integral) or _INTEGER_CELL.fullmatch(str(v))):
        return str(int(v))
    f = float(v) + 0.0                              # + 0.0 turns -0.0 into 0.0
    if f != f:
        return None
    if math.isinf(f):
        return "Inf" if f > 0 else "-Inf"
    text = repr(f) if f.is_integer() else format(f, ".15g")
    return format(Decimal(text), "f").removesuffix(".0")


def _in_set(cells, values: list) -> np.ndarray:
    """Whether each cell is one of the values a set filter permits.

    The two are compared as _plain_text writes them. Where one is a number and the other a
    text, a text that writes a number counts as that number. Two integers are compared
    exactly, also when a text writes one, and an integer and a float by the double nearest
    the integer. A missing cell is never one of them. Mirrors .in_set in
    R_workflow/R/querying.R, where every number is a double.
    """
    def written(chosen, exact):
        return {_number_text(v, exact) for v in chosen} - {None}

    def is_float(v):
        return _is_number(v) and not isinstance(v, numbers.Integral)

    texts = {_plain_text(v) for v in values} - {None}
    floats = written(filter(is_float, values), False)
    integers = written((v for v in values if isinstance(v, numbers.Integral)
                        and _is_number(v)), True)
    exact = written((v for v in values if not is_float(v)), True)
    nearest = written(values, False)

    def permitted(v):
        if _plain_text(v) in texts:
            return True
        if is_float(v):
            return _number_text(v) in nearest
        return (_number_text(v) in floats
                or _number_text(v, True) in (exact if _is_number(v) else integers))

    return np.array([permitted(v) for v in cells], dtype=bool)


def build_pool(lexicon: pd.DataFrame, filters: dict | None = None) -> pd.DataFrame:
    """Build an experimental candidate pool by filtering a lexicon.

    ``filters`` maps a column to either a two-element numeric range or a list of
    permitted values, either of which may be a list, a tuple, a NumPy array or a pandas
    column. A row missing the filtered column is dropped under either kind, and a range
    with a reversed or non-finite bound is an error rather than an empty pool. So is a
    range on a column that holds text, as one cell such as ``n/a`` makes a column read
    from a CSV file.

    Two numbers make a range, and a boolean is not a number, so YAML's
    ``[true, false]`` is a list of permitted values. It keeps both values of a logical
    column and no row of a column of 0s and 1s. To permit exactly two numbers, write them
    as text, as in ``["1", "3"]``.

    The cells and the permitted values of a list are compared as text. A whole number is
    written in full, ``1`` for 1.0 and ``100000`` for 1e5, and any other number to 15
    significant digits without an exponent, so the computed value ``0.1 + 0.2`` matches
    0.3. Where one of the two is a number and the other is text, text that writes a number
    counts as that number, so ``1e-5``, ``"1e-05"`` and ``"0.00001"`` permit the same
    cells of a numeric column. Two texts match only when they are the same text. Two
    whole numbers are compared exactly at any length. One past 2^53 is compared with a
    float as the double nearest it, which it may share with its neighbours, so an
    identifier that long is better given a letter, which makes it text.

    A filter naming a column the frame does not have is silently skipped, because the
    same function filters lexica, supplied pools and pair tables, and those carry
    different columns. The cost is that a misspelt key silently widens a
    selection, so every caller that takes its filters from a design checks the names
    against the frame first: ``run_pipeline`` for ``pool_filters``,
    ``match_stimuli`` for a condition's ``define_by``, and
    ``select_continuous_pairs`` for both.
    """
    df = lexicon
    if filters:
        for col, rng in filters.items():
            if col not in df.columns:
                continue
            vals = _filter_values(rng)
            if len(vals) == 2 and all(_is_number(v) for v in vals):
                _require_number_cells(lexicon[col], col)
                # YAML's .inf and .nan arrive as ordinary floats, and either one,
                # like a reversed range, silently empties the pool row by row.
                # Non-finite first: a NaN bound would make the reversal test
                # meaningless. Equal bounds stay legal (the zh design uses [2, 2]).
                if not all(math.isfinite(float(v)) for v in vals):
                    raise ValueError(
                        f"lexsync: filter '{col}' has a non-finite bound; "
                        "ranges need finite numbers.")
                if vals[0] > vals[1]:
                    raise ValueError(
                        f"lexsync: filter '{col}' has a reversed range; "
                        "give it as [low, high].")
                df = df[df[col].notna() & (df[col] >= vals[0]) & (df[col] <= vals[1])]
            else:
                df = df[_in_set(df[col], vals)]
    return df.reset_index(drop=True)
