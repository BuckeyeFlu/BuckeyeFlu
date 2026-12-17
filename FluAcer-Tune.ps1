<#
.SYNOPSIS
    FluAcer-Tune.ps1 -- responsiveness and gaming tuning for the Windows 11 PC "FluAcer".

.DESCRIPTION
    Goes past the usual "Ultimate Performance + disable Game DVR" tweaks into scheduler, MMCSS,
    timer, power-subsystem, PCIe/USB power, NIC driver, TCP stack, NTFS and Windows 11
    debloat changes. Visual effects (animations, transparency, Mica, shadows) are left alone.

    HARDWARE-AWARE: the script reads FluAcer's specs when it runs and changes what it does to match:
      * Laptop or desktop (chassis/battery)  -> laptops get AC-only power changes on the current plan
                                               (battery life, the Power mode slider and the Acer/Intel
                                               DTT thermal tuning all keep working); desktops get a
                                               dedicated "FluAcer Gaming" plan based on Ultimate Performance.
      * Modern Standby (S0)                  -> never swaps power plans (S0 laptops hide them anyway).
      * CPU vendor / hybrid cores            -> EPP and core-parking settings for both P- and E-core classes.
      * GPU(s): NVIDIA / AMD / Intel, hybrid -> HAGS only with a capable dGPU; per-app dGPU pinning
                                               only on hybrid (Optimus/AMD switchable) systems.
      * SSD / HDD / NVMe                     -> SysMain and TRIM decisions.
      * RAM size                             -> NTFS memory-usage decision.
      * Ethernet / Wi-Fi / Killer NIC        -> NIC power-saving, roaming, Ndu leak workaround.
      * BitLocker state                      -> skips any BCD edit that could trigger a recovery prompt.

    SAFETY:
      1. System Restore point (created before anything else).
      2. "reg export" of EVERY registry key before its first modification (C:\FluAcerTune\<stamp>\registry).
      3. A generated Undo-FluAcerTune.ps1 that restores each exact previous value/state.
      4. powercfg export of the active plan and a bcdedit /export of the boot store.
      5. -DryRun shows "current -> new" for every change and changes nothing.

    WHAT THIS SCRIPT NEVER TOUCHES (by design): Microsoft Defender, Windows Update (services, tasks,
    policies, Compatibility Appraiser), SmartScreen, UAC, Windows Firewall, VBS/HVCI/Memory Integrity,
    Core Isolation, LSA protection, Spectre/Meltdown mitigations, Secure Boot, BitLocker, TPM.

.PARAMETER DryRun
    Report every change that WOULD be made (with current and new values). Nothing is modified.

.PARAMETER Force
    Skip the interactive confirmations (computer-name check and the "type YES" prompt).

.PARAMETER NoRebootPrompt
    Do not offer a reboot at the end.

.EXAMPLE
    # Preview first (recommended):
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\FluAcer-Tune.ps1 -DryRun

.EXAMPLE
    # Apply:
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\FluAcer-Tune.ps1

.NOTES
    Undo: run C:\FluAcerTune\<timestamp>\Undo-FluAcerTune.ps1 elevated, or roll back with the
    restore point named "FluAcer-Tune <timestamp>".
    Must run in Windows PowerShell 5.1 (Checkpoint-Computer is missing from PowerShell 7);
    the script relaunches itself in 5.1, elevated, if needed.
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Force,
    [switch]$NoRebootPrompt
)

# =====================================================================================
#  IMPACT RATINGS USED THROUGHOUT (realistic estimates for a Win11 gaming laptop/desktop)
#    [5/5] Large and measurable: FPS, frametime stutter or input latency you will notice
#    [4/5] Clearly noticeable in specific situations
#    [3/5] Small but measurable
#    [2/5] Minor or situational: snappier UI, less background load, fewer ping spikes
#    [1/5] Marginal: there for completeness, or to undo a bad earlier tweak
#    [0/5] Report-only / informational (nothing is changed)
# =====================================================================================

# =====================================================================================
#  SECTION TOGGLES  ($true = run, $false = skip)
# =====================================================================================
$RunRestorePoint          = $true   # Restore point + powercfg/BCD exports (strongly recommended)
$ContinueWithoutRestore   = $false  # If the restore point fails: $false = abort, $true = keep going

$RunPowerTweaks           = $true   # Power plan, EPP, core parking, PCIe/USB/disk power, throttling
$RunSchedulerTweaks       = $true   # Win32PrioritySeparation, MMCSS, timer resolution, HAGS
$RunGamingTweaks          = $true   # Game Mode, Game DVR, windowed-game flip model, per-app dGPU
$RunInputTweaks           = $true   # Mouse acceleration, keyboard repeat, accessibility hotkeys
$RunUiResponsiveness      = $true   # Menu delay, startup-app delay, Explorer cloud lookups
$RunNetworkTweaks         = $true   # TCP stack globals, Nagle, Delivery Optimization P2P, Ndu
$RunNicDriverTweaks       = $true   # NIC driver properties: EEE/Green Ethernet, Wi-Fi roaming (brief disconnect)
$RunStorageTweaks         = $true   # TRIM, NTFS behaviour, SysMain, hibernation file
$RunDebloatApps           = $true   # Remove preinstalled Store apps (list below)
$RunDebloatServices       = $true   # Set telemetry/legacy services to Manual or Disabled
$RunDebloatTasks          = $true   # Disable telemetry/CEIP scheduled tasks
$RunAdsAndSuggestions     = $true   # Start/lock-screen/Settings ads, web search, Widgets, Edge background
$RunBootTimerCheck        = $true   # Remove a forced-HPET boot flag if a previous "tweak" set one
$RunCleanup               = $true   # Delete temp files older than 2 days
$RunComponentCleanup      = $false  # DISM StartComponentCleanup (safe but slow: 5-20 min)
$RunHardwareReport        = $true   # Report-only checks: refresh rate, RAM channels, drivers, disk space

# =====================================================================================
#  FINE-GRAINED OPTIONS
# =====================================================================================
# 'Auto' = choose from detected specs, 'Yes' = force on, 'No' = force off.
$PowerPlanStrategy        = 'Auto'  # 'Auto' | 'CustomPlan' (new Ultimate-based plan) | 'TuneCurrent' (AC values of active plan)
$DisablePowerThrottling   = 'Auto'  # Auto: desktops Yes, laptops No (EcoQoS matters on battery)
$DisableHibernation       = 'Auto'  # Auto: desktops Yes (frees disk), laptops No (hibernate is useful)
$DisableFastStartup       = 'Yes'
$DisableSysMain           = 'Auto'  # Auto: Yes only if every internal disk is an SSD
$DisableNdu               = 'Auto'  # Auto: Yes only if a Killer network adapter is present (known pool leak)
$DisableMouseAcceleration = $true
$FastKeyboardRepeat       = $true
$SetPrioritySeparation    = $true
$EnableHags               = $true   # Only applied when a capable discrete GPU is detected
$EnableVrrOptimizations   = $true
$DisableInterruptModeration = $false # Lower NIC latency for more CPU interrupts; off by default
$DisableWidgets           = $true   # Removes the Widgets board/weather button (saves ~100-300 MB)
$DisableEdgeBackground    = $true   # Edge Startup Boost / background mode (Edge shows "managed by your organization")
$DisableRecallSnapshots   = $true   # No-op unless FluAcer is a Copilot+ PC
$DenyBackgroundStoreApps  = $false  # Global "let apps run in background" = deny. Breaks Store-app notifications.
$DisablePrintSpooler      = $false  # Set $true only if you never print (also reduces attack surface)

# Hybrid-graphics laptops: full paths of game .exe files to pin to the high-performance GPU.
# Only applied when an iGPU + dGPU pair is detected. Example:
#   'C:\Program Files (x86)\Steam\steamapps\common\Counter-Strike Global Offensive\game\bin\win64\cs2.exe'
$HighPerfGpuApps = @(
)

# Store apps to remove. Wildcards allowed. Anything matching $ProtectedAppxRegex is never removed,
# even if listed here. Lines starting with # are kept installed; uncomment to remove them.
$AppxRemovalList = @(
    'Microsoft.BingNews'                 # News
    'Microsoft.BingWeather'              # Weather (comment out if you use it)
    'Microsoft.BingSearch'               # Bing Search app (24H2+)
    'Microsoft.GetHelp'                  # Get Help
    'Microsoft.Getstarted'               # Tips
    'Microsoft.MicrosoftOfficeHub'       # "Microsoft 365 (Office)" promo hub
    'Microsoft.MicrosoftSolitaireCollection'
    'Microsoft.People'
    'Microsoft.PowerAutomateDesktop'
    'Microsoft.Todos'
    'Microsoft.WindowsFeedbackHub'
    'Microsoft.WindowsMaps'
    'Microsoft.ZuneVideo'                # Movies & TV
    'Microsoft.549981C3F5F10'            # Cortana
    'Microsoft.MixedReality.Portal'
    'Microsoft.SkypeApp'
    'Microsoft.Messaging'
    'Microsoft.OneConnect'
    'Microsoft.Print3D'
    'Microsoft.Microsoft3DViewer'
    'Microsoft.Windows.DevHome'          # Dev Home (retired by Microsoft)
    'Microsoft.Copilot'                  # Copilot app (reinstallable from the Store)
    'MicrosoftTeams'                     # Consumer "Chat" Teams (NOT the work/school MSTeams)
    'Clipchamp.Clipchamp'
    'MicrosoftCorporationII.MicrosoftFamily'
    # 'Microsoft.YourPhone'              # Phone Link
    # 'Microsoft.OutlookForWindows'      # New Outlook
    # 'Microsoft.ZuneMusic'              # Media Player (a real player now; keep)
    # 'MSTeams'                          # Teams (work or school)
    # Acer OEM extras (NitroSense/PredatorSense/Quick Access/Care Center are protected below)
    '*AcerRegistration*'
    '*AcerCollection*'
    '*Jumpstart*'
    '*UserExperienceImprovementProgram*'
    # Third-party promo apps/stubs that OEM images often pin
    'king.com.*'                         # Candy Crush etc.
    '*TikTok*'
    'Facebook.Facebook*'
    'Facebook.Instagram*'
    'Disney.*'
    '*Booking.com*'
    '*AmazonAlexa*'
    'Amazon.com.Amazon'
    # 'SpotifyAB.SpotifyMusic'
    # '*Netflix*'
)

# Never removed, whatever the list above says: Store, winget, Windows Security UI, every Xbox/Game Bar/
# Gaming Services component (Game Pass, Game Mode overlay), runtimes, codecs, inbox tools, GPU control
# panels, and Acer's NitroSense/PredatorSense/Quick Access/Care Center (fans, MUX, battery limit, BIOS updates).
$ProtectedAppxRegex = 'WindowsStore|StorePurchaseApp|DesktopAppInstaller|SecHealthUI|Xbox|GamingApp|GamingServices|VCLibs|UI\.Xaml|\.NET\.|WindowsAppRuntime|Windows\.Photos|WindowsCalculator|WindowsNotepad|WindowsTerminal|Microsoft\.Paint|ScreenSketch|ImageExtension|VideoExtension|WebMediaExtensions|WindowsCamera|ShellExperienceHost|StartMenuExperienceHost|MicrosoftWindows\.Client|AAD\.BrokerPlugin|AccountsControl|LockApp|NVIDIACorp|AdvancedMicroDevices|AppUp\.Intel|RealtekSemiconductor|Dolby|NitroSense|PredatorSense|QuickAccess|CareCenter'

# =====================================================================================
#  DELIBERATELY NOT INCLUDED (myths, harmful, or against the "keep security" rule)
#  - Disabling Defender/SmartScreen/UAC/Firewall/Windows Update: security, excluded per requirements.
#  - Disabling VBS/HVCI (Memory Integrity) or CPU mitigations: can gain 2-10% in some CPU-bound
#    games, but these are security features. Excluded.
#  - Disabling the page file: no speed gain, causes crashes when commit runs out.
#  - LargeSystemCache=1, DisablePagingExecutive=1, SvcHostSplitThresholdInKB: server/obsolete or
#    cosmetic; no measurable gaming benefit on modern Windows.
#  - Forcing HPET (bcdedit useplatformclock yes): RAISES timer overhead. Section 13 removes it if set.
#  - disabledynamictick / tscsyncpolicy / global 0.5 ms timer tools: mixed results, real power cost.
#  - Disabling TCP auto-tuning, the "QoS 20% reserved bandwidth" myth, TcpWindowSize/DefaultTTL hacks:
#    obsolete or harmful. Section 7 puts auto-tuning back to normal if it was disabled.
#  - "Turn off write-cache buffer flushing": data loss risk on power loss.
#  - Clearing Prefetch or GPU shader caches: makes the next launches SLOWER (recompile stutter).
#  - Disabling Windows Search: breaks Start search; minimal gain.
#  - Disabling visual effects/transparency/animations: excluded per requirements (and near-free on any GPU).
#  - Disabling the Compatibility Appraiser task: feeds Windows Update eligibility. Excluded.
#  - Disabling Reserved Storage: hurts Windows Update reliability. Excluded.
#  - Removing Edge/WebView2/OneDrive: dependencies and personal choice. Not touched.
#  - Manual IRQ affinity/MSI-mode edits: device-specific; modern GPU/NVMe drivers already use MSI-X.
# =====================================================================================


