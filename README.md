# Strata

Repository for launching and managing local Strata model instances.

## Scripts

| Script | Description |
|--------|-------------|
| `strata-launch.ps1` | Launches a Strata model with all parameters sourced from a JSON config file passed as an argument. |

## Usage

1. Create a JSON config file in `D:\Strata\config` (use `config.example.json` as a template), e.g. `D:\Strata\config\q2_0.json`.
2. Run the script, passing the config file name as an argument:

   ```powershell
   .\strata-launch.ps1 q2_0.json
   ```

   An absolute path to the config file is also accepted.

   An optional `-Console` switch can be passed to force `noTui` off — i.e., run
   with the TUI even when the config sets `noTui` to true:

   ```powershell
   .\strata-launch.ps1 q2_0.json -Console
   ```

The script loads all launch parameters from the config file and invokes, for example:

```powershell
strata launch --model q2_0 --context 256k --access lan --listen 192.168.1.23 --port 8080 --api-key <key> --save-preset q2_0 --no-tui --yes --gpu 0
```

### Config file parameters

| Parameter | Required | Maps to |
|-----------|----------|---------|
| `model` | Yes | `--model` |
| `context` | Yes | `--context` |
| `family` | No | `--family` |
| `access` | No | `--access` |
| `listen` | No | `--listen` |
| `port` | No | `--port` |
| `apiKey` | No | `--api-key` |
| `savePreset` | No | `--save-preset` |
| `noTui` | No | `--no-tui` |
| `yes` | No | `--yes` |
| `gpu` | No | `--gpu` |
| `kv` | No | `--kv` (KV format, e.g. `int8`, `q4_0`, `fp16`) |
| `mtp` | No | `--mtp` (`on`, `off` or `auto`) |
| `kv-resident` | No | `--set kv-resident=…` |
| `expert-cache` | No | `--set expert-cache=…` |
| `prefill` | No | `--set prefill=…` |
| `spec` | No | `--set spec=…` |
| `spec-min-p` | No | `--set spec-min-p=…` |
| `vram-reserve-mib` | No | `--set vram-reserve-mib=…` |
| `env` | No | Environment variables to set before launch (see below) |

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
script syntax, config validation, the arguments passed to `strata`, and the
`env` environment-variable handling. The real `strata` CLI is stubbed out, so
the tests run anywhere PowerShell and Pester are installed — no model server
needed.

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

## Notes

- API keys are never committed; key files and common secret patterns are excluded via `.gitignore`.
- The `strata` CLI must be installed and available on the `PATH`.
- The test suite is written against Pester 3.x (the version available here); Pester 5+ uses a different assertion syntax and would need the tests updated.
