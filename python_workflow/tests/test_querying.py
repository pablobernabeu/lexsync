import math
import re
import unicodedata

import numpy as np
import pandas as pd
import pytest
import yaml

from lexsync.io_utils import read_csv_utf8
from lexsync.querying import (
    _number_text,
    _plain_text,
    add_neighbourhood,
    build_pool,
    load_items,
    load_lexicon,
    load_pool,
    merge_norms,
)

# Every code point Python's str.strip() removes, i.e. every one whose
# str.isspace() is true: the Unicode White_Space property plus the C0
# information separators U+001C-U+001F. Written as code points so the set is
# unambiguous and the source stays readable; test-querying.R pins this same
# list, holding R's stringi trim and Python's str.strip() to one definition.
STRIPPED = [
    0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x1C, 0x1D, 0x1E, 0x1F, 0x20, 0x85, 0xA0,
    0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007,
    0x2008, 0x2009, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
]
# Format characters, not whitespace: a zero-width space, a Mongolian vowel
# separator and a word joiner must survive in both engines.
KEPT = [0x200B, 0x180E, 0x2060]


# The R engine cannot ask Python what it strips: R_workflow/R/querying.R names
# the set instead, as ICU's White_Space plus the four separators. Both sides of
# that equation are asserted -- here against str.strip() itself, and in
# test-querying.R against stringi -- so neither can drift unnoticed.
def test_stripped_is_exactly_the_whitespace_python_strips():
    assert [cp for cp in range(0x110000) if chr(cp).isspace()] == STRIPPED
    assert [chr(cp).strip() for cp in STRIPPED] == [""] * len(STRIPPED)
    assert not any(chr(cp).isspace() for cp in KEPT)


def test_load_lexicon(schema, en_lexicon_path):
    lex = load_lexicon(en_lexicon_path, schema, "english")
    assert {"word", "freq_zipf", "length", "frequency", "id"} <= set(lex.columns)
    assert (lex["length"] == lex["word"].str.len()).all()
    assert lex["word"].is_unique


# Pins the same contract as "load_lexicon needs word and the frequency column the schema
# names" in the R engine's test-querying.R, which stopped at a lexicon without the frequency
# column with an empty message. This engine raised a bare KeyError.
def test_load_lexicon_needs_word_and_the_frequency_column(tmp_path):
    def load(header, text):
        path = tmp_path / "lexicon.csv"
        path.write_text(header + "\ncat,4.5,noun\n", encoding="utf-8")
        return load_lexicon(str(path), yaml.safe_load(text))

    other = "dimensions: {frequency: {column: zipf_us}}"
    for header, text, missing in (
            ("form,freq,pos", "seed: 1", "'word', 'freq_zipf'"),
            ("form,zipf_us,pos", other, "'word'"),
            ("word,freq_zipf,pos", other, "'zipf_us'"),
            # What the schema lists comes first, and the two are required beside it.
            ("word,freq,pos", "lexicon_schema: {required: [aoa, word]}", "'aoa', 'freq_zipf'"),
            ("word,freq_zipf,pos", "lexicon_schema: {required: aoa}", "'aoa'")):
        message = "lexsync: lexicon is missing required column(s): " + missing
        with pytest.raises(ValueError, match=re.escape(message) + "$"):
            load(header, text)
    # A lexicon under another frequency column needs no freq_zipf.
    assert load("word,zipf_us,pos", other)["frequency"].tolist() == [4.5]


def test_add_neighbourhood():
    df = pd.DataFrame({"word": ["cat", "car", "cap", "dog"]})
    out = add_neighbourhood(df, reference=df["word"].tolist(), n_old=2)
    # 'cat' differs from 'car' and 'cap' by a single substitution -> N = 2
    assert int(out.loc[out.word == "cat", "n_density"].iloc[0]) == 2
    assert (out["old20"] > 0).all()


def test_build_pool():
    df = pd.DataFrame({"word": list("abcde"), "frequency": [1, 2, 3, 4, 5], "pos": "n"})
    assert len(build_pool(df, {"frequency": [2, 4]})) == 3
    assert len(build_pool(df, {"pos": "n"})) == 5


# Pins the same contract as "load_lexicon drops rows whose word is missing" in
# the R engine's test-querying.R: a missing word must be dropped, not coerced to
# a word-like string, or the two engines' ids diverge from this row on.
def test_load_lexicon_drops_missing_words(schema, tmp_path):
    path = tmp_path / "gappy.csv"
    path.write_text("word,freq_zipf\ncat,5.0\n,4.0\ndog,3.0\nNA,2.0\ncow,1.0\n", encoding="utf-8")
    lex = load_lexicon(str(path), schema)
    assert lex["word"].tolist() == ["cat", "cow", "dog"]
    assert lex["id"].tolist() == [1, 2, 3]


