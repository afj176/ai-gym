"""Checks for Hugging Face model search, repository inspection and the resumable download queue:
run `python3 linux/tests/hub_model_checks.py`.

Ports the behaviour of windows/src/AiGym/HubModels.cs and ModelDownloads.cs against canned answers. No network
is used. Set AIGYM_LIVE_HUB=1 to also search and inspect a small public repository on the real Hub.
"""
from __future__ import annotations

import hashlib
import io
import json
import os
import struct
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from aigym import hubmodels, hubtoken, netjson, store, web  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def refuse(action, name: str, kinds=(OSError, ValueError, RuntimeError)) -> BaseException:
    try:
        action()
    except kinds as error:
        check(True, name)
        return error
    raise SystemExit("FAIL expected refusal: " + name)


class Fake:
    """Canned answers keyed by URL: (status, body, location[, headers]) or a callable taking the request headers.
    A list is answered in turn."""

    def __init__(self, answers: dict) -> None:
        self.answers = answers
        self.requests: list[tuple[str, dict]] = []
        self.lock = threading.Lock()

    def __call__(self, url, headers, timeout):
        with self.lock:
            self.requests.append((url, dict(headers)))
            answer = self.answers.get(url, (404, b"", None))
            if isinstance(answer, list):
                answer = answer.pop(0) if len(answer) > 1 else answer[0]
        if callable(answer):
            answer = answer(headers)
        status, body, location = answer[:3]
        stream = io.BytesIO(body)
        return web.Reply(status, location, len(body), stream.read, lambda: None, answer[3] if len(answer) > 3 else {})


def ok(value, headers: dict | None = None):
    return (200, json.dumps(value).encode("utf-8"), None, headers or {})


def blob(data: bytes) -> str:
    return hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()


def gguf_prefix(context: int) -> bytes:
    def text(value: str) -> bytes:
        data = value.encode()
        return struct.pack("<Q", len(data)) + data
    return (b"GGUF" + struct.pack("<IQQ", 3, 1, 2) + text("general.architecture") + struct.pack("<I", 8) + text("llama")
            + text("llama.context_length") + struct.pack("<II", 4, context) + bytes(4096))


def search_checks() -> None:
    api = "https://huggingface.co/api/models"
    listed = [{"id": "unsloth/Qwen3-4B-GGUF", "pipeline_tag": "text-generation", "tags": ["gguf"], "downloads": 9000, "lastModified": "2026-10-01"},
              {"id": "acme/embedder", "pipeline_tag": "feature-extraction", "tags": ["safetensors"], "downloads": 10},
              {"id": "noowner", "tags": []}]
    fake = Fake({f"{api}?limit=40&full=true&sort=downloads&direction=-1&search=qwen%203&author=unsloth&filter=gguf": ok(listed),
                 f"{api}/acme/embedder": ok(listed[1])})
    client = hubmodels.HubClient(transport=fake)
    found = client.search(" qwen 3 ", "Unsloth", "GGUF")
    check([m.id for m in found] == ["unsloth/Qwen3-4B-GGUF", "acme/embedder"] and found[0].capability == "Chat" and found[0].format == "GGUF"
          and found[1].capability == "Embeddings" and found[0].publisher == "unsloth" and found[0].name == "Qwen3-4B-GGUF",
          "search sends the publisher and format filters, keeps owner/name ids and names capabilities")
    check(client.search("acme/embedder", "", "")[0].format == "Safetensors" and client.search("acme/embedder", "Unsloth", "") == [],
          "an exact owner/model opens that model, still honouring the filters")
    refuse(lambda: hubmodels.repo("../etc"), "a repository id outside owner/name is refused")
    for bad in ("a/../b", "/abs", "a\\b", "CON.txt", "x/aux", "ends.", "ends ", "a//b", "a:b", "x" * 221):
        refuse(lambda b=bad: hubmodels.relative(b), f"an unsafe repository path is refused: {bad[:20]}")
    check(hubmodels.relative("sub/dir/model.gguf") == "sub/dir/model.gguf", "an ordinary nested path is accepted")
    check(hubmodels.file_url("acme/m", "a" * 40, "dir/file name.gguf") == f"https://huggingface.co/acme/m/resolve/{'a' * 40}/dir/file%20name.gguf",
          "file URLs pin the commit and escape each path part")
    refuse(lambda: hubmodels.file_url("acme/m", "main", "x.gguf"), "a download without a pinned commit is refused")


