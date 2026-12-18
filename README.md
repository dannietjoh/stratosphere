# Strata

Repository for launching and managing local Strata model instances.

## Scripts

| Script | Model | Description |
|--------|-------|-------------|
| `q2_0.ps1` | `q2_0` | Launches the `q2_0` model with a 256k context window, LAN access on `192.168.1.11:18080`, GPU 0, and a saved preset named after the model. |

## Usage

1. Create a JSON config file in `D:\Strata\config` (use `config.example.json` as a template), e.g. `D:\Strata\config\q2_0.json`.
2. Run the script, passing the config file name as an argument:

   ```powershell
   .\q2_0.ps1 q2_0.json
   ```

   An absolute path to the config file is also accepted.

The script loads all launch parameters from the config file and invokes:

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