# Pins the same contract as "load_lexicon strips the whitespace Python strips"
# in the R engine's test-querying.R. The word is the canonical key behind every
# byte-order tie-break, so a word padded with a no-break space must reduce to
# the same key, length and id in both engines.
def test_load_lexicon_strips_unicode_whitespace(schema, tmp_path):
    pad = "".join(chr(cp) for cp in STRIPPED)
    path = tmp_path / "padded.csv"
    body = f'word,freq_zipf\n"{pad}dog{pad}",5.0\n" cat ",4.0\n'
    path.write_text(body, encoding="utf-8")
    lex = load_lexicon(str(path), schema)
    assert lex["word"].tolist() == ["cat", "dog"]
    assert lex["length"].tolist() == [3, 3]
    assert lex["id"].tolist() == [1, 2]


# The mirror of the above: these are format characters, not whitespace, so
# neither engine may strip them. Pinning the boundary stops a future Unicode
# trim from over-reaching and silently re-keying a lexicon.
def test_load_lexicon_keeps_zero_width_characters(schema, tmp_path):
    zw = chr(KEPT[0])
    path = tmp_path / "zw.csv"
    path.write_text(f'word,freq_zipf\n"{zw}dog{zw}",5.0\n', encoding="utf-8")
    lex = load_lexicon(str(path), schema)
    assert lex["word"].tolist() == [f"{zw}dog{zw}"]
    assert lex["length"].tolist() == [5]


# Pins the same contract as "load_lexicon and load_pool lower-case by the full Unicode
# mapping" in test-querying.R. A final capital sigma becomes U+03C2 and U+0130 becomes
# i + U+0307, as str.lower() and the R engine's .lower_invariant() give them. Under
# pandas 3 with pyarrow, the pandas .str.lower() this engine used gave U+03C3 and a
# bare i, so the two engines keyed, sorted and measured these words differently.
def test_load_lexicon_and_load_pool_lower_case_by_the_full_unicode_mapping(schema, tmp_path):
    def text(*cps):
        return "".join(map(chr, cps))
    upper = [text(0x39F, 0x394, 0x39F, 0x3A3), text(0x130) + "stanbul", text(0xC1) + "RBOL"]
    lower = [text(0x69, 0x307) + "stanbul", text(0xE1) + "rbol", text(0x3BF, 0x3B4, 0x3BF, 0x3C2)]
    path = tmp_path / "cased.csv"
    path.write_text("word,freq_zipf\n" + "".join(f"{w},4.0\n" for w in upper),
                    encoding="utf-8")
    lex = load_lexicon(str(path), schema)
    assert lex["word"].tolist() == lower
    assert lex["length"].tolist() == [9, 5, 4]
    assert load_pool(str(path), schema)["pool"]["word"].tolist() == lower


# Pins the same contract as "merge_norms preserves the lexicon's row order" in
# the R engine's test-dimensions.R.
def test_merge_norms_preserves_lexicon_order():
    lex = pd.DataFrame({"word": ["a", "b", "c", "d"], "freq": [1, 2, 3, 4]})
    norms = pd.DataFrame({"word": ["d", "b"], "conc": [1.0, 2.0]})
    out = merge_norms(lex, norms)
    assert out["word"].tolist() == ["a", "b", "c", "d"]
    assert out["freq"].tolist() == [1, 2, 3, 4]
    assert out["conc"].tolist()[1::2] == [2.0, 1.0]
    assert out["conc"].isna().tolist() == [True, False, True, False]
    assert list(out.columns) == ["word", "freq", "conc"]


def test_merge_norms_does_not_join_on_a_missing_key():
    lex = pd.DataFrame({"word": ["cat", None]})
    norms = pd.DataFrame({"word": ["cat", None], "conc": [1.0, 2.0]})
    out = merge_norms(lex, norms)
    assert out["conc"].tolist()[0] == 1.0
    assert out["conc"].isna().tolist() == [False, True]


# Pins the same contract as "merge_norms joins on the same cleaned key" in the R
# engine's test-querying.R: the join key gets the lexicon's own trim and
# case-fold, so a no-break-space-padded norm table still joins in both engines.
def test_merge_norms_trims_the_join_key():
    nbsp = chr(0xA0)
    lex = pd.DataFrame({"word": ["cat", "dog"]})
    norms = pd.DataFrame({"word": [nbsp + "CAT" + nbsp, " dog"], "conc": [1.0, 2.0]})
    out = merge_norms(lex, norms)
    assert out["conc"].tolist() == [1.0, 2.0]


# Pins the same contract as "load_lexicon reports a lexicon left with no rows"
# in the R engine's test-querying.R. R used to die here on base R's "replacement
# has 1 row, data has 0" while Python handed back an empty frame; both engines
# now raise the same message, naming the file.
@pytest.mark.parametrize(
    "body",
    ["word,freq_zipf\n", "word,freq_zipf\n,1.0\nNA,2.0\n", "word,freq_zipf\ncat,\n"],
    ids=["header-only", "no-words", "no-frequencies"],
)
def test_load_lexicon_reports_an_empty_lexicon(schema, tmp_path, body):
    path = tmp_path / "empty.csv"
    path.write_text(body, encoding="utf-8")
    with pytest.raises(ValueError, match="has no usable rows"):
        load_lexicon(str(path), schema, "english")


