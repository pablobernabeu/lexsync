# Experiments and triggers

Once a set of stimuli exists, an experiment has to present it on the right machine at the right
times and, in an EEG study, tell the amplifier when each stimulus appeared. lexsync generates that
experiment. This guide covers the declarative trial model that lets one engine serve six paradigms
and three presentation targets, how items are rotated across lists and blocked into practice and
fillers, and where each target writes the trigger and why.

## A trial is data

A trial is a list of events, and an event is a dictionary. No paradigm's event sequence is written
as code in the backends that render the three targets, so a new paradigm is a change of
configuration and needs no new renderer.

```python exec="1" source="block" result="text" session="experiments"
import lexsync

for event in lexsync.resolve_events({"paradigm": "lexical_decision"}):
    print(event)
```

`resolve_events` returns a design's `events` list if it has one, and otherwise the default sequence
of the paradigm it names, defaulting to `factorial`. Supplying `events` is how you build a trial the
registry does not have.

An event's `type` is one of `fixation`, `text`, `mask`, `blank`, `region_by_region`, `response`,
`question` or `feedback`. Its `content` is either a literal, such as `"+"` or `"#####"`, or a field
reference in braces, such as `"{target}"`, which is filled per trial from the loop table. Its
`trigger` is a whole-number EEG code from 1 to 255, or the token `condition` or `item`, and is
written on the event's onset flip. `onset_locked` is accepted but does not change this.

`duration_ms` is the event's length in milliseconds, the unit all three targets present, so a design
asks for the same interval wherever it runs. `duration_frames` is also accepted, as several
registered paradigms give their durations that way, and is converted to milliseconds at
`presentation.assumed_refresh_hz`, 60 by default. An event that gives both uses `duration_ms`.