def repository(root: Path) -> tuple[dict, dict, str]:
    """A repository with a split GGUF, a single GGUF, a projection file and an indexed Safetensors bundle."""
    ident, revision = "acme/tiny-chat", "c" * 40
    files = {"config.json": json.dumps({"model_type": "llama", "max_position_embeddings": 32768}).encode(),
             "tokenizer.json": b"{}", "README.md": b"# tiny",
             "model-00001-of-00002.safetensors": b"A" * 300, "model-00002-of-00002.safetensors": b"B" * 200, "old.safetensors": b"C" * 50,
             "model.safetensors.index.json": json.dumps({"weight_map": {"a": "model-00001-of-00002.safetensors", "b": "model-00002-of-00002.safetensors"}}).encode(),
             "tiny-Q4_K_M.gguf": gguf_prefix(40960), "mmproj-tiny.gguf": b"GGUF" + bytes(10),
             "big/tiny-F16-00001-of-00002.gguf": b"G" * 70, "big/tiny-F16-00002-of-00002.gguf": b"H" * 70,
             "broken-00001-of-00003.gguf": b"I" * 5}
    lfs = {"tiny-Q4_K_M.gguf", "model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors", "old.safetensors",
           "big/tiny-F16-00001-of-00002.gguf", "big/tiny-F16-00002-of-00002.gguf", "mmproj-tiny.gguf", "broken-00001-of-00003.gguf"}

    def entry(path: str) -> dict:
        data = files[path]
        item = {"type": "file", "path": path, "size": len(data), "oid": blob(data)}
        if path in lfs:
            item["lfs"] = {"oid": hashlib.sha256(data).hexdigest(), "size": len(data)}
        return item
    paths = list(files)
    tree = f"https://huggingface.co/api/models/{ident}/tree/{revision}?recursive=true&limit=1000"
    second = f"https://huggingface.co/api/models/{ident}/tree/{revision}?recursive=true&limit=1000&cursor=2"
    answers = {f"https://huggingface.co/api/models/{ident}": ok({"id": ident, "sha": revision, "gated": "manual", "cardData": {"license": "apache-2.0", "base_model": ["acme/base"]}}),
               tree: ok([entry(p) for p in paths[:6]] + [{"type": "directory", "path": "big"}], {"link": f'<{second}>; rel="next"'}),
               second: ok([entry(p) for p in paths[6:]])}
    for path, data in files.items():
        url = hubmodels.file_url(ident, revision, path)
        answers[url] = (302, b"", f"https://cas-bridge.xethub.hf.co/{hashlib.md5(path.encode()).hexdigest()}?X-Amz-Signature=secret")
        answers[answers[url][2]] = ranged(data)
    return answers, files, ident


def ranged(data: bytes):
    def answer(headers: dict):
        spec = headers.get("Range")
        if not spec:
            return 200, data, None, {}
        start, _, end = spec[len("bytes="):].partition("-")
        start, end = int(start), int(end) if end else len(data) - 1
        part = data[start:end + 1]
        return 206, part, None, {"content-range": f"bytes {start}-{start + len(part) - 1}/{len(data)}"}
    return answer


