# Stratosphere

Repository for launching and managing local Strata model instances.

## Scripts

| Script | Description |
|--------|-------------|
| `strata-launch.ps1` | Launches a Strata model with all parameters sourced from a YAML config file passed as an argument (absolute path). |
| `strata-launch.sh` | Bash equivalent of `strata-launch.ps1` for Linux, macOS and WSL. |

## Usage

1. Create a YAML config file in `D:\Strata\config` (use `config.example.yaml` as a template), e.g. `D:\Strata\config\q2_0.yaml`. JSON configs are still accepted — JSON is a subset of the YAML this repo reads — but new configs are YAML.
2. Run the script, passing the absolute path to the config file as an argument:

   ```powershell
   .\strata-launch.ps1 D:\Strata\config\q2_0.yaml
   ```

   The config path must be absolute — the script uses it as-is, with no
   config-directory fallback.

   An optional `-Console` switch can be passed to force `noTui` off — i.e., run
   with the TUI even when the config sets `noTui` to true:

   ```powershell
   .\strata-launch.ps1 D:\Strata\config\q2_0.yaml -Console
   ```

   Two further switches tune the [engine-package switching](#engine-package-switching):
   `-DryRun` prints the launch plan — including what a swap would do if a launch
   failed the GPU check — without moving anything or launching, and
   `-NoEngineSwap` skips the repair entirely:

   ```powershell
   .\strata-launch.ps1 D:\Strata\config\q2_0.yaml -DryRun
   ```

The script loads all launch parameters from the config file and invokes, for example:

```powershell
strata launch --model q2_0 --context 256k --access lan --listen 192.168.1.23 --port 8080 --api-key-env STRATA_API_KEY --save-preset q2_0 --no-tui --yes --gpu 0
```

### Bash launcher (Linux, macOS, WSL)

`strata-launch.sh` mirrors `strata-launch.ps1` field for field and reads the same
config files. It requires `bash`, `python3` (for YAML config parsing —
`yamlite.py`, a small stdlib-only parser next to the launcher) and the `strata`
CLI on the `PATH`:

```bash
./strata-launch.sh /mnt/d/Strata/config/q2_0.yaml        # absolute path required
./strata-launch.sh /mnt/d/Strata/config/q2_0.yaml --console
```

The config path must be absolute — both launchers use it as-is, with no
config-directory fallback. `--console` is the equivalent
of PowerShell's `-Console` and forces `noTui` off. `--dry-run` and
`--no-engine-swap` are the equivalents of PowerShell's `-DryRun` and
`-NoEngineSwap`.

### Config file parameters

| Parameter | Required | Maps to |
|-----------|----------|---------|
| `model` | Yes | `--model` |
| `context` | Yes | `--context` |
| `family` | No | `--family` |
| `access` | No | `--access` |
| `listen` | No | `--listen` |
| `port` | No | `--port` |
| `apiKey` | No | Exports the key as the `STRATA_API_KEY` environment variable and passes `--api-key-env STRATA_API_KEY` |
| `apiKeyEnv` | No | `--api-key-env <name>` — reads the key from this environment variable |
| `savePreset` | No | `--save-preset` |
| `noTui` | No | `--no-tui` |
| `yes` | No | `--yes` |
| `gpu` | No | `--gpu` — a card number (`"0"`, `"0,1"`) or a GPU name (see [GPU selection](#gpu-selection)) |
| `kv` | No | `--kv` (KV format, e.g. `int8`, `q4_0`, `fp16`) |
| `mtp` | No | `--mtp` (`on`, `off` or `auto`) |
| `vision` | No | `--vision` (enable vision/multimodal support, e.g. `on`, `off`, `cpu` or `gpu`) |
| `preWarm` | No | Pre-warm the model after launch by polling for readiness and sending a minimal request (compensates for Strata's lack of built-in pre-warming) |
| `kv-resident` | No | `--set kv-resident=…` |
| `expert-cache` | No | `--set expert-cache=…` |
| `prefill` | No | `--set prefill=…` |
| `spec` | No | `--set spec=…` |
| `spec-min-p` | No | `--set spec-min-p=…` |
| `vram-reserve-mib` | No | `--set vram-reserve-mib=…` |
| `env` | No | Environment variables to set before launch (see below) |
| `images` | No | Persisted into the installed run config before launch — the image-generation route (see [Image generation](#image-generation)) |

### GPU selection

`gpu` accepts either card numbers or a GPU name as it is called in the OS:

```json
{ "gpu": "0" }
{ "gpu": "0,1" }
{ "gpu": "AMD Radeon RX 6950 XT" }
```

Card numbers (and lists of them) are passed to `--gpu` unchanged. A name is
resolved to the card number the Strata runtime numbers cards with, so configs
keep working on machines with different or multiple GPUs. The lookup runs the
installed engine package's `strata-device --list-devices` helper, which lists
every GPU numbered the way the HIP/CUDA runtime numbers them — the same
numbering `--gpu` expects — and works whether or not a Strata instance is
running. When no engine package is found, a running instance is asked instead
(`strata status --json`). Two environment variables override the lookup:
`STRATA_COMPONENTS_DIR` (where engine packages are looked for — the same
variable Strata itself uses) and `STRATA_DEVICE_EXE` (the helper to run
directly).

Names are matched case-insensitively; a unique partial name (`"RX 6950 XT"`)
also resolves. When the name matches no card — or more than one — the launcher
fails and lists the cards it can see rather than guessing.

### Engine package switching

The step-1 GPU check that `strata launch` runs resolves the *main* engine
package (the `engine` component under the Strata components directory). Engine
packages are built per AMD generation — an `rdna2` package covers gfx1030-1032,
an `rdna3` package covers gfx1100-1102/1151 — and when several packages are
installed the resolver prefers the rdna3 build. On a machine with cards of more
than one generation (an eGPU next to an internal card, for example) the
installed package may therefore not cover the card a config asks for, even
though a package for it exists.

The check only runs when a model is actually being installed or reconfigured —
re-launching an installed model short-circuits setup — and shape models run on
their own self-contained shape engines, so the main engine's architecture only
matters at that setup step. The launcher therefore swaps engines **lazily**: it
launches first and only acts when strata fails the step-1 GPU check because no
installed engine package covers the configured card. A steady-state launch
never touches the engine packages.

When `gpu` is set and a launch fails on the engine architecture, the launcher
repairs the installed packages and retries once:

- If every installed package covers the card(s), nothing happens and the
  failure is reported as-is.
- Packages that do not cover are **parked** — moved, never deleted, to a park
  directory (default: the `parked` directory next to the components directory,
  e.g. `%LOCALAPPDATA%\Strata\parked`; override with `STRATA_ENGINE_PARK_DIR`).
- If no installed package covers, the newest parked package that covers is
  moved into place.

Safety rails:

- A package a running process is started from is never moved; the launcher
  refuses and names the process to stop first.
- A same-named package already at the destination is only replaced when it is
  an identical copy (same files, same sizes); anything else is reported rather
  than guessed at.
- When nothing installed or parked covers the card, the launcher fails with the
  packages it found and how to fix it (`strata update --backend …`).
- A package that declares no architectures is left alone, with a warning.

The repair is skipped (with a warning) when no GPU list is available — no engine
package ships `strata-device` and no instance is running to ask — and only
happens when the config sets `gpu`; without it the launcher does not guess a
target card. A launch failure that does not read as an engine architecture
error (a port in use, a model crash) is never repaired — it is reported as-is.

### API keys

The key is never passed on the command line (command lines are readable by every
process on the machine); it is handed to `strata launch` via `--api-key-env`.
Two config options are supported:

- `apiKey`: the key value itself. The script exports it as the `STRATA_API_KEY`
  environment variable for the launch and passes `--api-key-env STRATA_API_KEY`.
  The key still lives in the config file.
- `apiKeyEnv`: the *name* of an environment variable that already holds the key.
  The script passes `--api-key-env <name>` and the key never touches the config
  file. This is the recommended option — set a user or machine variable once:

  ```powershell
  [Environment]::SetEnvironmentVariable('STRATA_API_KEY', 'sk-strata-...', 'User')
  ```

  ```json
  { "apiKeyEnv": "STRATA_API_KEY" }
  ```

When both are set, `apiKeyEnv` wins.

### Engine settings

`kv-resident`, `expert-cache`, `prefill`, `spec`, `spec-min-p` and
`vram-reserve-mib` are advanced engine settings. They are handed to the engine
through the CLI's `--set KEY=VALUE` passthrough (e.g. `spec` becomes
`--set spec=2`). Each is optional and only passed when present in the config:

```json
{
  "kv-resident": 32768,
  "expert-cache": "auto",
  "prefill": "auto",
  "spec": 2,
  "spec-min-p": 0.5,
  "vram-reserve-mib": 1024
}
```

### Image generation

The optional `images` parameter is a JSON object describing Strata's image
generation route (`POST /v1/images/generations`). `strata launch` regenerates
the private launch config from the model's *installed run config* on every
launch, so a section that lives only in the launch config is dropped by the
next restart. The launcher therefore persists the section declared here into
the installed run config — `%LOCALAPPDATA%\Strata\install\strata-<family>-<model>.json`
on Windows, `$XDG_DATA_HOME/strata/install/strata-<family>-<model>.json` on
Linux/macOS (override with `STRATA_INSTALL_DIR`) — before launching, and every
generated launch config inherits it. `family` is required when `images` is
declared. The sync is idempotent and only runs on real launches (never with
`-Stop` or `-DryRun`); a config that declares no `images` section leaves the
installed run config untouched.

The section itself is produced by Strata's image installer
(`terminal/tools/image/install.py` in the Strata repository); copy it into the
config as YAML (the installer emits JSON; quote values that must stay strings,
like `0.25` and `2988060`):

```yaml
images:
  model_name: qwen-image-2.1-turbo
  exe: 'D:\Strata\terminal\engine-image\sd-cli.exe'
  backend: vulkan
  quant: Q4_K_M
  diffusion_model: 'D:\Strata\models\qwen-image-2.1-turbo\qwen-image-2.1-turbo-Q4_K_M.gguf'
  vae: 'D:\Strata\models\qwen-image-2.1-turbo\qwen_image_2.1_vae_bf16.safetensors'
  llm: 'D:\Strata\models\qwen-image-2.1-turbo\Qwen3-VL-8B-Instruct-UD-Q4_K_XL.gguf'
  args: ['--diffusion-fa', '--vae-tiling', '--vae-tile-overlap', '0.25']
  gpu_policy: keep
  uma: false
  sd_cpp: '2988060'
  gpu: 0
```

Notes:

- `backend: "vulkan"` is the documented backend for AMD GPUs on Windows: the
  driver JIT-compiles the diffusion shaders, so no GPU-specific HIP kernels
  are needed.
- `gpu` accepts a GPU name or a card number. A name is resolved at launch
  time with the same lookup as the general `gpu` field (the installed
  engine's strata-device helper, falling back to a running server's device
  snapshot) and the resolved number is what gets persisted — images.py feeds
  it straight to `GGML_VK_VISIBLE_DEVICES`. The lookup reports the card
  numbers the Strata runtime uses; `GGML_VK_VISIBLE_DEVICES` expects the
  Vulkan enumeration order. On most machines both follow the physical device
  order, but if diffusion lands on the wrong card, set `gpu` to the explicit
  Vulkan index (`vulkaninfo --summary` lists it).
- `gpu_policy: "keep"` never unloads the chat engine's card — required when a
  second card runs the chat model.

### Standalone image server

Strata's built-in image route shares one queue with the chat server — an image
job takes the service's turn, so chat waits for it and the other way round. The
`image-server/` directory holds a small standalone OpenAI-compatible image
server that runs the same Qwen-Image model on its own port, its own GPU pin and
its own one-job queue, completely apart from the chat server: image jobs never
touch it. Start it with `image-server\image-server.ps1` (or `image-server.sh`);
see [image-server/README.md](image-server/README.md) for the config, the
endpoints and the tests.

### Environment variables

The optional `env` parameter is a JSON object whose keys are environment variable names and whose values are the values to set. They are applied to the `strata` process before it starts:

```json
{
  "env": {
    "EXAMPLE_ENV_VAR": "example-value"
  }
}
```

## Tests

A Pester suite (`tests\strata-launch.tests.ps1`) covers `strata-launch.ps1`:
script syntax, config validation, the arguments passed to `strata`, the
`env` environment-variable handling, GPU name resolution, and the
engine-package switching. The real `strata` CLI is stubbed out, so the tests
run anywhere PowerShell, Pester and Python 3 are installed — no model server
needed (both launchers read configs through `yamlite.py`, whose own suite
`tests\yamlite.tests.py` runs via the same runner).

Run them with:

```powershell
.\tests\run-tests.ps1
```

The runner executes every `*.tests.ps1` under `tests\` and exits non-zero if
anything fails, so it drops straight into CI or a pre-commit hook. To run the
suite directly with Pester:

```powershell
Invoke-Pester .\tests\strata-launch.tests.ps1
```

The bash equivalent (`tests\strata-launch.tests.sh`) covers `strata-launch.sh`
with the same stubbed-CLI approach — including the engine-package switching —
plus bash-specific checks (config-dir resolution, CLI surface, exit-code
propagation). It needs no test framework — just bash and python3 — and runs
under WSL, Linux or macOS (the in-use process check is skipped on systems
without `/proc`, e.g. macOS):

```bash
bash tests/run-tests.sh
```

## Notes

- API keys are never committed; key files and common secret patterns are excluded via `.gitignore`. Keys are also never passed on the launch command line (see [API keys](#api-keys)).
- The `strata` CLI must be installed and available on the `PATH`.
- The test suite is written against Pester 3.x (the version available here); Pester 5+ uses a different assertion syntax and would need the tests updated.