# Pins the same contract as "load_lexicon refuses a frequency column that is not
# numeric" in test-querying.R. A thousands separator makes the column text under the
# shared reading rule. This engine then failed inside pandas' float conversion, and the
# R engine had read "1,000" as 1000.
def test_load_lexicon_refuses_a_frequency_column_that_is_not_numeric(schema, tmp_path):
    path = tmp_path / "grouped.csv"
    path.write_text('word,freq_zipf\ncat,"1,000"\ndog,2\n', encoding="utf-8")
    msg = ("lexsync: lexicon column 'freq_zipf' must hold plain decimal numbers, "
           "but it holds '1,000'.")
    with pytest.raises(ValueError, match=re.escape(msg)):
        load_lexicon(str(path), schema, "english")


# Pins the same contract as "load_lexicon refuses Zipf values outside 0 to 9" in
# test-querying.R. Frequencies per million saved as freq_zipf were read as Zipf values,
# so a filter on [3.8, 7] selected different words with nothing said. A log count such
# as SUBTLEX-US's Lg10WF stays within the range, and no check on the values can catch it.
def test_load_lexicon_refuses_zipf_values_outside_0_to_9(schema, tmp_path):
    path = tmp_path / "per_million.csv"
    path.write_text("word,freq_zipf\nthe,29449.18\ndog,192.76\n", encoding="utf-8")
    msg = ("lexsync: freq_zipf values reach 29449.2, which looks like frequencies per "
           "million; convert with Zipf = log10(per million) + 3 or use normalise_lexicon().")
    with pytest.raises(ValueError, match=re.escape(msg)):
        load_lexicon(str(path), schema, "english")
    path.write_text("word,freq_zipf\nthe,7.5\ndog,-0.25\n", encoding="utf-8")
    with pytest.raises(ValueError, match=re.escape("freq_zipf values fall to -0.25, below 0")):
        load_lexicon(str(path), schema, "english")
    # The ends of the scale are Zipf values, and a log count passes.
    path.write_text("word,freq_zipf\nthe,9\ndog,0\ncat,6.1766\n", encoding="utf-8")
    assert len(load_lexicon(str(path), schema, "english")) == 3


def test_missing_column_raises(schema, tmp_path):
    bad = tmp_path / "bad.csv"
    pd.DataFrame({"notword": ["x"]}).to_csv(bad, index=False)
    # pytest.raises, as everywhere else in this file. The try/assert False form
    # this replaces passes for the wrong reason under `python -O`, which strips
    # asserts: the call would raise nothing, the vanished assert would not
    # complain, and the test would report success having checked nothing.
    with pytest.raises(ValueError, match="required column"):
        load_lexicon(str(bad), schema)


# Pins the same contract as "load_items trims the ASCII whitespace readr trims"
# in the R engine's test-querying.R. Both engines' readers trim every field, so
# the same padded table gives the same stimulus text, set ids and condition
# labels in each.
def test_load_items_trims_ascii_whitespace(tmp_path):
    path = tmp_path / "items.csv"
    path.write_text(
        "item,condition,target\n"
        '"  i2  ","  related  ","  padded target  "\n'
        '"\ti1\t","\tunrelated\t","\ttab padded\t"\n',
        encoding="utf-8",
    )
    items = load_items(str(path), ["target"])
    assert items["target"].tolist() == ["padded target", "tab padded"]
    assert items["condition"].tolist() == ["related", "unrelated"]
    # The set id is byte order over the trimmed item, so the padding must not
    # decide it: trimmed, 'i1' sorts before 'i2'.
    assert items["set"].tolist() == [2, 1]


# A no-break space is not ASCII whitespace and readr does not touch it, so
# neither engine may: this pins the boundary that keeps the two readers agreed.
def test_load_items_keeps_non_ascii_whitespace(tmp_path):
    nbsp = chr(0xA0)
    path = tmp_path / "nbsp.csv"
    body = f'item,condition,target\ni1,related,"{nbsp}cat{nbsp}"\n'
    path.write_text(body, encoding="utf-8")
    items = load_items(str(path), ["target"])
    assert items["target"].tolist() == [f"{nbsp}cat{nbsp}"]


# Pins the same contract as "load_items refuses missing or blank cells" in the R
# engine's test-querying.R. A missing cell used to arrive as NaN, be stringified
# to the literal 'nan' and flow on; a blank condition then defeated the hash-key
# guard downstream. Both readers read a blank, 'NA' or all-whitespace cell as
# missing, and the message is the same.
@pytest.mark.parametrize(
    "body,col",
    [
        ("item,condition,target\n,related,cat\n", "item"),
        ("item,condition,target\ni1,,cat\n", "condition"),
        ("item,condition,target\ni1,related,\n", "target"),
        ('item,condition,target\ni1,"   ",cat\n', "condition"),
        ("item,condition,target\ni1,NA,cat\n", "condition"),
    ],
    ids=["blank-item", "blank-condition", "blank-target",
         "whitespace-condition", "literal-NA"],
)
def test_load_items_refuses_missing_cells(tmp_path, body, col):
    path = tmp_path / "items.csv"
    path.write_text(body, encoding="utf-8")
    msg = ("lexsync: the items table has missing value(s) in column '%s'; "
           "every item, condition and presented field must be filled." % col)
    with pytest.raises(ValueError, match=re.escape(msg)):
        load_items(str(path), ["target"])


