import bz2
import codecs
import gzip
import io
import lzma
import re
import struct
import zipfile

import pandas as pd
import pytest
import yaml

from lexsync.counterbalancing import counterbalance
from lexsync.io_utils import (
    _is_continuous,
    clean_field,
    read_config,
    read_csv_utf8,
    sha256_file,
    slugify,
    write_csv_utf8,
)

# The R engine (readr) writes LF on every platform, so LF is the cross-engine
# contract. test-io_utils.R pins these same bytes and this same digest.
EXPECTED_BYTES = b"word,condition\ncat,high\ndog,low\n"
EXPECTED_SHA256 = "8084f4888fa65455ee56e7eca2954b07b114f5b962bb78c6e8c73c9928e66ad5"


def _frame():
    return pd.DataFrame({"word": ["cat", "dog"], "condition": ["high", "low"]})


def test_write_csv_utf8_pins_lf_on_every_platform(tmp_path):
    path = write_csv_utf8(_frame(), str(tmp_path / "s.csv"))
    assert open(path, "rb").read() == EXPECTED_BYTES


def test_write_csv_utf8_digest_is_platform_independent(tmp_path):
    # The datasheet advertises this digest as provenance, so it must be fixed by
    # the content alone -- not by the os.linesep of the machine that ran it.
    path = write_csv_utf8(_frame(), str(tmp_path / "s.csv"))
    assert sha256_file(path) == EXPECTED_SHA256


def test_write_csv_utf8_round_trips(tmp_path):
    # read_csv_utf8 gives text columns the object dtype under every pandas, so the
    # frame read back is compared with object columns. pandas 3 builds _frame() with
    # its own "str" dtype, and DataFrame.equals compares dtypes as well as values.
    path = write_csv_utf8(_frame(), str(tmp_path / "nested" / "s.csv"))
    assert read_csv_utf8(path).equals(_frame().astype(object))


def test_read_csv_utf8_keeps_words_that_look_like_missing_values(tmp_path):
    path = tmp_path / "s.csv"
    path.write_bytes(b"word,gloss\nnull,x\nnan,y\n,z\nNA,w\n")
    out = read_csv_utf8(str(path))
    assert list(out["word"][:2]) == ["null", "nan"]
    assert out["word"][2:].isna().all()


# The datasheet's numbers used to go through format specifications such as :.3f,
# which round correctly here but differently from R's sprintf(), which hands the
# rounding to the platform's C library: R 4.6.1 on Windows printed 0.0825 at three
# places as "0.082" and 0.165 at two as "0.16". _fmt_dp prints the integer that
# _round_dp's own arithmetic gives, so no printf rounds anything. test-io_utils.R
# pins the same strings for .fmt_dp.
def test_fmt_dp_rounds_half_away_from_zero_without_a_printf():
    from lexsync.io_utils import _fmt_dp, _round_dp
    assert _fmt_dp(0.0825, 3) == "0.083"
    assert _fmt_dp(0.1125, 3) == "0.113"
    assert _fmt_dp(0.165, 2) == "0.17"
    assert _fmt_dp(0.0005, 4) == "0.0005"
    assert _fmt_dp(-0.0825, 3) == "-0.083"
    assert _fmt_dp(-0.465, 2) == "-0.47"
    assert _fmt_dp(1, 4) == "1.0000"
    assert _fmt_dp(3.05, 3) == "3.050"
    assert _fmt_dp(12.5, 0) == "13"
    # A value that rounds to zero never prints as "-0".
    assert _fmt_dp(-0.0004, 3) == "0.000"
    # The stored record keeps four places, so a display at three rounds twice:
    # 0.08249 is stored as 0.0825 and shown as 0.083. This is the documented residual.
    assert _fmt_dp(_round_dp(0.08249, 4), 3) == "0.083"
    # Missing values print the placeholder.
    assert _fmt_dp(None, 2) == "--"
    assert _fmt_dp(float("nan"), 2) == "--"
    assert _fmt_dp(None, 2, na="n/a") == "n/a"
    assert [_fmt_dp(v, 2) for v in (float("inf"), float("-inf"))] == ["Inf", "-Inf"]


# A setting such as an alpha, a bound or a tolerance k, and the confidence level an
# alpha gives, are printed with %g once the shared rounder has taken them to six
# places, so 1 - 2 * 0.05 prints as 90 and a bound read as 1.0 or 1 prints as 1 in
# both engines. test-io_utils.R pins the same strings for .fmt_g.
def test_fmt_g_prints_a_setting_without_trailing_digits():
    from lexsync.io_utils import _fmt_g
    assert _fmt_g((1 - 2 * 0.05) * 100) == "90"
    assert _fmt_g((1 - 2 * 0.005) * 100) == "99"
    assert _fmt_g((1 - 2 * 0.001) * 100) == "99.8"
    assert [_fmt_g(v) for v in (0.05, 0.5, 1.0, 1, 1.5, 2.0)] == [
        "0.05", "0.5", "1", "1", "1.5", "2"]



