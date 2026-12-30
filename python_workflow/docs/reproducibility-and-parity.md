# Reproducibility and parity

Most stimulus sets are described without being shared. A paper says the words were matched on
length and frequency, gives two tables of means, and the set itself either never appears or appears
as a spreadsheet with no account of where it came from. In lexsync, the design is a file, the
selection is a function of that file, and the run emits the provenance record that lets someone
else arrive at the same words.

This guide covers what the cross-engine guarantee promises, the mechanisms that make it hold, where
it stops, how it is tested and what a run records about itself.

## The guarantee

For the deterministic matching methods, the R and Python engines produce byte-identical output from
identical input. The guarantee covers the selection, the computed dimensions and the generated
experiment. Both engines select the same words, pair them the same way and assign them to the same
conditions and lists. They write the same value into the stimuli CSV for every dimension derived at
run time. They generate the same PsychoPy script, OpenSesame experiment, jsPsych page and three
tables the first two read, trial order included. 'Byte-identical' is meant literally. Statistically
equivalent sets, or files that agree to several decimal places, would not meet the guarantee.

The two engines share no code. They are separate implementations, in different languages, on
different linear-algebra stacks, and each is a package in its own right. They share a
specification made up of the schema, the design file, the algorithm and the rules for every point
where an implementation could legitimately choose either of two answers.

## Mechanisms behind byte-identical output

The guarantee rests on a set of mechanisms. Most of them have a cost, and each removes one way in
which the two engines could come to differ.

There is no random number generator anywhere in the package. Wherever a naive implementation would
sample, lexsync spreads evenly or hashes. The matcher's anchor is an even spread across the sorted
subpool, the continuous selector is two even spreads, `build_lexdec_stimuli` draws its real words
the same way, and trial order is a keyed hash of the design, described below. A seeded generator
would be reproducible within an engine, but R's and NumPy's differ, so it would not give the same
draws in both engines.

Every ordering is by UTF-8 bytes. The lexicon is sorted by bytes at load time, item tables are
mapped to set ids in byte order and pseudoword base words are processed in byte order. Under
`tie_break: bytes`, the matcher breaks a tie by the word's bytes and then its lexicon id. Under the
default, `tie_break: hash`, it compares hexadecimal SHA-256 digests, whose digits sort the same way
in both engines. With locale-collated sorting, a German laptop and an English
continuous-integration runner would disagree about which of two words comes first, and one
reversed tie-break at the top of a pool would affect every selection after it.

Distances are rounded to nine decimal places before they are compared: in the matcher, in the
`joint` cost matrix, in the overlap cap and in the continuous selector's Pearson correlations. Two
engines can compute the same distance and differ in the last bit. If that bit decides a comparison,
the same tie-break rule gives different results in the two engines. The tie-break is therefore
meaningful only when distances are rounded first.

Missing values are kept out of the comparisons. A candidate missing a matched dimension, or in a
continuous design the predictor or a control, has no distance to rank. A bare `min()` over NaN keeps
whichever row it happened to see first, which makes the selection depend on pool row order. Both
engines therefore exclude such candidates before selecting, and the matcher still sorts a NaN
distance last, as R's `order(na.last = TRUE)` does.

CSV input is read by one rule in both engines. Each engine reads every cell as text and converts it
itself, because pandas and readr guess types by different heuristics. Header names and cells are
trimmed of spaces, tabs, carriage returns and line feeds. After trimming, an empty cell and `NA`,
quoted or not, are missing. Every other word is a value, `null`, `nan` and `None` included, which
pandas would otherwise have read as missing (`None` from pandas 2.0). A column is numeric only when
every value is a plain decimal number, with an optional sign, point and exponent and no thousands
separators. It is logical only when every value is TRUE or FALSE in upper, lower or title case, so
`T` and `F` stay text. Any other column is text, a column of dates included. Every row counts
towards the type, so one cell such as `n/a` makes a column of numbers text. A range, a matched
dimension, a continuous design's predictor and controls and the dimensions that list balancing
equates need numbers, and both engines stop with an error that names the column and the cell. Leave
a cell without a value empty. The columns a paradigm presents, and an item table's `item` and
`condition`, are always text. A header that names a column twice is rejected with an error, and an
empty header cell is named by its position (`...3`). Text columns keep the object dtype they had
before pandas 3 made `str` its default string dtype.