# The boundary of the refusal above: both readers treat only '' and 'NA' as
# missing, so a literal 'nan' is a kept value and must stay one.
def test_load_items_keeps_a_literal_nan_label(tmp_path):
    path = tmp_path / "nan.csv"
    path.write_text("item,condition,target\ni1,nan,cat\n", encoding="utf-8")
    items = load_items(str(path), ["target"])
    assert items["condition"].tolist() == ["nan"]


# Pins the same contract as "load_items refuses a duplicate item and condition
# pair" in the R engine's test-querying.R: it is the pair that must be unique,
# so the same item under another condition passes.
def test_load_items_refuses_a_duplicate_item_condition_pair(tmp_path):
    path = tmp_path / "dup.csv"
    path.write_text(
        "item,condition,target\ni1,related,cat\ni1,unrelated,dog\ni1,related,cow\n",
        encoding="utf-8")
    msg = ("lexsync: the items table repeats item 'i1' for condition 'related'; "
           "each item and condition pair may appear once.")
    with pytest.raises(ValueError, match=re.escape(msg)):
        load_items(str(path), ["target"])


# Pins the same contract as "load_items keeps numeric ids as written" in the R
# engine's test-querying.R. `item` is now read as text: left to inference, both
# readers number-parsed '01' down to 1 (and pandas float-promoted the whole
# column to '1.0' ids whenever any cell was missing), so ids must survive
# exactly as written.
def test_load_items_keeps_numeric_ids_as_written(tmp_path):
    path = tmp_path / "ids.csv"
    path.write_text("item,condition,target\n01,related,cat\n2,related,dog\n",
                    encoding="utf-8")
    items = load_items(str(path), ["target"])
    assert items["item"].tolist() == ["01", "2"]
    assert items["set"].tolist() == [1, 2]


# Spanish words written once with a precomposed accent (NFC) and once with the base
# letter and a combining acute (NFD). The NFD forms are derived with unicodedata, since
# a literal one looks exactly like its NFC twin in the source. test-querying.R builds
# the same strings with intToUtf8().
NFC_WORDS = ["avión", "limón", "café", "árbol"]
NFD_WORDS = [unicodedata.normalize("NFD", w) for w in NFC_WORDS]


# Pins the same contract as "NFC and NFD spellings are one word" in the R engine's
# test-querying.R. The two spellings used to be two words of different lengths, so a
# matcher could put one in each condition of a single matched set. After trimming and
# case-folding, every word is normalised to NFC, and the first row in file order wins.
def test_nfc_and_nfd_spellings_are_one_word(schema, tmp_path):
    path = tmp_path / "mixed.csv"
    rows = ["word,grp,freq_zipf"]
    # Interleaved, so the row kept for a word is sometimes the NFD one.
    for i, (nfc, nfd) in enumerate(zip(NFC_WORDS, NFD_WORDS, strict=True)):
        first, second = (nfc, nfd) if i % 2 == 0 else (nfd, nfc)
        rows += [f"{first},a,{4 + i}", f"{second.upper()},b,{4 + i}"]
    path.write_text("\n".join(rows) + "\n", encoding="utf-8")

    for frame in (load_pool(str(path), schema)["pool"], load_lexicon(str(path), schema)):
        assert len(frame) == len(NFC_WORDS)
        assert all(unicodedata.is_normalized("NFC", w) for w in frame["word"])
        assert sorted(frame["word"]) == sorted(NFC_WORDS)
        assert frame["length"].tolist() == [len(w) for w in frame["word"]]
        # The first row in file order is kept, which is grp a for every word.
        assert set(frame["grp"]) == {"a"}
        # One of each word's two rows is NFD after case-folding, which keeps the
        # accent decomposed or composed as written. So four forms changed under NFC,
        # and eight distinct keys became four.
        assert frame.attrs["input_normalisation"] == {"changed": 4, "collapsed": 4}


# Clean input carries no normalisation record, so no shipped datasheet changes.
def test_nfc_input_carries_no_normalisation_record(schema, en_lexicon_path):
    assert "input_normalisation" not in load_lexicon(en_lexicon_path, schema).attrs


# Pins the same contract as "an NFD norm key joins an NFC lexicon" in the R engine's
# test-querying.R. The key used to miss, and the dimension was silently NaN.
def test_an_nfd_norm_key_joins_an_nfc_lexicon():
    lex = pd.DataFrame({"word": NFC_WORDS})
    norms = pd.DataFrame({"word": NFD_WORDS, "conc": [1.0, 2.0, 3.0, 4.0]})
    out = merge_norms(lex, norms)
    assert out["conc"].tolist() == [1.0, 2.0, 3.0, 4.0]