def _csv_fixture():
    """The CSV-reading fixture, built row by row exactly as test-io_utils.R builds it.

    1,200 rows, so that a reader guessing types from the first 1,000 sees only numbers
    in `late` and misses the 'n/a' at row 1,101.
    """
    lines = ["word , freq_zipf,pos,tf,flag,grouped,late,date,miss,n,num,inf"]
    for i in range(1, 1201):
        lines.append(",".join([
            "w%04d" % i,
            " 3.25 " if i == 1 else "4.5",
            {1: '" NOUN "', 2: "\tverb\t", 3: ""}.get(i, "noun"),
            "T" if i % 2 else "F",
            "" if i == 4 else ("TRUE" if i % 2 else "False"),
            '"1,000"' if i == 1 else "2",
            "n/a" if i == 1101 else str(i),
            "2026-10-02",
            {1: " NA ", 2: '"NA"'}.get(i, "1.5"),
            str(i),
            {1: "+1.5", 2: ".5", 3: "5.", 4: "-2E-2", 5: "1e3"}.get(i, "0"),
            "Inf" if i == 1 else "1",
        ]))
    return ("\n".join(lines) + "\n").encode("ascii")


def _kind(col):
    """A column's type as the cross-engine contract names it."""
    if col.dtype == "int64":
        return "integer"
    if col.dtype == "float64":
        return "number"
    if col.dtype == bool or all(isinstance(v, bool) for v in col.dropna()):
        return "logical"
    return "text"


def _cells(col, n):
    return [None if pd.isna(v) else v for v in col[:n]]


# The same fixture, types and values are pinned by "one CSV fixture reads the same in
# both engines" in test-io_utils.R.
def test_one_csv_fixture_reads_the_same_in_both_engines(tmp_path):
    path = tmp_path / "f.csv"
    path.write_bytes(_csv_fixture())
    out = read_csv_utf8(str(path))
    assert list(out.columns) == ["word", "freq_zipf", "pos", "tf", "flag", "grouped",
                                 "late", "date", "miss", "n", "num", "inf"]
    assert {c: _kind(out[c]) for c in out.columns} == {
        "word": "text", "freq_zipf": "number", "pos": "text", "tf": "text",
        "flag": "logical", "grouped": "text", "late": "text", "date": "text",
        "miss": "number", "n": "integer", "num": "number", "inf": "text"}
    assert len(out) == 1200
    assert _cells(out["freq_zipf"], 2) == [3.25, 4.5]
    assert _cells(out["pos"], 4) == ["NOUN", "verb", None, "noun"]
    assert _cells(out["tf"], 2) == ["T", "F"]
    assert _cells(out["flag"], 5) == [True, False, True, None, True]
    assert _cells(out["grouped"], 2) == ["1,000", "2"]
    assert out["late"][1100] == "n/a" and out["late"][0] == "1"
    assert out["date"][0] == "2026-10-02"
    assert _cells(out["miss"], 3) == [None, None, 1.5]
    assert list(out["n"]) == list(range(1, 1201))
    assert _cells(out["num"], 6) == [1.5, 0.5, 5.0, -0.02, 1000.0, 0.0]
    assert _cells(out["inf"], 2) == ["Inf", "1"]


def test_read_csv_utf8_keeps_as_character_columns_as_trimmed_text(tmp_path):
    path = tmp_path / "f.csv"
    path.write_bytes(_csv_fixture())
    out = read_csv_utf8(str(path), as_character=["n", "flag", "freq_zipf", "absent"])
    assert _cells(out["n"], 2) == ["1", "2"]
    assert _cells(out["flag"], 4) == ["TRUE", "False", "TRUE", None]
    assert _cells(out["freq_zipf"], 2) == ["3.25", "4.5"]
    assert "absent" not in out.columns


def test_read_csv_utf8_refuses_a_column_name_given_twice(tmp_path):
    # Trimming the header can make two names one, and either engine's reader would
    # then rename one of them by its own rule, so neither would know which is `word`.
    path = tmp_path / "f.csv"
    path.write_bytes(b"word,freq_zipf,word \ncat,4,dog\n")
    with pytest.raises(ValueError, match="names column 'word' more than once"):
        read_csv_utf8(str(path))


def test_read_csv_utf8_names_an_empty_header_cell_by_its_position(tmp_path):
    path = tmp_path / "f.csv"
    path.write_bytes(b"word,,freq_zipf,\ncat,x,4,\n")
    out = read_csv_utf8(str(path))
    assert list(out.columns) == ["word", "...2", "freq_zipf", "...4"]


