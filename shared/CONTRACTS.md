# AI Gym shared contracts

AI Gym for Windows, macOS and Linux reads and writes the same profile files, drives the same Python helpers in `shared/runtime`, and shows Scope from `shared/brand`. This file is the contract all three follow. Golden cases in `shared/fixtures` are generated from the .NET implementation and must be reproduced byte for byte by the Python and Swift clients. A change to a format updates this file, all three apps and the fixtures together.

```
dotnet run --project shared/tools/FixtureGen -- shared/fixtures/datasets   # regenerate the golden cases
python shared/tools/check_brand.py                                          # shared palettes and poses match the Windows source
```

## JSON rules

The Windows app uses System.Text.Json with default options.

- **Property names** are PascalCase and matched case-sensitively. Exceptions: dataset rows (`entity`, `messages`, `role`, `content`), training `status.json`, `events.jsonl`, checkpoints and the Python manifests, which are camelCase or lowercase as written below.
- **Enums** are integers, except in `agent-labs/*.json`, where they are strings.
- **Guids** use lowercase `D` format.
- **Times** are ISO 8601 with seven fractional digits and an offset (`2026-12-01T09:30:00.1234567+00:00`), always UTC. `null` members are written, not omitted.
- **Escaping**: anything that is hashed must be escaped as .NET does:
  - `"` `&` `'` `+` `<` `>` and the backtick become `\u00XX`.
  - Every non-ASCII character becomes `\uXXXX` with upper-case hex; non-BMP characters become surrogate pairs.
  - Control characters use `\b \t \n \f \r` where one exists, otherwise `\u00XX`; DEL becomes `\u007F`.
  - Backslash becomes `\\`.
- **Indented files**:
  - Indent with two spaces and separate keys with `": "`.
  - Windows ends lines with CRLF; other clients use LF. Readers accept both, and a UTF-8 BOM.
- **Atomic writes**: write `<file>.<guid>.tmp` beside the target and rename it over the target.
- **Hashes** are upper-case hex SHA-256 of the UTF-8 text. Comparisons ignore case.
- **String lengths** in the limits below count UTF-16 code units (.NET `String.Length`).
- **Blank** means .NET `char.IsWhiteSpace` for every character (Unicode White_Space).

## Profile folder

- **Folder choice**, in order:
  1. `AIGYM_DATA_HOME`.
  2. `data/` beside the app when `portable.flag` is there.
  3. The platform default:
     - Windows: `%LOCALAPPDATA%\AiGym`
     - macOS: `~/Library/Application Support/AiGym`
     - Linux: `$XDG_DATA_HOME/AiGym`, or `~/.local/share/AiGym`
- **Paths**: stored paths are absolute and native to the machine, so runs and bundles do not move between operating systems. Evidence and datasets do.

| Path | Contents |
| --- | --- |
| `datasets/<id>.json` | One saved dataset |
| `datasets/<id>.source` | Where a dataset added from your own files or Hugging Face came from |
| `dataset-sources/huggingface/` | Parquet files downloaded from Hugging Face, by dataset and commit |
| `dataset-sources/kaggle/` | Files downloaded from Kaggle, by dataset and version |
| `training-bundles.json` | Recently exported bundles |
| `agent-labs/training/<id>/` | One training run |
| `comparisons/<id>.json` | Comparison evidence, plus a `.lease` beside it |
| `agent-labs/<id>.json` | Agent lab experiment |
| `ai-connections.json` | Saved model connections |
| `model-library.json` | Model locations and runtime paths |
| `model-servers/<id N>/` | One started model server |
| `appearance.json` | Theme, palette and reduced motion |

## Datasets — `GymDatasets.cs`, fixtures in `fixtures/datasets`

### Import

- **Input**: UTF-8 JSONL of at most 1 GiB. A leading BOM is dropped and invalid bytes become U+FFFD.
- **Rows**: split the text on `\n` and skip blank lines. Each row is `{"entity": string, "messages": [{"role", "content"[, "weight"]}][, "origin"]}`.
  - Unknown properties are ignored. A wrong type is a JSON error, and so is `NaN`.
  - **`weight`** is optional, on assistant messages only, and is the integer `0` or `1`. `0` keeps the reply in the conversation as context, but training does not learn from it. Absent, `null` and `1` all mean the reply is learned from. `1.0` and `true` are JSON errors.
  - **`origin`** is optional. Absent or `null` means the row was imported as written; `"generated"` means a model wrote it.
  - Absent optional members are never written back, so a dataset saved before they existed keeps its hashes. A member that was given, such as `"weight":1`, is kept as given.
- **Row rules**:
  - `entity` is not blank and is at most 500 characters.
  - There are 2–64 messages and none is null.
  - Every role is `system`, `user` or `assistant`.
  - At least one message has role `user`, and the last has role `assistant`.
  - Every content is not blank and is at most 32,000 characters.
  - `weight` is `0` or `1` and appears only on assistant messages. At least one assistant message has a weight other than `0`.
  - `origin` is `"generated"` when present.
- **Dataset rules**: at most 1,000,000 rows, at least 2 rows and at least 2 distinct entities. An app that offers a size choice defaults it to 10,000 rows.
- **Error messages**: the fixtures under `invalid/` must all be rejected. The message wording follows Windows:
  - `Row N of <file> is not valid JSON. …`
  - `Invalid example at row N. …`
  - `Use at least two examples from distinct entities.`

### Saved file

`{"Id","Name","Imported","SourceHash","Examples":[{entity,messages:[{role,content[,weight]}][,origin]}],"ContentHash"[,"HeldOut"]}`

- Members are written in that order: `role`, `content`, `weight`, and `entity`, `messages`, `origin`.