def inspect_checks(root: Path) -> None:
    answers, files, ident = repository(root)
    fake = Fake(answers)
    client = hubmodels.HubClient(lambda: "hf_secret", fake)
    repo = client.inspect(ident)
    names = [v.name for v in repo.variants]
    check(repo.revision == "c" * 40 and repo.license == "apache-2.0" and repo.gated and repo.base_model == "acme/base",
          "inspection pins the commit and reads licence, gating and base model")
    check(set(names) == {"tiny-Q4_K_M.gguf", "mmproj-tiny.gguf", "big/tiny-F16.gguf", "Safetensors bundle"} and names == sorted(names, key=lambda n: next(v.bytes for v in repo.variants if v.name == n)),
          "variants are each complete GGUF, every shard of a split one, and the Safetensors bundle, smallest first; incomplete splits are left out")
    bundle = next(v for v in repo.variants if v.format == "Safetensors")
    check({f.path for f in bundle.files} == {"config.json", "tokenizer.json", "README.md", "model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors",
                                             "model.safetensors.index.json"}, "the Safetensors bundle keeps only the weights its index names")
    check(next(v for v in repo.variants if v.name == "mmproj-tiny.gguf").note.startswith("Projection companion")
          and next(v for v in repo.variants if v.name == "big/tiny-F16.gguf").note.startswith("Includes every shard"), "variant notes explain projections and splits")
    tokens = [(u, h) for u, h in fake.requests]
    check(all(h.get("Authorization") == "Bearer hf_secret" for u, h in tokens if u.startswith("https://huggingface.co/"))
          and all("Authorization" not in h for u, h in tokens if "xethub" in u), "the read token goes to huggingface.co only, never to storage hosts")
    gguf = next(v for v in repo.variants if v.name == "tiny-Q4_K_M.gguf")
    check(client.inspect_context(repo, gguf) == (40960, "Pinned GGUF header") and client.inspect_context(repo, bundle) == (32768, "Pinned config.json"),
          "the context limit comes from the pinned GGUF header or config.json")
    check(any(h.get("Range") == "bytes=0-1048575" for u, h in fake.requests if "xethub" in u), "only the GGUF header's first MiB is requested")
    no_range = Fake({**answers, **{k: (lambda d: (lambda _h: (200, d, None, {})))(files["tiny-Q4_K_M.gguf"]) for k in answers if "xethub" in k}})
    check(hubmodels.HubClient(transport=no_range).inspect_context(repo, gguf) == (None, ""), "a server that ignores Range gives an unknown context, not a full download")
    bad = dict(answers)
    bad[f"https://huggingface.co/api/models/{ident}/tree/{'c' * 40}?recursive=true&limit=1000"] = ok([], {"link": '<https://evil.example/api/models/x>; rel="next"'})
    refuse(lambda: hubmodels.HubClient(transport=Fake(bad)).inspect(ident), "a pagination link off the Hub is refused")
    collide = dict(answers)
    collide[f"https://huggingface.co/api/models/{ident}/tree/{'c' * 40}?recursive=true&limit=1000"] = ok([
        {"type": "file", "path": "Model.json", "size": 1, "oid": "a" * 40}, {"type": "file", "path": "model.json", "size": 1, "oid": "b" * 40}])
    refuse(lambda: hubmodels.HubClient(transport=Fake(collide)).inspect(ident), "paths that differ only by case are refused")
    gated = Fake({f"https://huggingface.co/api/models/{ident}": (401, b"", None)})
    error = refuse(lambda: hubmodels.HubClient(transport=gated).inspect(ident), "a gated repository without access is refused")
    check("add a Hugging Face read token" in str(error), "gated access says how to get in")


def wait(queue: hubmodels.Downloads, job_id: str, states: tuple, seconds: float = 20) -> hubmodels.Download:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        job = next(j for j in queue.snapshot() if j.id == job_id)
        if job.state in states and queue.current_id != job_id:
            return job
        time.sleep(.05)
    raise SystemExit(f"FAIL download did not reach {states}: {job.state} · {job.detail}")