# Pins the same contract as "read_csv_utf8 refuses a row it cannot place" in
# test-io_utils.R. pandas refused such a file with an error that named neither the file
# nor the row, and the R engine read it, moving the cells of an overlong row into the
# wrong columns.
@pytest.mark.parametrize("lines, row, cells, columns", [
    (["item,condition,prime,target", "1,a,doctor,nurse", "1,b,doctor, MD,nurse",
      "2,a,b,c,d,e"], 3, 5, 4),
    # A trailing comma makes a cell too, and a header with one column is a header.
    (["a,b", "1,2,", "3,4"], 2, 3, 2),
    (["a", "1", "2,3"], 3, 2, 1),
    # A quoted line break does not end a row, and an empty line is not one.
    (["a,b", '"x', 'y",2', "", "3,4,5"], 3, 3, 2),
    (["a,b", "1,2", '3,"4', "5,6", ""], 3, None, 2),
    (["a,b", '1,"2'], 2, None, 2),
    (["a,b", "1,2", '"'], 3, None, 2),
    # The first bad row is the one named, and an unclosed mark before a surplus of cells,
    # wherever it stands, because the marks are looked at before the rows are read.
    (["a,b", "1,2,3", "4,5,6"], 2, 3, 2),
    (["a,b", "1,2,3", '4,"5', "6,7"], 3, None, 2),
    (["a,b", '1,2,"3', "4,5"], 2, None, 2),
])
def test_read_csv_utf8_refuses_a_row_it_cannot_place(tmp_path, lines, row, cells, columns):
    path = tmp_path / "f.csv"
    path.write_bytes("\n".join(lines).encode("utf-8"))
    head = "lexsync: row %d of '%s', counting the header, has " % (row, path)
    if cells is None:
        message = head + "a quotation mark that is never closed."
    else:
        message = head + ("%d cells, but the header has %d. Put a cell that holds a comma "
                          "in quotation marks, and double any quotation mark inside it."
                          % (cells, columns))
    with pytest.raises(ValueError, match="^" + re.escape(message) + "$"):
        read_csv_utf8(str(path))


_TEXT_AFTER = ("lexsync: row %d of '%%s', counting the header, has a quoted cell with text "
               "after its closing quotation mark. Close each cell that a quotation mark opens, "
               "and double any quotation mark inside it.")
_UNCLOSED = ("lexsync: row %d of '%%s', counting the header, has a quotation mark that is never "
             "closed.")
_HEADER_MARK = ("lexsync: the header of '%s' has a quotation mark inside an unquoted cell. Put "
                "the column name in quotation marks, with no space before the first, and double "
                "the mark inside it.")


# Pins the same files as "read_csv_utf8 refuses a misplaced quotation mark" in
# test-io_utils.R. A cell without its closing mark ran on to the next mark, in whatever row
# that stood, so the rows in between became one and a word took the values of another, with
# no message. In the R engine, such a mark in the header ended the session or made column
# names of the whole file.
@pytest.mark.parametrize("eol", ["\n", "\r\n", "\r"])
@pytest.mark.parametrize("lines, message", [
    (["word,note,aoa", 'dog,"a pet, tame,3.1', 'cat,"a pet",3.4', 'cow,"farm animal",4.0',
      "pig,farm animal,4.2"], _TEXT_AFTER % 2),
    (["word,note,aoa", 'dog,"a pet,3.1', 'cat,"a pet,3.4', "cow,farm animal,4.0"],
     _TEXT_AFTER % 2),
    # The row named is the one the cell opens in, past a quoted line break and blank lines.
    (["a,b", '"x', 'y",2', "", " ", '3,"a "b""', "4,5"], _TEXT_AFTER % 3),
    # A doubled mark does not close a cell.
    (["a,b", '1,"x""', "2,y"], _UNCLOSED % 2),
    # The header.
    (['a,"b,c', "1,2,3"], _UNCLOSED % 1),
    (['"a,b', "1,2"], _UNCLOSED % 1),
    (['word,"note,aoa', 'dog,"x",3.1'], _TEXT_AFTER % 1),
    (['word,height 5",aoa', "dog,1,3.1", "cat,2,3.4"], _HEADER_MARK),
    (["", 'word, "aoa"', "dog,3.1"], _HEADER_MARK),
    (["\ufeff", 'wo"rd,"aoa', "dog,3.1"], _HEADER_MARK),
])
def test_read_csv_utf8_refuses_a_misplaced_quotation_mark(tmp_path, lines, message, eol):
    path = tmp_path / "f.csv"
    path.write_bytes("".join(line + eol for line in lines).encode("utf-8"))
    with pytest.raises(ValueError, match="^" + re.escape(message % path) + "$"):
        read_csv_utf8(str(path))


