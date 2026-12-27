#!/usr/bin/env python3
"""Standalone OpenAI-compatible image server for Qwen-Image-2.1-Turbo, run by stable-diffusion.cpp's sd-cli.

Why this exists: Strata's own image route (terminal/serve/images.py) shares one FIFO between chat and image
jobs -- an image job takes the service's turn, so a chat request waits for the image and the other way round
(Strata docs/IMAGES.md, "Sharing the GPU with the text model").  This server runs the image model completely
apart from the chat server: its own port, its own one-job-at-a-time queue, its own GPU pin.  Image jobs never
touch the chat server, and chat never waits for an image.

The sd-cli command, the Turbo schedule, the request checks, the stored-file retention and the flatten
behaviour mirror Strata's terminal/serve/images.py (the same pinned sd-cli build and the model card:
8 steps, CFG 1, euler, Turbo's sigmas, --diffusion-fa, Vulkan VAE tiling).  Differences from Strata's route:
there is no chat engine here, so there is no gpu_policy; a client disconnect does not cancel the job (it
finishes and the response write simply fails); the timing object is called "server" instead of "strata".

Endpoints
  POST /v1/images/generations   OpenAI's shape: prompt, size, n, seed, steps, response_format, background
  GET  /v1/images/files/<name>  a stored image from response_format "url" (the newest keep_files are kept)
  GET  /health                  status JSON: busy/queued, totals, the last job's figures
  GET  /                        the endpoint list

Run:  python image_server.py --config ..\\config\\image-server.yaml    (or image-server.ps1 / .sh)

One sd-cli process per request: the model loads from the page cache each time (a few seconds) and no image
memory stays on the GPU between images.  Qwen-Image-2.1-Turbo is under the Qwen Research License, not Apache
2.0 -- read https://huggingface.co/Qwen/Qwen-Image-2.1-Turbo/blob/main/LICENSE before commercial use.
"""
from __future__ import annotations

import argparse
import base64
import contextlib
import json
import os
import random
import re
import secrets
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import yamlite  # noqa: E402  the repo's stdlib-only YAML reader (configs are YAML now)

# ------------------------------------------------------------------------------- the model's settings
# Qwen-Image-2.1-Turbo's own schedule (model_index.json "sample_sigmas") plus the terminal 0, as Unsloth's card
# passes it to sd-cli; it is an 8-step schedule, so another step count leaves the schedule to sd.cpp
TURBO_SIGMAS = "1.0,0.978453,0.95418,0.926626,0.89508,0.845148,0.704534,0.414568,0.0"
TURBO_STEPS = 8
DEFAULT_MODEL = "qwen-image-2.1-turbo"
SIZE_STEP = 32                     # sd.cpp's Qwen-Image-2.1 docs: dimensions divisible by 32
MIN_SIDE = 256
BACKGROUNDS = ("auto", "opaque", "transparent")
PNG_SIG = b"\x89PNG\r\n\x1a\n"
FLATTEN_ZLIB_LEVEL = 6             # the smallest file of levels 1/3/6, and fast enough
FILE_NAME = re.compile(r"^[0-9a-f]{32}\.png$")
STEP_LINE = re.compile(r"\|\s*(\d+)/(\d+)\s*-")       # sd.cpp's progress bar: "|====    | 3/8 - 14.1s/it"
TIMING = re.compile(r"(get_learned_condition|sampling|decode_first_stage) completed, taking "
                    r"([0-9]+(?:\.[0-9]+)?) ?(ms|s)\b")


class ImageRequestError(ValueError):
    """A request the server refuses (400)."""


class ImageJobFailed(RuntimeError):
    """sd-cli ended without the images (500); the message carries the end of its log."""


# ------------------------------------------------------------------------------- request checks
def parse_size(value, max_side: int) -> tuple[int, int]:
    """OpenAI's size, "1024x1024" (or "auto": 1024x1024) -> (width, height); each side a multiple of 32 from
    256 to max_side."""
    if value is None or value == "auto":
        return 1024, 1024
    if not isinstance(value, str):
        raise ImageRequestError("size: a string WIDTHxHEIGHT, e.g. \"1024x1024\"")
    m = re.fullmatch(r"\s*(\d{2,5})\s*[xX×]\s*(\d{2,5})\s*", value)
    if not m:
        raise ImageRequestError(f"size: WIDTHxHEIGHT, e.g. \"1024x1024\", not {value!r}")
    w, h = int(m.group(1)), int(m.group(2))
    for side in (w, h):
        if side < MIN_SIDE or side > max_side or side % SIZE_STEP:
            raise ImageRequestError(f"size {w}x{h}: each side a multiple of {SIZE_STEP} from {MIN_SIDE} to {max_side}")
    return w, h


