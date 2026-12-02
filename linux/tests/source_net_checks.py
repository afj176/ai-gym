"""Checks for Hugging Face and Kaggle datasets against canned answers: run `python3 linux/tests/source_net_checks.py`.

Ports windows/tests/AiGym.DatasetChecks/HubChecks.cs and KaggleChecks.cs. No network is used. Set AIGYM_LIVE_HUB=1 to also run the same flow against the real
Hub and Kaggle.
"""
from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from aigym import hub, kaggle, sources, store, web  # noqa: E402
import parquet_checks  # noqa: E402  (its small Parquet writer)
from aigym.datasets import DatasetError  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def refuse(action, name: str) -> None:
    try:
        action()
    except (OSError, DatasetError):
        check(True, name)
        return
    raise SystemExit("FAIL expected refusal: " + name)


class Fake:
    """A transport with canned answers keyed by URL. An answer is (status, body, location) or a list of them,
    taken in turn. Unknown URLs get `missing`."""

    def __init__(self, answers: dict, missing: int = 404) -> None:
        self.answers = answers
        self.missing = missing
        self.requests: list[tuple[str, dict]] = []

    def __call__(self, url: str, headers: dict, timeout: float) -> web.Reply:
        self.requests.append((url, dict(headers)))
        answer = self.answers.get(url, (self.missing, b"", None))
        if isinstance(answer, list):
            answer = answer.pop(0) if len(answer) > 1 else answer[0]
        status, body, location = answer
        stream = io.BytesIO(body)
        return web.Reply(status, location, len(body), stream.read, lambda: None)


def ok(value) -> tuple[int, bytes, None]:
    return 200, (value if isinstance(value, str) else json.dumps(value)).encode("utf-8"), None