# Pins the same files as "read_csv_utf8 reads a well-placed quotation mark" in
# test-io_utils.R.
def test_read_csv_utf8_reads_a_well_placed_quotation_mark(tmp_path):
    def read(text, **options):
        path = tmp_path / "f.csv"
        path.write_bytes(text.encode("utf-8"))
        out = read_csv_utf8(str(path), **options)
        return {name: _cells(out[name], len(out)) for name in out.columns}

    # Spaces and tabs may follow a closing mark, and a mark inside an unquoted cell is part
    # of it.
    assert read('w,note,n\ndog,"a, b" ,1\ncat,"c"\t,2\nowl,5" tall,3\nhen, "d",4\n') == {
        "w": ["dog", "cat", "owl", "hen"], "note": ["a, b", "c", '5" tall', '"d"'],
        "n": [1, 2, 3, 4]}
    assert read('\ufeff"w","height 5"""\n"a ""b""","" \n"""","2"') == {
        "w": ['a "b"', '"'], 'height 5"': [None, 2]}
    # A tab-separated file has no quoting.
    assert read('w\ta"b\ndog\t"1\ncat\t2" x\n', delim="\t") == {
        "w": ["dog", "cat"], 'a"b': ['"1', '2" x']}


def _zipped(data):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as archive:
        archive.writestr("f.csv", data)
    return out.getvalue()


# Pins the same files as the two tests of a compressed file in test-io_utils.R. A mark left
# open in one joined rows here, with no message, and the R engine read a blank line as a row
# when the lines ended in carriage returns.
@pytest.mark.parametrize("ending, pack", [
    (".gz", gzip.compress), (".bz2", bz2.compress), (".xz", lzma.compress),
    (".GZ", gzip.compress), (".zip", _zipped)])
def test_read_csv_utf8_reads_a_compressed_file_by_the_same_rules(tmp_path, ending, pack):
    path = tmp_path / ("f.csv" + ending)

    def read(data):
        path.write_bytes(pack(data))
        return read_csv_utf8(str(path))

    out = read(codecs.BOM_UTF8 + b'w,note\r\rdog,"a, b"\r\r,c\rcat,')
    assert {name: _cells(out[name], 3) for name in out.columns} == {
        "w": ["dog", None, "cat"], "note": ["a, b", "c", None]}
    with pytest.raises(ValueError, match="^" + re.escape(_TEXT_AFTER % 2 % path) + "$"):
        read(b'w,note\ndog,"a pet\ncat,"a pet"\n')
    message = "lexsync: row 3 of '%s', counting the header, has 3 cells, but the header has 2."
    with pytest.raises(ValueError, match=re.escape(message % path)):
        read(b"w,note\ndog,a\ncat,a,b\n")


def test_read_csv_utf8_refuses_an_overlong_row_of_a_tab_separated_file(tmp_path):
    # A tab-separated file is read with no quoting, so there is no hint about it.
    path = tmp_path / "f.tsv"
    path.write_bytes(b'a\tb\n1\t"2\n3\t4\t5')
    message = ("lexsync: row 3 of '%s', counting the header, has 3 cells, but the header "
               "has 2." % path)
    with pytest.raises(ValueError, match="^" + re.escape(message) + "$"):
        read_csv_utf8(str(path), delim="\t")


def test_read_csv_utf8_reads_quoted_commas_and_fills_a_short_row(tmp_path):
    path = tmp_path / "f.csv"
    path.write_bytes(b'word,gloss,freq\ncat,"small, furry",4\ndog,"a ""best"" friend",5\n')
    assert list(read_csv_utf8(str(path))["gloss"]) == ["small, furry", 'a "best" friend']
    # The cells a short row lacks are missing, as in the R engine, which dropped such a
    # row altogether when it was the last and no line break came after it.
    for text in (b"a,b,c\n3,4,5\n1,2\n", b"a,b,c\n3,4,5\n1,2"):
        path.write_bytes(text)
        out = read_csv_utf8(str(path))
        assert out["a"].tolist() == [3, 1] and out["b"].tolist() == [4, 2]
        assert out["c"].isna().tolist() == [False, True] and out["c"][0] == 5


# A carriage return alone ends the lines of a file saved in the old Macintosh format. Pins
# the same files as "read_csv_utf8 keeps the last row whichever line break the file uses"
# in test-io_utils.R.
@pytest.mark.parametrize("last", ["4,x", "4"])
@pytest.mark.parametrize("note", ["small", '"small\nfurry"', '"small\rfurry"'])
@pytest.mark.parametrize("end", ["", "same", "\n"])
@pytest.mark.parametrize("eol", ["\r", "\n", "\r\n"])
def test_read_csv_utf8_keeps_the_last_row_whichever_line_break_the_file_uses(
        tmp_path, eol, end, note, last):
    lines = ['word,freq,"a\nnote"', "cat,1," + note, "dog,2,y", "owl,3,z", "hen," + last]
    path = tmp_path / "f.csv"
    path.write_bytes((eol.join(lines) + (eol if end == "same" else end)).encode())
    out = read_csv_utf8(str(path))
    assert out["word"].tolist() == ["cat", "dog", "owl", "hen"]
    assert out["freq"].tolist() == [1, 2, 3, 4]
    assert out["a\nnote"].tolist()[:3] == [note.strip('"'), "y", "z"]
    assert out["a\nnote"].isna().tolist() == [False, False, False, last == "4"]


