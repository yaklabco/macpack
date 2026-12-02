# Unicode inputs

`zig build gen-unicode` turns the two data files in this directory into `src/unicode_tables.zig`, the tables behind `src/unicode.zig`. The generator is `tools/gen_unicode.zig`. `zig build test` fails if the checked-in tables are not what the generator produces.

| File | Holds | Taken from |
| --- | --- | --- |
| `UnicodeData-3.2.0.trimmed.txt` | Canonical decompositions and canonical combining classes of Unicode 3.2 | [UnicodeData-3.2.0.txt](https://www.unicode.org/Public/3.2-Update/UnicodeData-3.2.0.txt) from the Unicode Character Database |
| `hfsplus-casefold.txt` | The case folding of HFS+ name comparison, with the code points it ignores | `gLowerCaseTable` in `FastUnicodeCompare.c`, the [download](https://developer.apple.com/library/archive/technotes/tn/downloads/tn1150.1.hqx) of Apple Technical Note [TN1150](https://developer.apple.com/library/archive/technotes/tn/tn1150.html) |

The header of each file says what was kept. The `NOTICE` file at the top of the repository holds the Unicode licence.

## Why these versions

HFS+ fixes both tables for good, because a change would make existing volumes unreadable. TN1150 says that Mac OS X 10.3 and later decompose names with the Unicode 3.2 tables, and that names are compared with the table of its `FastUnicodeCompare` routine. Later Unicode versions must not be used here.

Some characters stay composed whatever the Unicode data says. TN1150 names U+2000 to U+2FFF and U+F900 to U+FAFF. Every character outside the Basic Multilingual Plane also stays composed. Apple Technical Q&A [QA1173](https://developer.apple.com/library/archive/qa/qa1173/_index.html) names only U+2F800 to U+2FAFF there, but macOS leaves the musical symbols U+1D15E to U+1D1C0 composed too, and those are the only other such characters that Unicode 3.2 decomposes. `zig build check-hfs-names` checks this on macOS. The trimmed Unicode data leaves all of these decompositions out, and the generator skips them if it is given the complete file.

Combining classes are kept for the Basic Multilingual Plane only. macOS does not reorder the combining marks of the other planes, which in Unicode 3.2 are the musical marks U+1D165 to U+1D1AD, so HFS+ in effect gives them class zero.

Hangul syllables have no entries. `src/unicode.zig` decomposes them by arithmetic, as TN1150 requires.

## Rebuilding the inputs

Neither input should ever need to change. To rebuild one from the file its publisher distributes:

```sh
zig build gen-unicode -Dunicode-data=path/to/UnicodeData-3.2.0.txt
zig build gen-unicode -Dfast-unicode-compare=path/to/FastUnicodeCompare.c
```

Apple ships `FastUnicodeCompare.c` inside `tn1150.1.hqx`, a BinHex-encoded StuffIt archive. `unar` unpacks it.