def hub_checks(root: Path) -> None:
    ident, main, parquet = "acme/support-chats", "1" * 40, "2" * 40
    api, viewer = "https://huggingface.co/api/datasets", "https://datasets-server.huggingface.co"

    # A real Parquet file for the fake Hub to serve.
    def shard(start: int) -> bytes:
        return parquet_checks.flat([("question", True), ("answer", True), ("topic", True)],
                                   [[f"Question {i}", f"Answer {i}", f"topic-{i % 2}"] for i in range(start, start + 4)], 4, codec=1)
    first, second = shard(0), shard(4)

    def listed(name: str) -> dict:
        return {"dataset": ident, "config": "default", "split": "train", "filename": name, "size": len(first if name == "0000.parquet" else second),
                "url": f"https://huggingface.co/datasets/{ident}/resolve/refs%2Fconvert%2Fparquet/default/train/{name}"}

    answers = {
        api + "?limit=50&full=true&sort=downloads&direction=-1&search=support%20chats&filter=task_categories%3Atext-generation": ok(
            [{"id": ident, "gated": False, "downloads": 1234, "likes": 5, "lastModified": "2026-01-02T03:04:05.000Z", "cardData": {"license": "cc-by-nc-4.0"},
              "tags": ["size_categories:1K<n<10K", "format:parquet", "task_categories:text-generation", "language:en"]},
             {"id": "acme/locked", "gated": "manual", "tags": ["license:mit"]}]),
        f"{api}/{ident}": ok({"id": ident, "sha": main, "gated": False, "cardData": {"license": "cc-by-nc-4.0"}, "tags": []}),
        f"{api}/{ident}/revision/refs%2Fconvert%2Fparquet": ok({"id": ident, "sha": parquet}),
        f"{viewer}/parquet?dataset=acme%2Fsupport-chats": ok({"parquet_files": [listed("0000.parquet"), listed("0001.parquet"),
            {"config": "default", "split": "test", "url": f"https://huggingface.co/datasets/{ident}/resolve/refs%2Fconvert%2Fparquet/default/test/0000.parquet", "size": 10}]}),
        f"{viewer}/size?dataset=acme%2Fsupport-chats": ok({"size": {"splits": [
            {"config": "default", "split": "test", "num_rows": 2, "num_bytes_parquet_files": 10},
            {"config": "default", "split": "train", "num_rows": 8, "num_bytes_parquet_files": len(first) + len(second)},
            {"config": "other", "split": "train", "num_rows": 9, "num_bytes_parquet_files": 9}]}}),
        f"{viewer}/first-rows?dataset=acme%2Fsupport-chats&config=default&split=train": ok(
            '{"features":[{"name":"question","type":{"dtype":"string","_type":"Value"}},{"name":"answer","type":{"dtype":"string","_type":"Value"}},'
            '{"name":"turns","type":[{"role":{"dtype":"string"}}]}],"rows":[{"row_idx":0,"row":{"question":"Question 0","answer":"Answer 0","turns":[]}},'
            '{"row_idx":1,"row":{"question":"Question 1","answer":"Answer 1","turns":[]}}]}'),
        # Files are served from the pinned commit and redirect to a storage host, which must not see the token.
        f"https://huggingface.co/datasets/{ident}/resolve/{parquet}/default/train/0000.parquet": (302, b"", "https://cas-bridge.xethub.hf.co/first"),
        "https://cas-bridge.xethub.hf.co/first": (200, first, None),
        f"https://huggingface.co/datasets/{ident}/resolve/{parquet}/default/train/0001.parquet": (302, b"", "https://cas-bridge.xethub.hf.co/second"),
        "https://cas-bridge.xethub.hf.co/second": (200, second, None),
        "https://huggingface.co/api/datasets?limit=50&full=true&sort=downloads&direction=-1&search=support%20chats": ok(
            [{"id": "acme/locked", "gated": "manual", "tags": []}, {"id": ident, "gated": False, "downloads": 1234, "cardData": {"license": "mit"}, "tags": ["size_categories:1K<n<10K"]}]),
        f"{api}/acme/elsewhere": (302, b"", "https://example.com/steal"),
        f"{api}/acme/porty": (302, b"", "https://huggingface.co:8443/api/datasets/acme/porty"),
        f"{api}/acme/locked": (403, b"", None),
    }
    fake = Fake(answers)
    client = hub.HubClient(lambda: "hf_test", fake)

    found = client.search("support chats", "text-generation", "")
    top = found[0] if found else None
    check(len(found) == 2 and top.id == ident and top.license == "cc-by-nc-4.0" and top.non_commercial and top.size == "1K<n<10K"
          and top.downloads == 1234 and not top.gated and found[1].gated and found[1].license == "mit",
          "search reads licence, size bucket, downloads and gating from the Hub's tags")
    review = client.review(ident)
    check(review.revision == main and review.parquet_revision == parquet and [s.split for s in review.splits] == ["train", "test"]
          and review.splits[0].rows == 8 and len([f for f in review.files if f.split == "train"]) == 2 and review.license == "cc-by-nc-4.0",
          "review pins both commits and lists splits with training first")
    check(str(review.splits[1]) == "test · 2 rows · 10 bytes", "a split reads as its name, rows and Parquet size")
    preview = client.first_rows(ident, "default", "train")
    check(preview.columns == ["question", "answer", "turns"] and preview.types == ["string", "string", "list"] and len(preview.rows) == 2
          and preview.rows[0][0] == "Question 0" and isinstance(preview.rows[0][2], sources.Node), "first rows come with column names and types")
    reported: list[int] = []
    download = client.download(review, review.splits[0], root, lambda done, _total: reported.append(done))
    check(download.files == 2 and download.files_available == 2 and all(Path(p).is_file() for p in download.paths)
          and reported[-1] == len(first) + len(second) and parquet in download.paths[0]
          and Path(download.paths[0]).as_posix().endswith(f"dataset-sources/huggingface/acme/support-chats/{parquet}/default/train/0000.parquet")
          and not list(root.rglob("*.part")), "both Parquet files of the split are downloaded under the pinned commit")
    check(all("Authorization" not in h for u, h in fake.requests if "xethub" in u)
          and all(h.get("Authorization") == "Bearer hf_test" for u, h in fake.requests if u.startswith(("https://huggingface.co/", "https://datasets-server.huggingface.co/"))),
          "the token is sent to the Hub and its viewer, never to the storage host")
    before = len(fake.requests)
    client.download(review, review.splits[0], root)
    check(len(fake.requests) == before, "files already downloaded are not fetched again")

    # Windows' limits: 45 seconds for the headers, then at most 60 seconds without data while a file downloads.
    timings: list[tuple[str, float]] = []

    def timed(url: str, headers: dict, timeout: float) -> web.Reply:
        reply = fake(url, headers, timeout)
        timings.append(("headers", timeout))
        reply.stall = lambda seconds: timings.append(("stall", seconds))
        return reply
    hub.HubClient(lambda: "", timed).download(review, review.splits[0], root / "timed")
    check(timings and all(t == ("headers", 45) for t in timings if t[0] == "headers") and timings.count(("stall", 60)) == 2,
          "a Hub download waits 45 seconds for headers and at most 60 seconds without data")
    table = sources.read_parts(download.paths, hub.label(review, review.splits[0]), hub.origin(review, review.splits[0]))
    mapping, _, sure = sources.detect(table, sources.profile(table))
    check(len(table.rows) == 8 and table.file == ident + " · train" and sure and mapping.shape == sources.PROMPT_RESPONSE
          and len(sources.convert(table, mapping).examples) == 8 and table.format == "Parquet"
          and table.origin == f"Hugging Face · {ident} · default/train · commit {parquet} (Parquet copy of {main})",
          "the downloaded files read as one table and map to conversations")

    # A split larger than the download limit takes its first files only; a file larger than listed is refused.
    big = hub.HubReview(ident, main, parquet, "", False, (hub.HubSplit("default", "train", 9, 3 * hub.MAX_DOWNLOAD_BYTES),),
                        (hub.HubParquetFile("default", "train", "default/train/0000.parquet", len(first)),
                         hub.HubParquetFile("default", "train", "default/train/0001.parquet", hub.MAX_DOWNLOAD_BYTES)))
    partial = client.download(big, big.splits[0], root)
    check(partial.files == 1 and partial.files_available == 2, "a split over 256 MB is downloaded up to the limit, the first files first")
    short = hub.HubReview(ident, main, parquet, "", False, review.splits, (hub.HubParquetFile("default", "train", "default/train/0001.parquet", len(second) - 1),))
    refuse(lambda: client.download(short, review.splits[0], root / "other"), "a file larger than Hugging Face listed is refused")
    check(not list(root.rglob("*.part")), "a failed download leaves no partial files behind")
    stopped = {"n": 0}

    def stop_soon() -> bool:
        stopped["n"] += 1
        return True
    try:
        client.download(review, review.splits[0], root / "stopped", cancel=stop_soon)
        check(False, "stopping a download")
    except web.Cancelled:
        check(not list((root / "stopped").rglob("*.parquet*")), "a download can be stopped and leaves nothing behind")

    refuse(lambda: client.review("acme/elsewhere"), "a redirect to a host that is not Hugging Face is refused")
    refuse(lambda: client.review("acme/porty"), "a redirect to another port is refused")
    refuse(lambda: client.review("../evil"), "a dataset ID that is not owner/name is refused")
    refuse(lambda: client.review("acme/missing"), "a missing dataset is reported, not crashed on")
    try:
        client.review("acme/missing")
    except OSError as error:
        check("not found" in str(error), "a missing dataset says it was not found")
    try:
        client.review("acme/locked")
    except OSError as error:
        check(str(error) == "This dataset needs access. Open its page on Hugging Face to accept its terms, then add a Hugging Face read token under Models › Find models.",
              "a gated dataset without access says to accept its terms and add a read token")
    public = hub.HubClient(transport=fake)
    fake.requests.clear()
    public.search("support chats")
    check(all("Authorization" not in h for _, h in fake.requests), "without a token nothing is sent as one")