Each target realises a duration in its own way. The PsychoPy script measures the display's refresh
rate at start-up, converts each duration to the nearest whole number of flips and locks the trigger
to the flip. The generated OpenSesame experiment builds every canvas of a trial before the trial
starts and times each event from the onset its display returns. It ends the event half a frame
before its duration is up, so that the next display appears on the refresh that ends it. On a
simulated display at 60, 120 and 144 Hz, the prime and the mask of the `priming` paradigm then last
the flips the PsychoPy script gives them. The paradigm's 83 ms stimulus-onset asynchrony stays
83.3 ms at all three rates. A duration within a millisecond or so of halfway between two whole
numbers of flips can still come out a flip longer or shorter than in PsychoPy. In the browser,
timing varies with the machine and the browser, and primes of 33 to 50 ms are not reliably realised
online. Whatever the target, verify the timing a study depends on with a photodiode, as
[checking the timing](#checking-the-timing) describes.

A text event's `case`, `upper` or `lower`, sets the letter case its text is shown in. The generated
experiments apply it as they show the text, with `str.upper()` and `str.lower()` in PsychoPy and
OpenSesame and `toUpperCase()` and `toLowerCase()` in jsPsych, so the loop tables and the data files
keep each item as it was written. lexsync never changes the case itself, because R's `toupper()`
leaves 'ß' as it is where Python and JavaScript give 'SS', and the two engines must write the same
files.

A mask's `length_of` names fields of the trials, and its one-character content is repeated as many
times as the longest of their values has characters, counted when the experiments are written:

```yaml
- type: mask
  content: '#'
  length_of: [prime, target]
  duration_ms: 500
```

The count is in characters, not bytes, over every trial of every list, so each target and each list
shows the same mask.

## When a response is collected

A response event after a text event collects its key from that stimulus's onset. The stimulus stays
on screen for its duration at most and a blank follows it. The window closes once the stimulus's
duration and the response's `timeout_ms` have both passed, so the default lexical decision collects
for 2,800 ms from the target's onset. A key pressed while the target is still visible counts, the
first key ends the trial, and every target times the reaction from the target's onset.

A design that asks the participant to wait, as a delayed-response EEG design does, keeps a window
that opens once the stimulus has gone:

```yaml
- type: response
  keys: [f, j]
  timeout_ms: 2000
  from: offset
```

A stimulus that should stay on screen for the whole window, as the `masked_priming` target does,
takes the window's length as its duration, and its response a `timeout_ms` of 0.

By default, a response after any other event is collected from the offset, so one that follows a
blank opens its window after the blank and times the reaction from the window's own onset.
`from: onset` after such an event is rejected, since a window from the onset opens with a text event
and none comes right before it. The datasheet records each response window as
`presentation.response_windows`, and its Methods text says when responses were collected.

## Instructions and the response mapping

Every generated experiment shows instructions and waits for the space bar before its first trial.
The participant reads them at their own pace, and the experimenter can start the run when the
participant is ready. A design gives its own text under `instructions`, which may hold line
breaks:

```yaml
instructions: |
  You will see a string of letters.
  Press F if it is a real English word and J if it is not.
```

The text is carried as data: JSON in the PsychoPy script and the jsPsych page, and an escaped
literal in the OpenSesame script, so nothing in it can become code. A control character other than
the line break is rejected. When a design gives no `instructions`, lexsync writes English
instructions that depend on the task. For a lexical decision, they name the keys for a word and a
pseudoword. For a categorisation, they say that the first key means yes and the second no, and for a
comprehension question, they say the same of its keys. For self-paced reading, they name the key
that shows the next region. In any other design with a response event, they say only which keys to
press, and the run log asks for instructions that say what each key means. The run log also notes a
design in another language that gives no text of its own. The targets' own short messages, such as
the prompt to press the space bar, are in English.

A lexical decision maps word to its response event's first key and pseudoword to its second. The
paradigm's events therefore map word to the left arrow key, and
`config/design_en_lexdec_blocks.yaml`, whose events use f and j, maps word to f, as its practice
table does. A design may give its own mapping, with keys its response event allows, and may rotate
it across lists:

```yaml
response_mapping: {word: j, pseudoword: f}
rotate_mapping_by_list: true
```

Rotated, list *k* moves each key *k* - 1 places along the response event's keys, which with two keys
swaps them in every even-numbered list, and each version's instructions name its own keys. A
mapping is rejected if it names a key the response event does not allow or a condition no trial
has. It is also rejected if it gives no key for a condition whose trials name no answer.

`export_experiments` gives each trial its correct key in `answer` as it assigns the trigger codes,
so every trial of a lexical decision can be scored. A practice or filler table keeps its own
answers, and the run log notes any that the mapping contradicts, as a rotated mapping does in its
even-numbered lists. Assigning the answers leaves the stimuli file unchanged. jsPsych records a key
by the browser's name for it, so the jsPsych page names each answer that way, `arrowleft` for
`left`, and in every target a correct response equals its trial's answer. The datasheet records the
mapping as `presentation.response_mapping`, and its Methods text says which key the participants
pressed for which condition.


## Timing that varies from trial to trial

A duration need not be the same on every trial. An event may instead declare a
`duration:` block, in one of two forms:

```yaml
- type: text
  content: '{prime}'
  duration: {from_column: prime_ms}          # read per trial from the items
- type: blank
  duration: {jitter: [400, 800], as: iti_ms} # drawn per trial, in milliseconds
```

The two exist for different reasons. A duration read from a column is a
manipulated variable. Here it is the prime's duration. With the mask that follows,
it sets the stimulus-onset asynchrony, the variable manipulated to separate
automatic from strategic processing. It belongs in the item table and in the
analysis. A jittered duration is not manipulated. It decorrelates the design
matrix, as EEG and fMRI designs routinely require.

Neither draws a random number. A jittered value is a uniform integer keyed on the
seed, the column name, the list, the set and the condition, so both engines
realise the same milliseconds and a rerun reproduces them. Because the column name
is part of the key, two jittered events take independent values.

Either form writes the realised milliseconds into the stimuli table and the loop
table, since the analysis needs them. `config/design_en_priming_jitter.yaml` is a
worked example carrying both. Its prime lasts `prime_ms` and a 33 ms mask follows,
so its stimulus-onset asynchrony is `prime_ms` plus 33 ms.

Every value read from a column must be a finite number of milliseconds, not negative. A blank or
negative cell is rejected with a message naming the column and the trial's set and condition. Left
alone, it would give an experiment that stops at the blank or shows the stimulus for no time at all.
Fractional milliseconds, such as the 33.333333 that an item table built on 60 Hz frames carries, are
rounded once with the rounder both engines share and written back. The stimuli, the loop tables and
all three targets then present the same whole milliseconds, and the run log counts the values
rounded. A fixed `duration_ms` or `duration_frames` is checked the same way, and the lower bound of
a jitter must not be negative.

## The six paradigms

`PARADIGMS` is a plain dictionary. Each entry gives the fields the paradigm presents, its
counterbalancing recipe and its default event sequence.

| Paradigm | Presents | Counterbalancing | The trial |
| --- | --- | --- | --- |
| `factorial` | `word` | `factorial` | Fixation, the critical word carrying the onset-locked condition marker, response, blank. |
| `lexical_decision` | `target` | `factorial` | The same shape, with a generic target field so a real word and a pseudoword are interchangeable. |
| `priming` | `prime`, `target` | `latin_square_target` | Backward pattern-masked: fixation, a 50 ms prime with its own fixed marker, a 33 ms `#####` mask, then the target with the condition marker (an 83 ms stimulus-onset asynchrony at 60 Hz). There is no forward mask, and prime and target keep the item table's letter case. |
| `masked_priming` | `prime`, `target` | `latin_square_target` | A forward mask of hash marks for 500 ms, as many as the longest prime or target has characters, a lower-case prime for three frames (50 ms at 60 Hz) with its own fixed marker, then the upper-case target with the condition marker, on screen until the response or for 2,000 ms, and a 250 ms blank. |
| `self_paced_reading` | `sentence`, `question` | `latin_square_target` | Fixation, the sentence region by region with the critical region marked, then a yes/no comprehension question. |
| `categorisation` | `target`, `category`, `answer` | `latin_square_target` | Fixation, the category cue, then the word to judge against it with the condition marker, response, blank. |

`masked_priming` has the arrangement of [Forster and Davis (1984)](references.md#forster-1984): a
forward mask of hash marks, a brief prime in lower case and the target in upper case. Without the
forward mask, a prime of 50 ms is usually visible. The change of case keeps a related prime and its
target from sharing their visual form, so that priming does not arise from the overlap of the two
displays. The durations in the table above are lexsync's defaults.

`config/design_en_rastle_repro.yaml` uses `masked_priming` for the
[Rastle, Davis and New (2004)](references.md#rastle-2004) reproduction. It is a lexical decision
whose nonword targets are fillers with the right arrow key as their answer, and its response mapping
puts both priming conditions on the left. `config/design_en_andrews_repro.yaml` runs the
[Andrews (1989)](references.md#andrews-1989) reproduction as a lexical decision the same way, with
one pseudoword per selected word. Both designs' comments say how the fillers were made and what
still differs from the original studies.

`categorisation` differs from lexical decision in where the question is asked. The category cue is a
trial event, shown afresh each time, since the category varies from trial to trial. Crossing one
word with two cues is how a categorisation study separates a property of the word from the demands
of the task. A robin is categorised as a bird quickly and as an animal slowly, and only the question
differs between the two judgements. The paradigm's recipe is `latin_square_target` for the same
reason a priming design uses one. Each item carries both cues, and a factorial deal would show a
participant the same target twice, turning the second presentation into a repetition-priming trial.

The `answer` field of a categorisation holds the key that is correct on the trial, so scoring is a
string comparison against the recorded response. Because the paradigm requires the field, the
PsychoPy and OpenSesame targets can score each response against it, and the jsPsych data rows carry
it beside the response. A categorisation also needs 'no' trials, or pressing the yes key on every
trial scores perfectly. `config/design_en_categorisation.yaml` is a worked example. Its 16 foils,
nouns that do not belong to the category they appear under, are fillers with the answer j.

`required_fields` lists what a design's items must carry: the paradigm's own fields, plus any extra
field its events reference.

```python exec="1" source="block" result="text" session="experiments"
print(lexsync.required_fields({"paradigm": "priming"}))
print(lexsync.required_fields({"paradigm": "self_paced_reading"}))
```

Adding a paradigm means adding an entry to `PARADIGMS` in both engines, with its event sequence, its
fields and its recipe. The backends then render it with no further code.

## Where the items come from

The corpus paradigms build their own items. Priming and self-paced reading cannot, because a prime,
a target and a sentence with a marked critical region are editorial work. Those designs set
`items.source: table` and point at a CSV.

`load_items` reads and checks it. The table must carry an `item` identifier, a `condition` label and
the paradigm's presented fields. Field values are checked for control characters and over-long
strings, so that a crafted item cannot corrupt the tables the experiments read or the jsPsych page.
Commas and quotation marks pass through, because they go into a quoted CSV that the experiment reads
at run time, or into the escaped JSON of the jsPsych page, rather than into generated code. Items
are then mapped to an integer `set` id in byte order, so that a table-sourced design counterbalances
the same way as a corpus-sourced one, and the same way in both engines.

In a self-paced-reading design, a sentence carries its own structure. Regions are delimited with `|`
in the `sentence` field, and a `critical_region` column gives the number, counted from 1, of the
region that gets the marker. A `region_by_region` event takes three keys of its own: `sep`
(the delimiter, `|` by default), `advance` (the key that brings on the next region, `space` by
default) and `critical_region_trigger` (the code sent at the critical region's onset, written as
`trigger` is). The paradigm sets it to `condition`, and an event without it sends no code. A
`question` event takes `keys` (`f` and `j` by default) and `timeout_ms` (5,000 by default).

A third source, `items.source: pool`, gives the matcher a candidate list of your own in place of a
whole lexicon. It affects only the selection and is described under
[supplied item pools](matching-and-designs.md#supplied-item-pools).

## Practice, fillers and feedback

A single data frame can be both the materials record and the experiment's trial list. That works
only while both contain the same trials, and they usually do not. Practice exists to settle the
participant into the task and is discarded before analysis. Fillers exist to dilute the manipulation
so the participant cannot guess it, and are likewise not analysed. Both have to reach the generated
experiment, and neither belongs in the stimuli file, the descriptives or the realised control.

The pipeline therefore writes the stimuli CSV and the reports from the main trials and generates the
PsychoPy, OpenSesame and jsPsych experiments from every presented trial. A `block` column marks
which is which, and it appears only when a design declares the blocks.

```yaml
practice:
  path: items/practice_en_lexdec.csv
fillers:
  path: items/fillers_en_lexdec.csv
```

Where each block goes is a methodological choice. Practice comes first, as its own run, ordered
within itself by the seeded keyed hash, so every participant given a list and trial order meets the
practice items in one fixed order. Fillers are interleaved with the main trials, because a block of
fillers at the end would be a second block the participant can tell apart. They are merged in before
the order is drawn, so one deterministic shuffle mixes them through. The main trials are renumbered
as a result, since adding fillers changes the sequence and the stimuli file records where each item
appeared.

Both blocks appear in every list and neither is counterbalanced, because they carry no manipulation
to rotate and every participant should get the same practice. In a resampled design, the copy of a
list in each replicate is a presentation version of its own, and it gets both blocks too. The
PsychoPy, OpenSesame and jsPsych experiments pause where the practice trials end and nowhere else,
since a pause around a filler would set it apart.

Each block's item table is read with the same validation as any other. Its items are given a `set`
range of their own, so that practice item 1 and main item 1 do not both become set 1. The counts and
the tables' checksums go into the datasheet, because what the participant saw is part of the
materials even when it is not part of the analysis.

A `feedback` event scores the trial and shows the result. It reads the field named by `answer`,
compares it as a string with the key the participant pressed, and displays `correct`, `incorrect` or
`no_response` for `duration_ms`.

```yaml
- type: feedback
  answer: answer
  correct: 'Correct'
  incorrect: 'Incorrect'
  no_response: 'Too slow'
  duration_ms: 600
  blocks: [practice]
```

The column named by `answer` travels with the trials into all three experiments. A design may name
a column of its own, which the practice table alone may hold, and a column that no trial has is
rejected. Such a column holds the design's names for the keys, `left` where the browser says
`arrowleft`, and the jsPsych page translates them as it compares them. On a trial with no answer
there, every key is called incorrect, and the run log counts such trials.

`blocks:` restricts an event to the named blocks. Its main use is to limit feedback to practice,
where it confirms the mapping the instructions state. In the task itself, feedback would
contaminate reaction times. The restriction has to be expressed on the event because the event list
is global to the design.

A feedback event scores a keypress, so one with no preceding `response` or `question` is rejected
when the experiment is generated. Left to run time, the error would appear as a different failure in
each of the three targets. `config/design_en_lexdec_blocks.yaml` combines practice, fillers and
feedback.

## Counterbalancing

`counterbalance` picks a recipe from the design's paradigm and applies it. A design's own `events`
list does not affect the recipe, so a priming design that reads its prime's duration from the items
keeps its Latin square. `counterbalance.recipe` names a recipe outright, `factorial` or
`latin_square_target`, for a design that needs the other one. Trial order within each list comes
from a keyed-hash shuffle seeded by `schema.seed`, and a `trial` column numbers the result.

The remaining examples follow one small design through to its three exported experiments. The
design runs against the bundled lexicon, so the output shown is the output you will get.

```python exec="1" source="block" session="experiments"
from importlib.resources import files

import yaml

import lexsync

data = files("lexsync") / "data"
schema = yaml.safe_load((data / "schema.yaml").read_text(encoding="utf-8"))
lexicon = lexsync.load_lexicon(
    str(data / "en_example.csv"), schema, language="english"
)

design = {
    "name": "demo", "language": "english", "n_per_condition": 6,
    "pool_filters": {"length": [3, 8], "frequency": [3.8, 7.0]},
    "conditions": [
        {"name": "high_frequency", "define_by": {"frequency": [5.2, 7.0]}},
        {"name": "low_frequency", "define_by": {"frequency": [3.8, 4.4]}},
    ],
    "match_on": ["length", "n_density", "old20"],
    "counterbalance": {"lists": 1},
    "timing": {"fixation_frames": 30, "word_frames": 30, "isi_frames": 15},
}

pool = lexsync.build_pool(lexicon, design["pool_filters"])
stimuli = lexsync.match_stimuli(pool, design, schema)
```

`factorial` shows every matched item. With more than one list, matched sets are dealt to lists round
robin by set index, so each list takes every *n*th set, where *n* is the number of lists, rather
than a contiguous block of them. A design with more lists than item sets is rejected, since the
surplus lists would be empty.

`latin_square_target` is for the paired and sentence paradigms, where the same target must not
appear twice in one list. Each item contributes exactly one trial to each list, in a condition
rotated by the list number. With `counterbalance.lists` unset, the number of lists equals the number
of conditions, which is the fully counterbalanced case.

The rotation is complete only when the lists and the item sets are multiples of the number of
conditions. One list confounds item and condition, since every participant sees each item in the
same condition. Two lists for three conditions show each item in only two of them, and nine items in
two conditions leave each list with five trials in one condition and four in the other. The run log
and the datasheet report such a rotation, and the Methods text calls it incomplete. With
`counterbalance.incomplete: error` in the design, or in the schema for every design, such a rotation
is rejected. The datasheet's `counterbalancing` record gives the recipe that ran, the lists the
stimuli table holds, whether the rotation is complete and the trials each list gives each
condition.

```python exec="1" source="block" result="text" session="experiments"
stimuli = lexsync.counterbalance(stimuli, design, schema)
print(
    stimuli[["trial", "list", "set", "condition", "word"]]
    .head(3)
    .to_string(index=False)
)
```

A design with a `replicate` column, from `resample_stimuli`, is counterbalanced replicate by
replicate, and trial order is numbered within each.

### Trial orders and runs of one condition

One seed gives each list one order, and every participant given that list meets it, so each item
sits at the same serial position for all of them. The order also has runs of one condition as long
as a uniform shuffle gives. Over seeds 1 to 1000 of a lexical decision with 60 words and 60
pseudowords, the longest run had a median of 7 and a maximum of 21. A run of seven is seven trials
in a row with the same correct key. Two settings change this, and both are off by default.

```yaml
counterbalance:
  lists: 2
  max_run: 2
  orders: 3
```

`max_run: k` caps every run of one condition at k trials, or of one value of the column `run_on`
names, where a missing value counts as a value of its own. The repair keeps as much of the seeded
order as the limit allows. Each step takes the earliest remaining trial in the seeded order that
neither extends the current run beyond k nor leaves the rest of the list unable to keep the limit.
This is the kind of sequence constraint that pseudorandomisation programs such as Mix impose
([van Casteren & Davis, 2006](references.md#van-casteren-2006)). Without the look-ahead, the repair
ran out of trials near the end of 931 of 1,000 seeded orders of a list of 40 words and 80
pseudowords at k = 2, a limit that some order of that list keeps. With it, only a limit that no
order can meet is rejected, and the message gives the counts that rule it out, such as 80
pseudoword trials against 40 others at k = 1. With fillers, the limit applies to the order they are
interleaved in, and the practice trials keep it on their own.

`orders: m` writes m orders of each list into the loop tables, as `order_1` to `order_m`, each
trial's position in each order. Order 1 is the seeded order, and orders 2 to m are ranked by the
same digest with the order's number in the key, each repaired under `max_run`. The experiments
choose an order by participant number. Participant *p* runs version `((p - 1) mod V) + 1` in order
`(((p - 1) div V) mod m) + 1`. The participants given one version therefore meet its orders in
turn, and a run without a participant number runs order 1. OpenSesame, whose loop presents its
table in file order, gets one experiment per version and order. The orders are stored in the loop
tables, which both engines write byte for byte, so the browser page needs no hashing of its own.
The datasheet's `counterbalancing` record gives the limit, the longest run realised in each version
and the number of orders, and the Methods text states them.

```python exec="1" source="block" result="text" session="experiments"
limited = dict(design, counterbalance={"lists": 1, "max_run": 2, "orders": 2})
ordered = lexsync.counterbalance(stimuli, limited, schema)
print(
    ordered.sort_values("order_2")[["trial", "order_1", "order_2", "condition", "word"]]
    .head(6)
    .to_string(index=False)
)
```

### Balanced list assignment

The factorial deal sends set 1 to list 1, set 2 to list 2 and so on. That is reproducible, but it
balances nothing. Every *n*th set goes to the same list, so a dimension that happens to vary
smoothly across sets is dealt out unevenly. Where each list goes to a different group of
participants, the unevenness is confounded with the group.

`counterbalance.optimise` searches instead for an assignment whose lists have near-equal totals on
the dimensions you name, by exchanging pairs of item sets between lists. List sizes are preserved,
since a swap trades one set for another.

```yaml
counterbalance:
  lists: 4
  optimise: true
  balance_on: [length, n_density, old20, frequency]
```

`balance_on` defaults to `match_on`, and the example adds frequency. Frequency is the manipulated
variable and so is not matched on, but it is manipulated *within* a list, since every list holds
both conditions. Equating the lists on its total therefore costs the manipulation nothing and
removes a difference between the participant groups who receive different lists. Naming only the
matched dimensions leaves frequency dealt arbitrarily. If `config/design_en_balanced_lists.yaml`
named only those three, the optimiser would improve them and make frequency worse than the arbitrary
deal had it. Balance what you want equated across lists, which is usually everything.

This is a steepest descent to a local optimum, not a global search. It guarantees that no single
exchange would improve matters further, unless `counterbalance.max_passes`, 500 passes by default,
stops the search first. In that case, the datasheet and the run log say so, and a higher bound may
balance the lists further. The datasheet records the imbalance before and after, so the improvement
is checkable. The objective is all-integer and ties are broken by the seeded keyed hash, which keeps
the two engines on the same assignment and stops list 1 being favoured for being numbered first.

It is off by default, and the default will not change. Switching it on changes which items a
participant sees, so it has to be a design decision, and a package upgrade must never make that
change for a study already running. It is rejected on a Latin-square design, where every item
already appears in every list and the lists are balanced on the items by construction. With
`resample`, each replicate is balanced on its own, and the imbalance reported is the sum over the
replicates. `balance_lists` runs the search alone if you want the assignment without applying it.
`config/design_en_balanced_lists.yaml` is the worked example.

Each dimension is counted in a unit of its own before the totals are compared. By default, the unit
is the dimension's mean, which suits ratio scales only. A dimension then weighs in proportion to its
SD over its mean, so its weight depends on where its scale starts. Zipf frequency starts near 3, and
in `config/design_en_balanced_lists.yaml` it counts for least of the four dimensions. Written as
Zipf - 3, it would move 22 of the 40 item sets to another list. `counterbalance.scale: mad` counts
each dimension's deviations from its mean in units of its mean absolute deviation. The values are
rounded to hundredths first, so adding a constant that is a whole number of hundredths leaves the
lists as they were. When the mean absolute deviation is below one hundredth, as for a bigram
frequency, the rounding is finer. The default stays `mean` so that a study already running keeps its lists, and
under `mad` the datasheet and the Methods text name the scale.

`participant_table` allocates participants to the cells of any crossed factors, cycling through the
grid, so the cells' counts are equal when the participant count is a multiple of the number of cells
and otherwise differ by one.

```python exec="1" source="block" result="text" session="experiments"
print(
    lexsync.participant_table(
        {"list": [1, 2], "order": ["forward", "reverse"]}, 4
    )
    .to_string(index=False)
)
```

The grid is crossed with the first factor varying fastest, matching R's `expand.grid`, so both
engines put participant 3 in the same cell.

!!! note "Trial order is identical in both engines"

    The selection, the pairing, the condition assignment and the trial order are all byte-identical
    across the engines. The shuffle draws no random number, since R's and NumPy's generators do not
    give the same permutation for the same seed. Each trial is instead ranked by the SHA-256 digest
    of its seed, replicate, list, set and condition, so the order is a pure function of the design.
    Either engine gives the same bytes on any platform. Every seed gives a different order, and
    across seeds there are no systematic position effects.

## Triggers

`assign_triggers` gives each row two EEG codes in the 0–255 range a parallel port can carry. The
condition marker starts at 101 and counts up per condition. The item marker starts at 40 and counts
up in code-point order of the set labels. `export_experiments` calls it for you, so you only need it
directly if you are exporting one target at a time.

The condition codes follow the order given in the `conditions` argument, or the order of first
appearance when there is none. The order of first appearance in a shuffled trial list depends on the
seed, so an analysis that decodes the codes should not rely on it. `export_experiments` therefore
passes the order of the design's `conditions` entries. The pipeline does the same and adds any other
condition in the order the item source lists it, such as the words before the pseudowords of a
generated lexical decision. Under every seed, the first condition the design lists is 101. A
condition missing from the given order takes the next free code, in code-point order of its label.

```python exec="1" source="block" result="text" session="experiments"
from lexsync.scripting import assign_triggers

print(
    assign_triggers(stimuli)[
        ["word", "condition", "condition_trigger", "item_trigger"]
    ]
    .head(3)
    .to_string(index=False)
)
```

The codes are written to the loop table as `condition_trigger` and `item_trigger`, and an event's
`trigger: condition` token resolves to the trial's `condition_trigger`:

```text
trial,list,set,condition,word,condition_trigger,item_trigger
1,1,4,high_frequency,came,101,43
2,1,1,high_frequency,perfect,101,40
3,1,3,high_frequency,remember,101,42
```

Code-point order is not numeric order once a design has ten sets or more. With sets 1 to 20, set 10
is 41 and set 2 is 51. Decode an item code through the loop table, which pairs each trial's set with
its code, and never from the label.

```python exec="1" source="block" result="text" session="experiments"
import pandas as pd

twenty = assign_triggers(pd.DataFrame({"condition": "a", "set": range(1, 21)}))
print(dict(zip(twenty["set"].tolist(), twenty["item_trigger"].tolist(), strict=True)))
```

Item codes stay below 240, since a code is one byte and 254 and 255 mark the session. A design may
send item codes together with condition codes, or with a code of its own from 40 to 239. Its item
codes are then drawn from the codes those leave free, skipping 101 upwards and the design's own
codes. Otherwise, sets 65 and 66 of a 70-set design would take 101 and 102, and an analysis that
cuts its epochs at the condition codes would also catch two items. Such a design is rejected when it
has more item sets than free codes, unless the schema sets `triggers.allow_code_overlap: true`,
which lets the item codes wrap and repeat within the free codes. Any other design takes its item
codes from 40 upwards, in code-point order of the set labels, wrapping at 200 values.

A literal code must be a whole number from 1 to 255. Anything else, a misspelt token such as
`conditon` included, is rejected when the experiment is generated, with a message naming the event.
A literal of 254 or 255, which the PsychoPy and OpenSesame experiments send when the session starts
and ends, is reported then. One equal to a condition code the design sends is reported too, as is
one within the range of the item codes it sends.

The schema sets the hardware defaults: `triggers.parallel_address` (`0x0378`, a typical LPT1 base
address) and `triggers.trigger_hold_ms` (50, above the 10 ms minimum most recorders need to register
a pulse). They describe the machine that runs the experiments, so a design does not set them, and
neither do the device settings below. `triggers.reset_after_frames: N`, read only when
`triggers.trigger_hold_ms` is not set, gives a hold of N + 1 frames at
`presentation.assumed_refresh_hz`. `triggers.inter_trigger_ms` is accepted but not used, since the
self-paced reading critical-region code is held like every other code, and the run log says so
when a schema sets it. `triggers.allow_code_overlap` is false by default.

Every code is held for `trigger_hold_ms` from the onset it marks. The PsychoPy script converts the
hold to the nearest whole number of flips at the refresh it measures, and never to fewer than the
flips that cover 10 ms. It therefore does not shorten on a fast display. The OpenSesame experiment
holds it in milliseconds, at least 10, and a code is reset by the first wait that reaches the end
of its hold. A hold that ends while the experiment waits for the next refresh lasts until that
display, up to a frame longer. One that ends after the last wait of a trial lasts until the next
trial's first display.

A code whose event is shorter than the hold stays on the port through the events after it and is
reset when the hold is up. A one-flip prime therefore gets the same pulse as an 800 ms target, and a
key that ends a stimulus early does not cut its code short. Only the next onset's code ends a code
before its hold is up, with a 0 written just before the new code. Both laboratory targets send 254
just before the first trial and 255 just after the last, held the same way.

### The trigger device

`triggers.backend` names the device both laboratory targets write the codes to. `parallel`, the
default, is the port at `triggers.parallel_address`. `serial` writes each code as one byte to the
device `triggers.serial_port` names, at `triggers.baudrate` bits per second, 115200 unless set:

```yaml
triggers:
  backend: serial
  serial_port: COM3      # /dev/ttyUSB0 on Linux, /dev/cu.usbserial-... on macOS
  baudrate: 115200       # the rate the device's manual gives
```

A serial backend without `triggers.serial_port` is rejected. A code is held and reset on a serial
device as on a parallel port, with a 0 written when its hold is up. A serial line delays each code
by an amount that varies from code to code, and a parallel port does not. A USB-serial adapter
carries each byte in a USB transfer, scheduled in frames of a millisecond on a full-speed
connection, and its driver adds a delay of its own. Adapters built on FTDI chips also hold data on
its way to the computer until their latency timer runs out, 16 ms by default. That matters for a
device that answers and for a response box on the same adapter. Measure the delay with a photodiode,
as [checking the timing](#checking-the-timing) describes, before a study relies on serial codes for
its timing.

`triggers.mode` sets what happens when the device cannot be opened, as on a laptop with no
parallel port. Under `auto`, the default, both targets print each code in the console, and a
screen before any other tells the experimenter that no codes will be sent. Pressing C goes on
without them, and escape stops the run. Every trial records the mode the run used, `hardware` or
`mock`, as `trigger_mode` in the PsychoPy data file and as `lexsync_trigger_mode` in the OpenSesame
log. Under `hardware`, when the device cannot be opened, the PsychoPy script stops before its
window opens and the OpenSesame experiment stops in its setup. Under `mock`, both print the codes
without trying the device, after the same notice.

## The three targets

`export_experiments` writes all three from the same rendered event list. It returns their paths
and lists under `files` every file it wrote, including the tables the experiments read.

```python
# illustrative: writes the experiment files into the working directory
paths = lexsync.export_experiments(
    stimuli, design, schema, outdir="output/experiments"
)
# {'psychopy': '.../demo_english_psychopy.py',
#  'opensesame': '.../demo_english.osexp',
#  'jspsych': '.../demo_english.html',
#  'files': ['.../demo_english_psychopy.py', '.../demo_english.osexp',
#            '.../demo_english.html', '.../demo_english_psychopy.csv',
#            '.../demo_english_opensesame.csv', '.../demo_english_opensesame_text.csv']}
```

Generation imports neither PsychoPy nor pyserial and only writes text, so the demonstration and the
test suite reproduce on a machine with no laboratory hardware attached.

Two schema settings shape the display. `presentation.text_height_px`, a whole number from 8 to 400
and 48 by default, is the height of the stimulus text in pixels in all three targets. In OpenSesame,
the setting is the experiment's `font_size`, which every screen uses, the instructions included.
`presentation.fullscreen`, true by default, runs the PsychoPy script full screen, as PsychoPy's
advice on reducing dropped frames recommends. With false, the script opens a 1280 × 1024 window.
OpenSesame takes full screen or a window from the mode it is launched in, and the generated file's
`fullscreen` line has no effect.

### PsychoPy

The PsychoPy export ([Peirce et al., 2019](references.md#peirce-2019)) is central to the
methodological argument for lexsync. The script reads its stimulus text at run time, as data, from
the conditions CSV beside it, so nothing in a stimulus can become code. It interprets an `EVENTS`
list embedded as JSON, so one interpreter serves every paradigm.

The trigger is written on the buffer flip on which the stimulus first appears, and reset on the
flip that ends its hold:

```python
# illustrative: an excerpt of the generated script, needing a PsychoPy window and port
def send_code(win, port, code):
    """Write ``code`` to the port on the next flip, the onset it marks, and hold it
    there for TRIGGER_HOLD_FRAMES flip intervals.

    The flips count the hold down (see count_flip), so a code outlives an event
    shorter than the hold and is reset in the events after it, on the flip that ends
    the hold. A code still held from an earlier onset ends on this one's flip, with a
    0 written just before the new code.
    """
    if PULSE["flips"] > 1:
        win.callOnFlip(PULSE["port"].setData, 0)
    win.callOnFlip(port.setData, code)
    PULSE.update(port=port, flips=TRIGGER_HOLD_FRAMES + 1)


def count_flip(win):
    """Count a flip against the code on the port, and queue its reset on the flip that
    ends the hold, so that the reset is as flip-locked as the onset."""
    if PULSE["flips"]:
        PULSE["flips"] -= 1
        if PULSE["flips"] == 1:
            win.callOnFlip(PULSE["port"].setData, 0)
```

`win.callOnFlip` queues the port write against the next flip, so the code is written on the flip
that shows the stimulus. The common alternative, sending the trigger from a separate
sequence-ordered item, adds whatever jitter lies between that item and the flip.

Every flip of every event counts the hold down, and the reset is queued the same way, one flip
before the hold expires, so that it takes effect on the flip that ends the hold. When the stimulus
is shorter than the hold, that flip comes in a later event. The pause between blocks waits without
flipping, so it first waits out the rest of the hold with `core.wait`, as the session markers do.
`TRIGGER_HOLD_FRAMES` is computed at start-up from `TRIGGER_HOLD_MS` and the measured refresh rate.
It is the hold rounded to whole flips, and never fewer than the flips that cover 10 ms. A declared
hold therefore lasts about the same time on a 60 Hz and a 144 Hz display.

Keys come from PsychoPy's `keyboard` module. A stimulus that collects its response passes its keys,
and `open_window` queues the reset of the keyboard's clock and the clearing of its queue on the same
onset flip as the trigger. The keyboard is polled after every flip, the first key ends the stimulus,
and its `rt` runs from the onset. A window kept with `from: offset`, each self-paced reading region
and each question open on their own first flip in the same way. Before the first trial, the script
shows the version's instructions and waits for the space bar. Escape there ends the run before a
data file is opened.

Each run writes a data file under `data/` beside the script, named
`<base>_p<participant>_v<version>_<date>-<time>.csv`, without the `_p` part when no participant
number is given. It holds one row per trial, written as the trial ends, so a run stopped with escape
leaves a valid file of the trials it completed. A row gives the participant, the version, the
replicate and the list, then the trial's own fields and trigger codes, then what the trial
recorded. `response`, `rt_ms` and `timed_out` hold the key, its reaction time in milliseconds and
whether the window closed without one. The reaction time runs from the onset of the stimulus the key
answers, or from the opening of a window kept with `from: offset`. `correct` says whether the key
was the trial's `answer`. It is 0 after a timeout and empty when the trial names no answer. In a
design without a response event, the question's key is the one scored. `region_rts_ms` holds each
self-paced reading region's time, joined by `|`, and `question_response` and `question_rt_ms` the
question's key and reaction time. Near its end, the row gives the measured `refresh_hz` and
`trigger_mode`, which is `hardware` when the codes went to the device and `mock` when they were
printed. It ends with `event_flips` and `event_onsets_ms`: the flips each event took and the time
of its first flip from the trial's first, joined by `|` in event order. A stimulus that collects
its response counts the blank after it as well, up to the key or the close of the window. The
realised durations can be checked against the declared ones there.

When the trigger device cannot be opened, on a development laptop, on macOS or in continuous
integration, the script follows `triggers.mode`, as [the trigger device](#the-trigger-device)
describes. By default, a mock port prints the codes and the script still runs, after a notice that
says so.

The test suite runs the generated script in this way, under a mock-PsychoPy harness, and asserts
that the onset trigger is flip-locked. It also checks that a key pressed while the target is shown
is recorded with its reaction time from the onset, and that every committed script writes one data
row per trial. It runs each trigger mode with and without a port, and with a serial device that
receives each code as one byte. With the display simulated at 60, 144 and 240 Hz, it also checks
every code each committed script sends, the session markers included. Each must last at least
10 ms and lie within half a flip of the hold, unless the next onset ends it.

### OpenSesame

The `.osexp` is generated block by block rather than from a template, and the result is a normal
OpenSesame experiment ([Mathôt et al., 2012](references.md#mathot-2012)): a trigger-setup inline
script, one inline script per event, a sequence and a loop. The loop is set to `sequential`,
because OpenSesame's default is random, which would discard the seeded trial order the CSV is
sorted by and put this target out of step with the other two.

```text
define inline_script lexsync_e1
	set description "Show the stimulus and collect the response from its onset"
	___prepare__
	_lexsync_c_e1 = Canvas()
	_lexsync_c_e1.text(_lexsync_row()[u'word'])
	_lexsync_c_e1_blank = Canvas()
	__end__
	___run__
	_t0 = _lexsync_c_e1.show()
	var.onset_time = _t0
	_lexsync_onset(int(var.get(u'condition_trigger', _eval=False)), _t0)
	_kb = Keyboard(keylist=[u'left', u'right'])
	_kb.flush()
	_key, _t = _lexsync_key(_kb, _t0 + 500 - _LEXSYNC_HALF_FRAME)
	if _key is None:
	    _lexsync_c_e1_blank.show()
	    _key, _t = _lexsync_key(_kb, _t0 + 500 + 2000)
	var.response = _key
	var.response_time = u'' if _key is None else _t - _t0
	var.timed_out = 1 if _key is None else 0
	_want = str(_lexsync_row().get(u'answer', u'')).strip()
	_got = u'' if _key is None else str(_key).strip()
	var.correct = (1 if _got == _want else 0) if _want else u''
```

OpenSesame prepares every item of a sequence before it runs any, so each script builds its canvases
in its prepare phase. Nothing is then built between one display and the next while the trial runs.
Between trials, the logger and the next trial's prepare phase run while the last display stays up,
so a trial's last event lasts a little longer than its duration. Each canvas is named after its
script, because all inline scripts share one workspace, and a shared name would show the canvas
prepared last.

`Canvas.show()` blocks until the flip and returns its timestamp, so the trigger is sent immediately
after the onset it marks, and every wait is timed from that onset. The word and its response window
are one script. The keyboard is flushed once the trigger is sent and polled until half a frame
before the word's 500 ms are up, so that the blank appears on the refresh that ends them. It is
then polled over the blank until the window closes. The response time is taken from the word's
onset. The script computes `correct` from the trial's `answer` itself. OpenSesame's own
`correct_response` is not used, since its variable syntax differs between 3.3 and 4.x.

The setup script measures the display's frame period once, as the median of the 20 intervals
between 21 flips, and logs it as `lexsync_frame_ms`. When the measurement fails, as it does on a
backend without a blocking flip, it takes the period from `presentation.assumed_refresh_hz`. It
also defines the helpers the event scripts call. `_lexsync_onset` sends a code, `_lexsync_wait`
sleeps until a time measured from an onset, and `_lexsync_key` polls the keyboard until one. Each
resets a code once its hold is up, so a code is held for `trigger_hold_ms` whether its event is
longer or shorter. The trigger device writes a code and returns, so writing a code does not
lengthen its event. The legacy clock the experiment selects counts whole milliseconds, so the waits
are kept to the millisecond, and so is a hold that ends during one. Two scripts around the loop
send the session markers, `lexsync_session_start` with 254 and `lexsync_session_end` with 255.

The setup script opens the device `triggers.backend` names, the parallel port or the serial port
`triggers.serial_port`, and follows `triggers.mode` when it cannot. Under `auto`, it falls back to
a printing stub, so the experiment opens and runs on a machine with no trigger hardware. An inline
script after it, `lexsync_trigger_notice`, then says so before any other screen and waits for C.
Under `hardware`, the setup script stops the experiment. Every trial logs `lexsync_trigger_mode`,
and `test_mode` is `yes` when the codes are printed.

The word in the event script above does not come from OpenSesame's variable store, because
OpenSesame evaluates what a loop table puts there. In both versions, a cell holding `[=...]` runs as
Python, and so does one holding a single `{` in OpenSesame 4.x, where it is read as an f-string, or
starting with `=` in 3.3. Both versions also retype a word such as `nan` or `007`, and 4.x shows
`True` as 1. In 4.x, `infinity` and `nan`, both in the English lexicon, stop the session. Unchecked,
an item table passed between laboratories could run code on the machine that presents it.

The loop table, `<base>_opensesame.csv`, therefore holds numbers only: `lexsync_row`, the trial's
position in loop order, with `lexsync_trial`, `lexsync_list`, `lexsync_set`, the trigger codes,
`critical_region` and any per-trial duration. The prefix matters because OpenSesame 4 makes every
loop column a global of the inline scripts, where `list` and `set` would shadow Python's built-in
functions of those names. The presented text, `condition`, `block` and `answer` are in a companion
file, `<base>_opensesame_text.csv`, which the setup script reads with Python's `csv` module, and
each script looks up its trial's row by `lexsync_row`. Copy both files with the experiment. A value
in a numeric column that is not a plain number is rejected when the experiment is generated. The
feedback script reads the response without evaluation, so a timeout shows `no_response` in both
versions. These rules were checked against the sources of OpenSesame 3.3.14 and 4.1.20.

A response kept after the stimulus with `from: offset` is a `keyboard_response` preceded by a blank
canvas. A `keyboard_response` draws nothing, so without the blank the preceding stimulus would stay
on screen for the whole response window. It also runs none of lexsync's code, so the script that
shows the blank first waits out any hold still running. After a stimulus shorter than the hold, the
window therefore opens when the hold is up, and `response_time`, which OpenSesame times from the
item's start, runs from there. A script after it records `timed_out` and `correct`.

Before the loop, an inline script, `lexsync_instructions`, shows the instructions and waits for the
space bar, and escape there stops the session. OpenSesame's canvas reads a subset of HTML, so the
script writes the text with `&`, `<` and `>` escaped and each line break as `<br />`. In a design
with practice trials, an inline script, `lexsync_block_break`, opens every trial. On the first trial
after the practice trials, it says that they have ended and waits for the space bar, as the PsychoPy
and jsPsych experiments do. It reads each trial's block from the text table, so the experiment needs
no run-if condition, a syntax that differs between OpenSesame 3.3 and 4.x.

A structural validator in the test suite checks the generated file's blocks and references. A second
test runs its scripts under an emulation of each version's variable store, on item text that
OpenSesame would otherwise evaluate. A third runs the generated scripts with the display simulated
at 60, 120 and 144 Hz. It checks that the priming experiment's prime and mask last the flips the
PsychoPy script gives them, and that every code lasts the hold.

OpenSesame writes nothing to its log file without a logger item, so every trial ends with one,
`lexsync_logger`, which writes every variable. Self-paced reading sets `lexsync_region_rts`, each
region's reading time joined by `|`, and a question sets `question_response` and `question_rt`. Each
trial clears the response variables before its first event, so a block that skips a response event
cannot log the previous trial's key. Before the logger, a script copies the trial's `condition`,
`block` and `answer` from the text table into `lexsync_condition`, `lexsync_block` and
`lexsync_answer`. Both versions' loggers write a variable without evaluating it.

### jsPsych

The browser export is a single HTML file carrying the same rendered events and the trial data
inline. It opens with a welcome screen that shows the instructions and waits for the space bar.
It attaches each item's design fields to every recorded row and ends by saving the collected data
as a CSV download, so it needs no server.

The jsPsych library, its keyboard-response plugin and its stylesheet load from a content delivery
network, so the machine that runs the page needs an internet connection. Each of the three files is
loaded with Subresource Integrity, its SHA-384 and `crossorigin="anonymous"`, so the browser will
not load a copy that differs from the published release. A page that collects participants'
responses therefore runs only the code it was written with. To run offline, point the tags at
downloaded copies and either serve the folder over http or remove each tag's `integrity` and
`crossorigin` attributes. A browser blocks the CORS request that a page opened from a `file://`
address would make for a local copy, so it could not check the hash.

A target and its response window are one jsPsych trial, recorded with `lexsync_event` set to
`target`. It accepts the response keys from the target's onset, shows the target for its duration
and runs on for the timeout. The first key ends it, and its `rt` is timed from the target's onset.

The exporter maps event-model key names to browser key names in the events and in each trial's
`answer`. `left` becomes `arrowleft`, and `space` becomes a literal space. It maps the design's
free-text `language` label to a BCP 47 tag for the `lang` attribute and falls back to `und`, because
no user agent can resolve a value such as `lang="english"`. A design may state `language_tag`
outright.

!!! note "The browser target records triggers but does not send them"

    A browser cannot drive a parallel port. Onset triggers are written into each trial's recorded
    data, which is enough to reconstruct the design offline but not to synchronise an amplifier.
    Online EEG synchronisation needs WebSerial, LSL or a photodiode. Hardware-timed triggers come
    from the two laboratory targets.

Every worked design in the repository is published as one of these files, and the Demo link in the
header opens one of them.

### Checking the timing

The durations above are what the generated code asks for, and what the test suite's simulated
displays confirm. A physical display adds delays that software cannot detect, such as an LCD's
input lag. A study whose effect depends on a duration or an onset should therefore be measured on
the machine that will run it. A photodiode on the screen, recorded by the same amplifier as the
trigger port, measures the display and the triggers on one clock.

1. Tape the photodiode over the place where the critical stimulus appears. White text on a black
   background drives most diodes. A small stimulus, such as a fixation cross, may need a white
   patch drawn with it for the pilot.
2. Run a pilot session on the laboratory machine, at the refresh rate and in the screen mode of
   the study, and record the diode and the trigger channel together. With
   `triggers.mode: hardware`, neither the pilot nor the study can start without the trigger
   device.
3. For each trial, measure the time from the trigger's onset to the diode's rise. It should be
   nearly constant. Its mean is the display's lag, which includes the time the screen takes to
   draw down to the diode and, on an LCD, an input lag that can exceed 10 ms. The analysis can
   subtract it. Its spread is the jitter an ERP average will carry.
4. Measure each critical stimulus from the diode's rise to its fall and compare it with the
   flips its duration asks for at that refresh rate: a 50 ms prime is three flips at 60 Hz and
   seven, 48.6 ms, at 144 Hz.
5. Measure the trigger pulses. Each should last about `trigger_hold_ms`, 50 ms by default, unless
   the next onset ends it sooner, and 254 should come before the first trial and 255 after the
   last.
6. Measure again after any change to the machine, the display, its refresh rate or the
   presentation software.

## Running a counterbalanced experiment

A design with more than one list, or with resampled item sets, has several presentation versions.
A version is one (replicate, list) pair of the presented trials, and the versions are numbered
from 1 in that order, so, in a design without replicates, version *k* is list *k*. Each participant
is presented one version. Presenting them all would show each target of a Latin square in every
condition, which is the repetition the rotation exists to prevent. In a resampled design, it would
also show every item sample. Participant *p* runs version `((p - 1) mod V) + 1` of the *V*
versions, the rule `participant_table` allocates by. Participants 1 to 4 of a two-list design
therefore run lists 1, 2, 1 and 2. `lexsync.scripting.presentation_versions` lists the versions of a
set of trials, and the PsychoPy script and the jsPsych page carry the same list.

```python
# illustrative: the versions of a counterbalanced two-list design
lexsync.scripting.presentation_versions(stimuli)
# [{'version': 1, 'replicate': 1, 'list': 1, 'n_trials': 12},
#  {'version': 2, 'replicate': 1, 'list': 2, 'n_trials': 12}]
```

The PsychoPy script runs the participant's version when launched as
`python <base>_psychopy.py --participant 3`. `--version 2` runs a version outright, and so does
`--list 2` in a design without replicates. Launched with none of these, the script asks for the
participant number and the version in a dialogue, where a blank version takes the participant's by
the rule. A version the script does not have stops the run, with a message, before any window
opens.

The jsPsych page reads the same choice from its address: `page.html?participant=3`,
`?version=2` or, without replicates, `?list=2`, each a whole number from 1. A page with more than
one version, opened with none of these, shows a screen saying how to open it and runs nothing. A
static page cannot count its participants, so a study recruited online without participant numbers
hands out one `?version=k` link per version. The welcome screen counts the trials of the version.
Every data row carries the participant, the version, the list and the replicate, and the data file
is named `<title>_p<participant>_v<version>.csv`.

The OpenSesame target writes one experiment per version, `<base>_list<k>.osexp`, or
`<base>_rep<r>_list<k>.osexp` when the versions span several replicates. A design with one version
and one trial order keeps `<base>.osexp`. Each experiment has its own loop and text tables, holding
only that version's trials, and the experimenter opens the participant's. At start-up, each
experiment compares the subject number OpenSesame asks for with its own version. When that
participant would normally run another one, it says so and waits for a key. Space goes on with this
file, and escape stops the session. The check runs once, before the loop, so the experiment needs
no run-if condition, a syntax that differs between OpenSesame 3.3 and 4.x.

The datasheet records the number of versions as `counterbalancing.versions` and the rule as
`counterbalancing.assignment`, and its Methods text says that each participant was presented one
version. Its artefact list and the run log name every file `export_experiments` wrote, the loop and
text tables included, since those hold the trial order and the trigger codes the experiments
present. The loop tables keep each version's trials together, ordered by replicate, list and trial,
and carry `replicate` when the design has one. Item codes are allocated by set, so, in a resampled
design, an item code identifies an item only within its replicate, and the `replicate` column tells
the replicates apart.

With `counterbalance.orders: m` (see [Trial orders and runs of one
condition](#trial-orders-and-runs-of-one-condition)), each version also has m trial orders.
Participant *p* runs order `(((p - 1) div V) mod m) + 1`. In a two-list design with two orders,
participants 1 and 2 run lists 1 and 2 in order 1, participants 3 and 4 run them in order 2, and
participant 5 starts the cycle again. The PsychoPy script and the jsPsych page sort the version's
trials by the participant's order, and a run without a participant number presents order 1. Their
data rows then carry the order, and their `trial` column numbers the trials as presented. The
OpenSesame target writes one experiment per version and order, `<base>_list<k>_order<j>.osexp`, or
`<base>_rep<r>_list<k>_order<j>.osexp` when the versions span several replicates and
`<base>_order<j>.osexp` for a design with one version. Each experiment's check compares the order as
well as the version, and every trial logs `lexsync_order`.