# =====================================================================================
#  BOOTSTRAP: Windows PowerShell 5.1 + elevation
# =====================================================================================
$ScriptPath = $MyInvocation.MyCommand.Path
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if ($PSVersionTable.PSEdition -ne 'Desktop' -or -not $IsAdmin) {
    if (-not $ScriptPath) { Write-Error 'Save this script as a .ps1 file and run it from disk.'; exit 1 }
    $forward = @()
    foreach ($k in $PSBoundParameters.Keys) { if ($PSBoundParameters[$k]) { $forward += "-$k" } }
    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Write-Host 'Relaunching in Windows PowerShell 5.1 as Administrator...' -ForegroundColor Yellow
    Start-Process -FilePath $ps51 -Verb RunAs -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit',
        '-File', "`"$ScriptPath`"") + $forward)
    exit
}

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$Stamp        = Get-Date -Format 'yyyyMMdd-HHmmss'
$RunLabel     = if ($DryRun) { "$Stamp-dryrun" } else { $Stamp }
$BackupRoot   = Join-Path $env:SystemDrive "FluAcerTune\$RunLabel"
$RegBackupDir = Join-Path $BackupRoot 'registry'
$RestorePointName = "FluAcer-Tune $Stamp"

$script:UndoLines     = New-Object System.Collections.Generic.List[string]
$script:Report        = New-Object System.Collections.Generic.List[object]
$script:BackedUpKeys  = @{}
$script:BackupCounter = 0
$script:CurrentSection = 'Setup'
$script:NicsToRestart = @{}
$script:RebootNeeded  = $false
$script:PowerSchemeIsNew = $false
$GuidRx = '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})'


# =====================================================================================
#  HELPERS
# =====================================================================================
function Q([string]$s) { "'" + ($s -replace "'", "''") + "'" }   # single-quoted PS literal

function Resolve-Choice([string]$Setting, [bool]$AutoValue) {
    switch ($Setting) { 'Yes' { return $true } 'No' { return $false } default { return $AutoValue } }
}

function Start-Section([string]$Name) {
    $script:CurrentSection = $Name
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor DarkMagenta
    Write-Host "  $Name" -ForegroundColor Magenta
    Write-Host ('=' * 78) -ForegroundColor DarkMagenta
}

function Out-Result {
    param([string]$Status, [string]$Tweak, [int]$Impact, [string]$Detail = '')
    $map = @{
        Changed      = @('[ OK ]', 'Green')
        WouldChange  = @('[DRY ]', 'Cyan')
        AlreadySet   = @('[ == ]', 'DarkGray')
        Skipped      = @('[SKIP]', 'DarkYellow')
        NotPresent   = @('[ -- ]', 'DarkGray')
        NotSupported = @('[ NA ]', 'DarkGray')
        Failed       = @('[FAIL]', 'Red')
        Info         = @('[INFO]', 'White')
    }
    $tag, $color = $map[$Status]
    $line = '  {0} [{1}/5] {2}' -f $tag, $Impact, $Tweak
    if ($Detail) { $line += "  ($Detail)" }
    Write-Host $line -ForegroundColor $color
    $script:Report.Add([pscustomobject]@{
        Section = $script:CurrentSection; Impact = $Impact; Tweak = $Tweak; Status = $Status; Detail = $Detail })
}

function Add-Undo([string]$Code) { if (-not $DryRun) { $script:UndoLines.Add($Code) } }

function Invoke-Native {
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList)
    $out = & $FilePath @ArgumentList 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ('{0} {1} failed (exit {2}): {3}' -f $FilePath, ($ArgumentList -join ' '), $LASTEXITCODE, (($out | Out-String).Trim()))
    }
    $out
}

# Generic change wrapper: honours -DryRun, records undo code, reports the result.
# (Parameter names are deliberately unusual so caller scriptblocks never get shadowed.)
function Invoke-Change {
    param([string]$ChgTweak, [int]$ChgImpact, [string]$ChgDetail, [scriptblock]$ChgAction, [string]$ChgUndo)
    if ($DryRun) { Out-Result WouldChange $ChgTweak $ChgImpact $ChgDetail; return }
    try {
        $null = & $ChgAction
        if ($ChgUndo) { Add-Undo $ChgUndo }
        Out-Result Changed $ChgTweak $ChgImpact $ChgDetail
    } catch {
        Out-Result Failed $ChgTweak $ChgImpact $_.Exception.Message
    }
}

# ---------- Registry ----------
function ConvertTo-RegExePath([string]$Path) {
    $p = $Path -replace '^Registry::', ''
    $p = $p -replace '^HKLM:\\', 'HKLM\' -replace '^HKCU:\\', 'HKCU\'
    $p = $p -replace '^HKEY_LOCAL_MACHINE\\', 'HKLM\' -replace '^HKEY_CURRENT_USER\\', 'HKCU\' -replace '^HKEY_USERS\\', 'HKU\'
    $p
}

function Backup-RegistryKey([string]$Path) {
    if ($DryRun -or [string]::IsNullOrEmpty($Path) -or $script:BackedUpKeys.ContainsKey($Path)) { return }
    $script:BackedUpKeys[$Path] = $true
    $regPath = ConvertTo-RegExePath $Path
    if (Test-Path -LiteralPath $Path) {
        $script:BackupCounter++
        $safe = $regPath -replace '[\\/:*?"<>|{} ]+', '_'
        if ($safe.Length -gt 120) { $safe = $safe.Substring($safe.Length - 120) }
        $file = Join-Path $RegBackupDir ('{0:D3}_{1}.reg' -f $script:BackupCounter, $safe)
        $null = & reg.exe export $regPath $file /y 2>&1
        if ($LASTEXITCODE -ne 0) { Write-Warning "reg export failed for $regPath" }
    } else {
        Add-Content -LiteralPath (Join-Path $RegBackupDir '_keys_that_did_not_exist_before.txt') -Value $regPath
    }
}

function Get-RegValueState([string]$Path, [string]$Name) {
    $r = [pscustomobject]@{ Exists = $false; Value = $null; Kind = $null }
    if (Test-Path -LiteralPath $Path) {
        $k = Get-Item -LiteralPath $Path
        if ($k.GetValueNames() -contains $Name) {
            $r.Exists = $true
            $r.Value  = $k.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $r.Kind   = $k.GetValueKind($Name).ToString()
        }
    }
    $r
}

function ConvertTo-PsLiteral($Value) {
    if ($null -eq $Value)        { return '$null' }
    if ($Value -is [byte[]])     { return '([byte[]]@(' + (($Value | ForEach-Object { '0x{0:X2}' -f $_ }) -join ',') + '))' }
    if ($Value -is [string[]])   { return '([string[]]@(' + (($Value | ForEach-Object { Q $_ }) -join ',') + '))' }
    if ($Value -is [string])     { return (Q $Value) }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [uint32] -or $Value -is [uint64]) { return "($Value)" }
    return (Q ([string]$Value))
}

function Format-RegValue($Value) {
    if ($null -eq $Value) { return '<null>' }
    if ($Value -is [byte[]]) { return 'hex:' + (($Value | ForEach-Object { '{0:X2}' -f $_ }) -join '') }
    if ($Value -is [array])  { return ($Value -join '|') }
    if ($Value -is [int] -and $Value -lt 0) { return ('0x{0:X8}' -f $Value) }
    if ($Value -is [string]) { return '"' + $Value + '"' }
    return [string]$Value
}

function Test-RegValueEqual($a, $b) {
    if ($a -is [array] -or $b -is [array]) { return ((@($a) -join "`0") -ceq (@($b) -join "`0")) }
    return ([string]$a -ceq [string]$b)
}

function Get-RegRestoreCode([string]$Path, [string]$Name, $State) {
    if ($State.Exists -and ($State.Kind -in 'String', 'ExpandString', 'DWord', 'QWord', 'MultiString', 'Binary')) {
        return ("if (-not (Test-Path -LiteralPath {0})) {{ New-Item -Path {0} -Force | Out-Null }}; " +
                "New-ItemProperty -LiteralPath {0} -Name {1} -PropertyType {2} -Value {3} -Force | Out-Null") -f `
                (Q $Path), (Q $Name), $State.Kind, (ConvertTo-PsLiteral $State.Value)
    }
    return 'Remove-ItemProperty -LiteralPath {0} -Name {1} -ErrorAction SilentlyContinue' -f (Q $Path), (Q $Name)
}

# Records the current state of a value in the undo script without changing it (used before
# fsutil/netsh, which write the registry themselves).
function Save-RegValueState([string]$Path, [string]$Name) {
    Backup-RegistryKey $Path
    Add-Undo (Get-RegRestoreCode $Path $Name (Get-RegValueState $Path $Name))
}

function Set-RegValue {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][AllowEmptyString()]$Value,
        [ValidateSet('String', 'ExpandString', 'DWord', 'QWord', 'MultiString', 'Binary')][string]$Type = 'DWord',
        [Parameter(Mandatory)][string]$Tweak,
        [int]$Impact = 1
    )
    # Normalise numbers: a command-argument literal like 0x26 arrives as a PSObject-wrapped Int32 whose
    # string form is "0x26", which would never compare equal to the stored 38.
    if ($Type -eq 'DWord') { $Value = [int]$Value } elseif ($Type -eq 'QWord') { $Value = [long]$Value }
    $state = Get-RegValueState -Path $Path -Name $Name
    if ($state.Exists -and $state.Kind -eq $Type -and (Test-RegValueEqual $state.Value $Value)) {
        Out-Result AlreadySet $Tweak $Impact; return
    }
    $from = if ($state.Exists) { Format-RegValue $state.Value } else { '<not set>' }
    $leaf = ($Path -replace '^.*\\([^\\]+\\[^\\]+)$', '$1')
    $detail = '...\{0}\{1}: {2} -> {3}' -f $leaf, $Name, $from, (Format-RegValue $Value)
    if ($DryRun) { Out-Result WouldChange $Tweak $Impact $detail; return }
    try {
        Backup-RegistryKey $Path
        if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force -ErrorAction Stop | Out-Null }
        New-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -PropertyType $Type -Force -ErrorAction Stop | Out-Null
        Add-Undo (Get-RegRestoreCode $Path $Name $state)
        Out-Result Changed $Tweak $Impact $detail
    } catch {
        Out-Result Failed $Tweak $Impact $_.Exception.Message
    }
}

# "k1=v1;k2=v2;" strings used by DirectX UserGpuPreferences: change some keys, keep the rest.
function Merge-KeyValueString([string]$Existing, [System.Collections.IDictionary]$Changes) {
    $d = [ordered]@{}
    if ($Existing) {
        foreach ($pair in ($Existing -split ';')) {
            if ($pair -match '^\s*([^=]+?)\s*=\s*(.*?)\s*$') { $d[$Matches[1]] = $Matches[2] }
        }
    }
    foreach ($k in $Changes.Keys) { $d[$k] = $Changes[$k] }
    (($d.Keys | ForEach-Object { '{0}={1}' -f $_, $d[$_] }) -join ';') + ';'
}

# ---------- Power ----------
function Get-ActiveSchemeGuid {
    $o = (& powercfg.exe /getactivescheme) -join ' '
    if ($o -match $GuidRx) { return $Matches[1].ToLower() }
    throw 'Could not read the active power scheme.'
}

function Find-PowerSchemeByName([string]$Name) {
    foreach ($l in (& powercfg.exe /list)) {
        if ($l -like "*($Name)*" -and $l -match $GuidRx) { return $Matches[1].ToLower() }
    }
    return $null
}

# Returns the AC index of a power setting (locale-independent: the last two 0x######## lines are AC, DC).
function Get-PowerAcIndex([string]$Scheme, [string]$Sub, [string]$Setting) {
    $out = & powercfg.exe /query $Scheme $Sub $Setting 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
    $hex = @($out | Where-Object { $_ -match ':\s*0x[0-9a-fA-F]{8}\s*$' })
    if ($hex.Count -lt 2) { return $null }
    if ($hex[$hex.Count - 2] -match '0x([0-9a-fA-F]{8})') { return [Convert]::ToInt32($Matches[1], 16) }
    return $null
}

function Set-PowerAcValue {
    param([string]$Scheme, [string]$Sub, [string]$Setting, [int]$Value, [string]$Tweak, [int]$Impact)
    $old = Get-PowerAcIndex $Scheme $Sub $Setting
    if ($null -ne $old -and $old -eq $Value) { Out-Result AlreadySet $Tweak $Impact; return }
    $oldTxt = if ($null -eq $old) { '<hidden/unknown>' } else { $old }
    if ($DryRun) { Out-Result WouldChange $Tweak $Impact "AC: $oldTxt -> $Value"; return }
    $null = & powercfg.exe /setacvalueindex $Scheme $Sub $Setting $Value 2>&1
    if ($LASTEXITCODE -ne 0) { Out-Result NotSupported $Tweak $Impact 'setting not present on this hardware'; return }
    if (-not $script:PowerSchemeIsNew -and $null -ne $old) {
        Add-Undo "powercfg.exe /setacvalueindex $Scheme $Sub $Setting $old"
    }
    Out-Result Changed $Tweak $Impact "AC: $oldTxt -> $Value"
}