# Pins the same contract as "load_items stores its text in NFC" in the R engine's
# test-querying.R: the item id, the condition and every presented field.
def test_load_items_stores_its_text_in_nfc(tmp_path):
    path = tmp_path / "items.csv"
    path.write_text(
        "item,condition,target\n"
        f"{NFD_WORDS[0]},{NFD_WORDS[1]},{NFD_WORDS[2]}\n"
        f"{NFC_WORDS[0]},x,{NFC_WORDS[3]}\n",
        encoding="utf-8")
    items = load_items(str(path), ["target"])
    assert items["item"].tolist() == [NFC_WORDS[0], NFC_WORDS[0]]
    assert items["condition"].tolist() == [NFC_WORDS[1], "x"]
    assert items["target"].tolist() == [NFC_WORDS[2], NFC_WORDS[3]]
    # One item in NFC and NFD is one item, so both rows share a set.
    assert items["set"].tolist() == [1, 1]
    assert items.attrs["input_normalisation"] == {"changed": 3, "collapsed": 0}


# Pins the same contract as "build_pool refuses a reversed range" in the R
# engine's test-querying.R: [7, 3] used to empty the pool without a word.
def test_build_pool_refuses_a_reversed_range():
    df = pd.DataFrame({"word": list("abcde"), "frequency": [1, 2, 3, 4, 5]})
    msg = "lexsync: filter 'frequency' has a reversed range; give it as [low, high]."
    with pytest.raises(ValueError, match=re.escape(msg)):
        build_pool(df, {"frequency": [7, 3]})


# Pins the same contract as "build_pool refuses a non-finite bound" in the R
# engine's test-querying.R: YAML's .nan/.inf used to drop every row silently.
def test_build_pool_refuses_a_non_finite_bound():
    df = pd.DataFrame({"word": list("abcde"), "frequency": [1, 2, 3, 4, 5]})
    msg = "lexsync: filter 'frequency' has a non-finite bound; ranges need finite numbers."
    for bad in ([float("nan"), 4.0], [2.0, float("inf")]):
        with pytest.raises(ValueError, match=re.escape(msg)):
            build_pool(df, {"frequency": bad})


# Equal bounds are a point, not a reversal: the zh design filters with [2, 2].
def test_build_pool_keeps_a_degenerate_range():
    df = pd.DataFrame({"word": list("abcde"), "frequency": [1, 2, 3, 4, 5]})
    assert build_pool(df, {"frequency": [2, 2]})["word"].tolist() == ["b"]


def test_build_pool_takes_bounds_computed_with_numpy():
    # A NumPy integer is no Python int, so bounds computed with NumPy were compared as
    # permitted values, and an array was one value that no cell matches. The filter then
    # kept two rows or none, without a word.
    df = pd.DataFrame({"word": list("abcde"), "frequency": [1, 2, 3, 4, 5],
                       "flag": [True, False, True, False, True]})
    low, high = np.int64(2), np.int64(4)
    for bounds in ([low, high], (low, high), [np.float32(2), np.int8(4)],
                   np.array([2, 4]), pd.Series([2, 4], index=[7, 8])):
        assert build_pool(df, {"frequency": bounds})["word"].tolist() == ["b", "c", "d"]
    with pytest.raises(ValueError, match="filter 'frequency' has a reversed range"):
        build_pool(df, {"frequency": np.array([4, 2])})
    # Three numbers are permitted values, and two booleans are no range.
    for values in ([low, high, np.int64(5)], np.array([2.0, 4.0, 5.0])):
        assert build_pool(df, {"frequency": values})["word"].tolist() == ["b", "d", "e"]
    assert build_pool(df, {"flag": np.array([True, False])})["word"].tolist() == list("abcde")
    assert build_pool(df, {"flag": np.True_})["word"].tolist() == ["a", "c", "e"]


def _text_column(name, held):
    """The error for a text column where numbers are needed, the same in both engines."""
    return re.escape(
        "lexsync: column '%s' is needed as numbers, but it holds the text '%s'. Write "
        "every value as a plain number and leave a missing one empty." % (name, held))


# Pins the same contract as "build_pool refuses a range on a text column" in the R
# engine's test-querying.R. One 'n/a' cell leaves a norm column text. The R engine then
# compared the bounds as text, and this one failed with a TypeError of Python's own.
def test_build_pool_refuses_a_range_on_a_text_column(tmp_path):
    path = tmp_path / "norms.csv"
    path.write_text("word,aoa,rated,code,none\ncat,3.1,TRUE,,\ndog,4.2,FALSE,,\n"
                    "tax,10.4,TRUE,,\nlaw,9.8,,,\noat,n/a,TRUE,,\n", encoding="utf-8")
    lex = merge_norms(pd.DataFrame({"word": ["cat", "dog", "tax", "law", "oat"]}), str(path))
    for bounds in ([1, 5], [3, 11]):
        with pytest.raises(ValueError, match=_text_column("aoa", "n/a")):
            build_pool(lex, {"aoa": bounds})
    # The cell is named even where an earlier filter has already dropped its row.
    with pytest.raises(ValueError, match=_text_column("aoa", "n/a")):
        build_pool(lex, {"word": ["cat", "dog"], "aoa": [1, 5]})
    # Numbers held as text are text too, and a category is judged by its values.
    lex["code"] = ["3", "4", "10", "9", None]
    with pytest.raises(ValueError, match=_text_column("code", "3")):
        build_pool(lex, {"code": [1, 5]})
    lex["code"] = lex["code"].astype("category")
    with pytest.raises(ValueError, match=_text_column("code", "3")):
        build_pool(lex, {"code": [1, 5]})
    # A set of values is compared as text, a logical column counts as 0 and 1, and a
    # column with no values at all is numeric and keeps no row.
    assert build_pool(lex, {"aoa": ["3.1", "n/a"]})["word"].tolist() == ["cat", "oat"]
    assert build_pool(lex, {"rated": [1, 5]})["word"].tolist() == ["cat", "tax", "oat"]
    assert len(build_pool(lex, {"none": [1, 5]})) == 0
    lex["none"] = pd.Series([None] * 5, dtype=object)
    assert len(build_pool(lex, {"none": [1, 5]})) == 0