def _int_field(req: dict, key: str, lo: int, hi: int, default):
    v = req.get(key)
    if v is None:
        return default
    if isinstance(v, bool) or not isinstance(v, int) or not lo <= v <= hi:
        raise ImageRequestError(f"{key}: a whole number from {lo} to {hi}")
    return v


def parse_request(req: dict, cfg: dict) -> dict:
    """The fields of one /v1/images/generations request, checked.  Unknown OpenAI fields (quality, style, user,
    moderation) are accepted and ignored; an output format other than PNG is refused.  OpenAI's background:
    "transparent" keeps the model's own alpha; "opaque", "auto" or none puts the picture on white (flatten_png)."""
    prompt = req.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        raise ImageRequestError("prompt: a non-empty string")
    if len(prompt) > 16000:
        raise ImageRequestError("prompt: at most 16000 characters")
    if "\0" in prompt:
        raise ImageRequestError("prompt: no NUL characters")
    fmt = req.get("response_format") or "b64_json"
    if fmt not in ("b64_json", "url"):
        raise ImageRequestError("response_format: b64_json or url")
    if req.get("output_format") not in (None, "png"):
        raise ImageRequestError("output_format: only png")
    background = req.get("background") or "auto"
    if background not in BACKGROUNDS:
        raise ImageRequestError("background: transparent, opaque or auto")
    w, h = parse_size(req.get("size"), int(cfg.get("max_side") or 2048))
    n = _int_field(req, "n", 1, int(cfg.get("max_n") or 4), 1)
    steps = _int_field(req, "steps", 1, 100, int(cfg.get("steps") or TURBO_STEPS))
    seed = _int_field(req, "seed", 0, 2 ** 62, None)
    if seed is None:
        seed = random.SystemRandom().randrange(0, 2 ** 31)
    return {"prompt": prompt, "width": w, "height": h, "n": n, "steps": steps, "seed": seed,
            "response_format": fmt, "background": background}


def write_prompt(work: Path, prompt: str) -> Path:
    """The job's prompt as a file for sd-cli's --prompt-file, readable by this user only.  Not on the command
    line: every local account can read a process's arguments.  UTF-8 without newline translation, read back by
    sd-cli as raw bytes, so the prompt is unchanged."""
    path = work / "prompt.txt"
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w",
                   encoding="utf-8", newline="") as f:
        f.write(prompt)
    return path


def sd_cli_args(cfg: dict, job: dict, out_pattern: str, prompt_file: str) -> list[str]:
    """The sd-cli command for one job: the model card's stable-diffusion.cpp command (8 steps, CFG 1, euler,
    Turbo's sigmas, the config's args -- --diffusion-fa, and on Vulkan the VAE tiling), the prompt from
    `prompt_file` (write_prompt), the size, seed and batch count."""
    cmd = [str(cfg["exe"]),
           "--diffusion-model", str(cfg["diffusion_model"]), "--vae", str(cfg["vae"]), "--llm", str(cfg["llm"]),
           "--prompt-file", prompt_file,
           "--steps", str(job["steps"]), "--cfg-scale", "1.0", "--sampling-method", "euler",
           "-W", str(job["width"]), "-H", str(job["height"])]
    if job["steps"] == TURBO_STEPS:
        cmd += ["--sigmas", str(cfg.get("sigmas") or TURBO_SIGMAS)]
    cmd += ["-s", str(job["seed"])]
    if job["n"] > 1:
        cmd += ["-b", str(job["n"])]
    cmd += ["-o", out_pattern]
    cmd += [str(a) for a in (cfg.get("args") or [])]
    return cmd