# ---------- Services / tasks / apps ----------
function Set-ServiceStartup {
    param([string]$Name, [ValidateSet('Disabled', 'Manual')][string]$StartupType, [string]$Tweak, [int]$Impact, [switch]$StopNow)
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $svc) { Out-Result NotPresent $Tweak $Impact "service $Name not installed"; return }
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    $p = Get-ItemProperty -LiteralPath $regPath -ErrorAction SilentlyContinue
    $cur = switch ($p.Start) {
        2 { if ($p.DelayedAutostart -eq 1) { 'delayed-auto' } else { 'auto' } }
        3 { 'demand' } 4 { 'disabled' } default { 'unknown' }
    }
    $want = if ($StartupType -eq 'Disabled') { 'disabled' } else { 'demand' }
    if ($cur -eq $want) { Out-Result AlreadySet $Tweak $Impact; return }
    $undo = $null
    if ($cur -in 'auto', 'delayed-auto', 'demand', 'disabled') {
        $undo = "sc.exe config `"$Name`" start= $cur | Out-Null"
        if ($cur -in 'auto', 'delayed-auto') { $undo += "; Start-Service -Name $(Q $Name) -ErrorAction SilentlyContinue" }
    }
    Backup-RegistryKey $regPath
    Invoke-Change -ChgTweak $Tweak -ChgImpact $Impact -ChgDetail "$Name : $cur -> $want" -ChgUndo $undo -ChgAction {
        Set-Service -Name $Name -StartupType $StartupType -ErrorAction Stop
        if ($StopNow -and $svc.Status -eq 'Running') { Stop-Service -Name $Name -Force -ErrorAction SilentlyContinue }
    }
}

function Disable-TaskSafe([string]$TaskPath, [string]$TaskName, [string]$Tweak, [int]$Impact = 1) {
    $t = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) { Out-Result NotPresent $Tweak $Impact; return }
    if ($t.State -eq 'Disabled') { Out-Result AlreadySet $Tweak $Impact; return }
    Invoke-Change -ChgTweak $Tweak -ChgImpact $Impact -ChgDetail "$TaskPath$TaskName" `
        -ChgUndo "Enable-ScheduledTask -TaskPath $(Q $TaskPath) -TaskName $(Q $TaskName) | Out-Null" `
        -ChgAction { Disable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop | Out-Null }
}

# ---------- NIC driver properties ----------
$NetClassKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
function Get-AdapterDriverKey([string]$InterfaceGuid) {
    foreach ($sub in (Get-ChildItem -LiteralPath $NetClassKey -ErrorAction SilentlyContinue)) {
        if ($sub.PSChildName -notmatch '^\d{4}$') { continue }
        $id = (Get-ItemProperty -LiteralPath $sub.PSPath -Name NetCfgInstanceId -ErrorAction SilentlyContinue).NetCfgInstanceId
        if ($id -eq $InterfaceGuid) { return "$NetClassKey\$($sub.PSChildName)" }
    }
    return $null
}

function Set-NicKeyword {
    param($Adapter, [string]$Keyword, [string]$Value, [string]$Label, [int]$Impact)
    # Exact match on purpose: -RegistryKeyword treats '*EEE' as a wildcard (it would also hit 'AdvancedEEE').
    $p = Get-NetAdapterAdvancedProperty -Name $Adapter.Name -AllProperties -ErrorAction SilentlyContinue |
         Where-Object { $_.RegistryKeyword -eq $Keyword } | Select-Object -First 1
    if (-not $p) { return }  # driver doesn't expose it: nothing to do, stay quiet
    $tweakName = "$($Adapter.Name): $Label"
    $cur = [string](@($p.RegistryValue)[0])
    if ($cur -eq $Value) { Out-Result AlreadySet $tweakName $Impact; return }
    if ($p.ValidRegistryValues -and (@($p.ValidRegistryValues) -notcontains $Value)) {
        Out-Result NotSupported $tweakName $Impact "driver does not offer value $Value"; return
    }
    $adapterName = $Adapter.Name
    Invoke-Change -ChgTweak $tweakName -ChgImpact $Impact -ChgDetail "$Keyword : $cur -> $Value" `
        -ChgUndo ("Get-NetAdapterAdvancedProperty -Name {0} -AllProperties | Where-Object {{ `$_.RegistryKeyword -eq {1} }} | Set-NetAdapterAdvancedProperty -RegistryValue {2} -NoRestart" -f (Q $adapterName), (Q $Keyword), (Q $cur)) `
        -ChgAction {
            $p | Set-NetAdapterAdvancedProperty -RegistryValue $Value -NoRestart -ErrorAction Stop
            $script:NicsToRestart[$adapterName] = $true
        }
}

function Set-NicDisplayValue {
    param($Adapter, [string]$DisplayNamePattern, [string]$ValuePattern, [string]$Label, [int]$Impact)
    $p = Get-NetAdapterAdvancedProperty -Name $Adapter.Name -ErrorAction SilentlyContinue |
         Where-Object { $_.DisplayName -match $DisplayNamePattern } | Select-Object -First 1
    if (-not $p) { return }
    $tweakName = "$($Adapter.Name): $Label"
    $target = @($p.ValidDisplayValues) | Where-Object { $_ -match $ValuePattern } | Select-Object -First 1
    if (-not $target) { Out-Result NotSupported $tweakName $Impact 'driver offers no matching value'; return }
    $cur = [string]$p.DisplayValue
    if ($cur -eq $target) { Out-Result AlreadySet $tweakName $Impact; return }
    $adapterName = $Adapter.Name; $dn = $p.DisplayName
    Invoke-Change -ChgTweak $tweakName -ChgImpact $Impact -ChgDetail "'$dn' : $cur -> $target" `
        -ChgUndo ("Set-NetAdapterAdvancedProperty -Name {0} -DisplayName {1} -DisplayValue {2} -NoRestart" -f (Q $adapterName), (Q $dn), (Q $cur)) `
        -ChgAction {
            $p | Set-NetAdapterAdvancedProperty -DisplayValue $target -NoRestart -ErrorAction Stop
            $script:NicsToRestart[$adapterName] = $true
        }
}


# =====================================================================================
#  SPEC DETECTION (everything below adapts to this)
# =====================================================================================
function Get-FluAcerSpecs {
    $cs   = Get-CimInstance Win32_ComputerSystem
    $cpu  = Get-CimInstance Win32_Processor | Select-Object -First 1
    $enc  = Get-CimInstance Win32_SystemEnclosure -ErrorAction SilentlyContinue
    $bat  = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
    $cv   = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $gpus = @(Get-CimInstance Win32_VideoController |
              Where-Object { $_.Name -notmatch 'Microsoft Basic|Remote|Virtual|Parsec|Meta Virtual|DisplayLink|Mirage' })
    $disks = @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
    $nics  = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceDescription -notmatch 'Bluetooth' })
    $dimms = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue)

    $laptopChassis = 8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32
    $isLaptop = ($bat.Count -gt 0) -or ($cs.PCSystemType -eq 2) -or
                (@($enc.ChassisTypes | Where-Object { $_ -in $laptopChassis }).Count -gt 0)

    # Modern Standby: "S0" listed in the first (available) block of powercfg /a
    $s0 = $false
    try {
        $a = (& powercfg.exe /a) -join "`n"
        $firstBlock = ($a -split "`n\s*`n")[0]
        $s0 = $firstBlock -match 'S0'
    } catch { }

    $gpuInfo = foreach ($g in $gpus) {
        $n = $g.Name
        $vendor = if ($n -match 'NVIDIA|GeForce|Quadro|RTX|GTX') { 'NVIDIA' } elseif ($n -match 'AMD|Radeon') { 'AMD' } elseif ($n -match 'Intel') { 'Intel' } else { 'Other' }
        $discrete = ($vendor -eq 'NVIDIA') -or ($n -match 'Radeon.*\b(RX|Pro)\b') -or ($n -match 'Arc.*\bA\d{3}|Arc.*\bB\d{3}')
        [pscustomobject]@{ Name = $n; Vendor = $vendor; Discrete = $discrete; DriverDate = $g.DriverDate
                           CurrentHz = $g.CurrentRefreshRate; MaxHz = $g.MaxRefreshRate }
    }
    $gpuInfo = @($gpuInfo)
    $hasD = @($gpuInfo | Where-Object Discrete).Count -gt 0
    $hasI = @($gpuInfo | Where-Object { -not $_.Discrete }).Count -gt 0

    $internal = @($disks | Where-Object { "$($_.BusType)" -ne 'USB' })
    $sysLetter = $env:SystemDrive.TrimEnd(':')
    $sysDiskNum = (Get-Partition -DriveLetter $sysLetter -ErrorAction SilentlyContinue).DiskNumber
    $sysPd = $disks | Where-Object { "$($_.DeviceId)" -eq "$sysDiskNum" } | Select-Object -First 1

    [pscustomobject]@{
        ComputerName     = $env:COMPUTERNAME
        Manufacturer     = $cs.Manufacturer
        Model            = $cs.Model
        IsAcer           = ($cs.Manufacturer -match 'Acer')
        IsLaptop         = [bool]$isLaptop
        IsModernStandby  = [bool]$s0
        OsName           = if ([int]$cv.CurrentBuildNumber -ge 22000) { $cv.ProductName -replace 'Windows 10', 'Windows 11' } else { $cv.ProductName }  # ProductName still says 10 on Win11
        OsDisplayVersion = $cv.DisplayVersion
        OsBuild          = [int]$cv.CurrentBuildNumber
        CpuName          = ($cpu.Name -replace '\s+', ' ').Trim()
        CpuVendor        = if ($cpu.Manufacturer -match 'Intel') { 'Intel' } elseif ($cpu.Manufacturer -match 'AMD') { 'AMD' } else { $cpu.Manufacturer }
        Cores            = $cpu.NumberOfCores
        Threads          = $cpu.NumberOfLogicalProcessors
        RamGB            = [math]::Round($cs.TotalPhysicalMemory / 1GB)
        Dimms            = $dimms
        Gpus             = $gpuInfo
        HasDiscreteGpu   = $hasD
        IsHybridGraphics = ($hasD -and $hasI)
        HasNvidia        = @($gpuInfo | Where-Object Vendor -eq 'NVIDIA').Count -gt 0
        HasAmdGpu        = @($gpuInfo | Where-Object Vendor -eq 'AMD').Count -gt 0
        Disks            = $disks
        HasInternalHdd   = @($internal | Where-Object { "$($_.MediaType)" -eq 'HDD' }).Count -gt 0
        HasNvme          = @($internal | Where-Object { "$($_.BusType)" -eq 'NVMe' }).Count -gt 0
        SystemDriveLetter= $sysLetter
        SystemDiskIsSsd  = ($sysPd -and ("$($sysPd.MediaType)" -eq 'SSD' -or "$($sysPd.BusType)" -eq 'NVMe'))
        Nics             = $nics
        WifiNics         = @($nics | Where-Object { $_.NdisPhysicalMedium -eq 9 -or $_.InterfaceDescription -match 'Wi-?Fi|Wireless|802\.11|WLAN' })
        HasKillerNic     = @($nics | Where-Object { $_.InterfaceDescription -match 'Killer' }).Count -gt 0
    }
}

function Show-Specs($S) {
    Write-Host ''
    Write-Host '  Detected hardware' -ForegroundColor White
    Write-Host ('    Computer : {0}  ({1} {2})  {3}' -f $S.ComputerName, $S.Manufacturer, $S.Model, $(if ($S.IsLaptop) { 'LAPTOP' } else { 'DESKTOP' }))
    Write-Host ('    OS       : {0} {1} (build {2}){3}' -f $S.OsName, $S.OsDisplayVersion, $S.OsBuild, $(if ($S.IsModernStandby) { ', Modern Standby (S0)' } else { '' }))
    Write-Host ('    CPU      : {0}  [{1}C/{2}T, {3}]' -f $S.CpuName, $S.Cores, $S.Threads, $S.CpuVendor)
    Write-Host ('    RAM      : {0} GB in {1} module(s)' -f $S.RamGB, $S.Dimms.Count)
    foreach ($g in $S.Gpus) { Write-Host ('    GPU      : {0}  [{1}]' -f $g.Name, $(if ($g.Discrete) { 'discrete' } else { 'integrated' })) }
    foreach ($d in $S.Disks) { Write-Host ('    Disk     : {0}  [{1}, {2}, {3:N0} GB]' -f $d.FriendlyName, $d.MediaType, $d.BusType, ($d.Size / 1GB)) }
    foreach ($n in $S.Nics) { Write-Host ('    NIC      : {0}  [{1}]' -f $n.InterfaceDescription, $n.Status) }
    Write-Host ''
    Write-Host '  Decisions based on these specs' -ForegroundColor White
    if ($S.IsLaptop) {
        Write-Host '    - Laptop: power changes are AC-only on the current plan; battery behaviour, the Power mode slider and OEM thermal tuning stay intact.'
        Write-Host '    - Laptop: hibernation and EcoQoS power throttling are kept (unless forced at the top).'
    } else {
        Write-Host '    - Desktop: creates/activates a "FluAcer Gaming" plan based on Ultimate Performance.'
    }
    if ($S.IsModernStandby) { Write-Host '    - Modern Standby: power plan is tuned in place, never swapped.' }
    if ($S.HasDiscreteGpu)  { Write-Host '    - Discrete GPU present: Hardware-accelerated GPU scheduling will be enabled.' }
    if ($S.IsHybridGraphics){ Write-Host '    - Hybrid graphics: games listed in $HighPerfGpuApps get pinned to the dGPU.' }
    if ($S.HasInternalHdd)  { Write-Host '    - Internal HDD present: SysMain stays on (it helps HDD launch times).' } else { Write-Host '    - All-SSD storage: SysMain can be disabled.' }
    if ($S.HasKillerNic)    { Write-Host '    - Killer NIC present: the Ndu driver is disabled (known non-paged pool leak with Killer).' }
    if ($S.WifiNics.Count)  { Write-Host '    - Wi-Fi present: Wi-Fi power saving off on AC, roaming aggressiveness lowered.' }
}


# =====================================================================================
#  0. SAFETY: RESTORE POINT + EXPORTS
# =====================================================================================
function Invoke-SafetySection {
    Start-Section '0. SAFETY: restore point and backups'
    if ($DryRun) {
        Out-Result WouldChange "Create System Restore point '$RestorePointName'" 0
        Out-Result WouldChange 'Export active power plan and BCD store' 0
        return
    }
    # Windows allows only one restore point per 24 h by default (SystemRestorePointCreationFrequency,
    # default 1440 min). Lower it to 0 for this run, then put the previous value back.
    $srKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
    $srPrev = Get-RegValueState $srKey 'SystemRestorePointCreationFrequency'
    $ok = $false
    try {
        Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop
        New-ItemProperty -LiteralPath $srKey -Name 'SystemRestorePointCreationFrequency' -PropertyType DWord -Value 0 -Force | Out-Null
        Write-Host '  Creating restore point (can take a minute)...' -ForegroundColor Gray
        Checkpoint-Computer -Description $RestorePointName -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
        $ok = [bool](Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Where-Object Description -eq $RestorePointName)
    } catch {
        Write-Warning "Restore point failed: $($_.Exception.Message)"
    } finally {
        if ($srPrev.Exists) {
            New-ItemProperty -LiteralPath $srKey -Name 'SystemRestorePointCreationFrequency' -PropertyType $srPrev.Kind -Value $srPrev.Value -Force | Out-Null
        } else {
            Remove-ItemProperty -LiteralPath $srKey -Name 'SystemRestorePointCreationFrequency' -ErrorAction SilentlyContinue
        }
    }
    if ($ok) { Out-Result Changed "Restore point '$RestorePointName' created" 0 }
    elseif ($ContinueWithoutRestore) { Out-Result Failed 'Restore point NOT created; continuing ($ContinueWithoutRestore = $true)' 0 }
    else { throw 'Restore point could not be created. Aborting (set $ContinueWithoutRestore = $true to override).' }

    try {
        $active = Get-ActiveSchemeGuid
        $null = Invoke-Native powercfg.exe @('/export', (Join-Path $BackupRoot "power-plan-$active.pow"), $active)
        $null = Invoke-Native bcdedit.exe @('/export', (Join-Path $BackupRoot 'bcd-backup.bcd'))
        Out-Result Changed "Exported power plan and BCD store to $BackupRoot" 0
    } catch { Out-Result Failed 'Export power plan / BCD' 0 $_.Exception.Message }
}


