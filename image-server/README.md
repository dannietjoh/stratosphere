# Standalone image server (Qwen-Image-2.1-Turbo)

A small OpenAI-compatible HTTP server that runs the image model **completely apart from the Strata chat
server**: its own port, its own one-job-at-a-time queue, its own GPU pin. Image jobs never take the chat
server's turn, and chat never waits for an image.

## Why

Strata's own image route (`POST /v1/images/generations` inside `strata launch`) shares one FIFO between chat
and image jobs — an image job takes the service's turn, so a chat request waits for the image and the other
way round (Strata `docs/IMAGES.md`, "Sharing the GPU with the text model"). With the image model on a
different GPU that serialization is pure overhead: it blocks chat for minutes and makes monitors look stale.
This server removes the coupling entirely. There is no chat engine here, so there is also no `gpu_policy`
(keep/shrink/unload) — the chat server is simply never involved.

Everything about the generation itself mirrors Strata's route: the same pinned `sd-cli` (stable-diffusion.cpp)
build, the same three model files, the same model card (8 steps, CFG 1, euler, Turbo's sigmas,
`--diffusion-fa`, and on Vulkan `--vae-tiling --vae-tile-overlap 0.25`), the same request checks, the same
stored-file retention, and the same flatten-to-white behaviour.

## Running it

```powershell
.\image-server\image-server.ps1                    # foreground, default config ..\config\image-server.yaml
.\image-server\image-server.ps1 -Stop              # stop the running server
.\image-server\image-server.ps1 -Config ..\config\other.yaml -Python C:\path\to\python.exe
```

```sh
./image-server/image-server.sh                     # foreground
./image-server/image-server.sh --stop
```

Python is resolved in this order: `-Python`, the config's `python` key, `python` on PATH, `py -3`.
The server writes its PID to `%TEMP%\strata-image-server\<port>.pid` (or `pid_file` in the config) so `-Stop`
can find it. One request runs at a time; the model loads from the page cache each time (a few seconds) and no
image memory stays on the GPU between images — same as Strata's route.

## Config (`config/image-server.yaml`)

| Key | Meaning |
| --- | --- |
| `port`, `host` | Where to listen (default `18082`, `0.0.0.0`). 18080 is the chat server and 18081 the small chat model's port — the image server keeps 18082, clear of both. |
| `exe` | The `sd-cli` executable (Strata's setup builds it into `engine-image/`). |
| `backend` | `vulkan` / `cuda` / `hip` / `cpu` — passed to sd-cli's backend selection via its env. |
| `gpu` | A card number, a list of card numbers, or a GPU **name** (or several, comma-separated / a list). Names are resolved to indices at startup from `sd-cli --list-devices` — exact match first (case-insensitive, whitespace-normalised), else a unique card whose name contains what was asked for — and the resolution is logged; the server refuses to start if a name matches none or more than one card. The index is what `GGML_VK_VISIBLE_DEVICES` / `CUDA_VISIBLE_DEVICES` / `HIP_VISIBLE_DEVICES` filter by. On the dev PC: `AMD Radeon RX 7600M XT` (or just `RX 7600M XT`) → 0, `RX 6950 XT` → 1. |
| `diffusion_model`, `vae`, `llm` | The three model files (Strata's `models/qwen-image-2.1-turbo/`). |
| `args` | Extra fixed sd-cli arguments (the model card's: `--diffusion-fa`, Vulkan VAE tiling). |
| `sigmas` | Override Turbo's sigma schedule (default: the 8-step one from the model card). |
| `max_n`, `max_side`, `steps` | Request limits and the default step count. |
| `timeout_s` | One job's wall-clock limit before sd-cli is killed (default 900). |
| `keep_files` | How many `response_format: url` PNGs to keep (default 64, oldest go). |
| `out_dir` | Where stored images and job folders live (default: a temp folder). |
| `flatten` | `false` skips the put-on-white step (images keep the model's transparency). |
| `api_key` / `api_key_env` | Optional bearer auth for `/v1/images/*` (`/health` and `/` stay open). `api_key_env` names an environment variable, read from the process environment first and then from the Windows user level — so a server launched from a stale shell still finds a variable set with `setx` or System Properties. |
| `python` | The interpreter to run, when it is not on PATH. |

## Endpoints

```sh
curl http://127.0.0.1:18082/v1/images/generations -H "Content-Type: application/json" ^
  -d "{\"prompt\": \"a gritty hooded hero on a mossy path\", \"size\": \"1536x864\", \"seed\": 42}"
```

| Route | Meaning |
| --- | --- |
| `POST /v1/images/generations` | OpenAI's shape: `prompt`, `size` (`WIDTHxHEIGHT`, sides multiples of 32, 256–`max_side`), `n` (1–`max_n`), `seed`, `steps`, `response_format` (`b64_json` default, or `url`), `background` (`auto`/`opaque`/`transparent`). The answer carries `data[].seed` and a `server` object (seconds, steps, backend, stage times, `flatten_s`). |
| `GET /v1/images/files/<name>` | A stored image from `response_format: url` (the newest `keep_files` are kept). |
| `GET /health` | Status JSON: `busy`/`queued`, totals, progress step, the last job's figures. |

## Flattening (the put-on-white step)

Qwen-Image-2.1's VAE decodes RGBA and sometimes leaves backgrounds transparent. Strata's route puts the
picture on white as an 8-bit RGB PNG; this server does the same with **pure stdlib** (zlib + the PNG filters
undone row by row), copying every other chunk (sd-cli's `parameters` text included) byte for byte. With
Pillow installed the pixel decode uses it instead — much faster on large pictures. `"flatten": false` or
`"background": "transparent"` skip the step.

## Differences from Strata's route

- No chat engine, so no `gpu_policy` (keep/shrink/unload) — nothing to give back, nothing to block.
- A client disconnect does not cancel the job (it finishes; the response write fails).
- The timing object in the answer is `server`, not `strata`.
- Strata's optional DiT-runner / noise / VAE-decoder `--model-args` are not wired up (this runs the plain
  pinned sd-cli build); add them via `args` if a build has them.

## Tests

```sh
python tests/image_server.tests.py        # the Python suite, standalone
powershell -File tests/run-tests.ps1      # the repo runner (Pester; includes this suite and yamlite's via wrappers)
```

## License

Qwen-Image-2.1-Turbo is under the **Qwen Research License** (not Apache 2.0): read
https://huggingface.co/Qwen/Qwen-Image-2.1-Turbo/blob/main/LICENSE before commercial use.