def parse_device_list(stdout: str) -> list[tuple[int, str]]:
    """(index, name) from sd-cli --list-devices' stdout lines ("Vulkan0<TAB>AMD Radeon RX 7600M XT").  The index
    is the one GGML_VK_VISIBLE_DEVICES / CUDA_VISIBLE_DEVICES / HIP_VISIBLE_DEVICES filter by; the "CPU" line and
    anything malformed are skipped."""
    out = []
    for line in stdout.splitlines():
        m = re.fullmatch(r"\s*([A-Za-z]+)(\d+)\t(.+?)\s*", line)
        if m:
            out.append((int(m.group(2)), m.group(3).strip()))
    return out


def list_devices(exe: str) -> list[tuple[int, str]]:
    """The GPU list sd-cli's backend enumerates, as (index, name) -- the same enumeration the visible-devices
    variables filter.  Run without any visible-devices variable so every card is listed."""
    env = {k: v for k, v in os.environ.items()
           if k not in ("GGML_VK_VISIBLE_DEVICES", "CUDA_VISIBLE_DEVICES", "HIP_VISIBLE_DEVICES")}
    try:
        proc = subprocess.run([str(exe), "--list-devices"], capture_output=True, text=True,
                              errors="replace", timeout=60, env=env)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise SystemExit(f"could not run '{exe} --list-devices' to resolve the GPU name: {e}") from e
    return parse_device_list(proc.stdout)


def _match_gpu(name: str, devices: list[tuple[int, str]]) -> int:
    """The index of the one card `name` identifies -- the launcher's lookup (strata-launch.ps1
    Resolve-GpuSelection): exact match first (case-insensitive, whitespace-normalised), else a unique card whose
    name contains what was asked for ("RX 6950 XT" inside "AMD Radeon RX 6950 XT").  SystemExit listing the
    cards when it matches none or more than one."""
    norm = re.sub(r"\s+", " ", name).strip().lower()

    def clean(s: str) -> str:
        return re.sub(r"\s+", " ", s).strip().lower()

    exact = [d for d in devices if clean(d[1]) == norm]
    if len(exact) == 1:
        return exact[0][0]
    partial = [d for d in devices if norm in clean(d[1])]
    if len(partial) == 1:
        return partial[0][0]
    listing = "\n".join(f"  {i} = {n}" for i, n in devices)
    raise SystemExit(f"GPU name '{name}' did not match exactly one card. Cards this PC has:\n{listing}\n"
                     f"Set gpu to one of these names or to a card number.")


def resolve_gpu(cfg: dict, say=print) -> None:
    """cfg["gpu"]: a card number or a list of card numbers passes straight through; a name (or several,
    comma-separated / a list) is resolved to its index here, the way the launcher resolves the images section's
    gpu.  Resolves in place and logs it; refuses to start when a name matches none or more than one card."""
    gpu = cfg.get("gpu")
    if gpu is None:
        return
    if isinstance(gpu, bool):
        raise SystemExit('gpu: a card number or a GPU name, not a boolean')
    if isinstance(gpu, int):
        return                                        # a card number: straight through
    items = [str(x).strip() for x in gpu] if isinstance(gpu, (list, tuple)) \
        else [p.strip() for p in str(gpu).split(",")]
    items = [i for i in items if i]
    if not items:
        return
    if all(re.fullmatch(r"\d+", i) for i in items):   # numbers (alone or comma-separated): straight through
        nums = [int(i) for i in items]
        cfg["gpu"] = nums[0] if len(nums) == 1 and not isinstance(gpu, (list, tuple)) else nums
        return
    devices = list_devices(cfg["exe"])
    if not devices:
        raise SystemExit(f"could not resolve GPU name(s) {items}: '{cfg['exe']} --list-devices' listed no GPUs. "
                         f"Set gpu to a card number instead of a name.")
    resolved = [_match_gpu(name, devices) for name in items]
    cfg["gpu"] = resolved if isinstance(gpu, (list, tuple)) or len(resolved) > 1 else resolved[0]
    say(f"[image-server] gpu {items} resolved to {cfg['gpu']}")


def _user_env(name: str) -> str:
    """A variable set at the Windows user level, for shells started before it was set (System Properties and
    setx do not reach already-running processes, so a server launched from a stale shell would miss it)."""
    if os.name != "nt" or not name:
        return ""
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as k:
            value, _ = winreg.QueryValueEx(k, name)
        return str(value)
    except OSError:
        return ""