def zipped(*entries: tuple[str, bytes]) -> bytes:
    memory = io.BytesIO()
    with zipfile.ZipFile(memory, "w") as archive:
        for name, body in entries:
            archive.writestr(name, body)
    return memory.getvalue()


def kaggle_checks(root: Path) -> None:
    ref, api = "acme/support-tweets", "https://www.kaggle.com/api/v1/datasets"
    csv = b"tweet_id,inbound,text,in_response_to_tweet_id\n1,True,It is broken,\n2,False,Sorry! Try a restart,1\n3,True,Still broken,\n4,False,We will replace it,3\n"
    # Kaggle zips large files. The archive here also carries an entry that tries to climb out of its folder.
    archive = zipped(("../../evil.csv", b"a,b\n1,2\n"), ("big.csv", csv))
    dataset = {"ref": ref, "title": "Support tweets", "subtitle": "Replies from brands", "totalBytes": 4096, "licenseName": "CC BY-NC-SA 4.0",
               "usabilityRating": 0.91, "downloadCount": 560, "lastUpdated": "2025-03-04T05:06:07Z", "currentVersionNumber": 7}
    answers = {
        api + "/list?page=1&search=support%20tweets": ok([dataset, {"ref": "bad ref", "title": "ignored"}]),
        api + "/view/" + ref: ok(dataset),
        api + "/list/" + ref: ok({"datasetFiles": [{"name": "sample.csv", "totalBytes": len(csv)}, {"name": "twcs/big.csv", "totalBytes": len(csv)}], "nextPageToken": "next"}),
        api + "/list/" + ref + "?pageToken=next": ok({"datasetFiles": [{"name": "notes.pdf", "totalBytes": 9}, {"name": "..\\..\\climb.csv", "totalBytes": 9},
                                                                       {"name": "data.parquet", "totalBytes": 9}], "nextPageToken": ""}),
        api + "/download/" + ref + "/sample.csv?datasetVersionNumber=7": (302, b"", "https://storage.googleapis.com:443/bucket/sample.csv?sig=1"),
        "https://storage.googleapis.com/bucket/sample.csv?sig=1": (200, csv, None),
        api + "/download/" + ref + "/twcs%2Fbig.csv?datasetVersionNumber=7": (302, b"", "https://storage.googleapis.com/bucket/big.csv.zip"),
        "https://storage.googleapis.com/bucket/big.csv.zip": (200, archive, None),
        api + "/view/acme/elsewhere": (302, b"", "https://example.com/steal"),
        api + "/view/acme/plain": (302, b"", "http://storage.googleapis.com/x"),
    }
    fake = Fake(answers, missing=403)
    client = kaggle.KaggleClient(fake)

    found = client.search("support tweets")
    first = found[0] if found else None
    check(len(found) == 1 and first.ref == ref and first.license == "CC BY-NC-SA 4.0" and first.non_commercial and first.version == 7
          and first.bytes == 4096 and abs(first.usability - 0.91) < 1e-9,
          "Kaggle search reads licence, size, usability and the version, and drops entries without a usable name")
    files = client.files(ref)
    check(len(files) == 5 and files[0].readable and files[1].name == "twcs/big.csv" and not files[2].readable and files[4].readable,
          "every page of a dataset's file list is read, unreadable file types are marked, and Parquet is readable")
    plain = client.download(first, files[0], root)
    check(plain.read_bytes() == csv and plain.as_posix().endswith("dataset-sources/kaggle/acme/support-tweets/v7/sample.csv"),
          "a small file downloads as it is, under the pinned version")
    check(any(u == api + "/download/" + ref + "/sample.csv?datasetVersionNumber=7" for u, _ in fake.requests), "the download asks for the pinned version")
    unpacked = client.download(first, files[1], root)
    check(unpacked.read_bytes() == csv and unpacked.as_posix().endswith("v7/twcs/big.csv") and not list(root.rglob("evil.csv"))
          and not (root.parent / "evil.csv").exists() and not list(root.rglob("*.part*")),
          "a zipped file is unpacked to its own name only; other archive entries are ignored and nothing is left behind")
    before = len(fake.requests)
    client.download(first, files[0], root)
    check(len(fake.requests) == before, "a file already downloaded is not fetched again")
    table = kaggle.read(unpacked, first, files[1])
    mapping, _, sure = sources.detect(table, sources.profile(table))
    check(sure and mapping.shape == sources.THREADS and table.file == ref + " · big.csv" and table.origin == f"Kaggle · {ref} · version 7 · twcs/big.csv"
          and len(sources.convert(table, mapping).examples) == 2, "the downloaded file is read and mapped like one of your own")
    stalls: list[tuple[float, float]] = []

    def timed(url: str, headers: dict, timeout: float) -> web.Reply:
        reply = fake(url, headers, timeout)
        reply.stall = lambda seconds: stalls.append((timeout, seconds))
        return reply
    kaggle.KaggleClient(timed).download(first, files[0], root / "timed")
    check(stalls == [(45, 60)], "a Kaggle download waits 45 seconds for headers and at most 60 seconds without data")
    refuse(lambda: client.download(first, files[2], root), "a file type that cannot be read is not downloaded")
    data = parquet_checks.flat([("prompt", True), ("response", True)], [["Hi", "Hello"], ["Bye", "Goodbye"]], 10, codec=1)
    fake.answers[api + "/download/" + ref + "/data.parquet?datasetVersionNumber=7"] = (200, data, None)
    chosen = kaggle.KaggleFile("data.parquet", len(data))
    pq = kaggle.read(client.download(first, chosen, root), first, chosen)
    check(pq.format == "Parquet" and len(pq.rows) == 2 and pq.file == ref + " · data.parquet", "a Parquet file from Kaggle is downloaded and read")
    refuse(lambda: client.download(first, files[3], root), "a file name that climbs out of the folder is refused")
    refuse(lambda: client.view("acme/elsewhere"), "a redirect to a host that is not Kaggle or its storage is refused")
    refuse(lambda: client.view("acme/plain"), "a redirect to plain HTTP is refused")
    refuse(lambda: client.view("acme/missing"), "a dataset Kaggle will not open is reported, not crashed on")
    refuse(lambda: client.view("../x"), "a dataset reference that is not owner/name is refused")
    check(all(not h for _, h in fake.requests), "no token or account is sent to Kaggle")
    big = kaggle.KaggleFile("huge.csv", kaggle.MAX_FILE_BYTES + 1)
    refuse(lambda: client.download(first, big, root), "a file over 4 GiB is not downloaded")
    missing = kaggle.KaggleClient(Fake({api + "/download/" + ref + "/other.csv?datasetVersionNumber=7": (200, zipped(("nope.csv", b"x")), None)}))
    refuse(lambda: missing.download(first, kaggle.KaggleFile("other.csv", 5), root), "an archive without the wanted file is reported")
    check(not list(root.rglob("*.part*")), "a failed download leaves no partial files behind")