A row with more cells than the header is rejected too, with an error that names the file and the
row. The usual cause is a comma in a sentence that has no quotation marks round it, which would move
the later cells of the row one column along. Put a cell that holds a comma in quotation marks, and
double any quotation mark inside it. The cells that a short row lacks are missing. A line may end in
a line feed, a carriage return or both, and a blank line is skipped.

A quotation mark at the start of a cell opens the cell, and the next mark that is not doubled closes
it, even several rows below. A mark left open would therefore join rows, so a file is rejected, with
an error that names the row in which the cell opens, when a mark is never closed or when text other
than spaces and tabs follows a closing mark. A mark inside an unquoted cell, as in `5"`, is part of
the cell, except in the header, where it is rejected. Write a column named `height 5"` as
`"height 5"""`. When the next mark happens to stand at the end of a cell, the joined rows look like a
quoted cell that holds line breaks, and no check can tell the two apart. A tab-separated file is read
with no quoting. A file compressed as `.gz`, `.bz2`, `.xz` or `.zip` is unpacked and read by the
same rules.

The numbers themselves are parsed to the same double in both engines. Python parses a number with
`float()`, which returns the nearest double. readr's parser and R's `as.numeric()` can each miss
that double by one unit in the last place. For a number of up to 15 significant digits, with a
power of ten within 10^22, R therefore multiplies or divides one exact integer by one exact power
of ten. That single operation is correctly rounded and gives Python's double. Any other number R
rounds in exact integer arithmetic, which gives Python's double on every platform. `as.numeric()`
is not used there, because it accumulates the digits in `long double`. Where that type is no wider
than a double, as on Apple Silicon, an emulation of R's parser missed on about one in ten of the
values `repr()` writes for computed doubles. A negative zero is read as zero, since the two engines
would otherwise write it as `-0` and `0`.

Each number is written as the shortest decimal that reads back as the same double, in fixed
notation from 0.001 and in scientific notation below, so `0.0539` stays `0.0539` and `0.000964643`
becomes `9.64643e-4`. Python's `repr()` gives that decimal. readr's formatter gives it for most
numbers and 17 digits for about 0.3% of them, such as `0.053900000000000003`, so the R engine forms
the text itself, in exact integer arithmetic wherever 15 digits are too few. Both engines refuse to
write a number of 10^15 or more, and one between 2^49 and 10^15 that has two decimals of equal
length.

`load_lexicon` drops missing words before coercing types. Python's `str()` renders a missing word
as the literal string `"nan"`, which would pass every later check, while R's `as.character(NA)`
stays `NA` and the row is dropped. One extra row would shift every id after it.

Text is written the same way too. pandas defaults its line terminator to `os.linesep`, so the same
selection would carry a different SHA-256 on Windows than on Linux. The datasheet records those
digests as provenance, so they must depend on the content alone. `write_csv_utf8` therefore always
writes LF line endings, and paths in the datasheet are recorded in POSIX form for the same reason.

Derived quantities are computed from integers. Bigram probabilities come from integer counts and are
rounded, and the subsyllabic constituent inventory is integer counts keyed by role and length.
Neither depends on the order in which the corpus was accumulated.

The generated experiments, 165 files across the 22 worked designs, are byte-identical as well. They
could differ between the engines in two places. One is the event JSON embedded in the PsychoPy
script, since jsonlite pads no separators and drops a whole number's fractional part, serialising a
2000 ms timeout as `2` rather than `2.0`. The Python engine writes the same form.