def resolve_api_key(cfg: dict) -> str:
    """The bearer key for /v1/images/*: the config's "api_key", else the environment variable its "api_key_env"
    names (the process environment first, then the Windows user level).  Empty means no auth."""
    key = cfg.get("api_key") or ""
    if not key:
        var = cfg.get("api_key_env") or ""
        key = os.environ.get(var, "") or _user_env(var)
    return key


def image_env(cfg: dict, base: dict | None = None) -> dict:
    """sd-cli's environment: the libraries its backend needs (setup's lib_dirs) first on the search path, the GPU
    to use when the config names one, and the config's own "env"."""
    env = dict(os.environ if base is None else base)
    env.setdefault("GGML_NO_BACKTRACE", "1")   # ggml's backtrace starts gdb: never on a user's machine
    dirs = [str(d) for d in cfg.get("lib_dirs") or [] if Path(d).is_dir()]
    if dirs:
        var = "PATH" if os.name == "nt" else "LD_LIBRARY_PATH"
        env[var] = os.pathsep.join(dirs + ([env[var]] if env.get(var) else []))
    gpu = cfg.get("gpu")
    if gpu is not None:
        var = {"cuda": "CUDA_VISIBLE_DEVICES", "hip": "HIP_VISIBLE_DEVICES",
               "vulkan": "GGML_VK_VISIBLE_DEVICES"}.get(cfg.get("backend"))
        if var:
            # one card is "0"; a list ([0, 1], "0,1") is every one of them, in order
            env[var] = (",".join(str(x).strip() for x in gpu if str(x).strip() != "")
                        if isinstance(gpu, (list, tuple)) else str(gpu))
            if var == "CUDA_VISIBLE_DEVICES":
                env["CUDA_DEVICE_ORDER"] = "PCI_BUS_ID"
    for k, v in (cfg.get("env") or {}).items():
        env[str(k)] = str(v)
    return env


# ------------------------------------------------------------------------------- the model's transparency
# Qwen-Image-2.1's VAE decodes RGBA: the model leaves some backgrounds transparent, with a flat key colour (often
# purple) under alpha 0.  By default the picture is put on white and written as an 8-bit RGB PNG; every chunk
# other than IHDR / IDAT (sd-cli's "parameters" text above all) is copied byte for byte.  background:
# "transparent" keeps sd-cli's PNG unchanged.  The decode is pure stdlib (zlib + the PNG filters undone row by
# row); with Pillow installed the pixels come from it instead, which is much faster on large pictures.


def _png_chunks(data: bytes) -> list[tuple[bytes, bytes]]:
    """[(type, the whole chunk's bytes)] of a PNG; ValueError on anything malformed."""
    if data[:8] != PNG_SIG:
        raise ValueError("not a PNG")
    out, i = [], 8
    while i < len(data):
        if i + 12 > len(data):
            raise ValueError("truncated chunk")
        n = struct.unpack(">I", data[i:i + 4])[0]
        end = i + 12 + n
        if end > len(data):
            raise ValueError("truncated chunk")
        t = data[i + 4:i + 8]
        if struct.unpack(">I", data[end - 4:end])[0] != zlib.crc32(data[i + 4:end - 4]) & 0xFFFFFFFF:
            raise ValueError(f"bad CRC in {t!r}")
        out.append((t, data[i:end]))
        i = end
        if t == b"IEND":
            break
    if not out or out[0][0] != b"IHDR" or out[-1][0] != b"IEND":
        raise ValueError("no IHDR / IEND")
    return out


def _rgba_flat(data: bytes, w: int, h: int, cs) -> bytes:
    """The RGBA pixels as flat bytes (w*h*4, row-major).  Pillow when it imports, else zlib + the PNG filters
    undone row by row (Average / Paeth rows go pixel by pixel)."""
    try:
        import io
        from PIL import Image
        with Image.open(io.BytesIO(data)) as im:
            im = im.convert("RGBA")
            if im.size == (w, h):
                return im.tobytes()
    except Exception:                       # noqa: BLE001 - a missing or broken Pillow: the fallback below
        pass
    raw = zlib.decompress(b"".join(c[8:-4] for t, c in cs if t == b"IDAT"))
    stride = w * 4
    if len(raw) != h * (1 + stride):
        raise ValueError("IDAT size")
    out = bytearray(h * stride)
    prev = bytearray(stride)
    pos = 0
    for y in range(h):
        f = raw[pos]
        pos += 1
        line = bytearray(raw[pos:pos + stride])
        pos += stride
        if f == 1:
            for x in range(4, stride):
                line[x] = (line[x] + line[x - 4]) & 255
        elif f == 2:
            for x in range(stride):
                line[x] = (line[x] + prev[x]) & 255
        elif f == 3:
            for x in range(stride):
                a = line[x - 4] if x >= 4 else 0
                line[x] = (line[x] + ((a + prev[x]) >> 1)) & 255
        elif f == 4:
            for x in range(stride):
                a = line[x - 4] if x >= 4 else 0
                b = prev[x]
                c = prev[x - 4] if x >= 4 else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[x] = (line[x] + pr) & 255
        elif f != 0:
            raise ValueError(f"PNG filter {f}")
        out[y * stride:(y + 1) * stride] = line
        prev = line
    return bytes(out)