# The lexicon of the four tests below, which test-querying.R writes row for row. Four
# words lack `animate` and one lacks `n_morph`, so this engine's reader holds both
# columns as floats. `is_noun` is logical, and `is_noun01` holds the same codes as 0
# and 1.
def _coded_lexicon(schema, tmp_path):
    rows = ["word,freq_zipf,animate,n_morph,is_noun,is_noun01"]
    for i in range(40):
        animate = "" if i % 10 == 9 else str(i % 2)
        n_morph = "" if i == 0 else str(1 + i % 3)
        noun = i % 3 != 0
        rows.append(f"w{i:02d},{3 + i % 4},{animate},{n_morph},"
                    f"{'TRUE' if noun else 'FALSE'},{int(noun)}")
    path = tmp_path / "coded.csv"
    path.write_text("\n".join(rows) + "\n", encoding="utf-8")
    return load_lexicon(str(path), schema)


def _n_selected(lex, text):
    """The rows build_pool keeps under a filter written as a design writes it."""
    return len(build_pool(lex, yaml.safe_load(text)))


# Pins the same contract as "a 0/1 norm with blanks filters categorically" in the R
# engine's test-querying.R. One missing value makes the column float, and the filter
# compared '1.0' with '1'. A condition on a norm that leaves some words uncovered thus
# selected nothing in this engine, where the R engine selected.
def test_a_zero_one_norm_with_blanks_filters_categorically(schema, tmp_path):
    lex = _coded_lexicon(schema, tmp_path)
    assert int(lex["animate"].isna().sum()) == 4
    assert lex["animate"].dtype == "float64"
    assert _n_selected(lex, "{animate: 1}") == 16
    assert _n_selected(lex, "{animate: 0}") == 20
    assert _n_selected(lex, "{animate: [1]}") == 16
    # A quoted code is text, compared with the cell as the R engine writes it: '1'.
    assert _n_selected(lex, "{animate: '1'}") == 16


# Pins the same contract as "a float column filters on whole values" in the R engine's
# test-querying.R.
def test_a_float_column_filters_on_whole_values(schema, tmp_path):
    lex = _coded_lexicon(schema, tmp_path)
    assert _n_selected(lex, "{n_morph: [1, 2, 3]}") == 39
    assert _n_selected(lex, "{n_morph: [1.0, 2.0, 3.0]}") == 39
    # Beside text, a number is text too, written without a decimal point.
    assert _n_selected(lex, "{n_morph: [1, a]}") == 13


# Pins the same contract as "a set filter finds a round number" in the R engine's
# test-querying.R. That engine compared the cell 100000 as '1e+05', and this one a
# number under 0.0001 as '1e-05', so a filter that permitted it kept no row.
def test_a_set_filter_finds_a_round_number(tmp_path):
    path = tmp_path / "round.csv"
    path.write_text("word,size\naa,100000\nbb,300000\ncc,7\ndd,0.00001\nee,0.5\nff,\n",
                    encoding="utf-8")
    lex = read_csv_utf8(str(path))

    def kept(text):
        return build_pool(lex, yaml.safe_load(text))["word"].tolist()

    assert kept("{size: [100000]}") == ["aa"]
    assert kept("{size: 100000}") == ["aa"]
    assert kept("{size: [100000, 300000, 7]}") == ["aa", "bb", "cc"]
    # Two numbers are a range, so a set of two is written as text, as the file has them.
    assert kept("{size: ['100000', '300000']}") == ["aa", "bb"]
    assert kept("{size: ['0.00001', '0.5']}") == ["dd", "ee"]
    assert kept("{size: [100000, x]}") == ["aa"]
    assert kept("{size: [0.00001, 0.5, x]}") == ["dd", "ee"]