def live(root: Path) -> None:
    client = hub.HubClient()
    hits = client.search("customer support")
    review = client.review("bitext/Bitext-customer-support-llm-chatbot-training-dataset")
    split = review.splits[0]
    preview = client.first_rows(review.id, split.config, split.split)
    files = client.download(review, split, root)
    table = sources.read_parts(files.paths, review.id, "Hugging Face")
    mapping, why, _ = sources.detect(table, sources.profile(table))
    converted = sources.convert(table, mapping)
    print(f"LIVE search {len(hits)} hits, first {hits[0].id} ({hits[0].size}, {hits[0].license}); review {split} at {review.parquet_revision[:7]}; "
          f"preview {','.join(preview.columns)}; table {len(table.rows):,} rows; {mapping.shape} "
          f"entity={mapping.entity_column}: {why} -> {len(converted.examples):,} conversations, removed "
          + "; ".join(f"{k}={v}" for k, v in converted.removed.items()))
    check(len(hits) > 0 and len(table.rows) == split.rows and len(converted.examples) > 20000, "live: a real dataset is found, reviewed, downloaded and converted")

    kc = kaggle.KaggleClient()
    found = kc.search("customer support")
    real = kc.view("thoughtvector/customer-support-on-twitter")
    listed = kc.files(real.ref)
    sample = next(f for f in listed if f.name.endswith("sample.csv"))
    path = kc.download(real, sample, root)
    ktable = kaggle.read(path, real, sample)
    kmap, kwhy, _ = sources.detect(ktable, sources.profile(ktable))
    kconv = sources.convert(ktable, kmap)
    print(f"LIVE Kaggle search {len(found)} hits, first {found[0].ref if found else '-'}; {real.ref} v{real.version} {real.license}; files "
          + ", ".join(f"{f.name} {f.bytes}" for f in listed) + f"; sample {len(ktable.rows)} rows; {kmap.shape}: {kwhy} -> {len(kconv.examples)} conversations, removed "
          + "; ".join(f"{k}={v}" for k, v in kconv.removed.items()))
    check(len(found) > 0 and real.version > 0 and len(ktable.rows) > 50 and kmap.shape == sources.THREADS,
          "live: a real Kaggle dataset is found, listed, downloaded and recognised as threads")


def main() -> None:
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch) / "profile"
        root.mkdir()
        hub_checks(root)
        kaggle_checks(root)
        if os.environ.get("AIGYM_LIVE_HUB") == "1":
            live(root)
    print(f"{checks} source network checks passed")


if __name__ == "__main__":
    main()