# Pins the same files as "read_csv_utf8 skips a blank line whichever line break the file
# uses" in test-io_utils.R. The R engine read a blank line of a file of carriage returns as
# a row of missing cells, and pandas took the comma of an empty first cell for part of the
# break before it, so this engine moved the row a column to the left.
@pytest.mark.parametrize("blank", ["", "  "])
@pytest.mark.parametrize("eol", ["\n", "\r\n", "\r"])
def test_read_csv_utf8_skips_a_blank_line_whichever_line_break_the_file_uses(
        tmp_path, eol, blank):
    def read(*lines, **options):
        path = tmp_path / "f.csv"
        path.write_bytes("".join(line + eol for line in lines).encode("utf-8"))
        out = read_csv_utf8(str(path), **options)
        return {name: _cells(out[name], len(out)) for name in out.columns}

    assert read(blank, "word,aoa,note", blank, "dog,3.1,x", blank, blank, ',3.4,"a\rb"',
                'cat,2,5" tall', blank, 'hen,1,"c"') == {
        "word": ["dog", None, "cat", "hen"], "aoa": [3.1, 3.4, 2, 1],
        "note": ["x", "a\rb", '5" tall', "c"]}
    # A line of tabs alone is blank in a tab-separated file.
    assert read("a\tb", "\t", '1\t"2', "\t", "\t3", delim="\t") == {
        "a": [1, None], "b": ['"2', "3"]}


def test_read_csv_utf8_reads_a_file_that_mixes_line_breaks(tmp_path):
    path = tmp_path / "f.csv"
    path.write_bytes(b"a,b\r\n1,2\r3,4\n\r,6\r\n")
    out = read_csv_utf8(str(path))
    assert _cells(out["a"], 3) == [1, 3, None] and out["b"].tolist() == [2, 4, 6]


def test_read_csv_utf8_reads_a_tab_separated_file_of_carriage_returns(tmp_path):
    path = tmp_path / "f.tsv"
    path.write_bytes(b'a"\tb\r1\t2\r3\t4')
    assert read_csv_utf8(str(path), delim="\t")["b"].tolist() == [2, 4]


def test_read_csv_utf8_reads_an_empty_file_as_no_columns(tmp_path):
    path = tmp_path / "f.csv"
    # A file of a byte-order mark alone is empty too.
    for data in (b"", codecs.BOM_UTF8, b"\r\r"):
        path.write_bytes(data)
        out = read_csv_utf8(str(path))
        assert list(out.columns) == [] and len(out) == 0, data


# Pins the same bits as "read_csv_utf8 parses a number to the double both engines
# reach" in test-io_utils.R. R's own parsers miss the nearest double on the first five:
# as.numeric() on the first and third, readr on the second, fourth and fifth. The
# eighth to twelfth defeated the as.numeric() fallback the R engine once used beyond 15
# significant digits, on x86-64, and the fourth defeated it on Apple Silicon, where
# long double is no wider than double. The last three are a decimal just above the
# largest double, which rounds down to it, the next 17-digit decimal, which rounds to
# inf, and a decimal just above half the smallest subnormal, which rounds up to that
# subnormal. A negative zero is read as zero, which both writers print as "0".
NUMBER_BITS = [
    ("0.586135918132", "3fe2c1a01cec6975"),
    ("50.768212762897100", "40496254cbba81a5"),
    ("2.91e-11", "3dbffeebfc8b81b5"),
    ("0.12345678901234567", "3fbf9add3746f65e"),
    ("1e-400", "0000000000000000"),
    ("-0", "0000000000000000"),
    ("-0.00", "0000000000000000"),
    ("4720.053418320736", "40b2700dacd2b491"),
    ("10e125", "5a17a2ecc414a03f"),
    ("5332246559989354200684", "447210fc94adb741"),
    ("7.3230939350514581251e+14", "4304d0408a1fdbcf"),
    ("1.7976931348623158e308", "7fefffffffffffff"),
    ("1.7976931348623159e308", "7ff0000000000000"),
    ("2.4703282292062328e-324", "0000000000000001"),
]


def test_read_csv_utf8_parses_a_number_to_the_double_both_engines_reach(tmp_path):
    path = tmp_path / "f.csv"
    path.write_bytes(("x\n" + "\n".join(s for s, _ in NUMBER_BITS) + "\n").encode("ascii"))
    out = read_csv_utf8(str(path))
    assert out["x"].dtype == "float64"
    assert [struct.pack(">d", v).hex() for v in out["x"]] == [b for _, b in NUMBER_BITS]
    path.write_bytes(b"z\n-0.00\n1.5\n")
    written = tmp_path / "w.csv"
    write_csv_utf8(read_csv_utf8(str(path)), str(written))
    assert written.read_bytes() == b"z\n0\n1.5\n"


def test_clean_field_rejects_control_characters():
    with pytest.raises(ValueError, match="control characters"):
        clean_field("cat\ndog", "word")


def test_clean_field_allows_commas_and_quotes():
    assert clean_field('the "big" cat, asleep', "word") == 'the "big" cat, asleep'