- `Name` is the file name without its extension.
- `SourceHash` is the hash of the decoded text.
- `HeldOut` is optional: a list of entities, from a held-out file of the user's own. When present it is the held-out side in place of the 80/20 split, everywhere a split is used (review, export, Compare, Enrich, Agent lab). It must be non-empty, without repeats, name only entities in `Examples`, and leave at least one entity for training; otherwise the file is skipped. Absent, it is not written, so older datasets keep their hashes. Enriching keeps it.
- `ContentHash` is the hash of the compact serialization of `Examples`. It is rechecked on load. A file that fails the check, or is larger than 2 GiB, is skipped with a reason and left on disk.

### Split and export

- **Split**: the dataset's `HeldOut` list when it has one. Otherwise sort the distinct entities by the hash of the entity (ordinal), then hold out the first `max(1, ceil(n * 0.2))` of them. The manifest's `SplitPolicy` says which.
- **Bundle**: export into a new folder only, staged as `.aigym-<guid>` and renamed. It contains:
  - `train.jsonl` and `evaluation.jsonl`: one `{"messages":[...]}` per line in dataset order, each line ending in LF. Messages carry `weight` when the dataset has it; `origin` is not exported.
  - `manifest.json`: `{"Version":1,"Kind":"ai-gym-training-handoff","Id","Name","SourceHash","CreatedUtc","SplitPolicy","Examples":[{"EntityHash","Split"}],"Files":{"TrainSha256","EvaluationSha256"}}`
- **`training-bundles.json`**: `[{"Name","Path"}]`, newest first, at most 50, deduplicated by path.

## Adding a dataset from your own files — `DatasetSources.cs`, fixtures in `fixtures/sources`

All three clients have the engine, Parquet included. All three have the screens for your own files. The result is an ordinary saved dataset, so every client can open it, and the same files, mapping and seed give the same dataset on every client.

- **Golden cases**: each folder in `fixtures/sources` holds an input file, `expected.json` (what Windows reads, profiles, detects, converts and checks, including the content hashes) and `examples.jsonl` (the checked conversations). A client reproduces every value from the input and the `mapping` and `options` recorded there.

### Reading

- **Files**: `.jsonl`/`.ndjson` (one JSON object per line), `.json` (a list of objects, or an object holding exactly one list), `.csv`/`.tsv` and `.parquet` (read as in "Reading Parquet" below). At most 4 GiB each.
- **Large files**: at most 1,000,000 rows are read from any file. A JSONL, CSV or TSV file over 1 GiB is read from its start up to the last complete line, and a cut CSV drops its last record. A single `.json` document over 96 MiB is refused. The recorded SHA-256 is always of the whole file. Nothing is uploaded.
- **Encoding**: UTF-8 or UTF-16 by byte order mark, then UTF-8 if every byte is valid, otherwise Latin-1.
- **Memory**: an app never starts what free memory cannot hold. Opening a text file needs 7 times the bytes it reads, importing or loading a dataset 3 times its size (an app whose own memory use differs uses its own measured factors), each with 512 MiB left over; otherwise it is refused with "`<what>` needs about `<size>` of memory, and `<size>` is available. Close other apps, stop a running model, or split the file." Every 8,192 rows or conversations it looks again and stops below 256 MiB free: "`<what>` was stopped because this computer is almost out of memory. Close other apps, stop a running model, or use a smaller file." A saved dataset that does not fit is skipped with the first reason and left on disk. Saving needs twice the result's bytes of free disk.
- **CSV**: RFC 4180 quoting. The delimiter is sniffed from the first 65,536 characters: for each of comma, tab, semicolon and pipe, in that order, a candidate whose first record has at least 2 fields scores (records among the first 20 with that many fields) × that many; the highest score wins, the earlier candidate on a tie, comma when none qualifies. Header names are trimmed, a blank one becomes `columnN` (1-based), and a repeated one gets ` (2)`, ` (3)`… appended until unique. Without a header the columns are `column1`, `column2`, …. A record with more fields than the header is an issue; a shorter one leaves the missing cells empty. At most 500 columns.
- **Bad lines** are left out and reported with their line numbers; they never stop the read.

### Reading Parquet — `DatasetSources.Parquet.cs`

All three clients read Parquet with AI Gym's own reader, not a Parquet library: Windows' is the reference, ported line for line to macOS (Foundation only, `Parquet.swift`) and Linux (standard library only, `parquet.py`). pyarrow is the reference: `shared/tools/FixtureGen/parquet/` holds inputs written by `shared/tools/make_parquet_inputs.py` (pyarrow 25; `legacy-lists` is written by hand, as older writers did), each with `<name>.pyarrow.jsonl`, what pyarrow reads turned into JSON by the rules below: a header line `{"columns","rows","sha256"}` (upper-case SHA-256 of the row lines joined with `\n`), then each row as one JSON array of its cells. A reader must give every line byte for byte; each input is also the golden case `fixtures/sources/parquet-<name>`.

