"""Device names shared by serving, setup probes and retained training runs."""
import contextlib
import re


class MpsApi:
    """Apple's Metal GPU (PyTorch "mps") behind the same calls the CUDA, XPU and ROCm namespaces offer."""

    def __init__(self, torch):
        self.torch = torch
        self.peak = 0

    def is_available(self):
        backend = getattr(getattr(self.torch, "backends", None), "mps", None)
        return bool(backend and backend.is_available())

    def device_count(self):
        return 1 if self.is_available() else 0

    def current_device(self):
        return 0

    def get_device_name(self, ordinal=0):
        return "Apple GPU (Metal)"

    def device(self, device):
        return contextlib.nullcontext()

    def is_bf16_supported(self):
        try:
            self.torch.ones(1, dtype=self.torch.bfloat16, device="mps")
            return True
        except (RuntimeError, TypeError):
            return False

    def mem_get_info(self, device=None):
        # Unified memory: what Metal recommends for this process, less what PyTorch holds.
        total = int(self.torch.mps.recommended_max_memory())
        return max(0, total - int(self.torch.mps.driver_allocated_memory())), total

    def manual_seed(self, seed):
        self.torch.mps.manual_seed(seed)

    def manual_seed_all(self, seed):
        self.torch.mps.manual_seed(seed)

    def get_rng_state(self, device=None):
        return self.torch.mps.get_rng_state()

    def get_rng_state_all(self):
        return [self.torch.mps.get_rng_state()]

    def set_rng_state(self, state, device=None):
        self.torch.mps.set_rng_state(state)

    def set_rng_state_all(self, states):
        self.torch.mps.set_rng_state(states[0])

    def reset_peak_memory_stats(self, device=None):
        self.peak = int(self.torch.mps.current_allocated_memory())

    def memory_allocated(self, device=None):
        now = int(self.torch.mps.current_allocated_memory())
        self.peak = max(self.peak, now)
        return now

    def max_memory_allocated(self, device=None):
        return max(self.peak, self.memory_allocated(device))


def family(device):
    return device.split(":", 1)[0]


def graphics_api(torch, backend, legacy_cuda=False):
    if backend == "xpu":
        return getattr(torch, "xpu", None)
    if backend == "mps":
        return MpsApi(torch)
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
    if not re.fullmatch(r"(?:cuda|xpu|rocm|mps)(?::(?:0|[1-9][0-9]?))?", requested):
        raise ValueError("Invalid Python compute device.")
    backend = family(requested)
    api = graphics_api(torch, backend, legacy_cuda=requested == "cuda")
    label = {"cuda": "NVIDIA CUDA", "xpu": "Intel XPU", "rocm": "AMD ROCm", "mps": "Apple Metal (MPS)"}[backend]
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