def test_slugify_is_lowercase_and_path_safe():
    assert slugify("En Lexdec", "English!") == "en_lexdec_english"


# Pins the same contract as "slugify folds case whatever the locale" in the R
# engine's test-io_utils.R, where base tolower() folded "I" to the dotless "i"
# under a Turkish locale and wrote the design's artefacts under a name this
# engine never produces. str.lower() is already locale-invariant; the assertion
# is what the R engine is now held to.
def test_slugify_is_locale_invariant():
    assert slugify("STUDY_I") == "study_i"
    assert slugify("En Lexdec", "English!").isascii()


def test_read_config_refuses_a_duplicated_mapping_key(tmp_path):
    # yaml.safe_load keeps the last value for a repeated key, silently; the R
    # engine's yaml::read_yaml() rejects the key by its libyaml parser default,
    # so this engine accepted a config the R engine refused. The messages differ
    # because R's comes from the C parser; behavioural parity -- both engines
    # refuse -- is the contract, and test-io_utils.R pins the R side of it.
    path = tmp_path / "dup.yaml"
    path.write_text("name: a\nname: b\n", encoding="utf-8")
    with pytest.raises(ValueError, match="duplicate mapping key 'name'"):
        read_config(str(path))
    # A key repeated in a NESTED mapping must be caught too, not just at the top.
    path.write_text("items:\n  source: table\n  source: pool\n", encoding="utf-8")
    with pytest.raises(ValueError, match="duplicate mapping key 'source'"):
        read_config(str(path))
    # And an ordinary config still loads, so the strict loader costs nothing.
    path.write_text("name: a\nitems:\n  source: pool\n", encoding="utf-8")
    assert read_config(str(path)) == {"name": "a", "items": {"source": "pool"}}


def test_read_config_reads_a_signed_or_a_large_number(tmp_path):
    """PyYAML's pattern for a decimal takes .5 and not -.5 or +.5, which stayed text here
    and were numbers in R, so a range [-.5, .5] became a set of two values. The R engine
    read a whole number past 2147483647 as missing, so a seed such as a date and time
    stopped its run. Pinned identically in test-io_utils.R."""
    path = tmp_path / "numbers.yaml"
    path.write_text("range: [-.5, +.5]\npowers: [-.5e+1, -.25E-1]\n"
                    "text: [-.5e1, '-.5', -.a]\nseed: 20261224001\n"
                    "bounds: [-3000000000, 3000000000]\nsmall: [3, -4, 0x10, 2147483647]\n"
                    "mixed: [1, a, 3000000000]\n100000: key\n", encoding="utf-8")
    cfg = read_config(str(path))
    assert cfg == {
        "range": [-0.5, 0.5], "powers": [-5.0, -0.025], "text": ["-.5e1", "-.5", "-.a"],
        "seed": 20261224001, "bounds": [-3000000000, 3000000000],
        "small": [3, -4, 16, 2147483647], "mixed": [1, "a", 3000000000], 100000: "key"}
    stim = pd.DataFrame({"word": list("abc"), "condition": "x", "set": [1, 2, 3]})
    assert list(counterbalance(stim, {"name": "t"}, {"seed": cfg["seed"]})["word"]) == [
        "b", "a", "c"]
    # The rule belongs to this reader alone, and PyYAML's own loader is as it was.
    assert yaml.safe_load("-.5") == "-.5"


def test_read_config_reads_an_unquoted_y_and_n_as_text(tmp_path):
    """YAML 1.1 lists y, Y, n and N among its booleans. PyYAML keeps them as text, and
    the R engine's yaml::read_yaml() read them as TRUE and FALSE, so `keys: [y, n]`
    gave R experiments waiting for keys named TRUE and FALSE. Both engines now read
    them as text, a mapping key `n:` included, and the other boolean spellings stay
    booleans in both. Pinned identically in test-io_utils.R."""
    path = tmp_path / "bools.yaml"
    path.write_text("keys: [y, n]\nupper: [Y, N]\nn: 1\ny: 2\n"
                    "long: [yes, no, on, off, true, false]\n", encoding="utf-8")
    assert read_config(str(path)) == {
        "keys": ["y", "n"], "upper": ["Y", "N"], "n": 1, "y": 2,
        "long": [True, False, True, False, True, False]}


def test_read_config_keeps_the_line_break_of_a_block_scalar_that_ends_the_file(tmp_path):
    """The R engine's yaml::read_yaml() joined the file's lines without the last line
    feed, so a literal block scalar that ends the file lost its final line break there
    and kept it here. Both engines read the file's bytes as they are now. Pinned
    identically in test-io_utils.R."""
    path = tmp_path / "block.yaml"
    path.write_bytes(b"name: a\ninstructions: |\n  Press a key.\n  Then wait.\n")
    assert read_config(str(path))["instructions"] == "Press a key.\nThen wait.\n"