# =====================================================================================
#  1. POWER
# =====================================================================================
function Invoke-PowerSection {
    Start-Section '1. POWER: plan, CPU boost behaviour, device link power'
    # Power-setting GUIDs (powercfg aliases in brackets)
    $SUB_PROCESSOR = '54533251-82be-4824-96c1-47b60b740d00'  # [SUB_PROCESSOR]
    $PERFEPP       = '36687f9e-e3a5-4dbf-b1dc-15eb381c6863'  # [PERFEPP]  EPP, class 0 / non-hybrid cores
    $PERFEPP1      = '36687f9e-e3a5-4dbf-b1dc-15eb381c6864'  # [PERFEPP1] EPP, class 1 (P-cores on hybrid Intel)
    $PERFBOOSTMODE = 'be337238-0d82-4146-a960-4f3749d470c7'  # [PERFBOOSTMODE]
    $CPMINCORES    = '0cc5b647-c1df-4637-891a-dec35c318583'  # [CPMINCORES]
    $CPMINCORES1   = '0cc5b647-c1df-4637-891a-dec35c318584'  # [CPMINCORES1]
    $SUB_PCIE      = '501a4d13-42af-4429-9fd1-a8218c268e20'  # [SUB_PCIEXPRESS]
    $ASPM          = 'ee12f906-d277-404b-b6da-e5fa1a576df5'  # [ASPM]
    $SUB_USB       = '2a737441-1930-4402-8d77-b2bebba308a3'
    $USBSUSPEND    = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
    $SUB_DISK      = '0012ee47-9041-4b5d-9b77-535fba8b1442'  # [SUB_DISK]
    $DISKIDLE      = '6738e2c4-e8a5-4a42-b16a-e040e769756e'  # [DISKIDLE]
    $SUB_WIFI      = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'
    $WIFIPOWER     = '12bbebe6-58d6-4636-95bb-3217ef867c1a'
    $SUB_AMDGFX    = 'e276e160-7cb0-43c6-b20b-73f5dce39954'
    $AMDSWITCH     = 'a1662ab2-9d34-4e53-ba8b-2639b9e20857'
    $ULTIMATE      = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
    $HIGHPERF      = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'

    $orig = Get-ActiveSchemeGuid
    $strategy = $PowerPlanStrategy
    if ($strategy -eq 'Auto') { $strategy = if ($Specs.IsLaptop -or $Specs.IsModernStandby) { 'TuneCurrent' } else { 'CustomPlan' } }
    if ($strategy -eq 'CustomPlan' -and $Specs.IsModernStandby) { $strategy = 'TuneCurrent' }
    $target = $orig

    # -----------------------------------------------------------------------------
    # [Impact 3/5] Dedicated "FluAcer Gaming" plan (desktops), cloned from Ultimate Performance
    #   What:      Ultimate Performance removes micro power-management latencies (min CPU state 100%,
    #              no core parking, no disk/PCIe idle). Cloned so the original plans stay untouched.
    #   Default:   Balanced (381b4222-...) is active.
    #   Trade-off: Higher idle power draw/heat (desktop: ~5-20 W). Laptops skip this (see TuneCurrent).
    # -----------------------------------------------------------------------------
    if ($strategy -eq 'CustomPlan') {
        $existing = Find-PowerSchemeByName 'FluAcer Gaming'
        if ($existing) {
            $target = $existing
            Out-Result Info "Reusing existing 'FluAcer Gaming' plan $existing" 3
            if ($orig -ne $existing) { Add-Undo "powercfg.exe /setactive $orig" }
        } elseif ($DryRun) {
            Out-Result WouldChange "Create 'FluAcer Gaming' plan from Ultimate Performance and activate it" 3 'values below are compared to the CURRENT plan'
        } else {
            $guid = $null
            foreach ($base in @($ULTIMATE, $HIGHPERF)) {
                $out = (& powercfg.exe /duplicatescheme $base 2>&1) -join ' '
                if ($LASTEXITCODE -eq 0 -and $out -match $GuidRx) { $guid = $Matches[1].ToLower(); break }
            }
            if ($guid) {
                $null = & powercfg.exe /changename $guid 'FluAcer Gaming' 'Created by FluAcer-Tune.ps1: tuned for low latency on AC power'
                $target = $guid
                $script:PowerSchemeIsNew = $true
                Add-Undo "powercfg.exe /setactive $orig; powercfg.exe /delete $guid"
                Out-Result Changed "Created 'FluAcer Gaming' plan ($guid)" 3
            } else {
                Out-Result Failed "Create 'FluAcer Gaming' plan" 3 'duplicatescheme failed; tuning the current plan instead'
            }
        }
    } else {
        Out-Result Info "Tuning AC values of the current plan $orig (battery/DC values untouched)" 0
    }

    # -----------------------------------------------------------------------------
    # [Impact 3/5] Energy Performance Preference (EPP) = 0 on AC (both core classes)
    #   What:      Tells Intel Speed Shift / AMD CPPC to favour performance: clocks ramp up in ~1 ms
    #              instead of waiting for sustained load. A big part of "snappiness".
    #   Default:   Balanced is OEM/plan dependent (often 25-33 on AC); High/Ultimate Performance = 0.
    #   Trade-off: More heat and fan noise when plugged in. Battery (DC) value is not touched.
    # -----------------------------------------------------------------------------
    Set-PowerAcValue $target $SUB_PROCESSOR $PERFEPP  0 'CPU energy/performance preference = 0 (AC)' 3
    Set-PowerAcValue $target $SUB_PROCESSOR $PERFEPP1 0 'CPU EPP for performance-core class = 0 (AC, hybrid CPUs)' 3

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Processor boost mode = Aggressive (2) on AC
    #   What:      Always use turbo when the scheduler requests more performance.
    #   Default:   Aggressive (2) on most systems; some OEM plans ship "Enabled" (1).
    #   Trade-off: Higher package power and temperature under bursty load.
    # -----------------------------------------------------------------------------
    Set-PowerAcValue $target $SUB_PROCESSOR $PERFBOOSTMODE 2 'Processor boost mode = Aggressive (AC)' 2

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Core parking minimum = 100% on AC (unparks all cores, both classes)
    #   What:      Parked cores take time to wake when a game spawns threads, which shows up as
    #              micro-stutter in CPU-heavy scenes.
    #   Default:   Balanced often 10% (OEM dependent; hidden setting); Ultimate/High Performance 100%.
    #   Trade-off: Slightly higher idle power on AC. Battery behaviour unchanged.
    # -----------------------------------------------------------------------------
    Set-PowerAcValue $target $SUB_PROCESSOR $CPMINCORES  100 'Core parking: min unparked cores = 100% (AC)' 2
    Set-PowerAcValue $target $SUB_PROCESSOR $CPMINCORES1 100 'Core parking (P-core class): min = 100% (AC)' 2

    # -----------------------------------------------------------------------------
    # [Impact 2/5] PCI Express Link State Power Management = Off on AC
    #   What:      ASPM puts the GPU/NVMe/Wi-Fi PCIe links into L0s/L1. Waking them adds latency
    #              (microseconds to milliseconds) and can cause frametime spikes on some laptops.
    #   Default:   Balanced = Moderate power savings (1); High/Ultimate = Off (0).
    #   Trade-off: A few watts more on AC.
    # -----------------------------------------------------------------------------
    Set-PowerAcValue $target $SUB_PCIE $ASPM 0 'PCIe Link State Power Management = Off (AC)' 2

    # -----------------------------------------------------------------------------
    # [Impact 1/5] USB selective suspend = Disabled on AC
    #   What:      Stops Windows from suspending idle USB devices: fixes mouse "wake lag", headset/DAC
    #              dropouts and controller disconnects.
    #   Default:   Enabled (1).
    #   Trade-off: Marginally higher power on AC.
    # -----------------------------------------------------------------------------
    Set-PowerAcValue $target $SUB_USB $USBSUSPEND 0 'USB selective suspend = Disabled (AC)' 1

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Turn off hard disk after = Never on AC
    #   What:      Avoids multi-second spin-up stalls when a game streams from an HDD; harmless on SSDs.
    #   Default:   20 minutes (1200 s).
    #   Trade-off: HDDs keep spinning while plugged in.
    # -----------------------------------------------------------------------------
    Set-PowerAcValue $target $SUB_DISK $DISKIDLE 0 'Turn off hard disk after = Never (AC)' 1

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Wi-Fi adapter power saving = Maximum Performance on AC
    #   What:      Stops 802.11 power-save polling, which shows up as periodic ping spikes.
    #   Default:   Maximum Performance on AC in stock Balanced, but some OEM plans ship Medium.
    #   Trade-off: None worth noting on AC.
    # -----------------------------------------------------------------------------
    if ($Specs.WifiNics.Count) { Set-PowerAcValue $target $SUB_WIFI $WIFIPOWER 0 'Wi-Fi power saving = Maximum Performance (AC)' 1 }

    # -----------------------------------------------------------------------------
    # [Impact 3/5] AMD switchable graphics = Maximize performance on AC (AMD GPU systems only)
    #   What:      Lets the AMD dGPU take apps it would otherwise leave on the iGPU.
    #   Default:   Plan dependent, usually "Optimize performance" (2).
    #   Trade-off: dGPU wakes more often on AC.
    # -----------------------------------------------------------------------------
    if ($Specs.HasAmdGpu) { Set-PowerAcValue $target $SUB_AMDGFX $AMDSWITCH 3 'AMD switchable graphics = Maximize performance (AC)' 3 }

    # Activate (also re-applies the edited AC values of an already-active plan).
    if (-not $DryRun) { $null = & powercfg.exe /setactive $target }

    # -----------------------------------------------------------------------------
    # [Impact 2/5 desktop | 1/5 laptop] Disable Power Throttling (EcoQoS) globally
    #   What:      Windows parks background/minimised processes on efficient cores at low clocks.
    #              Games alt-tabbed or overlays/voice chat can get throttled and hitch.
    #   Default:   Not set (throttling enabled).
    #   Trade-off: Higher power use by background apps; on laptops this hurts battery life, which is
    #              why Auto skips it on laptops.
    # -----------------------------------------------------------------------------
    if (Resolve-Choice $DisablePowerThrottling (-not $Specs.IsLaptop)) {
        Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling' -Name 'PowerThrottlingOff' -Value 1 `
            -Tweak 'Disable Power Throttling (EcoQoS)' -Impact $(if ($Specs.IsLaptop) { 1 } else { 2 })
    } else { Out-Result Skipped 'Disable Power Throttling (EcoQoS)' 1 'laptop: kept for battery life' }

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Disable Fast Startup (hybrid shutdown)
    #   What:      "Shut down" then does a real shutdown, so drivers and the kernel start clean.
    #              Fixes uptime-related driver weirdness (audio, NIC, GPU) and dual-boot NTFS locks.
    #   Default:   HiberbootEnabled = 1.
    #   Trade-off: Cold boot is a few seconds slower. Restart behaviour is unchanged.
    # -----------------------------------------------------------------------------
    if (Resolve-Choice $DisableFastStartup $true) {
        Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' -Value 0 `
            -Tweak 'Disable Fast Startup (clean kernel on every boot)' -Impact 1
    }
}