- **File**: `PAR1` at both ends and the footer (Thrift compact `FileMetaData`) before its 4-byte little-endian length. A file under 12 bytes or without the magic is "`<name>` is not a Parquet file." A footer ending in `PARE` is refused as encryption.
- **Read**: Thrift's compact protocol without a schema (unknown fields skipped, nesting at most 32); row groups in order; data pages v1 and v2 (v2 levels are never compressed, and `is_compressed: false` is honoured), dictionary pages (PLAIN or PLAIN_DICTIONARY), index pages skipped, CRCs not checked.
  - **Codecs**: UNCOMPRESSED, SNAPPY (raw block format, decoded in the file), GZIP, ZSTD.
  - **Encodings**: PLAIN; PLAIN_DICTIONARY and RLE_DICTIONARY (a bit-width byte, then RLE/bit-packed hybrid indices); the RLE/bit-packed hybrid for levels (v1: a 4-byte length first; v2: lengths in the page header) and for BOOLEAN values (RLE, with a 4-byte length first); DELTA_BINARY_PACKED (INT32, which wraps around at 32 bits, and INT64; miniblocks are always padded to full size); DELTA_LENGTH_BYTE_ARRAY (BYTE_ARRAY); DELTA_BYTE_ARRAY (BYTE_ARRAY, FIXED_LEN_BYTE_ARRAY); BYTE_STREAM_SPLIT (FLOAT, DOUBLE, INT32, INT64, FIXED_LEN_BYTE_ARRAY).
  - **Nesting**: structs, LIST (three-level, and two-level by parquet-format's rules: in a LIST group whose single field is repeated, that field is the element when it is not a group, has more than one field, or is named `array` or `<list name>_tuple`; otherwise its single field is), MAP and MAP_KEY_VALUE (a repeated group of key and value), and a repeated field with no annotation (a list of its values).
- **Refused**: "`<name>` could not be read as Parquet. It uses `<feature>`, which AI Gym does not read. Save it again with pyarrow's defaults, or as JSONL or CSV." with `<feature>` exactly one of: `encryption` (an encrypted footer, `encryption_algorithm`, or a column with crypto metadata), `columns kept in another file`, `LZO compression`, `Brotli compression`, `LZ4 compression` (LZ4 and LZ4_RAW), `compression codec <n>`, `the <NAME> encoding for levels` (anything but RLE, e.g. BIT_PACKED), `the <NAME> encoding for dictionary pages`, `the <NAME> encoding for <TYPE> values` (an encoding used on a type it does not fit), `the <NAME> encoding`, `an unknown encoding (<n>)`, `columns nested more than 32 deep`, `a footer over 64 MiB`, `a page header over 16 MiB`. `<NAME>` is PLAIN, GROUP_VAR_INT, PLAIN_DICTIONARY, RLE, BIT_PACKED, DELTA_BINARY_PACKED, DELTA_LENGTH_BYTE_ARRAY, DELTA_BYTE_ARRAY, RLE_DICTIONARY or BYTE_STREAM_SPLIT; `<TYPE>` the physical type's name.
- **Damaged**: "`<name>` could not be read as Parquet. It looks damaged: `<detail>`." Only the text before the detail is contracted. Every length, offset, count, level and dictionary index is checked against the bytes that hold it before use; a page must fit in its column chunk and unpack to exactly `uncompressed_page_size`; nothing is allocated from a size that has not been checked against the data or a limit.
- **Limits**:
  - At most 1,000,000 rows. Within the row group that reaches it, a column's pages are read until it holds the rows needed (and, for a repeated column, until the next row starts or the column ends). The table is cut short when the row groups' `num_rows` add up to more than was read.
  - Every dictionary and data page's `uncompressed_page_size` counts before it is unpacked; past 1 GiB (1,073,741,824 bytes) in one file: "`<name>` could not be read as Parquet. Its first rows unpack to more than 1 GiB."
  - Every dictionary and data page's `num_values` counts; past 33,554,432: "`<name>` could not be read as Parquet. Its first rows hold more than 33,554,432 values."
  - Once a row has been read, a row group whose columns' `total_uncompressed_size` or `num_values` (summed) would take either count past its limit is left out with the rest, and the table is cut short.
  - More than 500 top-level columns: "`<name>` has more than 500 columns."; no rows: "`<name>` holds no rows."; two top-level columns with one name: damaged.
- **Table**: the columns are the schema's top-level fields in order, and every row has every one. `Sha256` is of the whole file; `Format` and `Encoding` are `Parquet`.
- **Values as JSON**, compact (no spaces), the same at every depth:
  - A field that is not defined (an optional field, or anything above it, null) is `null`. BOOLEAN is `true`/`false`.
  - INT32 and INT64 are decimal integers, unsigned for INTEGER(signed = false) and UINT_8 … UINT_64. Integers stay numbers beyond 2^53.
  - FLOAT and DOUBLE: the shortest decimal that reads back as the same value at its own precision (32 bits for FLOAT and FLOAT16, 64 for DOUBLE; the closest such decimal when several have that length), written as ECMAScript's Number::toString writes it. With its digits `d` (k of them, no leading or trailing zeros) and point position n (value = 0.`d` × 10^n): `d` and n − k zeros when k ≤ n ≤ 21; `d` with a point after n digits when 0 < n ≤ 21; `0.`, −n zeros and `d` when −6 < n ≤ 0; otherwise the first digit, `.` and the rest when k > 1, `e`, `+` or `-`, and |n − 1|. Zero is `0` or `-0`; NaN and the infinities are the strings `"NaN"`, `"Infinity"`, `"-Infinity"`. So 0.1f is `0.1`, 1e21 is `1e+21`, 1e-7 is `1e-7`, 123456789012345678901.0 is `123456789012345680000`.
  - FLOAT16 (FIXED_LEN_BYTE_ARRAY of 2) is its value as a 32-bit float, as above.
  - Text: BYTE_ARRAY with STRING, ENUM or JSON (logical), or UTF8, ENUM or JSON (converted), decoded as UTF-8 with each invalid sequence replaced by U+FFFD (maximal subparts, as WHATWG decoding does). JSON stays text; it is not parsed.
  - A JSON string escapes `"` as `\"`, `\` as `\\`, U+0008 `\b`, U+000C `\f`, U+000A `\n`, U+000D `\r`, U+0009 `\t` and the rest of U+0000–U+001F as `\u00xx` (lower-case hex); everything else, `/`, U+007F and U+2028 included, is written as it is in UTF-8 (Python: `json.dumps(s, ensure_ascii=False)`).
  - Other BYTE_ARRAY and FIXED_LEN_BYTE_ARRAY values (no annotation, BSON, INTERVAL…) are standard base64 with padding, as a string. UUID (FIXED_LEN_BYTE_ARRAY of 16) is `"xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"` in lower case.
  - DECIMAL on INT32, INT64, BYTE_ARRAY or FIXED_LEN_BYTE_ARRAY (big-endian two's complement), with the scale of the logical type or, for the converted type, of the schema element: a string of the unscaled integer with a point before its last `scale` digits, zero-padded: `"1.50"`, `"-0.05"`, `"0.000"`, `"123"` for scale 0. A value over 32 bytes is damaged.
  - DATE (INT32 days since 1970-01-01): `"YYYY-MM-DD"`, proleptic Gregorian.
  - TIME (MILLIS on INT32, MICROS or NANOS on INT64; TIME_MILLIS, TIME_MICROS): `"HH:MM:SS.fff"` with always 3, 6 or 9 fraction digits, never `Z`.
  - TIMESTAMP (MILLIS, MICROS or NANOS on INT64; TIMESTAMP_MILLIS, TIMESTAMP_MICROS): `"YYYY-MM-DDTHH:MM:SS.fff"` with always 3, 6 or 9 fraction digits, then `Z` when it is adjusted to UTC (always for the converted types). Values before 1970 divide by floor.
  - INT96 (8 bytes of nanoseconds in the day, then the Julian day; 2440588 is 1970-01-01): a nanosecond timestamp without `Z`.
  - A date or timestamp outside 0001-01-01 … 9999-12-31, or a time outside 0 … one day, stays its stored integer, as a number; such an INT96 is `null`.
  - The logical type wins over the converted type. An annotation that does not fit its physical type, and a logical type the reader does not know, leave the value as its physical type says.
  - A struct is an object with its fields in schema order; a list an array (empty `[]`, a missing element `null`); a map an array of `{"key":…,"value":…}` in stored order, keeping repeated keys.
- **For ports**: ZSTD needs a decoder: Windows uses ZstdSharp.Port (MIT); Linux uses `compression.zstd` (Python 3.14+), then the `zstandard` module, then its own decoder (`zstd.py`); macOS has its own (`Zstd.swift`). Foundation has no portable gzip either, so macOS has its own inflate (`Inflate.swift`). Every decoder checks the frame's content checksum when the frame has one. Snappy and everything else is in the file. Python's `repr` gives a double's digits; for a 32-bit float try 1 to 9 significant digits and, among the correctly rounded decimal and its two neighbours in the last digit, take the closest that packs (`struct.pack('<f')`) to the same bits; Swift's `Float.description` and `Double.description` give the digits. Swift has no big integer, so a decimal's bytes become digits by repeated division. Integers up to 2^64 − 1 must never pass through a double. Keep each cell's JSON text exactly as written (System.Text.Json keeps the raw text).

### Shapes

| Shape | Detected from | Becomes |
| --- | --- | --- |
| `AiGym` | `entity` and a `messages` list of `role`/`content` | The row as it is, `weight` included |
| `Messages` | A `messages` list of `role`/`content` | One conversation per row |
| `ShareGPT` | A `conversations`, `conversation`, `messages`, `dialog` or `dialogue` list of `from`/`value` | One conversation per row |
| `Alpaca` | `instruction` and `output` (or `response`), optional `input` (or `context`) and `system` | user = instruction, a blank line, input (either alone when the other is blank); assistant = output; `system` becomes the system message |
| `PromptResponse` | A prompt-like and a reply-like column | One user and one assistant message per row |
| `TurnPerRow` | A repeating conversation ID, a speaker (or `inbound`) and a text column | Rows with one ID, in order, become one conversation |
| `Threads` | A message ID, a parent ID, a speaker (or `inbound`: true is the customer) and a text column | For each message nothing replies to, the path from the first message down to it. A message with several replies gives one conversation per reply |

- **Roles**: `human`, `user`, `customer`, `client`, `prompter`, `question` map to user; `gpt`, `assistant`, `agent`, `bot`, `model`, `support`, `answer`, `chatgpt`, `bard` to assistant; `system` to system. Anything else is skipped until the user gives it a role. Names compare without case.
- **Prompt and reply columns**: exact names first (`prompt`, `question`, … and `response`, `answer`, …). Otherwise a text column whose name contains a prompt word (`question`, `prompt`, `query`, `request`, `customer`, `client`, `user`, `human`) and one containing a reply word (`answer`, `response`, `reply`, `completion`, `agent`, `assistant`), preferring a name without `refined`, `summary`, `rewritten` or `cleaned`, then the shorter name. An `instruction`, `input` or `source` column beside such a prompt column becomes the system prompt.
- **Entity**: the chosen column. With none, each row is its own entity (`<File> · row N`, 1-based, where `<File>` is the table's file name or label, so rows of different files never share one), a `TurnPerRow` conversation its conversation ID as written, and a `Threads` conversation the trimmed ID of its first message. The entity checks apply to the whole conversation before it is split.
- **Turn order** compares as numbers when both values are numbers, as times when both are times, otherwise as text; ties keep file order.

### Conversion

Applied to each conversation in this order:

1. Add the system prompt, if one is set and the conversation has no system message.
2. Join back-to-back messages with the same role, when both are not blank, with `
` (on by default). A joined reply is context only when every part was.
3. Drop messages after the last assistant reply (on by default).
4. Cut a conversation longer than 64 messages after assistant replies, repeating its system message in each part (on by default).
5. Remove what still breaks an import rule, counted by reason. The reasons, worded exactly: `No assistant reply`, `Last message is not from the assistant`, `No user message`, `A message is blank`, `A message is over 32,000 characters`, `More than 64 messages`, `No reply to learn from`, `No entity`, `Entity is over 500 characters`, `Speaker has no role`, `Not a list of messages`, `No conversation ID`, `Left out by your filter`.

Two optional rules compare a column with a value (`=`, `!=`, `<=`, `>=`, `empty`, `not empty`; numbers compare as numbers): **leave out** matching rows, in every shape (for `TurnPerRow` and `Threads`, a matching row leaves out its whole conversation), and **do not learn from** matching assistant rows (`"weight": 0`), for `TurnPerRow` and `Threads`.

### Check

Applied to the conversations of every file together, in this order:

1. **Mask** (optional): email addresses become `[EMAIL]` and runs of 10–15 digits that look like phone numbers become `[PHONE]`. They are always counted.
2. **Duplicates**: conversations with the same compact `messages` JSON are duplicates, whatever their entity. The first is kept.
3. **Size**: the user chooses how many to keep. The default is 10,000, the least 2 and the most 1,000,000. When there are more:
   - Order the entities by `hash(seed + "
" + entity)` and each entity's conversations by `hash(seed + "
" + hash(messages JSON))`.
   - Take one conversation from each entity in turn until the size is reached.
   - Keep the chosen conversations in their original order. No random number generator is involved.
4. **Leaks**: a held-out conversation whose text also appears in training is removed. Text compares in lower case with every run of characters that are not letters or digits treated as one space. This repeats until the held-out entities stop changing, at most 8 rounds.

**With a held-out file of the user's own** (one of the files is chosen as held out):

1. Mask and remove duplicates as above, across the training files first and then the held-out file, so a held-out conversation that repeats a training one is the copy removed.
2. The held-out entities are those of the held-out file's remaining conversations. A training conversation with one of those entities is removed (`SameEntity`).
3. The size choice samples the training conversations only, as above; the held-out file is kept whole (`SizeLeftOut` counts what sampling left out).
4. A held-out conversation whose text appears in the sampled training conversations is removed, once.
5. The result is the training conversations in their order, then the held-out ones in theirs. `HeldOutEntities` is the number of held-out entities left, saved in ordinal order as the dataset's `HeldOut`.
6. It cannot be saved when no held-out or no training conversation is left, or when both together are over 1,000,000. The source record's `Check` adds `"Split":"file"`, `"HeldOutFile"` (the file's name) and `"SameEntity"`; with the 80/20 split it has `"Split":"entity"` and `"HeldOutFile":null`.

### Token lengths

- `shared/runtime/Count-Tokens.py --base <folder> --input <jsonl> --output <json>` counts each conversation's tokens with the base model's chat template exactly as `Train-LocalAdapter.py` does (offline; no repository code), writing `{"counts":[...]}` in input order.
- The Check step counts with the base model and Python chosen in Training lab. Conversations longer than the chosen training length (512, 1,024, 2,048 or 4,096) can be left out before the check; the source record then carries `"Tokens":{"Limit","LeftOut","Tokenizer"}`, otherwise `"Tokens":null`.

### Saved files

- **`datasets/<id>.json`** is the dataset. Its `SourceHash` is the hash of the files' SHA-256 values joined with `\n`.
- **`datasets/<id>.source`** records where it came from: `{"Version":1,"Kind":"ai-gym-dataset-source","DatasetId","Files":[{"Name","Origin","Path","Sha256","Bytes","Format","Encoding","Delimiter","Rows","Mapping","Conversations","Converted","Removed"}],"Check":{"Keep","Seed","MaskPersonal","Converted","Duplicates","Leaks","Saved","Split","HeldOutFile","SameEntity"},"Tokens"}`. Clients that do not know this file ignore it.

## Adding a dataset from Hugging Face — `HubDatasets.cs`

All three clients. It ends in the same mapping and check steps as your own files.

- **Hosts**: HTTPS to `huggingface.co`, `datasets-server.huggingface.co` and the `*.hf.co` / `*.huggingface.co` storage hosts they redirect to; at most 6 redirects. A read token, when one is saved, is sent to the first two only.
- **Search**: `GET huggingface.co/api/datasets?limit=50&full=true&sort=downloads&direction=-1&search=…`, with `&filter=task_categories:<task>` and `&filter=license:<id>` when chosen. An exact `owner/name` opens that dataset. Results show what the Hub returns: licence, gating, downloads, and the `size_categories` bucket rather than a row count.
- **Review**, before anything is downloaded:
  - `api/datasets/<id>` gives the commit, licence and gating.
  - `api/datasets/<id>/revision/refs%2Fconvert%2Fparquet` gives the commit of the Hub's Parquet copy.
  - `datasets-server…/parquet`, `/size` and `/first-rows` give the files, the rows and bytes of each subset and split, and the first rows with column types.
- **Download**: the Parquet files of one subset and split from `huggingface.co/datasets/<id>/resolve/<parquet commit>/<path>`, in name order, until 256 MiB would be passed. Each is written beside its target and renamed when its size matches. They are kept in `dataset-sources/huggingface/<id>/<parquet commit>/` and reused.
- **Reading**: the files are read as one table of at most 1,000,000 rows. A dataset's loading script, or any other code in it, is never fetched or run.
- **Record**: the source record's `Origin` names the dataset, subset, split and both commits.

## Adding a dataset from Kaggle — `KaggleDatasets.cs`

All three clients. A zipped download is unpacked with the platform's own zip support (on macOS, `/usr/bin/unzip`: `-Z1` lists the entries and `-p` writes the one chosen to a path the app picks, because `ditto` unpacks every entry, including ones named `../`). It ends in the same mapping and check steps as your own files.

- **Hosts**: HTTPS to `www.kaggle.com` and the `storage.googleapis.com` downloads it redirects to; at most 6 redirects. No account or token is used, so only public datasets that need no rules accepted can be opened.
- **Search**: `GET www.kaggle.com/api/v1/datasets/list?page=1&search=…` (20 results). An exact `owner/name` opens that dataset.
- **Review**: `…/datasets/view/<owner>/<name>` gives the licence, usability and current version; `…/datasets/list/<owner>/<name>` gives the files and sizes, following `nextPageToken`. Kaggle serves no row preview.
- **Download**: one chosen file from `…/datasets/download/<owner>/<name>/<file, URL-escaped>?datasetVersionNumber=<version>`, at most 2 GiB. Kaggle zips large files: when the download starts with `PK\x03\x04`, the entry with the wanted file name is unpacked to a path the app chooses, never one from the archive, and at most 4 GiB.
- **Kept in** `dataset-sources/kaggle/<owner>/<name>/v<version>/<file>` and reused.
- **Record**: the source record's `Origin` names the dataset, version and file.

## Enriching a dataset with a model — `DatasetEnrich.cs`

Windows has this today. A chat model the user runs locally writes new rows; the result is saved as a new dataset and the original is never changed.

- **Model**: a saved connection that can chat, called through the streaming chat contract below. Nothing is sent anywhere else.
- **Recipe** `rewrite-opening-user-message`: for each chosen conversation the model is asked for 1–5 rewrites of its first user message, given the reply that must still fit. Each kept rewrite becomes a new row: the same messages with that one message replaced, the same `entity`, and `"origin": "generated"`.
- **Seeds**: conversations on the training side only, never generated rows, ordered by `hash(seed + "\n" + hash(messages JSON))`, up to 5,000. Because held-out conversations are never seeds and new rows keep their entity, the held-out side is exactly what it was.
- **Reading the answer**: a JSON list of strings, or one rewrite per line with bullets, numbering and quotes removed. Lines beyond the number asked for are ignored.
- **Filters**, in order:
  1. No usable text, or over 32,000 characters.
  2. Near-copy: 90% or more of the same words as the original, or the same text (ignoring case and punctuation) as a user message already in the dataset or another kept rewrite.
  3. Optional grading: the model scores 1–5 how well the rewrite keeps the original's meaning and facts. 4 and 5 are kept. An unreadable score filters the rewrite.
- **Review**: every rewrite is shown beside its original with what the filters decided, and the user can keep or drop each one before saving.
- **Saved files**: the dataset holds the original rows followed by the kept rewrites. `datasets/<id>.source` is `{"Version":1,"Kind":"ai-gym-dataset-enrichment","DatasetId","From":{"Id","Name","ContentHash"},"Recipe","Model","Instructions","PerConversation","Seed","Grade","Written","Kept","Filtered":{status:count}}`.

## Connections — `ai-connections.json`

The file is an array of `{"Id","Name","Endpoint","Model","ManagedCapability":null|1,"Secret":"","RequestBudgetTokens":null|int,"ObservedContext":null|{"Tokens","ExactCounting","At"},"Checks":[{"Capability":0|1,"State","Detail","At","Models":[...]|null}]}`.

- **Capability**: `0` is Models, `1` is Chat.
- **Check state**: `Passed`, `Unavailable`, `Failed`, `Timed out`, `Unreachable`, `Invalid response` or `Empty response`. A new check replaces the older one with the same capability.
- **Endpoint rules**:
  - Scheme is `http` or `https`.
  - No user info, query or fragment.
  - Host is `localhost` or a literal loopback IP. DNS is never consulted, and IPv4-mapped IPv6 is rejected.
  - Path is `/`, `/v1` or `/v1/`.
  - Any port is allowed.
  - Normalize `localhost` to `127.0.0.1` and the path to `/`.
- **API keys**:
  - Windows keeps a remembered key DPAPI-protected in `Secret`.
  - macOS and Linux always write `Secret: ""` and keep keys in the Keychain or Secret Service under the connection `Id`, or for the session only.

### Checks

- **Models**: `GET v1/models`, reading `data[].id`.
- **Chat**: `POST v1/chat/completions` with this body:
  ```json
  {"model":M,"messages":[{"role":"user","content":"Reply with OK."}],"max_tokens":32,"stream":false,"temperature":0,"chat_template_kwargs":{"enable_thinking":false},"reasoning_effort":"none"}
  ```
  - If the answer is empty and `finish_reason` is `length`, retry once with 128 tokens.
- **Deadline**: 60 s.
- **Status mapping**:
  - 404, 405 or 501 → `Unavailable`.
  - Any other non-2xx → `Failed`.
- **Requests**: send `Authorization: Bearer` only when a key is set. Do not follow redirects or use a proxy.

### Streaming chat (Compare and Agent lab)

- **Request**: `POST v1/chat/completions` with `{"model","messages","stream":true,"max_tokens":N}`. Deadline 15 minutes. The response must be `text/event-stream`.
- **Server-sent events**:
  - Join the `data:` lines of an event; a blank line ends it.
  - Each `delta.content` adds to the answer. `delta.reasoning_content` and `delta.reasoning` count as thinking and are never shown as the answer.
  - Exactly one choice with index 0.
  - `finish_reason` must be `stop` or `length`.
  - `[DONE]` must come after a finish.
  - These are errors: tool calls, a model change partway through, an `error` payload, and `stop` with no content.
  - The first `model` seen is the observed model. It must equal the connection's model.
- **Output limits**: Compare asks for 512 tokens, Agent lab planning for 2,048 and the `model.prompt` tool for 1,024.
  - When the server can count tokens (llama.cpp `props`/`apply-template`/`tokenize`, or the managed Transformers `v1/chat/token-count`), lower the request to fit.
  - Otherwise send the wanted value.

## Compare — `comparisons/<id>.json`

`{"Id","State","Dataset","SourceHash","Baseline":{"Id","Model","Endpoint"},"Candidate":{…},"Rows":[{"EntityHash","Model","Expected","Output","FinishReason","Milliseconds","ExactMatch","Prompt":[{"Role","Content"}]|null}],"Qualification"}`

- **States**: `Running`, `Completed`, `Cancelled` or `Failed`.
- **Prompts**: the first 10 held-out examples in dataset order. Each example sends every message except the last one, which is withheld and stored as `Expected`.
- **Rows**: one baseline row then one candidate row per example. Only baseline rows carry `Prompt`.
- **Exact match**: the trimmed output equals the trimmed expected text, ordinal comparison.
- **Latency**: wall time of the streamed request only.
- **Running**: serial, and saved after every row. Any error stops the run as `Failed`, or `Cancelled` if the user stopped it.
- **Lease**: the writer creates `<file>.lease` exclusively and holds an exclusive lock until the final save; the file is never deleted. A reader showing a `Running` file tries a shared non-blocking lock: if the lock is held, the run is `Running`; otherwise it is `Interrupted`.
- **Qualification** text: `Up to ten held-out examples; displayed output, client latency, and exact match are observations, not a general quality score.`

## Agent lab — `agent-labs/<id>.json` (enums as strings)

```
{"Version":1,"Id","Created","Prompt","Title","Scope":"ai-gym-local","Context":"<JSON string>","State",
 "Steps":[{"Id","Tool","Title","Arguments":"<raw JSON>","State","Result":null|{"Kind","Summary","Data","Qualification","RequiresReview"},"Error","Started","Finished"}],
 "Events":[{"Sequence","At","StepId","Kind","Message","Completed","Total"}]}
```

### Values and limits

- **States**: `Ready`, `Planning`, `AwaitingReview`, `Running`, `Paused`, `Completed`, `Failed`, `Cancelled`, `Interrupted` or `SetupRequired`.
- **Event kinds**: `Started`, `Progress`, `Completed`, `SetupRequired`, `Cancelled` or `Failed`.
- **Limits**: at most 16 steps, 500 events (oldest dropped), 4 MiB per file and 20 experiments.
- **`Context`** is a JSON string: `{"Agent":<connection with Secret "">,"DatasetId","DatasetHash"}`.

### Saving and loading

- Saving holds `agent-labs/writer.lock` and refuses if the file's hash changed since it was read.
- On load, `Running` or `Planning` becomes `Interrupted`.

### Planning

- **Messages**: a fixed system instruction and a user message, `{"Request","Model","DatasetId","Tools":[{tool,arguments,purpose}]}`. The instruction text is in `GymLabServices.cs`.
- **Accepted reply**:
  - Requires `finish_reason` `stop`, at most 24,000 characters.
  - One optional `json` code fence is allowed.
  - Depth at most 12.
  - The root has exactly the key `steps`: 1–16 steps.
  - Each step has exactly the keys `tool`, `title` and `arguments`. `tool` is registered, `title` is 1–160 characters, and `arguments` is an object whose raw text is stored.

### Tools

| Tool | Effect | Arguments | Result kind |
| --- | --- | --- | --- |
| `capability.request` | Read | `{reason}` | Always ends the step as SetupRequired with the reason |
| `model.check` | ModelRequest | `{}` exactly | `capability`: the Chat check |
| `model.prompt` | ModelRequest | `{prompt}` exactly, 1–4,000 characters | `response`: `{Prompt,Output,FinishReason,Model}` |
| `dataset.inspect` | Read | `{}` | `dataset`: `{Id,Name,SourceHash,Examples,Entities,HeldOutEntities,HeldOutExamples}` |
| `dataset.quality` | Read | `{}` | `quality`: `{DuplicateGroups,DuplicateExamples,CrossEntityGroups,Qualification}`, grouping examples by the hash of their compact `messages` |
| `hub.search` | Network | `{query}` exactly, 2–200 characters | `hub-search`: `{query,results:[{dataset,license,nonCommercial,rows,downloads,tasks}]}`, at most 8, gated datasets left out |
| `hub.review` | Network | `{dataset}` exactly | `hub-review`: `{dataset,commit,license,splits:[{config,split,rows,bytes}],columns:[{name,type}],sampleRows}`, at most 3 rows. Downloads nothing |
| `hub.import` | SavesFiles | `{dataset,split,keep}` exactly; `keep` 2–1,000,000 | `hub-import`: downloads the split and saves a new dataset as "Adding a dataset from Hugging Face" does, with the detected mapping and seed `42`. Refuses unrecognised columns. Requires review; never approves export. |

### Running steps

- **Autopilot**: the `hub.*` tools run what the Datasets screens run, and the window shows each one there as it completes: the search typed and its results, the review with its first rows, then the saved dataset.
- **Rewriting later steps**: after a `hub.search` or `hub.review` step completes and steps remain, the planning model is sent the finished steps with their results (each result's data cut to 6,000 characters) and the remaining steps, and returns JSON in the plan format for the remaining steps. The answer must keep the same tools in the same order; otherwise the model is asked once more with the reason, and if it fails again the remaining steps stay as they were. An accepted answer replaces the steps that have not started, and each still waits for review. A `Progress` event records what happened.

- Steps run strictly in order, one at a time, and only after the user ticks the review box for that step.
- **On success**:
  - The step becomes `Completed`.
  - The run becomes `Completed` when every step is complete; otherwise it returns to `AwaitingReview`.
- **On failure**: `SetupRequired`, `Cancelled` or `Failed`.

## Training — `agent-labs/training/<id>/`, driven by `shared/runtime/Train-LocalAdapter.py`

### Configuration

- **`config.json`** is compact:
  ```json
  {"Base","Bundle","Output","Steps","SequenceLength","Rank","LearningRate","Device","Seed","CheckpointEvery"[,"DeviceName"]}
  ```
  - `DeviceName` is omitted on CPU.
  - Ranges: Steps 1–100,000, SequenceLength 16–4,096, Rank 1–64, LearningRate in (0, 0.01] and CheckpointEvery 1–100.
  - Device matches `cpu|(cuda|xpu|rocm|mps)(:N)?`. `mps` is Apple's Metal GPU, offered on Macs with Apple silicon; every client accepts it so profiles move between computers.
  - Resume is refused when the saved text differs from the new serialization.
- **Presets**:
  - `Quick check · 20 steps`: 20 steps, sequence 512, rank 8.
  - `Standard · 400 steps`: 400 steps, sequence 1,024, rank 8.
  - `Custom settings`.
  - Learning rate 0.0002, seed 3407 and checkpoint every 1 are fixed.

### Process

1. Hold `execution.lease` exclusively for the whole run.
2. Write `config.json`, delete any `pause.request`, and atomically write `status.json` as `{"state":"Starting","step":0,"total":Steps,"elapsedSeconds":0,"detail":"…"}`.
3. Run `python -u Train-LocalAdapter.py --config <run>/config.json [--probe]`, with stdout and stderr in `runtime.log` and the process owned by the app.
4. Poll `status.json` every 200 ms.

**Check setup** is the `--probe` run. It must end `Ready`. The app then writes `python.json`, a JSON string holding the interpreter path.

**Stop at checkpoint**:
1. Write `pause.request` with the text `Stop at the next optimizer boundary`.
2. If the process has not stopped within 30 s, kill it.
3. The final state `Interrupted` means paused.

**Resume** reruns the training with the same config.

### What is learned

- **Objective**: the loss covers assistant replies only. System and user messages, and assistant replies with `"weight": 0`, are context. Each learned reply runs from the first token after the template's generation prompt to the end of that turn.
  - A chat template whose turns cannot be located this way is refused before any update.
  - The status carries `trainingTokens` and `learnedTokens` for the training split.
- **Sizes**: each split holds 1–1,000,000 examples. An example longer than `SequenceLength` stops the run; nothing is truncated.
- **Order**: step `n` trains on example `n mod count` in bundle order, so a run sees the whole split only when Steps is at least its size.
- **Held-out loss** is the mean over at most 256 held-out examples, evenly spaced through the split and the same at every validation.
- **Runs started before this objective** have `"protocol": 1` in `identity.json`. They resume with the objective they started with (every token, at most 2,000 examples per split, every held-out example). New runs write `"protocol": 2`.

### Files the runtime writes

- **`status.json`** is cumulative.
  - **States**: `Fingerprinting`, `Ready`, `Loading`, `Resuming`, `Training`, `Evaluating`, `Interrupted`, `Completed` or `Failed`. A failure carries `error`.
  - **Optimizer emits** add `step`, `loss` and `elapsedSeconds`.
  - **Validation emits** add `evaluationLoss`.
  - The UI shows `Interrupted` as **Paused**.
  - When there is no status file the UI shows `Not started`, and when it cannot be read `Unknown`.
- **`events.jsonl`**: one cumulative status object per line.
  - **Loss points**: lines with `loss` whose `event` is missing or `optimizer`, keeping the last one per step.
  - **Held-out loss**: `event` `validation` with `evaluationLoss`.
- **Checkpoints and adapter**:
  - `checkpoint-<step>-<hex>/checkpoint.json` holds `{"identity","step","files"}`. The newest three are kept.
  - `latest.json` holds `{"directory","step"}`.
  - `identity.json` holds `{"hash","identity"}`.
  - `adapter/` holds the trained adapter, and `adapter-manifest.json` holds `{"identity","files"}`.
- **Resume** is allowed when `python.json` exists and the state is Ready, Interrupted, Training, Starting, Resuming or Error.
- **Run list**: the run folders, newest first by modified time, showing the last part of `Base` and the state.

## Models and serving — `shared/runtime/Serve-Transformers.py`, llama.cpp `llama-server`

### Discovery

- **GGUF**: a `*.gguf` file whose first bytes are `GGUF`.
  - The task is `Chat`, except names matching `rerank|embed|bge|mmproj|clip|vision` or split parts (`-00001-of-00003`), which are inventory only.
- **Transformers**: a folder with a `config.json` of at most 256 KiB and safetensors weights.
  - The task is `Chat` only when `ModelAdapters.json` supports its `model_type` and architecture, it has no `adapter_config.json`, and a tokenizer is present.
- **Skipped folders**: `.git`, `node_modules`, `venv`, `.venv`, `__pycache__` and `blobs`, plus download staging folders.

### Starting a server

- **Port**: the first free one in 18210–18229 on 127.0.0.1.
- **Limit**: at most three servers.
- **Alias**: `aigym-chat-<12 hex>`.
- **Server folder**: `model-servers/<guid N>/`.
- **llama-server** arguments:
  ```
  -m <gguf> --host 127.0.0.1 --port <p> --alias <alias> -c <ctx> --parallel 1 -b 256 -ub 128 --reasoning auto --spec-type none --device <dev|none> --split-mode none -ngl <99|0>
  ```
- **Transformers** arguments:
  ```
  Serve-Transformers.py --model-dir <dir> --model-id <alias> --device <cpu|cuda[:N]|xpu[:N]|rocm[:N]|mps[:N]> --port <p> --manifest <server>/manifest.json --context <n> [--device-name <gpu>] [--adapter-dir <run>/adapter]
  ```
  - The server writes progress into `manifest.json` (`status`, and `error: true` on failure).

### Readiness and the saved connection

- **Ready** when `GET v1/models` lists the alias. Poll every 750 ms for up to 5 minutes, then run the Chat check.
- **Saved connection**: the started server is saved with `ManagedCapability: 1`, `Endpoint: http://127.0.0.1:<p>/` and `Model: <alias>`. Its `Id` is a stable hash of the task and model path.
  - The first 16 bytes of SHA-256 of `Task + "\n" + FULLPATH` (upper case) [+ `"\n" + ADAPTER`].
  - The bytes are laid out as .NET `new Guid(byte[])`: bytes 3,2,1,0 – 5,4 – 7,6 – 8,9 – 10..15.
  - Stopping a server clears its `Checks`.

## Appearance — `appearance.json`

`{"Theme":"Default"|"Light"|"Dark","FontSize":14,"ReducedMotion":false,"Window":null|{…},"Palette":"Studio"}`

- **Theme**: `Default` follows the system.
- **Palettes**: the five in `brand/palettes.json`. An unknown palette falls back to Studio.
- **Unused fields**: keep fields your client does not use when you save.

## Scope

- **Poses**: `brand/scope.json` names all 30 poses and the moments each one marks, such as `datasets.empty`, `training.state.Interrupted` and `home.welcome`. Each client shows the pose for the moment, never a different one. A client without the feature behind a moment (for example `models.downloading` outside Windows) simply never shows it.
- **Installer moments**: moments that start with `installer.` are shown by the Windows installer's wizard pages, not by the apps.
- **Pose images**: 1536×1024 with transparent backgrounds, shown at a 3:2 ratio.
- **`scope-icon.png`**: the 256 px app mark, shown beside the "AI Gym" title.
