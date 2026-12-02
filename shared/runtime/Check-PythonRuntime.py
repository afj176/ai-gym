"""Verify a Python runtime against the requested device without opening a model or dataset."""
import argparse
import json
import os
from pathlib import Path

from PythonCompute import dtype_for, graphics_api, match_key, memory_bytes, optimizer_options, resolve

os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--backend", choices=("cpu", "cuda", "xpu", "rocm", "mps"), required=True)
    parser.add_argument("--gpu")
    parser.add_argument("--allow-sole-device", action="store_true")
    parser.add_argument("--training", action="store_true")
    parser.add_argument("--packed", action="store_true")
    parser.add_argument("--result", type=Path, required=True)
    args = parser.parse_args()
    try:
        if args.training and args.backend == "rocm":
            os.environ["TORCH_BLAS_PREFER_HIPBLASLT"] = "0"
        import torch
        from transformers import AutoModelForCausalLM, AutoTokenizer
        if args.training:
            from peft import get_peft_model
        if args.packed:
            import gptqmodel
            import optimum.gptq
            from packaging.version import Version
            if Version(gptqmodel.__version__) != Version("7.0.0"):
                raise ValueError("The packed runtime needs GPT-QModel 7.0.0.")

        requested = args.backend
        if requested != "cpu":
            api = graphics_api(torch, requested)
            names = [api.get_device_name(i) for i in range(api.device_count())] if api and api.is_available() else []
            matches = [i for i, name in enumerate(names) if args.gpu and match_key(name) == match_key(args.gpu)]
            if not matches and args.allow_sole_device and len(names) == 1:
                matches = [0]
            if not names:
                raise ValueError("PyTorch found no GPU for this backend. Check your graphics driver and PyTorch build.")
            if len(matches) != 1:
                raise ValueError("PyTorch could not uniquely match the selected GPU. Reported devices: " + ", ".join(names))
            requested = f"{requested}:{matches[0]}"

        device, api, name = resolve(torch, requested)
        dtype = torch.float16 if args.packed and api else dtype_for(torch, api, device)
        print(f"Checking token embedding on {name}…", flush=True)
        tokens = torch.tensor([[1, 4, 8, 5, 3, 12, 2, 1, 4, 8, 5]], device=device)
        table = torch.ones((32, 32), device=device, dtype=dtype)
        if torch.nn.functional.embedding(tokens, table).sum().item() != 352:
            raise ValueError("The token embedding check returned an unexpected value.")
        if args.training:
            weights = torch.nn.Parameter(torch.ones((16, 16), device=device, dtype=torch.float32))
            optimizer = torch.optim.AdamW([weights], **optimizer_options(requested))
            (weights.to(dtype) @ weights.to(dtype)).float().square().mean().backward()
            optimizer.step()
            if not torch.isfinite(weights).all().item():
                raise ValueError("The training compute check returned non-finite weights.")
        else:
            values = torch.ones((16, 16), device=device, dtype=dtype)
            if (values @ values)[0, 0].item() != 16:
                raise ValueError("The inference compute check returned an unexpected value.")
        free, total = memory_bytes(api, device)
        result = {"Device": requested, "DeviceName": name, "FreeBytes": free, "TotalBytes": total, "Error": None}
    except Exception as error:
        result = {"Error": f"{type(error).__name__}: {error}"[:1200]}
    args.result.write_text(json.dumps(result), encoding="utf-8")
    if result["Error"]:
        print(result["Error"], flush=True)
        raise SystemExit(1)


if __name__ == "__main__":
    main()
