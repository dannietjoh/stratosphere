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

The script loads all launch parameters from the config file and invokes, for example:

```powershell
strata launch --model q2_0 --context 256k --access lan --listen 192.168.1.11 --port 18080 --api-key <key> --save-preset q2_0 --no-tui --yes --gpu 0
```

### Config file parameters

| Parameter | Required | Maps to |
|-----------|----------|---------|
| `model` | Yes | `--model` |
| `context` | Yes | `--context` |
| `access` | Yes | `--access` |
| `listen` | Yes | `--listen` |
| `port` | Yes | `--port` |
| `apiKey` | Yes | `--api-key` |
| `savePreset` | No | `--save-preset` |
| `noTui` | No | `--no-tui` |
| `yes` | No | `--yes` |
| `gpu` | No | `--gpu` |

## Notes

- API keys are never committed; key files and common secret patterns are excluded via `.gitignore`.
- The `strata` CLI must be installed and available on the `PATH`.