# Pins the same texts as "a number is compared by one text" in the R engine's
# test-querying.R. The 13th and 14th numbers lie halfway between two decimals of 15
# digits, and the last is the smallest double.
def test_a_number_is_compared_by_one_text():
    numbers = [100000, 1e-5, 0.1 + 0.2, 1 / 3, 2.9999999999999996, -0.5, -0.0, 2.0 ** 53,
               20261224123456789.0, 1e23, 1e15, 123456789012345.6, 100000000000000.5,
               100000000000001.5, 1234567890123456.5, math.inf, 0.1234567890123455, 5e-324]
    texts = ["100000", "0.00001", "0.3", "0.333333333333333", "3", "-0.5", "0",
             "9007199254740992", "20261224123456788", "100000000000000000000000",
             "1000000000000000", "123456789012346", "100000000000000", "100000000000002",
             "1234567890123460", "Inf", "0.123456789012345",
             "0." + "0" * 323 + "494065645841247"]
    assert [_plain_text(v) for v in numbers] == texts
    assert [_number_text(v) for v in numbers] == texts
    # A text that writes a number has that number's text, and any other text has none.
    written = ["1e+05", "1E-5", "+0.30", ".5", "3.", "01", "-0", "20261224123456789"]
    assert [_number_text(v) for v in written] == [
        "100000", "0.00001", "0.3", "0.5", "3", "1", "0", "20261224123456788"]
    others = ["x", "1,000", "1\n", "Inf", "", None, math.nan, True]
    assert [_number_text(v) for v in others] == [None] * len(others)
    # Python holds a whole number in full, whatever its length.
    assert _plain_text(20261224123456789) == "20261224123456789"
    assert _number_text(np.int64(20261224123456789)) == "20261224123456788"
    for v in (np.int64(20261224123456789), "20261224123456789", "+020261224123456789"):
        assert _number_text(v, exact=True) == "20261224123456789"
    assert [_number_text(v, exact=True) for v in numbers + others] == texts + [None] * len(others)


def test_a_set_filter_tells_long_whole_numbers_apart():
    # Beside a text, a cell past 2^53 also matched its neighbours, and as a number, the
    # filter kept a neighbour alone. R holds such numbers as doubles, so this is Python's.
    ids = [20261224123456789, 20261224123456788, 20261224123456790, 7]
    whole = pd.DataFrame({"word": ["aa", "bb", "cc", "dd"], "id": ids})
    text = whole.assign(id=[str(i) for i in ids])

    def kept(frame, values):
        return build_pool(frame, {"id": values})["word"].tolist()

    for values in (ids[0], str(ids[0]), [str(ids[0]), "x"], [ids[0], "x"]):
        assert kept(whole, values) == ["aa"]
        assert kept(text, values) == ["aa"]
    # A float holds the nearest double, which the first two share.
    assert kept(whole, float(ids[0])) == ["aa", "bb"]
    assert kept(whole.assign(id=whole["id"].astype(float)), str(ids[0])) == ["aa", "bb"]


# Pins the same contract as "a set filter matches a number however it is written" in the
# R engine's test-querying.R.
def test_a_set_filter_matches_a_number_however_it_is_written():
    def kept(col, wanted):
        words = ["aa", "bb", "cc", "dd", "ee"][:len(col)]
        return build_pool(pd.DataFrame({"word": words, "col": col}),
                          {"col": wanted})["word"].tolist()

    # A computed decimal matches the decimal it is meant to be.
    steps = [0.1, 0.1 + 0.2, 0.7 - 0.1]
    assert kept(steps, [0.3, 0.6, 0.7]) == ["bb", "cc"]
    for wanted in (0.3, "0.3", ["0.30000000000000004", "x"]):
        assert kept(steps, wanted) == ["bb"]
    # A number given as text, in any form, against numbers.
    sizes = [100000, 300000, 1e-5]
    for wanted in (["1e+05", "x"], ["1e5", "x"], ["100000.0", "x"], [1e5, "x"]):
        assert kept(sizes, wanted) == ["aa"]
    for wanted in (["1e-05", "x"], ["0.00001", "x"], "1E-5", 1e-5):
        assert kept(sizes, wanted) == ["cc"]
    # A number against text, as one cell such as 'n/a' leaves a column. Text against text
    # is compared as it stands.
    sizes = ["1e+05", "100000", "1e-05", "n/a", None]
    assert kept(sizes, 100000) == ["aa", "bb"]
    assert kept(sizes, 1e-5) == ["cc"]
    assert kept(sizes, [1e-5, "n/a", None]) == ["cc", "dd"]
    assert kept(sizes, "100000") == ["bb"]
    assert kept(sizes, None) == []
    # Two whole numbers that agree to 15 digits are two numbers.
    ids = [20261224123456789, 20261224123456785]
    for col in (ids, [float(v) for v in ids]):
        assert kept(col, 20261224123456789) == ["aa"]
        assert kept(col, "20261224123456785") == ["bb"]


# A NumPy array of no dimensions is one value, as np.array(4) or the result of a NumPy
# reduction is.
def test_build_pool_takes_an_array_of_no_dimensions_as_one_value():
    lex = pd.DataFrame({"word": ["aa", "bb"], "length": [3, 4]})
    assert build_pool(lex, {"length": np.array(4)})["word"].tolist() == ["bb"]


# Pins the same contract as "a boolean filter on a logical column" in the R engine's
# test-querying.R. [true, false] was taken for a reversed numeric range and refused.
def test_a_boolean_filter_on_a_logical_column(schema, tmp_path):
    lex = _coded_lexicon(schema, tmp_path)
    assert _n_selected(lex, "{is_noun: [true, false]}") == 40
    assert _n_selected(lex, "{is_noun: [false, true]}") == 40
    assert _n_selected(lex, "{is_noun: [true]}") == 26
    assert _n_selected(lex, "{is_noun: ['TRUE']}") == 26


