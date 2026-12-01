"""Device names shared by serving, setup probes and retained training runs."""
import re


def family(device):
    return device.split(":", 1)[0]


def graphics_api(torch, backend, legacy_cuda=False):
    if backend == "xpu":
        return getattr(torch, "xpu", None)
    if backend == "rocm" and getattr(torch.version, "hip", None):
        return torch.cuda
    if backend == "cuda" and (legacy_cuda or not getattr(torch.version, "hip", None)):
        return torch.cuda
    return None


def match_key(name):
    name = re.sub(r"\((?:r|tm)\)|[®™]", "", name, flags=re.I)
    name = re.sub(r"^(?:AMD|Advanced Micro Devices, Inc\.)\s+", "", name.strip(), flags=re.I)
    return "".join(char.lower() for char in name if char.isalnum())


def resolve(torch, requested, expected_name=None):
    if requested == "cpu":
        return "cpu", None, "CPU"
    if not re.fullmatch(r"(?:cuda|xpu|rocm)(?::(?:0|[1-9][0-9]?))?", requested):
        raise ValueError("Invalid Python compute device.")
    backend = family(requested)
    api = graphics_api(torch, backend, legacy_cuda=requested == "cuda")
    label = {"cuda": "NVIDIA CUDA", "xpu": "Intel XPU", "rocm": "AMD ROCm"}[backend]
    if api is None or not api.is_available():
        raise ValueError(f"{label} is unavailable in this Python environment. Check the GPU driver and PyTorch build.")
    ordinal = int(requested.split(":", 1)[1]) if ":" in requested else api.current_device()
    if ordinal >= api.device_count():
        raise ValueError(f"The recorded {label} device is unavailable.")
    name = api.get_device_name(ordinal)
    if expected_name and match_key(name) != match_key(expected_name):
        raise ValueError(f"The recorded GPU was {expected_name}. The Python device now resolves to {name}.")
    # HIP uses the CUDA device namespace in PyTorch.
    device = f"{'cuda' if backend == 'rocm' else backend}:{ordinal}"
    return device, api, name


def dtype_for(torch, api, device):
    if api is None:
        return torch.float32
    with api.device(device):
        return torch.bfloat16 if api.is_bf16_supported() else torch.float16


def memory_bytes(api, device):
    if api is None:
        return None, None
    try:
        free, total = api.mem_get_info(device)
        # Some integrated drivers return the entire shared heap for both values.
        return (free, total) if 0 <= free < total else (None, None)
    except (AttributeError, NotImplementedError, RuntimeError):
        return None, None


def optimizer_options(device):
    if family(device) == "xpu":
        return {"fused": True}
    if family(device) == "rocm":
        return {"foreach": False, "fused": False}
    return {}