def download_checks(root: Path) -> None:
    answers, files, ident = repository(root)
    fake = Fake(answers)
    client = hubmodels.HubClient(lambda: "hf_secret", fake)
    repo = client.inspect(ident)
    gguf = next(v for v in repo.variants if v.name == "tiny-Q4_K_M.gguf")
    bundle = next(v for v in repo.variants if v.format == "Safetensors")
    storage = root / "Models"
    data = store.root()
    queue = hubmodels.Downloads(data, client)
    refuse(lambda: hubmodels.Downloads(data, client), "a second queue on the same profile is refused", (hubmodels.QueueBusy,))
    job = queue.enqueue(repo, bundle, str(storage))
    done = wait(queue, job.id, ("Ready in library", "Needs attention"))
    check(done.state == "Ready in library" and done.verified_files == len(bundle.files) and all(
        Path(done.folder, f.path).read_bytes() == files[f.path] for f in bundle.files) and not Path(done.staging).exists(),
        "a bundle downloads through the storage redirect, is verified (SHA-256 and Git blob SHA-1) and published")
    check(Path(done.folder).name == "aigym-" + done.id.replace("-", "") and done.detail == "All selected files verified. Model has not been started.",
          "the bundle lands in aigym-<id> and stays stopped")
    check(queue.enqueue(repo, bundle, str(storage)).id == job.id, "the same variant is not downloaded twice")
    saved = json.loads((data / "model-downloads.json").read_text(encoding="utf-8"))
    check(list(saved[0]) == ["Id", "Repository", "Revision", "Variant", "Format", "License", "StorageRoot", "Files", "State", "Detail", "Received",
                             "BytesPerSecond", "CurrentFile", "VerifiedFiles", "Created", "Completed", "LastByteAt", "Total", "Percent", "Name",
                             "Folder", "Staging", "Active", "Terminal", "ProgressText", "RateText"]
          and list(saved[0]["Files"][0]) == ["Path", "Size", "Hash", "Lfs"] and saved[0]["Id"] == job.id and saved[0]["Percent"] == 100,
          "model-downloads.json has the members Windows writes, in its order")

    # Resume: a partial staging file continues with a Range request.
    reviewed = "5f0c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f"
    staging = Path(hubmodels.canonical(str(storage))) / hubmodels.STAGING / reviewed.replace("-", "")
    staging.mkdir(parents=True)
    (staging / "tiny-Q4_K_M.gguf").write_bytes(files["tiny-Q4_K_M.gguf"][:1000])
    fake.requests.clear()
    resumed = wait(queue, queue.enqueue(repo, gguf, str(storage), reviewed).id, ("Ready in library", "Needs attention"))
    ranges = [h.get("Range") for u, h in fake.requests if "xethub" in u]
    check(resumed.state == "Ready in library" and ranges == ["bytes=1000-"] and Path(resumed.folder, "tiny-Q4_K_M.gguf").read_bytes() == files["tiny-Q4_K_M.gguf"],
          "a partial file resumes from its length with a Range request")

    # A wrong byte range and a corrupted file both stop with the partial data kept.
    split = next(v for v in repo.variants if v.name == "big/tiny-F16.gguf")
    shard = hubmodels.file_url(ident, repo.revision, "big/tiny-F16-00002-of-00002.gguf")
    target = answers[shard][2]
    answers[target] = lambda _h: (206, b"H" * 70, None, {"content-range": "bytes 5-74/75"})
    third = "6f0c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f"
    staged = Path(hubmodels.canonical(str(storage))) / hubmodels.STAGING / third.replace("-", "") / "big"
    staged.mkdir(parents=True)
    (staged / "tiny-F16-00002-of-00002.gguf").write_bytes(b"H" * 5)
    failed = wait(queue, queue.enqueue(repo, split, str(storage), third).id, ("Needs attention", "Ready in library"))
    check(failed.state == "Needs attention" and "mismatched byte range" in failed.detail and (staged / "tiny-F16-00002-of-00002.gguf").stat().st_size == 5,
          "a mismatched byte range stops the download and keeps the partial data")
    answers[target] = lambda _h: (200, b"X" * 70, None, {})
    queue.resume(third)
    corrupt = wait(queue, third, ("Needs attention", "Ready in library"))
    check(corrupt.state == "Needs attention" and corrupt.detail.startswith("Integrity check failed: big/tiny-F16-00002-of-00002.gguf")
          and (staged / "tiny-F16-00002-of-00002.gguf").stat().st_size == 0 and (staged / "tiny-F16-00001-of-00002.gguf").stat().st_size == 70,
          "a file that fails its hash is cleared for a fresh download while verified files are kept")
    answers[target] = ranged(files["big/tiny-F16-00002-of-00002.gguf"])
    queue.resume(third)
    check(wait(queue, third, ("Needs attention", "Ready in library")).state == "Ready in library", "retry downloads only what failed and publishes")

    # Pause and cancel while a transfer is held open.
    gate = threading.Event()
    mmproj = next(v for v in repo.variants if v.name == "mmproj-tiny.gguf")
    slow_url = answers[hubmodels.file_url(ident, repo.revision, "mmproj-tiny.gguf")][2]

    def slow(_headers):
        def read(_n, sent=[False]):
            if not sent[0]:
                sent[0] = True
                return b"GG"
            gate.wait(10)
            return b""
        return 200, b"", None, {"_read": read}
    real_call = fake.__call__

    class Slow(Fake):
        def __call__(self, url, headers, timeout):
            if url == slow_url:
                answer = slow(headers)
                return web.Reply(200, None, 14, answer[3]["_read"], lambda: None, {})
            return real_call(url, headers, timeout)
    queue.hub = hubmodels.HubClient(transport=Slow(answers))
    held = queue.enqueue(repo, mmproj, str(storage))
    deadline = time.monotonic() + 10
    while next(j for j in queue.snapshot() if j.id == held.id).received < 2 and time.monotonic() < deadline:
        time.sleep(.02)
    queue.pause(held.id)
    gate.set()
    paused = wait(queue, held.id, ("Paused",))
    check(paused.detail == "Partial files retained · resume when ready" and Path(paused.staging, "mmproj-tiny.gguf").stat().st_size == 2,
          "pausing stops at the next block and keeps the partial file")
    queue.pause(held.id, cancel=True)
    check(next(j for j in queue.snapshot() if j.id == held.id).state == "Cancelled", "a paused download can be cancelled")
    queue.hub = client

    # Disk space, cache reuse and a reload after the app closed.
    queue.free_space = lambda _folder: 0
    tight = wait(queue, queue.enqueue(repo, next(v for v in repo.variants if v.name == "mmproj-tiny.gguf"), str(root / "Elsewhere")).id, ("Needs attention",))
    check(tight.detail.startswith("Not enough disk space"), "a download that would not fit stops before writing")
    queue.free_space = lambda _folder: 1 << 40
    queue.close()
    cache = root / "hf-cache"
    snapshot = cache / "models--acme--tiny-chat" / "snapshots" / repo.revision
    snapshot.mkdir(parents=True)
    (snapshot / "mmproj-tiny.gguf").write_bytes(files["mmproj-tiny.gguf"])
    saved = netjson.loads((data / "model-downloads.json").read_text(encoding="utf-8"))
    saved[-1]["State"] = "Downloading"
    (data / "model-downloads.json").write_text(netjson.dumps(saved, indent=True), encoding="utf-8")
    fake.requests.clear()
    again = hubmodels.Downloads(data, client, [str(cache)])
    reopened = next(j for j in again.snapshot() if j.id == tight.id)
    check(reopened.state == "Paused" and reopened.detail == "Interrupted by app closure · resume when ready", "an interrupted download comes back paused")
    again.resume(tight.id)
    reused = wait(again, tight.id, ("Ready in library", "Needs attention"))
    check(reused.state == "Ready in library" and not any("mmproj" in u for u, _ in fake.requests), "a verified copy in the Hugging Face cache is reused, not downloaded")
    os.remove(Path(done.folder, "README.md"))
    again.close()
    third_open = hubmodels.Downloads(data, client)
    check(next(j for j in third_open.snapshot() if j.id == job.id).state == "Needs attention", "a published bundle with missing files needs attention")
    third_open.close()
    (data / "model-downloads.json").write_text('[{"Id": "x"}]', encoding="utf-8")
    refuse(lambda: hubmodels.Downloads(data, client), "an invalid saved queue is refused and kept as it is")
    check((data / "model-downloads.json").read_text(encoding="utf-8") == '[{"Id": "x"}]', "the unreadable queue file is preserved")