The other place is trial order. R's `sample()` and NumPy's PCG64 generator cannot give the same
permutation from the same seed, so both engines order the trials of a list by a keyed hash. Each
row is ranked by the SHA-256 digest of `seed|replicate|list|set|condition`, a tuple that identifies
the trial uniquely under either counterbalancing recipe. Distinct inputs to SHA-256 behave as
independent uniform draws, so sorting the rows by their digests realises a seeded random
permutation. Because a digest is a pure function of its input, the permutation is a pure function
of the design. Both engines give the same bytes on any platform, there is no generator state to
save or restore, and a different seed gives a different order.

The order is random in the sense a study needs, with no systematic position effects across seeds.
One seed gives each list one order. `counterbalance.orders` adds further orders, ranked by the same
digest with `order<j>` after the seed in the key. `counterbalance.max_run` repairs each order so
that no run of one condition is longer than the limit, by a rule both engines apply identically.

The tie-break is the one mechanism here that a design can set. `matching.tie_break` chooses
between two rules, and both keep the guarantee. `bytes` compares the words' UTF-8 bytes, and `hash`
compares the SHA-256 of `lexsync-tie-v1|` followed by the word. The two engines compute and order
either key identically. `bytes` reproduces the selections of lexsync 0.1, and `hash`, the
default, removes the early-alphabet skew that spelling gives a condition decided by ties
([Matching and designs](matching-and-designs.md#matching-procedure)). The salt is fixed and
independent of the seed, which keys the trial order. A tie key built on the seed would change the
items whenever a cohort's order was re-randomised, and would let a researcher choose among equally
matched sets by re-seeding.

## The YAML input contract

A design and the schema are read as YAML 1.1, by PyYAML here and by `yaml::read_yaml()` in R, and
the two readers resolve a few unquoted values differently. YAML 1.1 lists `y`, `Y`, `n` and `N`
among its booleans, and PyYAML keeps them as text. lexsync reads them as text in both engines, so
`keys: [y, n]` gives the response keys y and n. Booleans are written `true` and `false`. An unquoted
`yes`, `no`, `on` or `off` is a boolean to both readers as well. A response key that YAML reads as a
boolean is therefore rejected with an error that suggests quoting it, and so is a text that an event
shows, such as `correct: Yes`. A number as such a text is written in full, with no exponent, so
`1.0` shows 1 and `3000000000` all its digits. Quote a number of more than 15 significant digits,
which may be rounded. A norms entry names its join key `join_on`, since a bare `on` is read as true.
`counterbalance.optimise` must be `true` or `false`, and any other value, such as `n` or `1`, is
rejected with an error.

Some known differences remain. PyYAML reads `1:30` as the base-60 number 90, `1_000` as 1000,
`0b101` as 5 and `2026-10-13` as a date, and R reads all four as text. No worked design or schema
in the repository holds such a value. Quote one, or write the number plainly, where a design must
read alike in both engines. R also reads a sequence of one value, such as `[true]`, as that value,
while PyYAML keeps a list. `optimise: [true]` or `name: [demo]` therefore passes in R and is
rejected here, so write a single value without brackets.

## The Unicode input contract

Word matching, deduplication and the `length` dimension operate on Unicode code points, and every
text key is normalised to Unicode Normalization Form C (NFC). The words of a lexicon, a supplied
pool or a supplied reference list and both sides of a norm-table or pair-member join are first
trimmed and then lower-cased. Python uses its own `str.strip()` and `str.lower()`, and R lower-cases through ICU at the root
locale, which applies the same full Unicode case mapping. pandas' `.str.lower()` is avoided because
under pandas 3 with pyarrow it applies Arrow's simple mapping. That mapping turns a final capital
sigma into σ where `str.lower()` gives ς, and İ into a bare i where `str.lower()` keeps the dot as
U+0307.

The item id, condition and presented fields of an item table, practice and filler tables included,
are normalised as read. A precomposed character such as é and its
decomposed counterpart, the base letter followed by a combining accent, are therefore one character,
and a lexicon that mixes the two conventions holds each word once, in the first row the file gives
it. Unnormalised, the two spellings would be two words of different lengths, which the matcher could
place in opposite conditions of one matched set. When normalisation rewrites or merges anything, the
run log says how many forms it rewrote and how many duplicates it removed, and the datasheet records
the two counts as `materials_source.input_normalisation`. Input already in NFC, the form most
corpora distribute, produces neither the log entry nor the datasheet field.

Unicode's stability policy fixes the NFC form of every assigned character, so the two engines can
disagree only on a character that one engine's Unicode version assigns and the other's lacks.
Python's `unicodedata` follows the interpreter (Unicode 15.1 in Python 3.13), while R's stringi
uses the ICU it bundles or, on some Linux builds, the system's ICU, which may implement another
version.

The syllable estimator and the pseudoword generators carry a narrower contract still. Both are
orthographic approximations. The estimator is defined for Latin orthographies, and the generators
for alphabetic scripts. `count_syllables` decomposes a word (NFD), sets its combining marks aside
and counts the maximal runs of the letters a, e, i, o, u, y, æ, ø, dotless ı and œ, so a vowel
counts whatever its accent, in Polish, Czech, Hungarian, Romanian, Turkish and Vietnamese as in
English or Spanish. Hiatus (`idea` counts 2) and the Czech syllabic r and l (`vlk`, `krk`) stay
undercounted. A word holding a character outside the code points U+0001-U+024F, U+02B0-U+036F,
U+1E00-U+1EFF and U+2000-U+206F gets no estimate. Its `n_syllables` is NA in R and NaN in Python,
and `run_pipeline` stops with an error when a design refers to `n_syllables` while its pool holds
such a word. The test is on code-point ranges, which keeps the two engines independent of their
Unicode tables, and the same stability policy fixes the decompositions. The pseudoword generators
substitute among the letters the reference words attest, in UTF-8 byte order, so with a Spanish
lexicon they use its accented vowels and ñ. They stop with an error on a word in a logographic
script such as Chinese. The worked Chinese design matches on `length`, `n_density` and `old20`
for these reasons.

## File names

Every file a run writes is named after a stem built from the design's `name` and `language`, which
`design_stem` computes in both engines. The stem keeps ASCII letters and digits only, so names that
differ only outside ASCII would share it. Two designs named 词频 and 笔画, both in `chinese`, would
write the same files, the second overwriting the first. Whenever the name or the language holds a
non-ASCII character, the stem therefore ends in an underscore and the first eight hexadecimal digits
of the SHA-256 of the NFC-normalised text `name|language`. The two designs above write
`chinese_14aadfa7` and `chinese_444a1c5f`. A name and language with no ASCII letter or digit get the
eight digits alone, such as `e525cb84`. Normalising to NFC here keeps a precomposed and a decomposed
spelling of one name on one stem. Names in plain ASCII are unaffected. `run_all` also computes every
design's stem before it runs any, and stops with an error if two designs would write the same files,
such as `en-lexdec` and `en_lexdec`.

## Limits of the guarantee

`mahalanobis` and `optimal` are the two exceptions. The first inverts the pool's correlation matrix,
and the last bits of that inverse depend on the linear-algebra backend, which need not be the same
in R and Python. The second solves a linear assignment problem over distances rounded to nine
decimal places, so both engines give their solvers the same costs, but the two solvers can choose
differently among assignments of equal cost. The engines agree closely. `mahalanobis` usually still
agrees exactly, while `optimal` tends to select a different, equally optimal set when several
assignments share the minimum. Neither is guaranteed byte-for-byte, and each run's datasheet records
which case applies.

The guarantee is a hard constraint on which algorithms can be adopted. For this reason, neither
method is the default, although both are defensible improvements on it. According to
[the roadmap](https://github.com/pablobernabeu/lexsync#roadmap), a covariance-aware distance becomes
the default only if a determinism-safe implementation is found.

Almost everything on the path to a compared artefact is built from operations that IEEE-754 either
mandates to be correctly rounded or makes exact, so the engines agree by construction rather than
by measurement. That argument does not cover the Student t quantile and distribution behind the
confidence interval and the TOST *p*-value. They come from `scipy.stats.t` in Python and from `qt`
and `pt` in R, two independent implementations that were measured to disagree by up to about 1e-12
over the range these reports use. The published values are rounded to three and four decimal
places, which leaves margins of 5e-4 and 5e-5. The comparisons files therefore still come out
byte-identical, and these values are not among the documented exceptions. The guarantee there
rests on a margin of some seven orders of magnitude rather than on construction, and the reported
precision should not be widened without checking that margin first.

`normalise_lexicon` has the same kind of step. Zipf = log10(per million) + 3 calls each engine's
own `log10`, which IEEE-754 does not require to be correctly rounded. A value whose scaled Zipf lies
within one unit in the last place of a rounding boundary could therefore round to different
three-place values in the two engines. The function counts the values that lie within 1e-9 of a
boundary, and the count is expected to be 0. A run over a lexicon carrying `freq_permillion`
records it as `materials_source.zipf_derivation` in its datasheet and in its run log. A registry
entry's `derived` file, a lexicon normalised once and checksummed, lets both engines read the same
bytes and involves no such step.

A selection is only reproducible against a fixed lexicon. A design names the lexicon file it reads,
and the bundled corpora are a fixed, checksummed snapshot, so the demonstrations reproduce with no
download. The optional wordfreq connector is pinned to its frozen 3.x line, a stable snapshot of
usage through roughly 2021, which keeps a fetched lexicon reproducible. lexsync cannot keep a
corpus fetched from a changing URL reproducible, but the datasheet's SHA-256 of the source file
will show that it changed.

A reproducible lexicon is not a screened one. The repository's `corpora/derived/en.csv`, `es.csv`
and `zh.csv` hold the most frequent forms wordfreq returns, so they include proper names, acronyms
and other forms that are not words of the language, and N and OLD20 are computed over them. Their
share differs between frequency bands, which can confound a frequency contrast.
`corpora/derived/en_v2.csv` marks such forms in the English lexicon and counts N and OLD20 among
the others only. The package's English example holds only forms that `en_v2.csv` leaves unmarked,
while its Spanish and Chinese examples are slices of `es.csv` and `zh.csv` and are not screened.
[What the derived lexica
contain](https://github.com/pablobernabeu/lexsync/blob/main/corpora/ATTRIBUTION.md#what-the-derived-lexica-contain)
says what to check in a selection.

## Tests of the guarantee

`tests/test_parity.py` carries 22 cases, one per worked design. They span English, Spanish and
Mandarin Chinese and cover every item source and every paradigm: frequency and neighbourhood
contrasts, lexical decision under both pseudoword generators and in Spanish with accented letters,
the continuous design, resampling, priming, self-paced reading and three reproductions of published
designs.

Each case regenerates the Python selection and compares it against the committed R reference in
`output/stimuli/<base>_stimuli_R.csv`. The comparison is exact and it has two parts. The identity
columns must match as a set of rows. For a design that selects its own items, they are `word` or
`target`, `condition` and `set`, and for one that reads an item table, they are `list`, `set`,
`condition` and the item's presented fields, such as `prime` and `target` or `sentence`. A case adds
the columns it exists to check: `list` for balanced lists, `replicate` for resampled sets, `trial`
for practice and filler blocks, the realised `prime_ms` and `iti_ms` for jittered timing, the
joined member and pair columns for the pair-keyed design, the looked-up dimensions for a supplied
pool, `prime_type` for the masked-priming reproduction and `answer` for categorisation. `set` is
included because it records which item was matched to which. Without it, the test would place no
constraint on the pairing. Then every other shared column is compared value by value, because the
dimensions each engine computes at run time are written to the stimuli CSV and must agree too.
`trial` is among them, since the keyed-hash shuffle puts trial order inside the guarantee.

Three details in continuous integration keep the parity gate from passing vacuously.
`LEXSYNC_REQUIRE_PARITY=1` turns a skip into a failure, so a job meant to run both engines cannot
pass by quietly skipping. The R references are regenerated and then checked with
`git diff --exit-code -- output/stimuli/` before the parity suite runs, so an R-engine regression
fails the build. Without that step, the gate would only ever compare Python against the committed
snapshot, which an R-engine regression leaves unchanged. A final step runs each engine over every
design into a directory of its own and compares the two trees with `diff -r`. Both engines write
the generated experiments to the same paths, so a diff against the committed tree would only ever
compare the last engine to run against itself. Only the two per-engine provenance records, the
datasheet and the run log, are excluded from that comparison. This step fails the build when any
generated artefact differs between the engines.

The worked designs have clean inputs: every cell is in NFC, none is padded and the norms cover every
word. The gate therefore never runs the code that handles padded fields, missing values or unusual
YAML, and a defect that both engines share would pass it. The twin-edge cases test that code. Each
is a folder under `parity/twin_edge/` at the repository root, holding a small `design.yaml`, its
inputs, an optional `schema.yaml` and an `expect.yaml` that states the expected outcome. Input paths
are relative to the folder. An artefacts case keeps the files the design must produce, byte for
byte, in `expected/`, and may assert values in the datasheet. A refusal case gives a substring of
the error the design must raise.

`tests/test_twin_edge.py` and the R suite's `test-twin-edge.R` each check their own engine against
every case. CI also runs `tools/compare_engines.py --config parity/twin_edge`, which compares the
two engines on every artefacts case. Run without arguments, `python tools/compare_engines.py`
repeats the whole-tree comparison on your own machine, Windows included. It finds Rscript on the
`PATH` or through `LEXSYNC_RSCRIPT`. To add a case, create its folder with `design.yaml` and
`expect.yaml` and write `expected/` with `python tools/twin_edge.py --update <case>`. Read the files
it writes to confirm they are right, then run the R suite, which checks that the R engine writes the
same bytes. A fix for an input defect adds its case in the same commit, so that no commit leaves the
gate failing.

The rest of the suite covers parts that would otherwise need hardware to test: a mock-PsychoPy
harness that runs the generated script and asserts the onset trigger is flip-locked, a structural
validator for the generated OpenSesame experiment, and checks that the jsPsych export is well
formed and escapes HTML in stimulus data. The R package runs `R CMD check` on Ubuntu, macOS and
Windows, and the Python tests run on Python 3.10 to 3.15.

## The materials datasheet

Every run writes a datasheet, in JSON for machines and Markdown for people. It is the record that
accompanies a set, and it exists because the reproducibility literature in linguistics keeps finding
the same gap. Materials are described but rarely deposited in a form that permits reuse or
verification ([Bochynska et al., 2023](references.md#bochynska-2023)), and undisclosed researcher
degrees of freedom in data analysis inflate false positives
([Roettger, 2019](references.md#roettger-2019)). A datasheet supplies the machine-readable
metadata, licence and provenance that the FAIR principles ask to accompany data
([Wilkinson et al., 2016](references.md#wilkinson-2016)).

```python
# illustrative: needs a clone's config directory and writes the run into the working tree
paths = lexsync.run_pipeline("config/design_en_freqcontrast.yaml")
# output/reports/en_freqcontrast_english_datasheet_py.json
# output/reports/en_freqcontrast_english_datasheet_py.md
```

The JSON carries `design`, `materials_source`, `selection`, `dimensions`, `items`,
`counterbalancing`, `presentation`, `realised_control`, `equivalence`, `relational`, `resampling`,
`analysis`, `artifacts` and `reproducibility`, plus a `lexsync_datasheet_version` marker that
identifies the format. The Markdown renders the same content as prose and tables. From the
committed datasheet for the English frequency contrast:

```text
## Provenance

- **Paradigm:** factorial  |  **Item source:** corpus
- **Materials source:** `corpora/derived/en_v2.csv` (sha256 `46815cd56ac036cb…`)
- **Excluded words:** `config/exclude_en_demo.txt` (53 words, 53 removed, sha256 `cac9f88fb86fa6d0…`)
- **Selection:** standardised_euclidean
- **Cross-engine determinism:** byte-identical
- **Counterbalancing:** factorial, 1 list(s)
- **Items:** 160 rows across 2 conditions (low_frequency, high_frequency)
- **Seed:** 2026  |  **Versions:** engine python, lexsync 0.2.0, python 3.13.7, pandas 2.3.2, numpy 2.3.2, scipy 1.17.1, …
```

`Cross-engine determinism` is the caveat from 'Limits of the guarantee', recorded once per run. A design
that uses `mahalanobis` or `optimal` says so here, in the record that accompanies the materials.

The 'Selection transparency' section records how many items satisfied each condition's window
before matching, 534 high-frequency candidates and 3583 low-frequency ones for this design. That
number is the size of the discretionary pool the selection drew from, and reporting it makes
item-selection bias auditable ([Forster, 2000](references.md#forster-2000);
[Simmons et al., 2011](references.md#simmons-2011)). A set of 80 chosen from 534 is a different
object from a set of 80 chosen from 85. A candidate missing a matched dimension satisfies its window
but cannot be matched. The JSON record counts such candidates per condition in
`selection.incomplete_dropped`, and the methods paragraph leaves them out of its count of eligible
candidates.

For a matched design, the record also names the rule that broke exact ties, as
`selection.tie_break`, with its salt under `hash`. The Markdown says how ties were broken and that
the selection does not depend on the seed, which fixes the trial order.

The realised control is reported as a table. Each row names a pair of conditions and the
dimension's role. It gives the raw difference in the dimension's unit, Cohen's *d* with its
interval, the variance ratio, the TOST *p* and the verdict. The interval is the (1 - 2 x alpha)
interval and is labelled by the schema's alpha, 90% at the default of .05. The JSON holds the raw
difference as `mean_diff`. For a continuous design, it gives each dimension's realised SD, its
ratio to an even spread or to the pool, and each control's window. The record also counts the
items each condition holds, per replicate for resampled sets, as `items.n_per_condition_realised`,
and gives the request the selector applied as `design.n_per_condition`, the selector's default when
the design gives none. An item is counted once, however many lists show it. For an item table,
`items.n_items` gives the number of distinct items of the table that the stimuli hold.

The JSON keeps each statistic as the comparisons report rounded it, to three places and the TOST
*p* to four. The Markdown and the methods paragraph show them at two or three places and the TOST
*p* at four. The rounding is done from that record by lexsync's own formatter, half away from zero,
so both engines print the same digits. A *d* of 0.1649 is stored as 0.165 and is therefore shown as
0.17.

The suggested analysis is a crossed mixed-model formula on the stimuli file's own columns. For this
design, it is
`response ~ condition + scale(length, scale = FALSE) + scale(n_density, scale = FALSE) + scale(old20, scale = FALSE) + (1 + condition | subject) + (1 | item)`.
Crossing subjects and items guards against the language-as-fixed-effect fallacy
([Clark, 1973](references.md#clark-1973); [Baayen et al., 2008](references.md#baayen-2008)). Items
are a sample of the language, and an analysis that treats them as fixed over-generalises. The
matched dimensions enter centred, as covariates, because matching leaves residual differences and
[Sassenhagen and Alday (2016)](references.md#sassenhagen-2016) recommend adjusting for potential
confounds. A matched dimension that does not vary among the items is left out. Items take a random
slope for condition when the counterbalancing recipe rotates the conditions over them by a Latin
square, as the priming, self-paced reading and categorisation paradigms do. A continuous pair
design with more than one condition crosses the condition with its predictor.

The accompanying note calls the structure maximal ([Barr et al., 2013](references.md#barr-2013))
only when every fixed effect that varies within subjects or items has a random slope there. For a
design with covariates, it describes the slopes the model has. The note advises simplifying a model
that is singular or fails to converge ([Matuschek et al., 2017](references.md#matuschek-2017)). For
a design with more than two conditions, it advises recoding `condition` into the factors it
crosses, with sum coding.

The `counterbalancing` record says how the items were assigned to lists. It gives the recipe that
ran, the number of lists in the stimuli table and the trials each list gives each condition. It
also says whether a Latin-square rotation is complete and, if not, what leaves it incomplete. The
Markdown renders the counts as a table, so a claim of a rotation can be checked against them, and
the methods paragraph calls an incomplete rotation incomplete
([Experiments and triggers](experiments-and-triggers.md#counterbalancing)).

`methods_paragraph` turns the datasheet into prose you can paste into a methods section, filled
from the numbers above. The pipeline writes it into the Markdown datasheet, and you can call it on a
datasheet dictionary yourself with `lexsync.methods_paragraph(ds)`. For this design, it reads:

> 80 items per condition were selected from the English lexicon (wordfreq (Speer, 2022) screened
> against SUBTLEX-US (Brysbaert & New, 2009), data CC BY-SA 4.0; forms absent from SUBTLEX-US or
> beginning with a lower-case letter in under 10% of their uses are marked nonstandard, and N and
> OLD20 count only the unmarked forms; full corpus licence and citation at
> https://github.com/pablobernabeu/lexsync/blob/main/corpora/ATTRIBUTION.md) and matched item by
> item on length, n_density, old20 using lexsync's standardised_euclidean matcher. The largest
> difference on a matched dimension was 0.325 neighbours in n_density (high_frequency against
> low_frequency; d = 0.06, 90% CI [-0.21, 0.32]). Two one-sided tests at a bound of 0.5 SD (alpha
> 0.05) supported equivalence on 3 of 3 matched comparisons. No uncontrolled dimension differed by
> more than 0.5 SD. An exclusion list (exclude_en_demo.txt) removed 53 words from the candidates
> before selection. The smallest condition was selected from 534 eligible candidates, and the
> selection was deterministic and blind to any outcome measure. […]

The paragraph describes the realised control before it tests it, since tests on a selected set
concern a closed population ([Sassenhagen & Alday, 2016](references.md#sassenhagen-2016)). The
number of items it states is the number each condition holds, with the request beside it when a
`shortfall: allow` run fell short. With fewer than 23 items per condition at the default bound and
alpha, no dimension that varies can pass the equivalence tests, however well matched, and the
paragraph says so. It names, largest first, up to five comparisons of a dimension the design did not
control whose |*d*| exceeds the bound. For a generated lexical decision, the paragraph instead says
how its words and pseudowords differ on the dimensions the generator does not hold.

The Markdown datasheet also carries a pre-registration skeleton with its materials section already
filled from the run and its analysis plan filled with the suggested model. The remaining sections
are yours to complete before data collection.

`run_pipeline` calls `build_datasheet` and `write_datasheet` for you. To assemble a datasheet
outside the pipeline, call them yourself.

## The run log

Alongside the datasheet, each run writes a log in Markdown and JSON Lines, with a timestamped entry
per stage: which lexicon was loaded and how many words it held, the pool size after filtering, which
dimensions were derived, how many items were matched, the equivalence verdict on each dimension, and
every artefact written with its MD5. The experiments' loop and text tables are among them, and the
stimuli and report tables are logged with their row counts too. A design or schema key that lexsync
does not read is noted there as well, since it changed nothing about the run.

```python
# illustrative: writes run_log.md and run_log.jsonl into the working tree
from lexsync import logging as runlog

log = runlog.new_run_log("my_design", meta={"seed": 2026})
runlog.log_step(log, "loaded lexicon", {"words": 3000})
runlog.write_run_log(log, "run_log.md", "run_log.jsonl")
```

The Markdown log is for reading afterwards, and it alone carries the run metadata, such as the seed
and the schema path. The JSON Lines log holds the steps, one object per line, for programs that
parse them. The two logs, the datasheet's checksums and the design file together make a run
reconstructible from its own output.

## Reproducing the demonstrations

From a clone, one command reproduces the demonstrations:

```bash
python python_workflow/run_pipeline.py     # or: lexsync run
```

This regenerates every worked design into `output/`. Nothing in it needs PsychoPy, OpenSesame, a
parallel-port driver or an internet connection, since the bundled corpora are a checksummed snapshot
and generation writes text. If the regenerated stimuli differ from the committed ones, `git diff`
shows the difference, which is the same check continuous integration performs.
