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

- **Input**: UTF-8 JSONL of at most 16 MiB. A leading BOM is dropped and invalid bytes become U+FFFD.
- **Rows**: split the text on `\n` and skip blank lines. Each row is `{"entity": string, "messages": [{"role", "content"}]}`.
  - Unknown properties are ignored. A wrong type is a JSON error, and so is `NaN`.
- **Row rules**:
  - `entity` is not blank and is at most 500 characters.
  - There are 2–64 messages and none is null.
  - Every role is `system`, `user` or `assistant`.
  - At least one message has role `user`, and the last has role `assistant`.
  - Every content is not blank and is at most 32,000 characters.
- **Dataset rules**: at most 10,000 rows, at least 2 rows and at least 2 distinct entities.
- **Error messages**: the fixtures under `invalid/` must all be rejected. The message wording follows Windows:
  - `Row N of <file> is not valid JSON. …`
  - `Invalid example at row N. …`
  - `Use at least two examples from distinct entities.`

### Saved file

`{"Id","Name","Imported","SourceHash","Examples":[{entity,messages:[{role,content}]}],"ContentHash"}`

- `Name` is the file name without its extension.
- `SourceHash` is the hash of the decoded text.
- `ContentHash` is the hash of the compact serialization of `Examples`. It is rechecked on load. A file that fails the check, or is larger than 32 MiB, is skipped with a reason and left on disk.

### Split and export

- **Split**: sort the distinct entities by the hash of the entity (ordinal), then hold out the first `max(1, ceil(n * 0.2))` of them.
- **Bundle**: export into a new folder only, staged as `.aigym-<guid>` and renamed. It contains:
  - `train.jsonl` and `evaluation.jsonl`: one `{"messages":[...]}` per line in dataset order, each line ending in LF.
  - `manifest.json`: `{"Version":1,"Kind":"ai-gym-training-handoff","Id","Name","SourceHash","CreatedUtc","SplitPolicy","Examples":[{"EntityHash","Split"}],"Files":{"TrainSha256","EvaluationSha256"}}`
- **`training-bundles.json`**: `[{"Name","Path"}]`, newest first, at most 50, deduplicated by path.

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

### Running steps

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
  - Device matches `cpu|(cuda|xpu|rocm)(:N)?`.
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
  Serve-Transformers.py --model-dir <dir> --model-id <alias> --device <cpu|cuda[:N]|xpu[:N]|rocm[:N]> --port <p> --manifest <server>/manifest.json --context <n> [--device-name <gpu>] [--adapter-dir <run>/adapter]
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
