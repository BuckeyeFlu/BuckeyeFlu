# BuckeyeFlu

## FluAcer-Tune.ps1

A responsiveness and gaming tuning script for the Windows 11 PC **FluAcer** (Acer). It reads the
hardware when it runs (laptop or desktop, CPU, GPUs, SSD/HDD, RAM, NICs, Modern Standby, BitLocker)
and adjusts its changes to match.

### Run it

1. Copy `FluAcer-Tune.ps1` to the PC (e.g. `Downloads`).
2. Open **Windows PowerShell** in that folder and preview the changes first:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\FluAcer-Tune.ps1 -DryRun
   ```

3. Apply them (it relaunches as Administrator, creates a restore point, then asks you to type `YES`):

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\FluAcer-Tune.ps1
   ```

4. Reboot.

### Customise

Every section has an on/off variable at the top of the script (`$RunPowerTweaks`, `$RunDebloatApps`, ...).
Fine-grained options take `'Auto'` / `'Yes'` / `'No'`. The Store-app removal list is editable too.

### Undo

Each run writes to `C:\FluAcerTune\<timestamp>\`:

| File | Purpose |
|---|---|
| `Undo-FluAcerTune.ps1` | Restores every exact previous value/state (run elevated) |
| `registry\*.reg` | `reg export` of every key before it was modified |
| `power-plan-*.pow`, `bcd-backup.bcd` | Power plan and boot store exports |
| `report.csv`, `transcript.log` | What was changed, with impact ratings |

A System Restore point named `FluAcer-Tune <timestamp>` is also created.

### Never touched

Defender, Windows Update, SmartScreen, UAC, Firewall, VBS/HVCI/Memory Integrity, CPU mitigations,
Secure Boot, BitLocker.