# =====================================================================================
#  2. SCHEDULER / MMCSS / TIMERS / GPU SCHEDULING
# =====================================================================================
function Invoke-SchedulerSection {
    Start-Section '2. SCHEDULER: quantum, MMCSS, timer resolution, GPU scheduling'

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Win32PrioritySeparation = 0x26 (short, variable quanta, 3:1 foreground boost)
    #   What:      Gives the foreground window's threads 3x longer time slices than background threads.
    #   Default:   2, which on client Windows means the same thing. This writes it explicitly to undo
    #              "Adjust for best performance of: Background services" or an earlier bad tweak.
    #   Trade-off: Background work (encoding, compiles) runs a little slower while you game.
    # -----------------------------------------------------------------------------
    if ($SetPrioritySeparation) {
        Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' -Name 'Win32PrioritySeparation' -Value 0x26 `
            -Tweak 'Foreground quantum boost (Win32PrioritySeparation = 0x26)' -Impact 1
    }

    $mm = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
    # -----------------------------------------------------------------------------
    # [Impact 2/5] MMCSS SystemResponsiveness = 10
    #   What:      Share of CPU that MMCSS reserves for low-priority work while multimedia/game threads
    #              registered with MMCSS run. 10 is the lowest value Windows honours.
    #   Default:   20 (%).
    #   Trade-off: Background tasks get less CPU while audio/game MMCSS threads are busy.
    # -----------------------------------------------------------------------------
    Set-RegValue -Path $mm -Name 'SystemResponsiveness' -Value 10 -Tweak 'MMCSS SystemResponsiveness = 10%' -Impact 2

    # -----------------------------------------------------------------------------
    # [Impact 2/5] MMCSS NetworkThrottlingIndex = 0xFFFFFFFF (disabled)
    #   What:      While MMCSS audio/video plays, Windows caps non-multimedia network packet processing
    #              (~10 packets/ms). Gaming with Discord or music running triggers this.
    #   Default:   10.
    #   Trade-off: Slightly higher DPC load during heavy network transfers while audio is playing.
    # -----------------------------------------------------------------------------
    Set-RegValue -Path $mm -Name 'NetworkThrottlingIndex' -Value 0xFFFFFFFF -Tweak 'MMCSS network throttling disabled' -Impact 2

    # -----------------------------------------------------------------------------
    # [Impact 1/5] MMCSS "Games" task profile: Priority 6, Scheduling Category High, SFIO High
    #   What:      Raises CPU and I/O priority for threads that register with the "Games" MMCSS task.
    #   Default:   GPU Priority 8, Priority 2, Scheduling Category "Medium", SFIO Priority "Normal".
    #   Trade-off: Only affects titles/engines that use MMCSS "Games" (a minority); no downside otherwise.
    # -----------------------------------------------------------------------------
    $games = "$mm\Tasks\Games"
    Set-RegValue -Path $games -Name 'GPU Priority'        -Value 8      -Tweak 'MMCSS Games: GPU Priority = 8' -Impact 1
    Set-RegValue -Path $games -Name 'Priority'            -Value 6      -Tweak 'MMCSS Games: CPU Priority = 6' -Impact 1
    Set-RegValue -Path $games -Name 'Scheduling Category' -Value 'High' -Type String -Tweak 'MMCSS Games: Scheduling Category = High' -Impact 1
    Set-RegValue -Path $games -Name 'SFIO Priority'       -Value 'High' -Type String -Tweak 'MMCSS Games: SFIO (I/O) Priority = High' -Impact 1

    # -----------------------------------------------------------------------------
    # [Impact 2/5] GlobalTimerResolutionRequests = 1 (Windows 11 / Server 2022+)
    #   What:      Since Win11, a process's high-resolution timer request is ignored while its window
    #              is minimised or occluded. This puts back the old global behaviour, which helps
    #              frame limiters, Reflex/limiter tools, and games running behind an overlay or on a
    #              second monitor.
    #   Default:   Not set (per-process, occlusion-aware).
    #   Trade-off: More timer interrupts when any app asks for 1 ms (power/battery). Reboot required.
    # -----------------------------------------------------------------------------
    if ($Specs.OsBuild -ge 22000) {
        Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\kernel' -Name 'GlobalTimerResolutionRequests' -Value 1 `
            -Tweak 'Honour timer-resolution requests globally' -Impact 2
        $script:RebootNeeded = $true
    }

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Hardware-accelerated GPU scheduling (HAGS) = On  (only with a capable dGPU)
    #   What:      The GPU manages its own VRAM work queue, which lowers CPU overhead and latency.
    #              Required for NVIDIA DLSS Frame Generation.
    #   Default:   On for supported GPUs on clean Win11 installs (2); 1 = Off.
    #   Trade-off: A few older titles/drivers stutter with it; switch it off in Settings > Display >
    #              Graphics if you see that. Reboot required.
    # -----------------------------------------------------------------------------
    if ($EnableHags -and $Specs.HasDiscreteGpu) {
        Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name 'HwSchMode' -Value 2 `
            -Tweak 'Hardware-accelerated GPU scheduling = On' -Impact 2
        $script:RebootNeeded = $true
    } elseif ($EnableHags) { Out-Result Skipped 'Hardware-accelerated GPU scheduling' 2 'no discrete GPU detected' }
}


# =====================================================================================
#  3. GAMING
# =====================================================================================
function Invoke-GamingSection {
    Start-Section '3. GAMING: Game Mode, capture, flip model, dGPU pinning'

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Game Mode = On
    #   What:      Prioritises the game's threads and stops Windows Update from installing drivers or
    #              showing restart notifications while you play.
    #   Default:   On (1) on Win11; enforced in case an old "tweak" turned it off.
    #   Trade-off: None meaningful on current builds.
    # -----------------------------------------------------------------------------
    Set-RegValue -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'AutoGameModeEnabled' -Value 1 -Tweak 'Game Mode = On' -Impact 2
    Set-RegValue -Path 'HKCU:\Software\Microsoft\GameBar' -Name 'AllowAutoGameMode'   -Value 1 -Tweak 'Game Mode allowed' -Impact 2

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Game DVR / background capture = Off
    #   What:      Stops Xbox Game Bar's capture pipeline from hooking games and from recording
    #              "the last 30 s" in the background (which uses the GPU video encoder and disk).
    #   Default:   GameDVR_Enabled 1; background recording off unless you turned it on. If you had,
    #              the gain is closer to 4/5.
    #   Trade-off: No Win+Alt+G clips. Game Bar itself (overlay, performance widget, Xbox social) still works.
    # -----------------------------------------------------------------------------
    Set-RegValue -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled' -Value 0 -Tweak 'Game DVR capture hooks = Off' -Impact 2
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' -Name 'AppCaptureEnabled' -Value 0 -Tweak 'Game Bar app capture = Off' -Impact 2
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' -Name 'HistoricalCaptureEnabled' -Value 0 -Tweak 'Background recording = Off' -Impact 2

    # -----------------------------------------------------------------------------
    # [Impact 3/5] "Optimizations for windowed games" (flip-model upgrade) + VRR optimizations
    #   What:      Upgrades DX10/11 games in windowed/borderless mode from blt to flip presentation:
    #              lower latency, tear-free borderless, and VRR/G-Sync in windowed games.
    #              This skips the common "disable Fullscreen Optimizations" tweak, which is
    #              counterproductive on Win11 (breaks Auto HDR, slower alt-tab, no latency gain).
    #   Default:   Off unless enabled in Settings (newer builds may enable it). Other keys in this
    #              value (e.g. AutoHDREnable) are preserved.
    #   Trade-off: Rare conflicts with very old overlays or capture tools; per-game opt-out in
    #              Settings > System > Display > Graphics.
    # -----------------------------------------------------------------------------
    $dxKey = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'
    $curDx = (Get-RegValueState $dxKey 'DirectXUserGlobalSettings').Value
    $chg = [ordered]@{ SwapEffectUpgradeEnable = '1' }
    if ($EnableVrrOptimizations) { $chg['VRROptimizeEnable'] = '1' }
    Set-RegValue -Path $dxKey -Name 'DirectXUserGlobalSettings' -Value (Merge-KeyValueString $curDx $chg) -Type String `
        -Tweak 'Optimizations for windowed games + VRR optimizations' -Impact 3

    # -----------------------------------------------------------------------------
    # [Impact 5/5 when it applies] Pin listed games to the high-performance GPU (hybrid laptops)
    #   What:      Per-app GPU preference (same as Settings > Display > Graphics > High performance).
    #              Stops Optimus/AMD switchable graphics from leaving a game on the iGPU.
    #   Default:   "Let Windows decide".
    #   Trade-off: The dGPU always wakes for these apps (battery). No effect on desktops/MUX dGPU mode.
    # -----------------------------------------------------------------------------
    if ($Specs.IsHybridGraphics) {
        if ($HighPerfGpuApps.Count -eq 0) { Out-Result Info 'Hybrid graphics detected: add game .exe paths to $HighPerfGpuApps to pin them to the dGPU' 5 }
        foreach ($exe in $HighPerfGpuApps) {
            if (-not (Test-Path -LiteralPath $exe)) { Out-Result Skipped "Pin to dGPU: $exe" 5 'file not found'; continue }
            $curApp = (Get-RegValueState $dxKey $exe).Value
            Set-RegValue -Path $dxKey -Name $exe -Value (Merge-KeyValueString $curApp ([ordered]@{ GpuPreference = '2' })) -Type String `
                -Tweak "Pin to high-performance GPU: $(Split-Path $exe -Leaf)" -Impact 5
        }
    }
}


# =====================================================================================
#  4. INPUT
# =====================================================================================
function Invoke-InputSection {
    Start-Section '4. INPUT: mouse, keyboard, accessibility hotkeys'

    # -----------------------------------------------------------------------------
    # [Impact 3/5] Mouse acceleration ("Enhance pointer precision") = Off
    #   What:      1:1 mouse movement, so the same hand movement always gives the same cursor/aim distance.
    #   Default:   MouseSpeed "1", MouseThreshold1 "6", MouseThreshold2 "10" (acceleration on).
    #   Trade-off: The desktop cursor may feel slower; raise the pointer speed or mouse DPI to compensate.
    #              Raw-input games ignore this anyway; it matters for games and launchers that don't use raw input.
    # -----------------------------------------------------------------------------
    if ($DisableMouseAcceleration) {
        $m = 'HKCU:\Control Panel\Mouse'
        Set-RegValue -Path $m -Name 'MouseSpeed'      -Value '0' -Type String -Tweak 'Mouse acceleration off (MouseSpeed)' -Impact 3
        Set-RegValue -Path $m -Name 'MouseThreshold1' -Value '0' -Type String -Tweak 'Mouse acceleration off (Threshold1)' -Impact 3
        Set-RegValue -Path $m -Name 'MouseThreshold2' -Value '0' -Type String -Tweak 'Mouse acceleration off (Threshold2)' -Impact 3
        if (-not $DryRun) {
            # Apply live (SPI_SETMOUSE) so no sign-out is needed.
            try {
                if (-not ('FluAcer.Native' -as [type])) {
                    Add-Type -Namespace FluAcer -Name Native -MemberDefinition '[DllImport("user32.dll", SetLastError=true)] public static extern bool SystemParametersInfo(uint a, uint b, int[] c, uint d);'
                }
                [void][FluAcer.Native]::SystemParametersInfo(0x0004, 0, [int[]](0, 0, 0), 0x02)
            } catch { }
        }
    }

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Keyboard repeat delay = shortest (0 = ~250 ms), repeat rate = fastest (31)
    #   What:      Held keys (movement/backspace/arrows in menus) start repeating sooner.
    #   Default:   KeyboardDelay "1" (~500 ms), KeyboardSpeed "31".
    #   Trade-off: Easier to get accidental repeats when typing slowly. Takes effect at next sign-in.
    # -----------------------------------------------------------------------------
    if ($FastKeyboardRepeat) {
        Set-RegValue -Path 'HKCU:\Control Panel\Keyboard' -Name 'KeyboardDelay' -Value '0'  -Type String -Tweak 'Keyboard repeat delay = shortest' -Impact 2
        Set-RegValue -Path 'HKCU:\Control Panel\Keyboard' -Name 'KeyboardSpeed' -Value '31' -Type String -Tweak 'Keyboard repeat rate = fastest' -Impact 2
    }

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Turn off the Sticky/Toggle/Filter Keys HOTKEY prompts (features stay available)
    #   What:      Pressing Shift 5x or holding Shift 8 s mid-game no longer pops a dialog that
    #              alt-tabs you out of a fullscreen game.
    #   Default:   StickyKeys Flags "510", ToggleKeys "62", Keyboard Response "126".
    #   Trade-off: The shortcut to turn these accessibility features on is gone; Settings >
    #              Accessibility > Keyboard still has them.
    # -----------------------------------------------------------------------------
    $acc = 'HKCU:\Control Panel\Accessibility'
    Set-RegValue -Path "$acc\StickyKeys"        -Name 'Flags' -Value '506' -Type String -Tweak 'Sticky Keys hotkey prompt off' -Impact 2
    Set-RegValue -Path "$acc\ToggleKeys"        -Name 'Flags' -Value '58'  -Type String -Tweak 'Toggle Keys hotkey prompt off' -Impact 2
    Set-RegValue -Path "$acc\Keyboard Response" -Name 'Flags' -Value '122' -Type String -Tweak 'Filter Keys hotkey prompt off' -Impact 2
}


# =====================================================================================
#  5. UI RESPONSIVENESS (no visual sacrifices)
# =====================================================================================
function Invoke-UiSection {
    Start-Section '5. UI RESPONSIVENESS (animations/transparency untouched)'

    # -----------------------------------------------------------------------------
    # [Impact 2/5] MenuShowDelay = 100 ms
    #   What:      Hover delay before cascading/context submenus open. Menus still animate.
    #   Default:   "400".
    #   Trade-off: Submenus can open when you sweep the mouse across them.
    # -----------------------------------------------------------------------------
    Set-RegValue -Path 'HKCU:\Control Panel\Desktop' -Name 'MenuShowDelay' -Value '100' -Type String -Tweak 'Submenu hover delay 400 -> 100 ms' -Impact 2

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Startup-app launch delay = 0
    #   What:      Explorer normally holds back Run-key startup apps for ~10 s after sign-in. With 0,
    #              they start right away, so the desktop is "done" sooner.
    #   Default:   Not set (built-in delay).
    #   Trade-off: The first seconds after sign-in are busier. Trim startup apps (see report) for best results.
    # -----------------------------------------------------------------------------
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize' -Name 'StartupDelayInMSec' -Value 0 `
        -Tweak 'Remove startup-app launch delay' -Impact 2

    # -----------------------------------------------------------------------------
    # [Impact 1/5] File Explorer Home: don't query Office.com cloud files
    #   What:      Removes a network round-trip that makes File Explorer "Home" slow to fill in.
    #   Default:   1 (show).
    #   Trade-off: Cloud-only Microsoft 365 recent files no longer appear in Home. Local recents stay.
    # -----------------------------------------------------------------------------
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer' -Name 'ShowCloudFilesInQuickAccess' -Value 0 `
        -Tweak 'Explorer Home: skip Office.com cloud file lookup' -Impact 1
}


# =====================================================================================
#  6. NETWORK STACK
# =====================================================================================
function Invoke-NetworkSection {
    Start-Section '6. NETWORK: TCP stack, Nagle, P2P updates'
    Backup-RegistryKey 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'

    # -----------------------------------------------------------------------------
    # [Impact 4/5 if it had been disabled | 0 otherwise] TCP receive window auto-tuning = normal
    #   What:      Puts back the default that many old "gaming" guides disable (which caps download
    #              throughput badly on fast links).
    #   Default:   normal.
    #   Trade-off: None.
    # -----------------------------------------------------------------------------
    $ts = Get-NetTCPSetting -SettingName Internet -ErrorAction SilentlyContinue
    $at = if ($ts) { [string]$ts.AutoTuningLevelLocal } else { $null }
    if ($at -eq 'Normal') { Out-Result AlreadySet 'TCP auto-tuning = normal' 4 }
    else {
        $undo = if ($at) { "netsh.exe interface tcp set global autotuninglevel=$($at.ToLower()) | Out-Null" } else { $null }
        Invoke-Change -ChgTweak 'TCP auto-tuning = normal (undo a bad earlier tweak)' -ChgImpact 4 -ChgDetail "$at -> Normal" -ChgUndo $undo `
            -ChgAction { $null = Invoke-Native netsh.exe @('interface', 'tcp', 'set', 'global', 'autotuninglevel=normal') }
    }

    # -----------------------------------------------------------------------------
    # [Impact 2/5 if it had been disabled] Receive Side Scaling = Enabled
    #   What:      Spreads NIC receive processing across CPU cores instead of piling it on core 0
    #              (where it competes with the game's main thread).
    #   Default:   Enabled.
    #   Trade-off: None.
    # [Impact 1/5] Receive Segment Coalescing = Disabled
    #   What:      RSC merges incoming TCP segments to save CPU, at the cost of small delivery delays.
    #   Default:   Enabled (on NICs that support it).
    #   Trade-off: A bit more CPU for multi-gigabit downloads.
    # -----------------------------------------------------------------------------
    $og = Get-NetOffloadGlobalSetting -ErrorAction SilentlyContinue
    if ($og) {
        $rss = [string]$og.ReceiveSideScaling
        if ($rss -eq 'Enabled') { Out-Result AlreadySet 'Receive Side Scaling = Enabled' 2 }
        else {
            Invoke-Change -ChgTweak 'Receive Side Scaling = Enabled' -ChgImpact 2 -ChgDetail "$rss -> Enabled" `
                -ChgUndo "Set-NetOffloadGlobalSetting -ReceiveSideScaling $rss" `
                -ChgAction { Set-NetOffloadGlobalSetting -ReceiveSideScaling Enabled -ErrorAction Stop }
        }
        $rsc = [string]$og.ReceiveSegmentCoalescing
        if ($rsc -eq 'Disabled') { Out-Result AlreadySet 'Receive Segment Coalescing = Disabled' 1 }
        else {
            Invoke-Change -ChgTweak 'Receive Segment Coalescing = Disabled' -ChgImpact 1 -ChgDetail "$rsc -> Disabled" `
                -ChgUndo "Set-NetOffloadGlobalSetting -ReceiveSegmentCoalescing $rsc" `
                -ChgAction { Set-NetOffloadGlobalSetting -ReceiveSegmentCoalescing Disabled -ErrorAction Stop }
        }
    }

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Disable Nagle + delayed ACK on active interfaces (TcpAckFrequency=1, TCPNoDelay=1)
    #   What:      Sends small TCP packets right away and ACKs every segment. Helps TCP-based games
    #              (some MMOs/MOBAs, older titles). Most modern shooters use UDP, so they're unaffected.
    #   Default:   Not set (Nagle on, ACK every 2nd segment or after 200 ms).
    #   Trade-off: More small packets; slightly lower efficiency for bulk transfers on high-latency links.
    # -----------------------------------------------------------------------------
    foreach ($nic in @($Specs.Nics | Where-Object Status -eq 'Up')) {
        $ifKey = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($nic.InterfaceGuid)"
        if (-not (Test-Path -LiteralPath $ifKey)) { continue }
        Set-RegValue -Path $ifKey -Name 'TcpAckFrequency' -Value 1 -Tweak "$($nic.Name): ACK every segment (TcpAckFrequency)" -Impact 1
        Set-RegValue -Path $ifKey -Name 'TCPNoDelay'      -Value 1 -Tweak "$($nic.Name): Nagle off (TCPNoDelay)" -Impact 1
    }

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Delivery Optimization: download from Microsoft only, no peer upload
    #   What:      Stops Windows/Store updates being served to (and fetched from) other PCs, which
    #              can saturate upload bandwidth in the background and raise ping. Updates still download.
    #   Default:   1 (peers on the local network).
    #   Trade-off: Multi-PC homes download each update separately from Microsoft.
    #   Note:      This is the Settings toggle's own value (not a policy), so no "managed" banner.
    # -----------------------------------------------------------------------------
    Set-RegValue -Path 'Registry::HKEY_USERS\S-1-5-20\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Settings' `
        -Name 'DownloadMode' -Value 0 -Tweak 'Delivery Optimization peer-to-peer = Off' -Impact 2

    # -----------------------------------------------------------------------------
    # [Impact 2/5 with Killer NICs | 1/5 otherwise] Disable Ndu (Network Data Usage monitor driver)
    #   What:      Ndu has a long-known non-paged pool memory leak with Killer adapters (common in Acer
    #              Nitro/Predator laptops); RAM use creeps up over days of uptime.
    #   Default:   Start = 2 (automatic).
    #   Trade-off: Settings > Network > Data usage stops counting per-app usage. Reboot required.
    # -----------------------------------------------------------------------------
    if (Resolve-Choice $DisableNdu $Specs.HasKillerNic) {
        Set-RegValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\Ndu' -Name 'Start' -Value 4 `
            -Tweak 'Disable Ndu data-usage driver (Killer pool leak)' -Impact $(if ($Specs.HasKillerNic) { 2 } else { 1 })
        $script:RebootNeeded = $true
    }
}


# =====================================================================================
#  7. NIC DRIVER PROPERTIES
# =====================================================================================
function Invoke-NicDriverSection {
    Start-Section '7. NIC DRIVER: power saving, coalescing, Wi-Fi roaming (adapters restart briefly)'
    if (-not $Specs.Nics.Count) { Out-Result Skipped 'No physical network adapters found' 0; return }
    $restartQueued = $false

    foreach ($a in $Specs.Nics) {
        Backup-RegistryKey (Get-AdapterDriverKey $a.InterfaceGuid)
        if (-not $restartQueued) {
            Add-Undo "Get-NetAdapter -Physical | Where-Object Status -ne 'Disabled' | Restart-NetAdapter -Confirm:`$false"
            $restartQueued = $true
        }
        $isWifi = @($Specs.WifiNics | Where-Object InterfaceGuid -eq $a.InterfaceGuid).Count -gt 0

        # -------------------------------------------------------------------------
        # [Impact 2/5] Energy Efficient Ethernet / Green Ethernet / GigaLite / ULP = Off (wired)
        #   What:      802.3az EEE and vendor "green" modes put the PHY into low-power idle between
        #              packets; waking costs latency and causes ping spikes or link drops on some
        #              Realtek/Intel/Killer NICs. GigaLite can drop the link to 500 Mbps.
        #   Default:   Usually On/Enabled.
        #   Trade-off: ~0.5 W more on an idle wired link.
        # -------------------------------------------------------------------------
        if (-not $isWifi) {
            Set-NicKeyword $a '*EEE'                 '0' 'Energy Efficient Ethernet = Off' 2
            Set-NicKeyword $a 'EEELinkAdvertisement' '0' 'EEE link advertisement = Off (Intel)' 2
            Set-NicKeyword $a 'AdvancedEEE'          '0' 'Advanced EEE = Off (Realtek)' 2
            Set-NicKeyword $a 'EnableGreenEthernet'  '0' 'Green Ethernet = Off (Realtek)' 2
            Set-NicKeyword $a 'GigaLite'             '0' 'GigaLite (500 Mbps idle) = Off (Realtek)' 2
            Set-NicKeyword $a 'PowerSavingMode'      '0' 'Power Saving Mode = Off (Realtek)' 2
            Set-NicKeyword $a 'ULPMode'              '0' 'Ultra Low Power mode = Off (Intel)' 2
        }

        # -------------------------------------------------------------------------
        # [Impact 1/5] Packet Coalescing = Off
        #   What:      The NIC holds broadcast/multicast packets to batch interrupts (saves power,
        #              adds delay).
        #   Default:   Enabled.
        #   Trade-off: Slightly more CPU wakeups.
        # -------------------------------------------------------------------------
        Set-NicKeyword $a '*PacketCoalescing' '0' 'Packet Coalescing = Off' 1

        # -------------------------------------------------------------------------
        # [Impact 1/5] Interrupt Moderation = Off (optional, $DisableInterruptModeration)
        #   What:      One interrupt per packet instead of batching: ~10-50 us lower latency.
        #   Default:   Enabled.
        #   Trade-off: Much higher interrupt/DPC load at high throughput; can LOWER FPS on weak CPUs.
        # -------------------------------------------------------------------------
        if ($DisableInterruptModeration) { Set-NicKeyword $a '*InterruptModeration' '0' 'Interrupt Moderation = Off' 1 }

        if ($isWifi) {
            # ---------------------------------------------------------------------
            # [Impact 2/5] Wi-Fi Roaming Aggressiveness = Lowest
            #   What:      Fewer background scans for a "better" access point. Each scan briefly
            #              takes the radio off-channel, which shows up as 100-300 ms ping spikes in game.
            #   Default:   "3. Medium".
            #   Trade-off: Slower hand-off when you walk between mesh nodes/APs.
            # ---------------------------------------------------------------------
            Set-NicDisplayValue $a 'Roaming Aggressiveness' '^1\.|Lowest' 'Wi-Fi roaming aggressiveness = Lowest' 2

            # ---------------------------------------------------------------------
            # [Impact 1/5] MIMO Power Save Mode = No SMPS
            #   What:      Keeps all spatial streams active instead of powering antennas down.
            #   Default:   "Auto SMPS".
            #   Trade-off: Higher Wi-Fi power draw (noticeable on battery).
            # ---------------------------------------------------------------------
            Set-NicDisplayValue $a 'MIMO Power Save' 'No SMPS' 'Wi-Fi MIMO power save = No SMPS' 1
        }
    }

    if (-not $DryRun -and $script:NicsToRestart.Count) {
        Write-Host '  Restarting changed adapters (a few seconds offline)...' -ForegroundColor Gray
        foreach ($n in $script:NicsToRestart.Keys) { Restart-NetAdapter -Name $n -Confirm:$false -ErrorAction SilentlyContinue }
    }
}


# =====================================================================================
#  8. STORAGE
# =====================================================================================
function Invoke-StorageSection {
    Start-Section '8. STORAGE: TRIM, NTFS, SysMain, hibernation'
    $fsKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'

    function Set-FsBehavior([string]$QueryName, [int]$Value, [int[]]$AcceptAlso, [string]$Tweak, [int]$Impact, [string]$RegName) {
        $q = (& fsutil.exe behavior query $QueryName 2>$null) -join "`n"
        $cur = $null; if ($q -match '=\s*(\d+)') { $cur = [int]$Matches[1] }
        if ($null -ne $cur -and ($cur -eq $Value -or $cur -in $AcceptAlso)) { Out-Result AlreadySet $Tweak $Impact; return }
        $undo = if ($null -ne $cur -and -not ($QueryName -eq 'memoryusage' -and $cur -eq 0)) { "fsutil.exe behavior set $QueryName $cur | Out-Null" } else { $null }
        if (-not $DryRun -and $RegName) { Save-RegValueState $fsKey $RegName }
        Invoke-Change -ChgTweak $Tweak -ChgImpact $Impact -ChgDetail "$QueryName : $cur -> $Value" -ChgUndo $undo `
            -ChgAction { $null = Invoke-Native fsutil.exe @('behavior', 'set', $QueryName, "$Value") }
    }

    # -----------------------------------------------------------------------------
    # [Impact 4/5 if it was off | 0 otherwise] TRIM enabled (DisableDeleteNotify = 0)
    #   What:      Lets the SSD know which blocks are free. Without it, write speed and latency fall
    #              off as the drive fills.
    #   Default:   0 (TRIM on).
    #   Trade-off: None.
    # -----------------------------------------------------------------------------
    Set-FsBehavior 'DisableDeleteNotify' 0 @() 'TRIM enabled for SSDs' 4 'DisableDeleteNotification'

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Re-TRIM the system SSD now
    #   What:      Sends a full TRIM pass straight away (normally done weekly by "Optimize Drives").
    #   Default:   Weekly schedule (left enabled; on SSDs that task only TRIMs, it never defragments).
    #   Trade-off: A short burst of disk activity.
    # -----------------------------------------------------------------------------
    if ($Specs.SystemDiskIsSsd) {
        $L = $Specs.SystemDriveLetter
        Invoke-Change -ChgTweak "Re-TRIM system SSD ($L`:)" -ChgImpact 1 -ChgDetail 'Optimize-Volume -ReTrim' `
            -ChgAction { Optimize-Volume -DriveLetter $L -ReTrim -ErrorAction Stop }
    }

    # -----------------------------------------------------------------------------
    # [Impact 1/5] NTFS last-access timestamps = Off (user managed)
    #   What:      Reading a file no longer triggers a metadata write. Helps games/launchers that scan
    #              thousands of small files.
    #   Default:   2/3 "System managed" (already off on volumes >128 GB; 3 counts as done).
    #   Trade-off: Tools that rely on "last accessed" (some backup/tiering software) lose that data.
    # -----------------------------------------------------------------------------
    Set-FsBehavior 'disablelastaccess' 1 @(3) 'NTFS last-access updates off' 1 'NtfsDisableLastAccessUpdate'

    # -----------------------------------------------------------------------------
    # [Impact 1/5] NTFS 8.3 short-name creation = Off on all volumes
    #   What:      Stops NTFS creating DOS 8.3 aliases for every new file, which speeds up file creation
    #              in folders with many similar names (shader caches, mods, game data).
    #   Default:   2 (per-volume; the system volume usually creates them).
    #   Trade-off: Very old 16-bit era installers that need short paths can fail. Existing short names stay.
    # -----------------------------------------------------------------------------
    $n83 = Get-RegValueState $fsKey 'NtfsDisable8dot3NameCreation'
    if ($n83.Exists -and [int]$n83.Value -eq 1) { Out-Result AlreadySet 'NTFS 8.3 name creation off' 1 }
    else {
        if (-not $DryRun) { Save-RegValueState $fsKey 'NtfsDisable8dot3NameCreation' }
        Invoke-Change -ChgTweak 'NTFS 8.3 name creation off' -ChgImpact 1 -ChgDetail "$($n83.Value) -> 1" `
            -ChgAction { $null = Invoke-Native fsutil.exe @('8dot3name', 'set', '1') }
    }

    # -----------------------------------------------------------------------------
    # [Impact 1/5] NTFS memory usage = 2 (larger paged-pool cache for NTFS metadata), only with >= 16 GB RAM
    #   What:      Keeps more file-system metadata cached: faster directory walks and asset streaming
    #              in games with huge file counts.
    #   Default:   0/1 (normal).
    #   Trade-off: Uses more kernel paged pool; skipped on <16 GB systems.
    # -----------------------------------------------------------------------------
    if ($Specs.RamGB -ge 16) { Set-FsBehavior 'memoryusage' 2 @() 'NTFS metadata cache = large' 1 'NtfsMemoryUsage' }
    else { Out-Result Skipped 'NTFS metadata cache = large' 1 "only $($Specs.RamGB) GB RAM" }

    # -----------------------------------------------------------------------------
    # [Impact 1/5] SysMain (Superfetch) = Disabled, ONLY when all internal disks are SSDs
    #   What:      Stops speculative prefetching into RAM and its periodic disk/CPU bursts. On NVMe the
    #              launch-time benefit is negligible; on HDDs it's large (so Auto keeps it there).
    #   Default:   Automatic.
    #   Trade-off: Frequently used apps may open slightly slower right after boot.
    # -----------------------------------------------------------------------------
    if (Resolve-Choice $DisableSysMain (-not $Specs.HasInternalHdd)) {
        Set-ServiceStartup -Name 'SysMain' -StartupType Disabled -Tweak 'SysMain (Superfetch) disabled (all-SSD system)' -Impact 1 -StopNow
    } else { Out-Result Skipped 'SysMain (Superfetch)' 1 'HDD present: SysMain kept' }

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Hibernation off (desktops by default)
    #   What:      Deletes hiberfil.sys (about 40% of RAM size in GB) from C:.
    #   Default:   On.
    #   Trade-off: No Hibernate option, and no Fast Startup. Laptops keep it (Auto) because hibernate
    #              protects a running session when the battery runs low.
    # -----------------------------------------------------------------------------
    if (Resolve-Choice $DisableHibernation (-not $Specs.IsLaptop)) {
        $hib = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name HibernateEnabled -ErrorAction SilentlyContinue).HibernateEnabled
        if ($hib -eq 0) { Out-Result AlreadySet 'Hibernation off (frees hiberfil.sys)' 1 }
        else {
            Backup-RegistryKey 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'
            Invoke-Change -ChgTweak 'Hibernation off (frees hiberfil.sys)' -ChgImpact 1 -ChgDetail 'powercfg /hibernate off' `
                -ChgUndo 'powercfg.exe /hibernate on' -ChgAction { $null = Invoke-Native powercfg.exe @('/hibernate', 'off') }
        }
    } else { Out-Result Skipped 'Hibernation off' 1 'laptop: hibernate kept' }
}


# =====================================================================================
#  9. DEBLOAT: STORE APPS
# =====================================================================================
function Invoke-DebloatAppsSection {
    Start-Section '9. DEBLOAT: preinstalled Store apps (Xbox/Store/Security/Acer tools protected)'
    # [Impact 2/5 overall] Removes apps that run background tasks, live tiles, notifications or updaters.
    # Default: installed. Trade-off: reinstall from the Microsoft Store if you miss one (not auto-restorable).
    Write-Host '  Reading installed and provisioned packages...' -ForegroundColor Gray
    $installedAll   = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue)
    $provisionedAll = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue)

    foreach ($pattern in $AppxRemovalList) {
        $inst = @($installedAll   | Where-Object { $_.Name -like $pattern -and $_.Name -notmatch $ProtectedAppxRegex -and -not $_.NonRemovable })
        $prov = @($provisionedAll | Where-Object { $_.DisplayName -like $pattern -and $_.DisplayName -notmatch $ProtectedAppxRegex })
        if (-not $inst.Count -and -not $prov.Count) { continue }   # not on this PC: stay quiet
        $names = @(@($inst | ForEach-Object Name) + @($prov | ForEach-Object DisplayName) | Select-Object -Unique)
        $label = "Remove app: $($names -join ', ')"
        Invoke-Change -ChgTweak $label -ChgImpact 2 -ChgDetail "$($inst.Count) installed / $($prov.Count) provisioned" `
            -ChgUndo ("# App removed: {0} -- reinstall from the Microsoft Store if needed (not auto-restorable)." -f ($names -join ', ')) `
            -ChgAction {
                foreach ($p in $inst) {
                    try { Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop }
                    catch { Remove-AppxPackage -Package $p.PackageFullName -ErrorAction SilentlyContinue }
                }
                foreach ($p in $prov) { Remove-AppxProvisionedPackage -Online -PackageName $p.PackageName -ErrorAction SilentlyContinue | Out-Null }
            }
    }
}


