"""Dataset parity checks for the Linux client: run `python3 linux/tests/dataset_checks.py`.

Every case in shared/fixtures/datasets was produced by the Windows reference; these checks
require byte-identical split, bundle text and hashes, and that Windows-saved files load here.
"""
from __future__ import annotations

import os
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
FIXTURES = HERE.parent.parent / "shared" / "fixtures" / "datasets"

from aigym import datasets, netjson, store  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def main() -> None:
    cases = sorted(p for p in FIXTURES.iterdir() if p.is_dir() and p.name != "invalid")
    check(len(cases) >= 4, "shared dataset fixtures are present")
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        for case in cases:
            expected = netjson.loads((case / "expected.json").read_text(encoding="utf-8"))
            data = datasets.import_jsonl(case / "input.jsonl")
            name = case.name
            check(data.source_hash == expected["sourceHash"], f"{name}: source hash matches Windows")
            check(data.content_hash == expected["contentHash"], f"{name}: content hash matches Windows")
            check(len(data.examples) == expected["examples"] and data.entities == expected["entities"], f"{name}: example and entity counts")
            held = datasets.held_out(data)
            check(sorted(held) == sorted(expected["heldOut"]), f"{name}: held-out entities match Windows")
            train = datasets.bundle_lines(data, held, False)
            evaluation = datasets.bundle_lines(data, held, True)
            check(train.encode() == (case / "train.jsonl").read_bytes(), f"{name}: train.jsonl bytes match Windows")
            check(evaluation.encode() == (case / "evaluation.jsonl").read_bytes(), f"{name}: evaluation.jsonl bytes match Windows")
            saved = datasets.from_json(netjson.loads((case / "dataset.json").read_text(encoding="utf-8")))
            datasets.validate(saved)
            check(saved.examples == data.examples, f"{name}: Windows-saved dataset loads and validates")
            # Indented files use the writer's platform line ending (CRLF from Windows); everything else is identical.
            windows_text = (case / "dataset.json").read_bytes().decode("utf-8").replace(chr(13) + chr(10), chr(10))
            check(netjson.dumps(saved.to_json(), indent=True) == windows_text, f"{name}: saving writes the same JSON Windows writes")
            bundle = datasets.export(data, root / f"bundle-{name}")
            manifest = datasets.verify_bundle(bundle)
            check(manifest["Examples"] == expected["manifestExamples"], f"{name}: manifest provenance matches Windows")
            check(manifest["Files"] == {"TrainSha256": expected["trainSha256"], "EvaluationSha256": expected["evaluationSha256"]}, f"{name}: manifest file hashes match Windows")
        for bad in sorted((FIXTURES / "invalid").glob("*.jsonl")):
            try:
                datasets.import_jsonl(bad)
            except datasets.DatasetError:
                check(True, f"invalid {bad.stem} rejected")
            else:
                raise SystemExit(f"FAIL invalid {bad.stem} was accepted")

        data = datasets.import_jsonl(cases[0] / "input.jsonl")
        datasets.save(root, data)
        (root / "datasets" / "broken.json").write_text("{ not json", encoding="utf-8")
        loaded, skipped = datasets.load(root)
        check([x.id for x in loaded] == [data.id] and [x.file for x in skipped] == ["broken.json"], "unreadable files are skipped with a reason")
        # A verified file is not read again while something holds it, and is read when it changed.
        check(datasets.load(root)[0][0] is loaded[0], "an unchanged saved dataset is not read again")
        file = root / "datasets" / f"{data.id}.json"
        text = file.read_text(encoding="utf-8")
        file.write_text(text.replace('"role": "user"', '"role": "User"', 1), encoding="utf-8")
        os.utime(file, ns=(0, 10**18))  # a clock coarser than these checks would show no change
        check(not datasets.load(root)[0], "a changed saved dataset is read again and refused")
        check("2 GiB" in datasets._bound(), "the saved size bound is 2 GiB")
        file.write_text(text, encoding="utf-8")
        # The streamed reader against json, whatever the size of its pieces.
        plain = datasets.from_json(netjson.loads(text))
        reader = datasets._JsonReader
        try:
            for step in (1, 2, 7, 64):
                datasets._JsonReader = lambda stream, step=step: reader(stream, step)
                check(datasets._read_saved(file) == plain, f"a saved dataset is read the same {step} characters at a time")
            for bad in ("", "[]", "{", text[:-3], text + "x", text.replace('"Name":', '"Name"'), text.replace(",", ",,", 1), text.replace('"Examples": [', '"Examples": [,')):
                file.write_text(bad, encoding="utf-8")
                datasets._verified.clear()
                check(not datasets.load(root)[0], "a damaged saved dataset is skipped")
        finally:
            datasets._JsonReader = reader
        limit, datasets.MAX_SAVED_BYTES = datasets.MAX_SAVED_BYTES, 100
        file.unlink()
        try:
            datasets.save(root, data)
            check(False, "a dataset over the saved size bound is refused")
        except datasets.DatasetError as error:
            check("size bound. Keep fewer conversations." in str(error) and sorted(p.name for p in file.parent.iterdir()) == ["broken.json"],
                  "a dataset over the saved size bound is refused and leaves nothing behind")
        datasets.MAX_SAVED_BYTES = limit
        limit, datasets.MAX_EXAMPLES = datasets.MAX_EXAMPLES, 2
        try:
            datasets.import_jsonl(cases[0] / "input.jsonl")
            check(False, "too many examples are refused")
        except datasets.DatasetError as error:
            check(str(error) == "Use at most 2 examples.", "too many examples are refused")
        datasets.MAX_EXAMPLES = limit
        try:
            datasets.export(data, root / f"bundle-{cases[0].name}")
        except datasets.DatasetError:
            check(True, "existing bundle cannot be overwritten")
        check(not list(root.glob(".aigym-*")), "export staging cleaned")
        check(store.sha256_hex("abc") == "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD", "hash is upper-case SHA-256")
    print(f"{checks} dataset checks passed")


if __name__ == "__main__":
    main()