# Pins the same contract as "a boolean filter on a 0/1 column selects nothing" in the R
# engine's test-querying.R. A boolean is not a number in R, and as text it is TRUE or
# FALSE, which no 0/1 cell is.
def test_a_boolean_filter_on_a_zero_one_column_selects_nothing(schema, tmp_path):
    lex = _coded_lexicon(schema, tmp_path)
    assert _n_selected(lex, "{is_noun01: [true, false]}") == 0
    assert _n_selected(lex, "{is_noun01: true}") == 0
    assert _n_selected(lex, "{is_noun01: 1}") == 26


# Pins the same words as "a filter with a null or a boolean is a set" in the R engine's
# test-querying.R, which dropped the null, read the boolean as 1 and took the two numbers
# left for a range.
def test_a_filter_with_a_null_or_a_boolean_is_a_set():
    d = pd.DataFrame({"word": list("abcde"), "z": [0.5, 1, 2, 2.5, 3],
                      "pos": ["n", "v", "n", None, "FALSE"]})
    for text, kept in (("{z: [1, 3]}", "bcde"), ("{z: [~, 1, 3]}", "be"),
                       ("{z: [3, 0.5, ~]}", "ae"), ("{z: [~, 2]}", "c"),
                       ("{z: [true, 2.5]}", "d"), ("{z: [2.5, false]}", "d"),
                       ("{pos: [1, false]}", "e")):
        assert "".join(build_pool(d, yaml.safe_load(text))["word"]) == kept, text


def _neighbourhood_by_loop(words, reference, n_old=20):
    """The word-by-word computation add_neighbourhood used before it was vectorised,
    kept here as the specification the matrix version must reproduce."""
    import numpy as np
    from rapidfuzz.distance import Hamming, Levenshtein
    ref = list(dict.fromkeys(reference))
    n_density, old = [], []
    for w in words:
        same_len = [r for r in ref if len(r) == len(w)]
        n_density.append(int(sum(Hamming.distance(w, s) == 1 for s in same_len)))
        ld = np.array([Levenshtein.distance(w, r) for r in ref], dtype=float)
        ld = ld[ld > 0]
        k = min(n_old, ld.size)
        old.append(float(np.mean(np.partition(ld, k - 1)[:k])) if k else float("nan"))
    return n_density, old


def test_vectorised_add_neighbourhood_equals_the_loop_on_500_words(schema, en_lexicon_path):
    lex = load_lexicon(en_lexicon_path, schema)
    reference = lex["word"].tolist()
    # 500 words spread over the byte order, so every length the lexicon holds is in.
    sample = lex.iloc[::6].head(500).reset_index(drop=True)
    out = add_neighbourhood(sample[["word"]], reference=reference)
    n_density, old = _neighbourhood_by_loop(sample["word"].tolist(), reference)
    assert out["n_density"].tolist() == n_density
    assert out["old20"].tolist() == old


def test_add_neighbourhood_handles_an_empty_frame_and_reference():
    empty = add_neighbourhood(pd.DataFrame({"word": pd.Series([], dtype=object)}),
                              reference=["cat"])
    assert empty["n_density"].tolist() == [] and empty["old20"].tolist() == []
    alone = add_neighbourhood(pd.DataFrame({"word": ["cat"]}), reference=["cat"])
    assert alone["n_density"].tolist() == [0]
    assert pd.isna(alone["old20"].iloc[0])


def test_load_pool_keeps_only_reference_members_in_the_reference(schema, tmp_path):
    from lexsync.querying import load_pool
    lexicon = tmp_path / "lexicon.csv"
    lexicon.write_text("word,freq_zipf,reference_member\ncat,5.0,1\ncap,4.0,0\n"
                       "cot,4.1,1\ndog,5.2,0\n", encoding="utf-8")
    pool = tmp_path / "pool.csv"
    pool.write_text("word\ncat\ndog\n", encoding="utf-8")
    res = load_pool(str(pool), schema, lexicon=str(lexicon))
    assert res["reference"] == ["cat", "cot"]


def test_a_reference_member_column_must_hold_zero_or_one(schema, tmp_path):
    from lexsync.querying import load_pool
    lexicon = tmp_path / "lexicon.csv"
    lexicon.write_text("word,freq_zipf,reference_member\ncat,5.0,1\ncap,4.0,2\n",
                       encoding="utf-8")
    pool = tmp_path / "pool.csv"
    pool.write_text("word\ncat\n", encoding="utf-8")
    with pytest.raises(ValueError, match="lexsync: lexicon column 'reference_member' must "
                                         "hold 0 or 1 for every word."):
        load_pool(str(pool), schema, lexicon=str(lexicon))
    lexicon.write_text("word,freq_zipf,reference_member\ncat,5.0,0\ncap,4.0,0\n",
                       encoding="utf-8")
    with pytest.raises(ValueError, match="lexsync: lexicon column 'reference_member' marks "
                                         "no word as a member of the neighbourhood "
                                         "reference."):
        load_pool(str(pool), schema, lexicon=str(lexicon))