# The two key vocabularies, joined by newlines and hashed. test-io_utils.R pins the
# same digests for .DESIGN_KEYS and .SCHEMA_KEYS, so a key added to one engine only
# fails both suites.
DESIGN_KEYS_SHA256 = "0d3f42421a7f86fcaa4a8c5b68f1809bae54b3ec2b5587834b075b1e114fdead"
SCHEMA_KEYS_SHA256 = "6fe50b7e1f4cd526cb9a555bf649686c8859b62ec8783d24c6ba073ad1927aa3"


def test_the_key_vocabularies_agree_across_engines():
    import hashlib

    from lexsync.design import DESIGN_KEYS, SCHEMA_KEYS
    for keys, digest in ((DESIGN_KEYS, DESIGN_KEYS_SHA256), (SCHEMA_KEYS, SCHEMA_KEYS_SHA256)):
        assert hashlib.sha256("\n".join(keys).encode("utf-8")).hexdigest() == digest


def _valid_design(**extra):
    return {"name": "kt", "language": "english", "conditions": [
        {"name": "high", "define_by": {"frequency": [5, 7]}},
        {"name": "low", "define_by": {"frequency": [1, 3]}}],
        "match_on": ["length"], **extra}


def test_a_key_near_a_known_one_is_refused_and_any_other_is_noted():
    """One edit is a typo for a key of up to five characters and two for a longer
    one; a transposition counts as one edit. `notes` is two edits from `norms` and so
    is only noted. Pinned identically in test-io_utils.R."""
    from lexsync.design import validate_design
    refusals = {
        "nmae": "'nmae' (did you mean 'name'?)",
        "langauge": "'langauge' (did you mean 'language'?)",
        "fonts": "'fonts' (did you mean 'font'?)",
    }
    for key, tail in refusals.items():
        with pytest.raises(ValueError, match=re.escape("lexsync: unknown design key " + tail)):
            validate_design(_valid_design(**{key: "x"}), {})
    with pytest.raises(ValueError, match=re.escape(
            "lexsync: unknown design key 'counterbalance.list' "
            "(did you mean 'counterbalance.lists'?)")):
        validate_design(_valid_design(counterbalance={"list": 2}), {})
    with pytest.raises(ValueError, match=re.escape(
            "lexsync: unknown design key 'conditions[2].nmae' "
            "(did you mean 'conditions[2].name'?)")):
        validate_design({"name": "kt", "language": "english", "match_on": ["length"],
                         "conditions": [{"name": "a"}, {"nmae": "b"}]}, {})
    with pytest.raises(ValueError, match=re.escape(
            "lexsync: unknown schema key 'matchin' (did you mean 'matching'?)")):
        validate_design(_valid_design(), {"matchin": {}})
    # The schema may set counterbalance.incomplete, which the counterbalancing reads,
    # so it is neither refused nor noted as ignored.
    assert validate_design(_valid_design(), {"counterbalance": {"incomplete": "error"}}) == []
    with pytest.raises(ValueError, match=re.escape(
            "lexsync: unknown schema key 'counterbalance.incomplet' "
            "(did you mean 'counterbalance.incomplete'?)")):
        validate_design(_valid_design(), {"counterbalance": {"incomplet": "error"}})
    notes = validate_design(_valid_design(notes="x", date="May", x_owner="pb",
                                          events=[{"type": "blank", "duration_ms": 100,
                                                   "colour": "red"}]),
                            {"x_site": "Oxford", "comment": "y"})
    assert notes == [
        "lexsync: design key '%s' is not read by lexsync and is ignored; a later release "
        "will refuse it. Put annotations in `description` or a key beginning `x_`." % k
        for k in ("notes", "date", "events[1].colour")] + [
        "lexsync: schema key 'comment' is not read by lexsync and is ignored; a later "
        "release will refuse it. Put annotations in `description` or a key beginning `x_`."]


def test_the_tie_break_key_is_read_in_a_design_and_a_schema():
    """matching.tie_break is a setting in both files, so neither run notes it as
    ignored. Pinned identically in test-io_utils.R."""
    from lexsync.design import validate_design
    assert validate_design(_valid_design(matching={"tie_break": "hash"}),
                           {"matching": {"tie_break": "bytes"}}) == []


def test_counterbalance_optimise_must_be_true_or_false(tmp_path):
    """The R engine read the key with isTRUE() and this one by truthiness, so
    `optimise: n` or `1` balanced the lists here only. Once R read y as text,
    `optimise: y` would have split them in the same way. The values come through
    read_config, as a design file gives them. Pinned identically in test-io_utils.R."""
    from lexsync.design import validate_design
    message = "lexsync: counterbalance.optimise must be true or false."
    path = tmp_path / "cb.yaml"
    for text in ("y", "n", "1", "0", "'true'"):
        path.write_text("counterbalance: {lists: 2, optimise: %s}\n" % text, encoding="utf-8")
        design = _valid_design(counterbalance=read_config(str(path))["counterbalance"])
        with pytest.raises(ValueError, match=re.escape(message)):
            validate_design(design, {})
    for value in (True, False, None):
        assert validate_design(_valid_design(counterbalance={"lists": 2, "optimise": value}),
                               {}) == []


