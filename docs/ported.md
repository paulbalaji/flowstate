# Code adapted from other projects

Each source appears once, with its upstream commit and every file that uses it. Run `python3 Scripts/ported.py` to check both directions against the `Ported from` notices.

| Project, source and commit | Files in flowstate | Authors and licence | Changes and replacement | Checks | Blind comparison | Time and peak memory |
|---|---|---|---|---|---|---|
| `darktable src/iop/hlreconstruct/opposed.c a798d5faad8ac0771f897b8953fe8514c16eb0f3` | `Zig/raw_rebuild.zig` | [darktable developers, 2022–2026](https://github.com/darktable-org/darktable/blob/a798d5faad8ac0771f897b8953fe8514c16eb0f3/src/iop/hlreconstruct/opposed.c), GPL-3.0-or-later | Bayer only, in tiles that skip parts without a clipped site. All three colours meet at one level where all three clip. Light ends at four times sensor white. Replaced the fade to grey on photos with rebuilt light. | Unit tests in the file. Against the trial’s C version on 166 photos, no sample differs by more than 5 of 262,135. | 60 places, two readers, against 0.15.0. 40 wins, 0 losses, 20 ties and 42, 0, 18. The voted version still faded where all three colours clip. | 31 Dec 2026, M5 Pro, median of six runs. 60 MP with 152,000 clipped sites 5.6 ms, 24 MP with 2.3 million 12.3 ms, 24 MP with none 1.3 ms. Two bytes for each clipped site while it runs. |
