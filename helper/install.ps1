# Puts Fleet's helper on this Windows PC, or takes it off. Run it in PowerShell as administrator, from the folder it
# came in:
#
#   powershell -ExecutionPolicy Bypass -File install.ps1             install it, or update it
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Remove     stop it and take it off, its key with it
#
# The helper runs as the system account, from a task that starts with Windows, and answers on the PC's Tailscale
# address at port 4791 (opened in Windows Firewall to the tailnet's addresses only), on the home network at port 4792
# (TLS, opened to the PC's own subnet), where a phone pairs, and on 127.0.0.1:4790; nothing else. Run on a PC with no
# phone yet, it then waits for one: Fleet on an iPhone on the same Wi‑Fi lists this PC, and the six digits the phone
# shows are asked about here (fleetd --pair).
#
# A key for the helper's commands, as Macs set up before pairing share, comes from -AskKey, which asks for it without
# showing it, -Key, or a file named "key" beside this script (deleted once copied). Fleet on an iPhone that reaches the
# PC over Tailscale shows the command with -AskKey and the key to paste: a key typed into the command itself would stay
# in PowerShell's history. With a key given the installer does not wait for a phone. Without one, a key the PC already
# has stays; a phone paired needs none.
param([switch]$Remove, [string]$Key, [switch]$AskKey)
$ErrorActionPreference = 'Stop'

$program = Join-Path $env:ProgramFiles 'Fleet'
$state = Join-Path $env:ProgramData 'Fleet'
$binary = Join-Path $program 'fleetd.exe'
$task = 'Fleet helper'

function Fail($text) { Write-Host "Fleet: $text" -ForegroundColor Red; exit 1 }

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Fail 'run it as administrator: right-click PowerShell, choose Run as administrator, and run it again.'
}

function Stop-Helper {
    Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    # The helper, and one an update has just renamed (fleetd.old.exe) should it still be leaving.
    Get-Process fleetd* -ErrorAction SilentlyContinue | Where-Object { $_.Path -like (Join-Path $program 'fleetd*.exe') } | Stop-Process -Force
    Start-Sleep -Milliseconds 500
}

if ($AskKey -and -not $Remove) {
    $secure = Read-Host -AsSecureString "Fleet's key, as Fleet on the iPhone shows it"
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $Key = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    if (-not $Key.Trim()) { Fail 'no key was given.' }
}

if ($Remove) {
    Stop-Helper
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
    Get-NetFirewallRule -DisplayName "$task*" -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    Remove-Item $program, $state -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "Fleet's helper is off this PC."
    exit 0
}

# The helper for this PC's processor, as build.sh names it, or one named fleetd.exe.
$architecture = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$suffix = if ($architecture -eq 'ARM64') { 'arm64' } else { 'amd64' }
$source = @("fleetd-windows-$suffix.exe", 'fleetd.exe') | ForEach-Object { Join-Path $PSScriptRoot $_ } |
    Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $source) { Fail "the helper (fleetd-windows-$suffix.exe) is not beside this script." }
# Downloaded files carry the internet's mark, which would stop Windows running the helper unasked: these are Fleet's.
Get-ChildItem $PSScriptRoot -File | Unblock-File
& $source --version | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "the helper does not run on this PC ($architecture)." }

Stop-Helper
New-Item -ItemType Directory -Force -Path $program, $state | Out-Null
Copy-Item $source $binary -Force
# What an update leaves (the helper it replaced) or, stopped halfway, may leave (the one it was putting in).
Remove-Item (Join-Path $program 'fleetd.old.exe'), (Join-Path $program 'fleetd.new.exe') -Force -ErrorAction SilentlyContinue
# The key's folder: the system and administrators only (by their SIDs, which every language of Windows shares).
icacls $state /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "could not keep $state to administrators." }

$keyFile = Join-Path $PSScriptRoot 'key'
if (-not $Key -and (Test-Path $keyFile)) {
    $Key = (Get-Content $keyFile -Raw).Trim()
    Remove-Item $keyFile -Force
}
if ($Key) {
    # As Fleet on the iPhone shows it, in groups of four: the spaces go, and a key of hexadecimal digits is in small letters.
    $Key = $Key -replace '\s', ''
    if ($Key -match '^[0-9a-fA-F]+$') { $Key = $Key.ToLower() }
    if ($Key.Length -lt 32) { Fail 'the key given is too short.' }
    [IO.File]::WriteAllText((Join-Path $state 'key'), "$Key`n")
}

# Started with Windows, as the system account, again a minute after it stops, and never stopped for running long. A run
# asked for while it runs waits for it to end: an update asks for one, then leaves, and the run starts the new helper.
$action = New-ScheduledTaskAction -Execute $binary
$trigger = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances Queue
$account = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
Register-ScheduledTask -TaskName $task -Description "Fleet's helper: tells Fleet on your iPhone and Macs how this PC is doing." `
    -Action $action -Trigger $trigger -Settings $settings -Principal $account -Force | Out-Null

# Port 4791 from the tailnet's addresses only (Tailscale gives every device one in 100.64.0.0/10), and 4792 from the
# PC's own subnet: a home Wi‑Fi Windows calls Public is still the one the phone is on.
Get-NetFirewallRule -DisplayName "$task*" -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName $task -Direction Inbound -Action Allow -Protocol TCP -LocalPort 4791 `
    -RemoteAddress '100.64.0.0/10' -Program $binary -Profile Any | Out-Null
New-NetFirewallRule -DisplayName "$task (home network)" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 4792 `
    -RemoteAddress LocalSubnet -Program $binary -Profile Any | Out-Null

Start-ScheduledTask -TaskName $task
& $binary --wait
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
# Someone at the PC, with no phone yet and no key just given (the phone that showed it needs no pairing): it waits for
# the first one.
if ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected -and -not $Key -and
    -not (Test-Path (Join-Path $state 'phones.json'))) {
    Write-Host ''
    & $binary --pair
    if ($LASTEXITCODE -ne 0) { Write-Host "To pair a phone later, run in PowerShell as administrator: & '$binary' --pair" }
}
exit 0