def settings_checks(root: Path) -> None:
    value = hubmodels.download_settings()
    check(value["Folder"] == hubmodels.canonical(str(store.root() / "Models")) and value["ProtectedToken"] == "", "the default download folder is Models in the profile")
    store.write_json("model-download-settings.json", {"Folder": "C:\\Users\\x\\Models", "ProtectedToken": "AQAAANCMnd8BFdERjHoAwE"})
    kept = hubmodels.save_download_folder(str(root / "picked"))
    saved = store.read_json("model-download-settings.json")
    check(saved == {"Folder": hubmodels.canonical(str(root / "picked")), "ProtectedToken": "AQAAANCMnd8BFdERjHoAwE"} and kept == saved,
          "a Windows profile's folder is replaced by a native path and its protected token is left alone")
    link = root / "linked"
    os.symlink(root / "picked", link)
    check(hubmodels.save_download_folder(str(link))["Folder"] == hubmodels.canonical(str(root / "picked")), "a linked folder is stored as its real path")
    refuse(lambda: hubmodels.no_links(str(link / "file")), "a path through a link is refused")
    check(hubtoken.KEY_ID == "huggingface-read-token" and " free on " in hubmodels.storage_space(str(root / "picked" / "not-yet")),
          "free space is reported for a folder that does not exist yet")


def live(root: Path) -> None:
    client = hubmodels.HubClient()
    found = client.search("TinyLlama-1.1B-Chat-v1.0-GGUF", "", "GGUF")
    repo = client.inspect("TheBloke/TinyLlama-1.1B-Chat-v1.0-GGUF")
    smallest = repo.variants[0]
    context = client.inspect_context(repo, smallest)
    print(f"LIVE {len(found)} results; {repo.id}@{repo.revision[:12]} {repo.license}; {len(repo.variants)} variants, smallest {smallest}; context {context}")
    check(len(repo.variants) > 3 and context[0] == 2048, "live: a public GGUF repository is inspected and its context read from the header")


def main() -> None:
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        os.environ["AIGYM_DATA_HOME"] = str(root / "profile")
        search_checks()
        inspect_checks(root)
        download_checks(root)
        settings_checks(root)
        if os.environ.get("AIGYM_LIVE_HUB") == "1":
            live(root)
    print(f"{checks} Hugging Face model checks passed")


if __name__ == "__main__":
    main()