# =====================================================================================
#  10. DEBLOAT: SERVICES
# =====================================================================================
function Invoke-DebloatServicesSection {
    Start-Section '10. DEBLOAT: services (Xbox, Update, Defender, Search untouched)'
    # -----------------------------------------------------------------------------
    # [Impact 1/5] DiagTrack (Connected User Experiences and Telemetry) = Disabled
    #   What:      The main telemetry uploader; it periodically wakes up to collect and upload data.
    #   Default:   Automatic.
    #   Trade-off: "Optional diagnostic data" features/Feedback Hub uploads stop. Updates are unaffected.
    # -----------------------------------------------------------------------------
    Set-ServiceStartup -Name 'DiagTrack' -StartupType Disabled -Tweak 'Telemetry service (DiagTrack) disabled' -Impact 1 -StopNow
    # [Impact 1/5] MapsBroker (Downloaded Maps Manager) -- Default: Automatic (Delayed). Trade-off: offline maps don't update.
    Set-ServiceStartup -Name 'MapsBroker' -StartupType Disabled -Tweak 'Downloaded Maps Manager disabled' -Impact 1 -StopNow
    # [Impact 1/5] RetailDemo -- store demo mode. Default: Manual. Trade-off: none for home PCs.
    Set-ServiceStartup -Name 'RetailDemo' -StartupType Disabled -Tweak 'Retail Demo service disabled' -Impact 1
    # [Impact 1/5] TrkWks (Distributed Link Tracking Client) -- tracks moved files on NTFS across
    #   domain networks. Default: Automatic. Trade-off: shortcuts to files moved between network PCs won't self-heal.
    Set-ServiceStartup -Name 'TrkWks' -StartupType Manual -Tweak 'Distributed Link Tracking -> Manual' -Impact 1
    # [Impact 1/5] WMPNetworkSvc -- legacy Windows Media Player network sharing. Default: Manual.
    Set-ServiceStartup -Name 'WMPNetworkSvc' -StartupType Disabled -Tweak 'WMP Network Sharing disabled' -Impact 1
    # [Impact 1/5] Fax. Default: Manual. Trade-off: no fax.
    Set-ServiceStartup -Name 'Fax' -StartupType Disabled -Tweak 'Fax service disabled' -Impact 1
    # -----------------------------------------------------------------------------
    # [Impact 1/5] Print Spooler = Disabled (OPTIONAL, $DisablePrintSpooler)
    #   Default:   Automatic.  Trade-off: no printing or "Print to PDF". Also shrinks attack surface.
    # -----------------------------------------------------------------------------
    if ($DisablePrintSpooler) { Set-ServiceStartup -Name 'Spooler' -StartupType Disabled -Tweak 'Print Spooler disabled' -Impact 1 -StopNow }

    # Explicitly KEPT: XblAuthManager, XblGameSave, XboxNetApiSvc, XboxGipSvc (Game Pass, cloud saves,
    # controllers), GamingServices, WSearch (Start search), wuauserv/UsoSvc/WaaSMedicSvc/BITS (Update),
    # WinDefend/SecurityHealthService/mpssvc (security), lfsvc (Find My Device), WerSvc.
}


