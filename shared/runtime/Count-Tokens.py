"""Count the tokens of each conversation the way Train-LocalAdapter.py does, with a local base model's tokenizer.

Usage: Count-Tokens.py --base <folder> --input <conversations.jsonl> --output <counts.json>
Each input line is {"messages":[{"role","content"[,"weight"]}]}. The output is {"counts":[n, ...]} in input order.
Offline only: no Hub access and no repository code is run.
"""
import argparse
import json
import os
import sys
from collections.abc import Mapping
from pathlib import Path

os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        from transformers import AutoTokenizer
        base = args.base.resolve()
        if not (base / "config.json").is_file() and not (base / "tokenizer_config.json").is_file():
            raise ValueError("Choose a local Transformers base model folder, not GGUF weights.")
        tokenizer = AutoTokenizer.from_pretrained(base, local_files_only=True, trust_remote_code=False)
        if not tokenizer.chat_template:
            raise ValueError("This base model's tokenizer has no chat template, so its token counts would not match training.")
        counts = []
        for line in args.input.read_text(encoding="utf-8-sig").splitlines():
            if not line.strip():
                continue
            messages = [dict(role=m["role"], content=m["content"]) for m in json.loads(line)["messages"]]
            tokens = tokenizer.apply_chat_template(messages, tokenize=True, add_generation_prompt=False)
            if isinstance(tokens, Mapping):
                tokens = tokens["input_ids"]
            counts.append(len(tokens))
        temp = args.output.with_name(args.output.name + ".tmp")
        temp.write_text(json.dumps({"counts": counts}), encoding="utf-8")
        os.replace(temp, args.output)
        return 0
    except Exception as error:  # The app shows this line to the user.
        print(f"{type(error).__name__}: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