def test_counterbalance_scale_is_mean_or_mad():
    """counterbalance.scale decides how the balance optimiser weighs its dimensions, so
    a value it does not know is refused before anything is selected, with one message
    in both engines. Pinned identically in test-io_utils.R."""
    from lexsync.design import validate_design
    for value in ("mean", "mad", None):
        assert validate_design(_valid_design(counterbalance={"lists": 2, "scale": value}),
                               {}) == []
    for value, shown in (("range", "range"), ("MAD", "MAD"), (True, "true"), (1, "1")):
        with pytest.raises(ValueError, match=re.escape(
                "lexsync: unknown counterbalance.scale '%s'. Known scales: mean, mad."
                % shown)):
            validate_design(_valid_design(counterbalance={"lists": 2, "scale": value}), {})


def test_a_response_events_from_is_a_key_lexsync_reads():
    """`from` on a response event says where its window opens, so it is neither refused
    nor noted, and a value other than onset or offset is refused before anything is
    written. Pinned identically in test-io_utils.R."""
    from lexsync.design import validate_design
    events = [{"type": "text", "content": "{word}", "duration_ms": 800},
              {"type": "response", "keys": ["f", "j"], "from": "offset"}]
    assert validate_design(_valid_design(events=events), {}) == []
    with pytest.raises(ValueError, match=re.escape(
            "lexsync: event 2 gives `from: later`, but a response event takes from: onset "
            "or from: offset.")):
        validate_design(_valid_design(events=[events[0], dict(events[1], **{"from": "later"})]),
                        {})


def test_repeated_and_blank_names_are_judged_alike_in_both_engines():
    """The first entry that repeats an earlier name is the one reported, as R's
    duplicated() reports it. Only spaces, tabs and line breaks make a name blank, as
    for R's trimws(): a no-break space is a name, and a vertical tab is a control
    character. str.strip() called both blank. Pinned identically in test-io_utils.R."""
    from lexsync.design import design_stem, validate_design
    with pytest.raises(ValueError, match=re.escape(
            "lexsync: condition name 'b' appears more than once")):
        validate_design({"name": "kt", "language": "english", "match_on": ["length"],
                         "conditions": [{"name": n} for n in ("a", "b", "b", "a")]}, {})
    assert validate_design({"name": " ", "language": "english"}, {}) == []
    assert design_stem({"name": " ", "language": "english"}) == "english_fc0557ea"
    with pytest.raises(ValueError, match=re.escape(
            "lexsync: the design's `name` contains control characters")):
        validate_design({"name": "\x0b", "language": "english"}, {})
    with pytest.raises(ValueError, match=re.escape("lexsync: the design has no `name`.")):
        validate_design({"name": " \t\r\n", "language": "english"}, {})


def test_design_stem_keeps_ascii_names_and_checksums_others():
    """Designs named 词频 and 笔画 in Chinese both wrote chinese_*, and an all-Chinese
    name and language wrote files beginning with an underscore or a dot. The suffix is
    over the NFC form, so canonically equivalent spellings share a stem. Pinned
    identically in test-io_utils.R."""
    from lexsync.design import design_stem
    assert design_stem({"name": "En Lexdec", "language": "english"}) == "en_lexdec_english"
    assert design_stem({"name": "词频", "language": "chinese"}) == "chinese_14aadfa7"
    assert design_stem({"name": "笔画", "language": "chinese"}) == "chinese_444a1c5f"
    assert design_stem({"name": "频率", "language": "中文"}) == "e525cb84"
    assert design_stem({"name": "café", "language": "french"}) == "caf_french_b679d075"
    assert design_stem({"name": "café", "language": "french"}) == "caf_french_b679d075"
    with pytest.raises(ValueError, match="hold no letter or digit"):
        design_stem({"name": "!!", "language": "--"})
    with pytest.raises(ValueError, match="the design has no `name`"):
        design_stem({"language": "english"})


def test_a_continuous_design_over_a_supplied_pool_takes_the_continuous_path():
    # The predicate allowed corpus and table only, so a 'continuous' block over
    # items.source 'pool' fell through to the conditions matcher and failed with
    # a different obscure error in each engine, even though run_pipeline's
    # corpus/pool branch handles continuous selection generically. The R twin
    # "a continuous design over a supplied pool takes the continuous path" in
    # test-io_utils.R pins the same outcomes.
    cont = {"predictor": "frequency", "controls": ["length"]}
    assert _is_continuous({"continuous": cont, "items": {"source": "pool"}})
    assert _is_continuous({"continuous": cont})            # default source: corpus
    assert not _is_continuous({"items": {"source": "pool"}})
    with pytest.raises(ValueError,
                       match="cannot be combined with items.source 'generate'"):
        _is_continuous({"continuous": cont, "items": {"source": "generate"}})
