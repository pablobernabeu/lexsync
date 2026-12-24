# lexsync run log: en_freqcontinuous

- Engine: Python 3.13.7
- Started: 2026-12-24T19:35:28
- Finished: 2026-12-24T19:35:30

## Run metadata

- design: en_freqcontinuous
- language: english
- paradigm: factorial
- source: corpus
- seed: 2026
- mode: continuous
- schema_path: config/schema.yaml

## Steps

- **2026-12-24T19:35:28**: lexsync: the design gives no `instructions`, and lexsync cannot tell what the response keys of a factorial design mean, so the experiments only name the keys; give `instructions` that say what each key means.
- **2026-12-24T19:35:28**: loading lexicon 'corpora/derived/en_v2.csv'
- **2026-12-24T19:35:29**: lexicon loaded: 30000 words
    - words: 30000
- **2026-12-24T19:35:29**: exclude_words: removed 53 of the 53 listed word(s) from the candidates (config/exclude_en_demo.txt)
    - exclude_words: config/exclude_en_demo.txt
    - sha256: cac9f88fb86fa6d0e6dbabc287c9ebb782100d071eeded13eb812584b9d41e9f
    - n_removed: 53
- **2026-12-24T19:35:29**: pool after filters: 6308 words
    - pool: 6308
- **2026-12-24T19:35:29**: selected 80 items spanning 'frequency' (continuous design)
    - predictor: frequency
- **2026-12-24T19:35:29**: continuous: 'length' correlation with the predictor r = -0.226
- **2026-12-24T19:35:29**: continuous: 'n_density' correlation with the predictor r = 0.301
- **2026-12-24T19:35:29**: continuous: 'old20' correlation with the predictor r = -0.295
- **2026-12-24T19:35:29**: wrote 'en_freqcontinuous_english_stimuli_py.csv'
    - path: output\stimuli\en_freqcontinuous_english_stimuli_py.csv
    - rows: 80
    - md5: ef4feebea410e6a1b40610574f3731a9
- **2026-12-24T19:35:29**: wrote 'en_freqcontinuous_english_descriptives_py.csv'
    - path: output\reports\en_freqcontinuous_english_descriptives_py.csv
    - rows: 4
    - md5: 8deba049a56522b5428aa66b8a529ab4
- **2026-12-24T19:35:29**: wrote 'en_freqcontinuous_english_comparisons_py.csv'
    - path: output\reports\en_freqcontinuous_english_comparisons_py.csv
    - rows: 4
    - md5: 6de5d8a105d57d2a0f13418a86c4d4b4
- **2026-12-24T19:35:30**: wrote 'en_freqcontinuous_english_psychopy.py'
    - path: output\experiments\en_freqcontinuous_english_psychopy.py
    - rows: None
    - md5: 08f728bc309b8353642b78d950e426c4
- **2026-12-24T19:35:30**: wrote 'en_freqcontinuous_english.osexp'
    - path: output\experiments\en_freqcontinuous_english.osexp
    - rows: None
    - md5: cb2a75b1c214c4fb75a33e0c64814009
- **2026-12-24T19:35:30**: wrote 'en_freqcontinuous_english.html'
    - path: output\experiments\en_freqcontinuous_english.html
    - rows: None
    - md5: bcb0f1de7c96a7b4f08f79ba4abff742
- **2026-12-24T19:35:30**: wrote 'en_freqcontinuous_english_psychopy.csv'
    - path: output\experiments\en_freqcontinuous_english_psychopy.csv
    - rows: None
    - md5: bcdd546051f2673d0cf58a96721dca07
- **2026-12-24T19:35:30**: wrote 'en_freqcontinuous_english_opensesame.csv'
    - path: output\experiments\en_freqcontinuous_english_opensesame.csv
    - rows: None
    - md5: 667f183c9bffc66dfd04f92645e07466
- **2026-12-24T19:35:30**: wrote 'en_freqcontinuous_english_opensesame_text.csv'
    - path: output\experiments\en_freqcontinuous_english_opensesame_text.csv
    - rows: None
    - md5: 639f53f5320babf616c29c70cb1440ea
- **2026-12-24T19:35:30**: wrote 'en_freqcontinuous_english_datasheet_py.json'
    - path: output\reports\en_freqcontinuous_english_datasheet_py.json
    - rows: None
    - md5: 23d3db13498d9ae7da6d5e896aeba54c
- **2026-12-24T19:35:30**: wrote 'en_freqcontinuous_english_datasheet_py.md'
    - path: output\reports\en_freqcontinuous_english_datasheet_py.md
    - rows: None
    - md5: 1af4eadf084b072663f4d8ada244ce6c