def png_has_alpha(data: bytes) -> bool:
    """An alpha channel by the IHDR's colour type (4 grey + alpha, 6 RGBA); False for anything unreadable."""
    return len(data) > 25 and data[:8] == PNG_SIG and data[12:16] == b"IHDR" and data[25] in (4, 6)


def flatten_png(data: bytes) -> bytes:
    """An 8-bit RGBA PNG -> the same picture on white as an 8-bit RGB PNG (round(rgb * a + 255 * (1 - a))),
    every chunk other than IHDR / IDAT copied byte for byte.  Any other PNG comes back unchanged.  Raises on a
    malformed PNG (the caller then keeps the original)."""
    cs = _png_chunks(data)
    w, h, depth, ctype, comp, filt, inter = struct.unpack(">IIBBBBB", cs[0][1][8:21])
    if ctype != 6 or depth != 8:
        return data                                   # RGB (or anything else): nothing to flatten
    if comp or filt or inter:
        raise ValueError("unsupported PNG layout")
    rgba = _rgba_flat(data, w, h, cs)
    out = bytearray()
    stride = w * 4
    for y in range(h):
        out.append(0)                                 # filter 0 rows
        base = y * stride
        for x in range(0, stride, 4):
            a = rgba[base + x + 3]
            inv = 255 - a
            out.append((rgba[base + x] * a + 255 * inv + 127) // 255)
            out.append((rgba[base + x + 1] * a + 255 * inv + 127) // 255)
            out.append((rgba[base + x + 2] * a + 255 * inv + 127) // 255)

    def chunk(t: bytes, d: bytes) -> bytes:
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)

    res, idat_done = bytearray(PNG_SIG), False
    for t, c in cs:
        if t == b"IHDR":
            res += chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
        elif t == b"IDAT":
            if not idat_done:
                res += chunk(b"IDAT", zlib.compress(bytes(out), FLATTEN_ZLIB_LEVEL))
                idat_done = True
        else:
            res += c                                  # tEXt "parameters", IEND, ...: byte for byte
    return bytes(res)


def log_figures(log: str) -> dict:
    """The job's stage times from sd-cli's log: text_encode_ms, sampling_s, vae_decode_s (the last of each line;
    the "N ms" form is read as well as the seconds form)."""
    out = {}
    for stage, num, unit in TIMING.findall(log):
        secs = float(num) / 1000 if unit == "ms" else float(num)
        key, val = {"get_learned_condition": ("text_encode_ms", secs * 1000),
                    "sampling": ("sampling_s", secs),
                    "decode_first_stage": ("vae_decode_s", secs)}[stage]
        out[key] = round(val, 3)
    return out


# ------------------------------------------------------------------------------- the server
class ImageServer:
    """One sd-cli process per request, one request at a time (its own lock -- nothing to do with the chat
    server's FIFO).  Mirrors Strata's serve/images.py ImageGen, minus the chat-engine policies."""

    def __init__(self, cfg: dict, say=print):
        self.cfg = dict(cfg)
        self.model = self.cfg.get("model_name") or DEFAULT_MODEL
        out = self.cfg.get("out_dir")
        self.dir = Path(out) if out else Path(tempfile.mkdtemp(prefix="strata-images-standalone-"))
        self.dir.mkdir(parents=True, exist_ok=True)
        self.keep_files = int(self.cfg.get("keep_files") or 64)
        self.lock = threading.Lock()              # one sd-cli at a time
        self.totals = {"images": 0, "jobs": 0, "seconds": 0.0, "failed": 0}
        self.last = None                          # the last job's figures (/health)
        self.progress = None                      # (step, steps) of the running job
        self._say = say

    def missing(self) -> list[str]:
        return [self.cfg[k] for k in ("exe", "diffusion_model", "vae", "llm") if not Path(self.cfg[k]).exists()]

    def _prune(self) -> None:
        """Keep the newest keep_files PNGs of response_format url (the oldest go)."""
        files = sorted((p for p in self.dir.glob("*.png") if FILE_NAME.match(p.name)),
                       key=lambda p: p.stat().st_mtime)
        for p in files[:max(0, len(files) - self.keep_files)]:
            with contextlib.suppress(OSError):
                p.unlink()

    def file(self, name: str) -> Path | None:
        """A stored image (response_format url) by its name, or None."""
        if not FILE_NAME.match(name or ""):
            return None
        p = self.dir / name
        return p if p.is_file() else None

    def run(self, job: dict) -> tuple[list[bytes], dict]:
        """Run sd-cli for `job` (parse_request's dict) -> (the PNG files' bytes in order, figures).
        ImageJobFailed when sd-cli fails, times out or writes no image."""
        work = Path(tempfile.mkdtemp(prefix="job-", dir=self.dir))
        pattern = str(work / "img_%d.png")
        try:
            cmd = sd_cli_args(self.cfg, job, pattern, str(write_prompt(work, job["prompt"])))
        except BaseException:                       # the prompt file was not made: nothing else is in the folder yet
            for p in work.iterdir():
                with contextlib.suppress(OSError):
                    p.unlink()
            with contextlib.suppress(OSError):
                work.rmdir()
            raise
        timeout = float(self.cfg.get("timeout_s") or 900)
        logf = work / "sd-cli.log"
        t0 = time.monotonic()
        self.progress = (0, job["steps"])
        why = None
        with self.lock:
            with open(logf, "w", encoding="utf-8", errors="replace") as lf:
                try:
                    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                            stdin=subprocess.DEVNULL, env=image_env(self.cfg),
                                            cwd=str(work), text=True, errors="replace", bufsize=1)
                except OSError as e:
                    raise ImageJobFailed(f"sd-cli did not start ({cmd[0]}): {e}") from e

                def pump():
                    for line in proc.stdout:
                        lf.write(line)
                        m = STEP_LINE.search(line)
                        if m:
                            self.progress = (int(m.group(1)), int(m.group(2)))

                reader = threading.Thread(target=pump, daemon=True)
                reader.start()
                while proc.poll() is None:
                    if time.monotonic() - t0 > timeout:
                        why = f"it ran past timeout_s ({timeout:g} s)"
                        proc.kill()
                        break
                    time.sleep(0.2)
                with contextlib.suppress(subprocess.TimeoutExpired):
                    proc.wait(timeout=30)
                reader.join(timeout=10)
        secs = time.monotonic() - t0
        self.progress = None
        log = logf.read_text(encoding="utf-8", errors="replace")
        outs = [work / f"img_{i}.png" for i in range(job["n"])]
        try:
            if why or proc.returncode != 0 or not all(p.is_file() for p in outs):
                self.totals["failed"] += 1
                tail = "\n".join(log.strip().splitlines()[-12:])
                what = why or (f"sd-cli exited with code {proc.returncode}" if proc.returncode
                               else "sd-cli wrote no image")
                self._say(f"image job failed: {what}\n{tail}")
                raise ImageJobFailed(f"{what}; the end of its log:\n{tail}")
            images = [p.read_bytes() for p in outs]
        finally:
            for p in work.iterdir():
                with contextlib.suppress(OSError):
                    p.unlink()
            with contextlib.suppress(OSError):
                work.rmdir()
        figures = {"seconds": round(secs, 2), "steps": job["steps"], "n": job["n"],
                   "size": f"{job['width']}x{job['height']}", "seed": job["seed"],
                   "backend": self.cfg.get("backend"), "quant": self.cfg.get("quant")}
        figures.update(log_figures(log))
        if self.cfg.get("flatten", True) and job.get("background", "auto") != "transparent":
            t1 = time.monotonic()
            flat = [self._flatten(png) for png in images]
            images = [png for png, _ in flat]
            job["alpha_kept"] = any(kept for _, kept in flat)   # a picture went out with its alpha after all
            figures["flatten_s"] = round(time.monotonic() - t1, 3)
        self.totals["jobs"] += 1
        self.totals["images"] += job["n"]
        self.totals["seconds"] += secs
        self.last = figures
        return images, figures

    def _flatten(self, png: bytes) -> tuple[bytes, bool]:
        """flatten_png, never failing the request -> (the picture, whether it still has an alpha channel).  On
        any error the picture goes out as sd-cli wrote it."""
        try:
            out = flatten_png(png)
            return out, png_has_alpha(out)
        except Exception as e:                      # noqa: BLE001 - a malformed PNG, ...: the original picture
            self._say(f"image: the picture keeps its transparency (it could not be put on white: {e})")
            return png, png_has_alpha(png)

    def store(self, data: bytes) -> str:
        """Keep one PNG for response_format url -> its file name (32 random hex digits: the name is the access)."""
        name = secrets.token_hex(16) + ".png"
        (self.dir / name).write_bytes(data)
        self._prune()
        return name

    def response(self, images: list[bytes], job: dict, figures: dict, base_url: str) -> dict:
        data = []
        for i, png in enumerate(images):
            item = {"revised_prompt": job["prompt"], "seed": job["seed"] + i}
            if job["response_format"] == "url":
                item["url"] = f"{base_url}/v1/images/files/{self.store(png)}"
            else:
                item["b64_json"] = base64.b64encode(png).decode("ascii")
            data.append(item)
        return {"created": int(time.time()), "data": data, "model": self.model,
                "output_format": "png", "size": f"{job['width']}x{job['height']}", "server": figures,
                "background": "transparent" if job.get("background") == "transparent" or job.get("alpha_kept")
                else "opaque"}

    def status(self) -> dict:
        out = {"enabled": True, "model": self.model, "backend": self.cfg.get("backend"),
                "quant": self.cfg.get("quant"), "gpu": self.cfg.get("gpu"), **self.totals}
        if self.progress:
            out["step"], out["steps"] = self.progress
        if self.last:
            out["last"] = self.last
        return out


# ------------------------------------------------------------------------------- HTTP
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "StrataImageServer/1.0"

    def log_message(self, fmt, *args):              # the job lines are the interesting output
        pass

    def _authorized(self) -> bool:
        key = getattr(self.server, "api_key", "")
        if not key:
            return True
        return self.headers.get("Authorization", "") == f"Bearer {key}"

    def _send(self, status: int, body: bytes, ctype: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _json(self, status: int, obj) -> None:
        self._send(status, json.dumps(obj).encode("utf-8"), "application/json")

    def _body(self) -> bytes:
        try:
            n = int(self.headers.get("Content-Length", 0))
        except ValueError:
            n = 0
        return self.rfile.read(n) if n > 0 else b""

    def do_GET(self):
        gen: ImageServer = self.server.gen          # noqa: F821 - set in main()
        path = self.path.split("?", 1)[0]
        if path == "/health":
            self._json(200, gen.status())
        elif path == "/":
            self._json(200, {"endpoints": ["POST /v1/images/generations", "GET /v1/images/files/<name>",
                                           "GET /health"]})
        elif path.startswith("/v1/images/files/"):
            if not self._authorized():
                self._json(401, {"error": {"message": "missing or wrong API key"}})
                return
            p = gen.file(path[len("/v1/images/files/"):])
            if p is None:
                self._json(404, {"error": {"message": "no such image"}})
                return
            self._send(200, p.read_bytes(), "image/png")
        else:
            self._json(404, {"error": {"message": f"no route for GET {path}"}})

    def do_POST(self):
        gen: ImageServer = self.server.gen          # noqa: F821
        path = self.path.split("?", 1)[0]
        if path != "/v1/images/generations":
            self._json(404, {"error": {"message": f"no route for POST {path}"}})
            return
        if not self._authorized():
            self._json(401, {"error": {"message": "missing or wrong API key"}})
            return
        try:
            req = json.loads(self._body() or b"{}")
        except ValueError:
            self._json(400, {"error": {"message": "the body is not JSON"}})
            return
        if not isinstance(req, dict):
            self._json(400, {"error": {"message": "the body is not a JSON object"}})
            return
        try:
            job = parse_request(req, gen.cfg)
        except ImageRequestError as e:
            self._json(400, {"error": {"type": "invalid_request_error", "message": str(e)}})
            return
        print(f"[image-server] image: {job['width']}x{job['height']}, n={job['n']}, {job['steps']} steps, "
              f"seed {job['seed']}", flush=True)
        try:
            images, figures = gen.run(job)
        except ImageJobFailed as e:
            self._json(500, {"error": {"type": "server_error", "code": "image_generation_failed",
                                       "message": str(e)}})
            return
        host = self.headers.get("Host") or f"{self.server.server_address[0]}:{self.server.server_address[1]}"
        base = f"{'https' if (self.headers.get('X-Forwarded-Proto') or '').lower() == 'https' else 'http'}://{host}"
        self._json(200, gen.response(images, job, figures, base))
        print(f"[image-server] image done in {figures['seconds']:.1f} s", flush=True)


# ------------------------------------------------------------------------------- entry point
def load_config(path: str) -> dict:
    p = Path(path)
    if not p.is_file():
        raise SystemExit(f"no config at {p} (copy config/image-server.example.yaml and fill it in)")
    try:
        cfg = yamlite.load(p)
    except Exception as e:
        raise SystemExit(f"{p} is not valid YAML: {e}") from e
    if not isinstance(cfg, dict):
        raise SystemExit(f"{p} must hold a YAML mapping")
    return cfg


def pid_file(cfg: dict) -> Path:
    out = cfg.get("pid_file")
    if out:
        return Path(out)
    return Path(tempfile.gettempdir()) / "strata-image-server" / f"{cfg.get('port') or 18082}.pid"


class QuietThreadingHTTPServer(ThreadingHTTPServer):
    # A client that vanishes while its keep-alive connection is still open —
    # its process exits, the OS resets the socket — surfaces as
    # ConnectionResetError or BrokenPipeError in the handler thread, either
    # while waiting for the next request line or while writing a finished
    # job's response back. That is ordinary client-disconnect noise, not a
    # server fault: stay quiet about it. Everything else still prints.
    def handle_error(self, request, client_address):
        exc = sys.exc_info()[1]
        if isinstance(exc, (ConnectionResetError, BrokenPipeError)):
            return
        super().handle_error(request, client_address)


def main(argv=None) -> int:
    default_cfg = Path(__file__).resolve().parent.parent / "config" / "image-server.yaml"
    ap = argparse.ArgumentParser(description="Standalone Qwen-Image image server (sd-cli), apart from the "
                                             "Strata chat server")
    ap.add_argument("--config", default=os.environ.get("IMAGE_SERVER_CONFIG") or str(default_cfg),
                    help="the YAML config (default: IMAGE_SERVER_CONFIG, else ../config/image-server.yaml)")
    args = ap.parse_args(argv)
    cfg = load_config(args.config)

    problems = [str(cfg[k]) for k in ("exe", "diffusion_model", "vae", "llm")
                if not Path(cfg.get(k) or "").exists()]
    if problems:
        for m in problems:
            print(f"[image-server] missing file: {m}", file=sys.stderr, flush=True)
        return 1
    resolve_gpu(cfg)                       # names -> card numbers, in place (sd-cli --list-devices)

    gen = ImageServer(cfg)
    api_key = resolve_api_key(cfg)
    host = str(cfg.get("host") or "0.0.0.0")
    port = int(cfg.get("port") or 18082)
    try:
        httpd = QuietThreadingHTTPServer((host, port), Handler)
    except OSError as e:
        print(f"[image-server] cannot listen on {host}:{port}: {e}", file=sys.stderr, flush=True)
        return 2
    httpd.gen = gen
    httpd.api_key = api_key
    httpd.daemon_threads = True

    pf = pid_file(cfg)
    try:
        pf.parent.mkdir(parents=True, exist_ok=True)
        pf.write_text(str(os.getpid()), encoding="utf-8")
    except OSError:
        pf = None
    print(f"[image-server] {gen.model} on {cfg.get('backend')} (GPU {cfg.get('gpu')}, quant "
          f"{cfg.get('quant') or '?'}), port {port}, images in {gen.dir}", flush=True)
    print(f"[image-server] ready: http://{host}:{port}/v1/images/generations"
          f"{' (API key required)' if api_key else ''}", flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()
        if pf is not None:
            with contextlib.suppress(OSError):
                pf.unlink()
    return 0


if __name__ == "__main__":
    sys.exit(main())