# =====================================================================================
#  11. DEBLOAT: SCHEDULED TASKS
# =====================================================================================
function Invoke-DebloatTasksSection {
    Start-Section '11. DEBLOAT: telemetry/CEIP scheduled tasks'
    # Each: [Impact 1/5]. Default: Ready (enabled). Trade-off: less diagnostic data sent to Microsoft;
    # these tasks wake at idle/logon and can cause CPU/disk bursts at bad moments.
    # NOT touched: Microsoft Compatibility Appraiser (Windows Update eligibility), UpdateOrchestrator,
    # WindowsUpdate, Windows Defender, ExploitGuard, StartupAppTask.
    $tasks = @(
        @('\Microsoft\Windows\Customer Experience Improvement Program\', 'Consolidator', 'CEIP data consolidator'),
        @('\Microsoft\Windows\Customer Experience Improvement Program\', 'UsbCeip',      'CEIP USB data collector'),
        @('\Microsoft\Windows\Autochk\',                                 'Proxy',        'Autochk SQM data upload'),
        @('\Microsoft\Windows\Feedback\Siuf\',                           'DmClient',     'Feedback/SIUF client'),
        @('\Microsoft\Windows\Feedback\Siuf\',                           'DmClientOnScenarioDownload', 'Feedback/SIUF scenario download'),
        @('\Microsoft\Windows\Maps\',                                    'MapsUpdateTask', 'Offline maps updater'),
        @('\Microsoft\Windows\Maps\',                                    'MapsToastTask',  'Maps notifications'),
        @('\Microsoft\Windows\DiskDiagnostic\',                          'Microsoft-Windows-DiskDiagnosticDataCollector', 'Disk diagnostic telemetry upload'),
        @('\Microsoft\Windows\Application Experience\',                  'MareBackup',   'Compatibility telemetry backup (CPU spikes)')
    )
    foreach ($t in $tasks) { Disable-TaskSafe $t[0] $t[1] "Disable task: $($t[2])" 1 }
}


# =====================================================================================
#  12. ADS, SUGGESTIONS, WIDGETS, WEB SEARCH, EDGE BACKGROUND
# =====================================================================================
function Invoke-AdsSection {
    Start-Section '12. ADS & SUGGESTIONS (Spotlight wallpapers and all visuals kept)'
    $cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Stop silent "suggested app" installs and pre-installed promo apps coming back
    #   What:      Stops Windows quietly installing Candy Crush/TikTok-style apps after updates or for new profiles.
    #   Default:   1 (enabled).
    #   Trade-off: None.
    # -----------------------------------------------------------------------------
    foreach ($v in 'SilentInstalledAppsEnabled', 'PreInstalledAppsEnabled', 'PreInstalledAppsEverEnabled', 'OemPreInstalledAppsEnabled') {
        Set-RegValue -Path $cdm -Name $v -Value 0 -Tweak "No auto-installed promo apps ($v)" -Impact 2
    }

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Tips, "suggested content" and Start suggestions off
    #   What:      Turns off Start-menu app suggestions (338388), tips/tricks notifications (338389),
    #              Settings-app suggestions (338393/353694/353696), the post-update "welcome" page
    #              (310093) and the "finish setting up" nags.
    #   Default:   1 (enabled).
    #   Trade-off: No Windows tips.
    # -----------------------------------------------------------------------------
    foreach ($v in 'SystemPaneSuggestionsEnabled', 'SoftLandingEnabled', 'SubscribedContent-338388Enabled', 'SubscribedContent-338389Enabled',
                   'SubscribedContent-338393Enabled', 'SubscribedContent-353694Enabled', 'SubscribedContent-353696Enabled', 'SubscribedContent-310093Enabled') {
        Set-RegValue -Path $cdm -Name $v -Value 0 -Tweak "Suggestions off ($v)" -Impact 1
    }
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement' -Name 'ScoobeSystemSettingEnabled' -Value 0 `
        -Tweak "'Finish setting up your device' nag off" -Impact 1

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Lock screen: keep Spotlight pictures, drop the "fun facts/tips" text overlay
    #   Default:   1.  Trade-off: none (the visuals stay).
    # -----------------------------------------------------------------------------
    Set-RegValue -Path $cdm -Name 'RotatingLockScreenOverlayEnabled' -Value 0 -Tweak 'Lock screen tips overlay off (Spotlight kept)' -Impact 1
    Set-RegValue -Path $cdm -Name 'SubscribedContent-338387Enabled'  -Value 0 -Tweak 'Lock screen fun facts off' -Impact 1

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Start menu "Recommended" promotions, account nags and OneDrive ads in Explorer off
    #   Default:   1.  Trade-off: no app promotions in Start. Your recent files still show.
    # -----------------------------------------------------------------------------
    $adv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    Set-RegValue -Path $adv -Name 'Start_IrisRecommendations'    -Value 0 -Tweak 'Start: promoted recommendations off' -Impact 1
    Set-RegValue -Path $adv -Name 'Start_AccountNotifications'   -Value 0 -Tweak 'Start: account notifications off' -Impact 1
    Set-RegValue -Path $adv -Name 'ShowSyncProviderNotifications' -Value 0 -Tweak 'Explorer: OneDrive/sync provider ads off' -Impact 1

    # -----------------------------------------------------------------------------
    # [Impact 1/5] Advertising ID, tailored experiences, feedback prompts, telemetry level = Required
    #   Default:   Per OOBE choices; AllowTelemetry policy not set.
    #   Trade-off: Less personalised ads/tips. AllowTelemetry=1 is the lowest level Home/Pro honour.
    #              Windows Update and Defender cloud protection are unaffected.
    # -----------------------------------------------------------------------------
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' -Name 'Enabled' -Value 0 -Tweak 'Advertising ID off' -Impact 1
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Privacy' -Name 'TailoredExperiencesWithDiagnosticDataEnabled' -Value 0 -Tweak 'Tailored experiences off' -Impact 1
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Siuf\Rules' -Name 'NumberOfSIUFInPeriod' -Value 0 -Tweak 'Feedback prompts never' -Impact 1
    Set-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' -Name 'AllowTelemetry' -Value 1 -Tweak 'Diagnostic data = Required only' -Impact 1

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Start/taskbar search: no Bing web results, no "search highlights"
    #   What:      Local search returns faster and no longer waits on a network round-trip; the search
    #              box doesn't load animated doodle content.
    #   Default:   Web results on; highlights on.
    #   Trade-off: Web searches need a browser. (Policy key: Settings may say "managed by your organization".)
    # -----------------------------------------------------------------------------
    Set-RegValue -Path 'HKCU:\Software\Policies\Microsoft\Windows\Explorer' -Name 'DisableSearchBoxSuggestions' -Value 1 -Tweak 'Start search: Bing web results off' -Impact 2
    Set-RegValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\SearchSettings' -Name 'IsDynamicSearchBoxEnabled' -Value 0 -Tweak 'Search highlights off' -Impact 1

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Widgets board off (policy)
    #   What:      Stops Widgets.exe and its WebView2 processes (~100-300 MB RAM, background network).
    #   Default:   Allowed.
    #   Trade-off: No Widgets panel or taskbar weather.
    # -----------------------------------------------------------------------------
    if ($DisableWidgets) {
        Set-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Dsh' -Name 'AllowNewsAndInterests' -Value 0 -Tweak 'Widgets board off' -Impact 2
    }

    # -----------------------------------------------------------------------------
    # [Impact 2/5] Microsoft Edge: Startup Boost and "continue running in background" off
    #   What:      Edge otherwise preloads at sign-in and stays resident after you close it (RAM + CPU at boot).
    #   Default:   Both on.
    #   Trade-off: Edge's first launch is ~1 s slower; edge://management shows "managed by your organization".
    # -----------------------------------------------------------------------------
    if ($DisableEdgeBackground) {
        Set-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Name 'StartupBoostEnabled'   -Value 0 -Tweak 'Edge Startup Boost off' -Impact 2
        Set-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' -Name 'BackgroundModeEnabled' -Value 0 -Tweak 'Edge background mode off' -Impact 2
    }

    # -----------------------------------------------------------------------------
    # [Impact 0-2/5] Recall snapshots off (only matters on Copilot+ PCs)
    #   Default:   Not set.  Trade-off: no Recall timeline.
    # -----------------------------------------------------------------------------
    if ($DisableRecallSnapshots) {
        Set-RegValue -Path 'HKCU:\Software\Policies\Microsoft\Windows\WindowsAI' -Name 'DisableAIDataAnalysis' -Value 1 -Tweak 'Recall snapshots off' -Impact 1
    }

    # -----------------------------------------------------------------------------
    # [Impact 2/5] OPTIONAL: deny background execution to all Store apps ($DenyBackgroundStoreApps)
    #   Default:   User-controlled per app.
    #   Trade-off: Breaks notifications/sync for Store apps (Phone Link, WhatsApp, Mail, Teams).
    # -----------------------------------------------------------------------------
    if ($DenyBackgroundStoreApps) {
        Set-RegValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy' -Name 'LetAppsRunInBackground' -Value 2 -Tweak 'Store apps: background execution denied' -Impact 2
    }
}


# =====================================================================================
#  13. BOOT / TIMER SANITY
# =====================================================================================
function Invoke-BootTimerSection {
    Start-Section '13. BOOT: timer configuration sanity check'
    # -----------------------------------------------------------------------------
    # [Impact 4/5 if present | 0 otherwise] Remove a forced HPET (useplatformclock)
    #   What:      Many "FPS boost" guides set useplatformclock=yes, which forces the slow HPET as the
    #              time source and adds microseconds to every QueryPerformanceCounter call (games call
    #              it thousands of times per frame). Deleting the value puts back the default (invariant TSC).
    #   Default:   Not present.
    #   Trade-off: None. Skipped while BitLocker protects C: (a BCD change could trigger a recovery-key prompt).
    # -----------------------------------------------------------------------------
    $bcd = (& bcdedit.exe /enum '{current}' 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { Out-Result Failed 'Read boot configuration' 0 'bcdedit failed'; return }
    if ($bcd -match '(?im)^\s*useplatformclock\s+(\S+)') {
        $val = $Matches[1]
        $bitlockerOn = $true
        try {
            $bl = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
            $bitlockerOn = ([string]$bl.ProtectionStatus -eq 'On')
        } catch {
            $mb = (& manage-bde.exe -status $env:SystemDrive 2>$null) -join "`n"
            $bitlockerOn = -not ($mb -match 'Protection Off|Protection Status:\s+Protection Off')
        }
        if ($bitlockerOn) {
            Out-Result Skipped "Remove forced HPET (useplatformclock = $val)" 4 'BitLocker is on: suspend it for one reboot, then run: bcdedit /deletevalue useplatformclock'
        } else {
            Invoke-Change -ChgTweak "Remove forced HPET (useplatformclock = $val)" -ChgImpact 4 -ChgDetail 'bcdedit /deletevalue useplatformclock' `
                -ChgUndo "bcdedit.exe /set '{current}' useplatformclock $val | Out-Null" `
                -ChgAction { $null = Invoke-Native bcdedit.exe @('/deletevalue', '{current}', 'useplatformclock') }
            $script:RebootNeeded = $true
        }
    } else { Out-Result AlreadySet 'No forced HPET in boot config (useplatformclock absent)' 4 }

    if ($bcd -match '(?im)^\s*disabledynamictick\s+(\S+)') {
        Out-Result Info "Note: disabledynamictick = $($Matches[1]) is set (left as is; costs battery on laptops)" 0
    }
}


# =====================================================================================
#  14. CLEANUP
# =====================================================================================
function Invoke-CleanupSection {
    Start-Section '14. CLEANUP: temp files (shader caches and Prefetch deliberately kept)'
    # -----------------------------------------------------------------------------
    # [Impact 1/5] Delete temp files older than 2 days from %TEMP% and C:\Windows\Temp
    #   Default:   Storage Sense may do this if enabled.  Trade-off: not undoable (they're temp files).
    # -----------------------------------------------------------------------------
    $cutoff = (Get-Date).AddDays(-2)
    foreach ($dir in (@($env:TEMP, (Join-Path $env:SystemRoot 'Temp')) | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $files = @(Get-ChildItem -LiteralPath $dir -Recurse -Force -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff })
        $mb = [math]::Round((($files | Measure-Object Length -Sum).Sum) / 1MB, 1)
        if (-not $files.Count) { Out-Result AlreadySet "Temp cleanup: $dir" 1; continue }
        Invoke-Change -ChgTweak "Temp cleanup: $dir" -ChgImpact 1 -ChgDetail "$($files.Count) files, $mb MB" `
            -ChgAction { $files | Remove-Item -Force -ErrorAction SilentlyContinue }
    }

    # -----------------------------------------------------------------------------
    # [Impact 1/5] DISM component store cleanup (OPTIONAL, slow). No /ResetBase, so installed updates
    #   can still be uninstalled.  Default: Windows runs it on its own schedule.  Trade-off: 5-20 min.
    # -----------------------------------------------------------------------------
    if ($RunComponentCleanup) {
        Invoke-Change -ChgTweak 'DISM StartComponentCleanup' -ChgImpact 1 -ChgDetail 'removes superseded components' `
            -ChgAction { $null = Invoke-Native dism.exe @('/Online', '/Cleanup-Image', '/StartComponentCleanup') }
    }
}


# =====================================================================================
#  15. HARDWARE REPORT (read-only; often the biggest wins are here)
# =====================================================================================
function Invoke-HardwareReport {
    Start-Section '15. HARDWARE REPORT (read-only recommendations)'
    foreach ($g in $Specs.Gpus) {
        if ($g.CurrentHz -and $g.MaxHz -and $g.CurrentHz -lt $g.MaxHz -and $g.MaxHz -ge 100) {
            Out-Result Info "$($g.Name): display at $($g.CurrentHz) Hz but supports up to $($g.MaxHz) Hz. Set it in Settings > Display > Advanced display" 5
        }
        if ($g.DriverDate -and $g.DriverDate -lt (Get-Date).AddMonths(-6)) {
            Out-Result Info "$($g.Name): driver dated $($g.DriverDate.ToString('yyyy-MM-dd')). Update from the GPU vendor (or Acer Care Center)" 4
        }
    }
    if ($Specs.Dimms.Count -eq 1) {
        Out-Result Info 'Single memory module detected (single-channel). A matched second module typically gives +10-30% FPS in CPU/iGPU-bound games' 5
    }
    $slow = @($Specs.Dimms | Where-Object { $_.ConfiguredClockSpeed -and $_.Speed -and $_.ConfiguredClockSpeed -lt $_.Speed })
    if ($slow.Count) {
        Out-Result Info ("RAM running at {0} MT/s vs rated {1}. Enable XMP/EXPO in BIOS if available" -f $slow[0].ConfiguredClockSpeed, $slow[0].Speed) 3
    }
    if ($Specs.RamGB -lt 16) { Out-Result Info "$($Specs.RamGB) GB RAM: 16 GB+ is the practical minimum for modern games" 4 }
    $c = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'" -ErrorAction SilentlyContinue
    if ($c -and $c.Size) {
        $pct = [math]::Round(100 * $c.FreeSpace / $c.Size)
        if ($pct -lt 15) { Out-Result Info "$($env:SystemDrive) is $(100 - $pct)% full. Keep 15%+ free so SSD writes stay fast" 3 }
    }
    $startup = @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue)
    if ($startup.Count) {
        Out-Result Info ("{0} startup entries: {1}. Disable unneeded ones in Task Manager > Startup apps" -f $startup.Count, (($startup | Select-Object -ExpandProperty Name -Unique) -join ', ')) 2
    }
}


# =====================================================================================
#  MAIN
# =====================================================================================
New-Item -ItemType Directory -Path $RegBackupDir -Force | Out-Null
try { Start-Transcript -Path (Join-Path $BackupRoot 'transcript.log') -Force | Out-Null } catch { }

try {
    Write-Host ''
    Write-Host '  FluAcer-Tune  --  responsiveness & gaming tuning for Windows 11' -ForegroundColor Magenta
    if ($DryRun) { Write-Host '  DRY RUN: nothing will be changed.' -ForegroundColor Cyan }

    $Specs = Get-FluAcerSpecs
    Show-Specs $Specs

    if ($Specs.ComputerName -ne 'FluAcer') {
        Write-Warning "This script was written for 'FluAcer' but this PC is '$($Specs.ComputerName)'. Settings still adapt to the detected hardware."
        if (-not $Force -and -not $DryRun) {
            if ((Read-Host '  Continue anyway? (y/N)') -notmatch '^[yY]') { throw 'Cancelled by user.' }
        }
    }
    if ($Specs.OsBuild -lt 22000) { Write-Warning 'Windows 10 detected: some Windows 11 tweaks will report NotPresent/NotSupported.' }

    $loggedOn = (Get-CimInstance Win32_ComputerSystem).UserName
    $runAs = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    if ($loggedOn -and $loggedOn -ne $runAs) {
        Write-Warning "Running as '$runAs' but '$loggedOn' is signed in. Per-user (HKCU) tweaks will go to '$runAs'. Run from your own admin account for best results."
    }

    if (-not $DryRun -and -not $Force) {
        Write-Host ''
        Write-Host "  Backups go to: $BackupRoot" -ForegroundColor Gray
        if ((Read-Host '  Type YES to apply these changes') -cne 'YES') { throw 'Cancelled by user.' }
    }

    if ($RunRestorePoint) { Invoke-SafetySection } else { Write-Warning 'Restore point section is OFF. Registry exports and the undo script are still created.' }

    $sections = @(
        @($RunPowerTweaks,        'Invoke-PowerSection'),
        @($RunSchedulerTweaks,    'Invoke-SchedulerSection'),
        @($RunGamingTweaks,       'Invoke-GamingSection'),
        @($RunInputTweaks,        'Invoke-InputSection'),
        @($RunUiResponsiveness,   'Invoke-UiSection'),
        @($RunNetworkTweaks,      'Invoke-NetworkSection'),
        @($RunNicDriverTweaks,    'Invoke-NicDriverSection'),
        @($RunStorageTweaks,      'Invoke-StorageSection'),
        @($RunDebloatApps,        'Invoke-DebloatAppsSection'),
        @($RunDebloatServices,    'Invoke-DebloatServicesSection'),
        @($RunDebloatTasks,       'Invoke-DebloatTasksSection'),
        @($RunAdsAndSuggestions,  'Invoke-AdsSection'),
        @($RunBootTimerCheck,     'Invoke-BootTimerSection'),
        @($RunCleanup,            'Invoke-CleanupSection'),
        @($RunHardwareReport,     'Invoke-HardwareReport')
    )
    foreach ($s in $sections) {
        if (-not $s[0]) { Write-Host "`n  (section $($s[1] -replace 'Invoke-|Section','') skipped by toggle)" -ForegroundColor DarkGray; continue }
        try { & $s[1] } catch { $script:CurrentSection = $s[1]; Out-Result Failed "Section $($s[1]) aborted" 0 $_.Exception.Message }
    }

    # ---------------- Undo script ----------------
    if (-not $DryRun) {
        $undoPath = Join-Path $BackupRoot 'Undo-FluAcerTune.ps1'
        $lines = $script:UndoLines.ToArray(); [array]::Reverse($lines)
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('#Requires -RunAsAdministrator')
        [void]$sb.AppendLine("# Auto-generated by FluAcer-Tune.ps1 on $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') for $($env:COMPUTERNAME).")
        [void]$sb.AppendLine('# Restores every value/state this run changed, newest first. Run in elevated Windows PowerShell:')
        [void]$sb.AppendLine("#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$undoPath`"")
        [void]$sb.AppendLine("# Full fallbacks: restore point '$RestorePointName', and the .reg exports in .\registry (import with reg import).")
        [void]$sb.AppendLine('$ErrorActionPreference = ''Continue''')
        foreach ($l in $lines) {
            if ($l.StartsWith('#')) { [void]$sb.AppendLine($l) }
            else { [void]$sb.AppendLine("try { $l } catch { Write-Warning `$_.Exception.Message }") }
        }
        [void]$sb.AppendLine('powercfg.exe /setactive scheme_current')
        [void]$sb.AppendLine('Write-Host ''Undo complete. Reboot to finish restoring kernel/driver settings.'' -ForegroundColor Green')
        Set-Content -LiteralPath $undoPath -Value $sb.ToString() -Encoding UTF8
    }

    # ---------------- Summary ----------------
    Start-Section 'SUMMARY'
    $script:Report | Export-Csv -LiteralPath (Join-Path $BackupRoot 'report.csv') -NoTypeInformation -Encoding UTF8
    $interesting = $script:Report | Where-Object { $_.Status -in 'Changed', 'WouldChange', 'Failed' } | Sort-Object Impact -Descending
    if ($interesting) {
        $interesting | Format-Table @{ n = 'Impact'; e = { "$($_.Impact)/5" } }, Status, Tweak -AutoSize -Wrap | Out-String -Width 220 | Write-Host
    }
    $script:Report | Group-Object Status | Sort-Object Name | ForEach-Object { Write-Host ('    {0,-13} {1}' -f $_.Name, $_.Count) }

    Write-Host ''
    Write-Host '  Manual steps that matter most on this hardware (a script cannot safely do these):' -ForegroundColor White
    if ($Specs.IsLaptop) {
        Write-Host '    [5/5] Game plugged in. Settings > System > Power & battery > Power mode = "Best performance" (plugged in).'
    }
    if ($Specs.IsAcer) {
        Write-Host '    [5/5] NitroSense/PredatorSense: pick Turbo/Performance mode and Auto/Max fans while gaming.'
        Write-Host '    [5/5] If your model has a MUX switch (GPU mode "Discrete"/"dGPU only"), enable it: often +10-20% FPS.'
        Write-Host '    [3/5] Acer Care Center / Acer support site: update BIOS and chipset drivers.'
    }
    if ($Specs.HasNvidia) {
        Write-Host '    [3/5] NVIDIA: use Reflex in games that have it, otherwise Low Latency Mode = On; cap FPS ~3 below refresh with G-Sync.'
    }
    if ($Specs.HasAmdGpu) {
        Write-Host '    [3/5] AMD: enable Anti-Lag in Adrenalin; cap FPS ~3 below refresh with FreeSync.'
    }

    Write-Host ''
    Write-Host "  Log, report.csv, registry exports: $BackupRoot" -ForegroundColor Gray
    if (-not $DryRun) {
        Write-Host "  UNDO everything:  powershell -ExecutionPolicy Bypass -File `"$(Join-Path $BackupRoot 'Undo-FluAcerTune.ps1')`"" -ForegroundColor Yellow
        Write-Host '  A reboot is required for scheduler, timer, HAGS, Ndu and sign-in-level changes.' -ForegroundColor Yellow
    } else {
        Write-Host '  Dry run complete. Re-run without -DryRun to apply.' -ForegroundColor Cyan
    }
} catch {
    Write-Host ''
    Write-Host "  STOPPED: $($_.Exception.Message)" -ForegroundColor Red
} finally {
    try { Stop-Transcript | Out-Null } catch { }
}

if (-not $DryRun -and -not $NoRebootPrompt -and $script:Report.Count -and
    @($script:Report | Where-Object Status -eq 'Changed').Count -gt 0) {
    if ((Read-Host '  Reboot now? (y/N)') -match '^[yY]') { Restart-Computer -Force }
}
