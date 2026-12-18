# Strata

Repository for launching and managing local Strata model instances.

## Scripts

| Script | Model | Description |
|--------|-------|-------------|
| `q2_0.ps1` | `q2_0` | Launches the `q2_0` model with a 256k context window, LAN access on `192.168.1.11:18080`, GPU 0, and a saved preset named after the model. |

## Usage

1. Place the API key for the model in `D:\Strata\apikeys\<model>` (e.g. `D:\Strata\apikeys\q2_0`).
2. Run the script from PowerShell:

   ```powershell
   .\q2_0.ps1
   ```

The script reads the key, validates it is present and non-empty, then invokes:

```powershell
strata launch --model q2_0 --context 256k --access lan --listen 192.168.1.11 --port 18080 --api-key <key> --save-preset q2_0 --no-tui --yes --gpu 0
```

## Notes

- API keys are never committed; key files and common secret patterns are excluded via `.gitignore`.
- The `strata` CLI must be installed and available on the `PATH`.
