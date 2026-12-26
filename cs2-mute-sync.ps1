<#
CS2 Mute Sync

Syncs the CS2 mute list (voice_ban.dt) across all Steam accounts on this PC,
mutes everyone on your Steam block list, and sends players you mute in game
to the userscript so they get blocked on Steam too.

CS2 only accepts a changed voice_ban.dt if Steam is closed while it is written
(Steam checks the file when it starts and uploads it to Steam Cloud). So this
script runs instead of Steam's own startup entry: it syncs first, then starts
Steam in the tray like Steam normally does.

  cs2-mute-sync.ps1 -Install     take over Steam's startup entry, add a "Steam (sync)" desktop shortcut
  cs2-mute-sync.ps1 -Uninstall   put Steam's startup entry back
  cs2-mute-sync.ps1              sync, then start Steam (closes Steam first if it is running and CS2 is not)
  cs2-mute-sync.ps1 -DryRun      show what a sync would do, change nothing

Data, backups and log: %APPDATA%\cs2-mute-sync
#>

$ErrorActionPreference = 'Stop'

$Mode = if ($args.Count -gt 0) { [string]$args[0] } else { '' }
$DryRun = $Mode -eq '-DryRun'

$SteamId64Base   = [UInt64]76561197960265728
$MaxRemovals     = 5      # more unmutes than this in one account at once = something went wrong, don't trust it
$DataDir         = Join-Path $env:APPDATA 'cs2-mute-sync'
$BackupDir       = Join-Path $DataDir 'backup'
$LogFile         = Join-Path $DataDir 'log.txt'
$RunKey          = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$RunName         = 'Steam'
$OriginalRunFile = Join-Path $DataDir 'steam-run-original.txt'
$AliasLine       = 'alias q "host_writeconfig; quit"'
$Kv3Header       = '<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:generic:version{7412167c-06e9-4698-aff2-e63eb59037e7} -->'
$ImportUrl       = 'https://steamcommunity.com/my/friends/#import='
$Utf8NoBom       = New-Object System.Text.UTF8Encoding $false
$ScriptPath      = $PSCommandPath
$SelfArgs        = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`""
$SelfCommand     = "powershell.exe $SelfArgs"

New-Item -ItemType Directory -Force -Path $DataDir, $BackupDir | Out-Null
$StateDir = if ($DryRun) { Join-Path $DataDir 'dryrun' } else { $DataDir }
if ($DryRun) {
    # a dry run starts from a copy of the real state and writes only into the dryrun folder
    if (Test-Path $StateDir) { Remove-Item -Recurse -Force $StateDir }
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    Get-ChildItem $DataDir -File -Filter '*.txt' | Where-Object { $_.Name -ne 'log.txt' } | Copy-Item -Destination $StateDir
}
$MasterFile    = Join-Path $StateDir 'muted.txt'        # shared mute list (SteamID64, one per line)
$SentFile      = Join-Path $StateDir 'sent.txt'         # IDs already sent to the browser for blocking
$BlockSeenFile = Join-Path $StateDir 'block-seen.txt'   # IDs already taken from the Steam block list file

function Write-Log([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}{2}' -f (Get-Date), $(if ($DryRun) { '[dry run] ' } else { '' }), $Message
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
    Write-Host $line
}

# ---------- Small file helpers ----------
function Read-IdSet([string]$Path) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    if (Test-Path $Path) {
        foreach ($l in [IO.File]::ReadAllLines($Path)) { if ($l -match '^\d{17}$') { [void]$set.Add($l) } }
    }
    return ,$set
}
function Write-IdSet([string]$Path, $Set) {
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, (($Set | Sort-Object) -join "`n"), $Utf8NoBom)
    Move-Item -Force $tmp $Path
}
function Get-SeenFile([string]$AccountId) { Join-Path $StateDir "seen-$AccountId.txt" }

# ---------- Steam ----------
function Get-SteamPath {
    $p = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
    if (-not $p) { $p = 'C:\Program Files (x86)\Steam' }
    return ($p -replace '/', '\')
}
function Get-SteamExe { Join-Path (Get-SteamPath) 'steam.exe' }
function Test-SteamRunning { [bool](Get-Process steam -ErrorAction SilentlyContinue) }
function Test-Cs2Running { [bool](Get-Process cs2 -ErrorAction SilentlyContinue) }

function Stop-Steam {
    if (-not (Test-SteamRunning)) { return $true }
    Write-Log 'closing Steam'
    Start-Process (Get-SteamExe) -ArgumentList '-shutdown'
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Milliseconds 500
        if (-not (Test-SteamRunning)) { Start-Sleep -Milliseconds 500; return $true }
    }
    return $false
}
function Start-Steam {
    if (Test-SteamRunning) { return }
    Start-Process (Get-SteamExe) -ArgumentList '-silent'
    Write-Log 'started Steam'
}

function Get-AccountIds {
    Get-ChildItem (Join-Path (Get-SteamPath) 'userdata') -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d+$' -and $_.Name -ne '0' -and (Test-Path (Join-Path $_.FullName '730')) } |
        ForEach-Object { $_.Name }
}
# SteamID64 of every account on this PC (never mute or block yourself)
function Get-OwnSteamIds {
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    Get-ChildItem (Join-Path (Get-SteamPath) 'userdata') -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d+$' -and $_.Name -ne '0' } |
        ForEach-Object { [void]$set.Add([string]($SteamId64Base + [UInt64]$_.Name)) }
    return ,$set
}
function Get-VoiceBanPath([string]$AccountId) {
    Join-Path (Get-SteamPath) "userdata\$AccountId\730\remote\voice_ban.dt"
}

# ---------- voice_ban.dt (KV3 text) ----------
# Returns an ordered dictionary: SteamID64 -> flags
function Read-VoiceBan([string]$Path) {
    $map = [ordered]@{}
    if (-not (Test-Path $Path)) { return $map }
    $text = [IO.File]::ReadAllText($Path)
    $users = [regex]::Match($text, 'users\s*=\s*\[([^\]]*)\]')
    if (-not $users.Success) { return $map }
    foreach ($m in [regex]::Matches($users.Groups[1].Value, '\{([^{}]*)\}')) {
        $body  = $m.Groups[1].Value
        $sid   = [regex]::Match($body, 'steamid\s*=\s*(\d{17})')
        $flags = [regex]::Match($body, 'flags\s*=\s*(\d+)')
        if ($sid.Success) { $map[$sid.Groups[1].Value] = $(if ($flags.Success) { $flags.Groups[1].Value } else { '3' }) }
    }
    return $map
}

function Write-VoiceBan([string]$AccountId, $Map) {
    $path = Get-VoiceBanPath $AccountId
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("[`n")
    foreach ($k in $Map.Keys) { [void]$sb.Append("`t`t{`n`t`t`tflags = $($Map[$k])`n`t`t`tsteamid = $k`n`t`t},`n") }
    [void]$sb.Append("`t]")
    $usersBlock = $sb.ToString()

    $text = $null
    if (Test-Path $path) {
        $text = [IO.File]::ReadAllText($path)
        $re = [regex]'users\s*=\s*\[[^\]]*\]'
        $text = if ($re.IsMatch($text)) { $re.Replace($text, ("users = `n`t" + $usersBlock).Replace('$', '$$'), 1) } else { $null }
    }
    if (-not $text) { $text = "$Kv3Header`n{`n`tusers = `n`t$usersBlock`n`tplayer_volume_map = null`n}" }

    if ($DryRun) {
        [IO.File]::WriteAllText((Join-Path $StateDir "voice_ban-$AccountId-after.dt"), $text, $Utf8NoBom)
        return
    }
    if (Test-Path $path) {
        Copy-Item $path (Join-Path $BackupDir ("voice_ban-$AccountId-{0:yyyyMMdd-HHmmss}.dt" -f (Get-Date)))
        Get-ChildItem $BackupDir -Filter "voice_ban-$AccountId-*.dt" | Sort-Object LastWriteTime -Descending |
            Select-Object -Skip 20 | Remove-Item -Force
    } else {
        New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    }
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, $text, $Utf8NoBom)
    Move-Item -Force $tmp $path
}

# ---------- Sync ----------
# Compare an account's file with what we wrote/saw last time:
# new IDs = muted in game -> add to shared list; missing IDs = unmuted in game -> remove.
# If many IDs are missing at once, CS2 probably lost the list: keep everyone and warn.
function Merge-Account([string]$AccountId, $FileMap, $Master) {
    $seen = Read-IdSet (Get-SeenFile $AccountId)
    $added = 0
    foreach ($id in $FileMap.Keys) { if (-not $seen.Contains($id) -and $Master.Add($id)) { $added++ } }
    $missing = @($seen | Where-Object { -not $FileMap.Contains($_) })
    $removed = 0
    if ($missing.Count -gt $MaxRemovals) {
        Write-Log "WARNING account $AccountId : $($missing.Count) players disappeared from the mute file at once. Not unmuting anyone, they will be written back."
    } else {
        foreach ($id in $missing) { if ($Master.Remove($id)) { $removed++ } }
    }
    Write-Log "account $AccountId : $($FileMap.Count) in file, +$added new mutes, -$removed unmutes"
}

function Get-DownloadsPath {
    try { $p = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path; if ($p) { return $p } } catch {}
    return (Join-Path $env:USERPROFILE 'Downloads')
}
# Steam block list saved by the userscript -> mute them too (only IDs not taken before,
# so an in-game unmute is not undone)
function Merge-BlockList($Master, $Sent) {
    $file = Get-ChildItem (Get-DownloadsPath) -Filter 'steam-block-list*.json' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $file) { return }
    $seen = Read-IdSet $BlockSeenFile
    $added = 0
    foreach ($m in [regex]::Matches([IO.File]::ReadAllText($file.FullName), '\d{17}')) {
        if ($seen.Add($m.Value)) {
            [void]$Sent.Add($m.Value)        # already blocked on Steam, no need to send it back
            if ($Master.Add($m.Value)) { $added++ }
        }
    }
    Write-IdSet $BlockSeenFile $seen
    if ($added) { Write-Log "block list $($file.Name): +$added new mutes" }
}

# Build the shared list and work out what each account's file should contain
function Get-SyncPlan {
    $master = Read-IdSet $MasterFile
    $sent = Read-IdSet $SentFile
    $accounts = @(Get-AccountIds)
    foreach ($acct in $accounts) { Merge-Account $acct (Read-VoiceBan (Get-VoiceBanPath $acct)) $master }
    Merge-BlockList $master $sent
    foreach ($id in @(Get-OwnSteamIds)) { [void]$master.Remove($id) }

    $plan = @()
    foreach ($acct in $accounts) {
        $map = Read-VoiceBan (Get-VoiceBanPath $acct)
        $drop = @($map.Keys | Where-Object { -not $master.Contains($_) })
        if ($drop.Count -gt $MaxRemovals) {
            # never wipe a file: keep them and put them back on the shared list
            Write-Log "WARNING account $acct : sync would remove $($drop.Count) mutes, keeping them instead"
            foreach ($id in $drop) { [void]$master.Add($id) }
        }
    }
    foreach ($acct in $accounts) {
        $map = Read-VoiceBan (Get-VoiceBanPath $acct)
        $before = $map.Count
        $changes = 0
        foreach ($id in ($master | Sort-Object)) { if (-not $map.Contains($id)) { $map[$id] = '3'; $changes++ } }
        foreach ($id in @($map.Keys)) { if (-not $master.Contains($id)) { $map.Remove($id); $changes++ } }
        $plan += [pscustomobject]@{ Account = $acct; Map = $map; Before = $before; Changes = $changes }
    }
    return [pscustomobject]@{ Master = $master; Sent = $sent; Plan = $plan }
}

function Invoke-Sync {
    if (-not $DryRun -and ((Test-SteamRunning) -or (Test-Cs2Running))) { Write-Log 'Steam or CS2 is running, not syncing'; return }
    $s = Get-SyncPlan
    # last check right before writing
    if (-not $DryRun -and ((Test-SteamRunning) -or (Test-Cs2Running))) { Write-Log 'Steam or CS2 started during sync, not writing'; return }
    foreach ($p in $s.Plan) {
        if ($DryRun -or $p.Changes -gt 0) {
            Write-VoiceBan $p.Account $p.Map
            Write-Log "account $($p.Account) : $(if ($DryRun) { 'would write' } else { 'wrote' }) $($p.Map.Count) mutes (was $($p.Before))"
        }
        $now = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($id in $p.Map.Keys) { [void]$now.Add($id) }
        Write-IdSet (Get-SeenFile $p.Account) $now
    }
    Write-IdSet $MasterFile $s.Master
    Write-IdSet $SentFile $s.Sent
}

# Players muted in game who are not blocked on Steam yet -> open the userscript's import page
function Send-ToBrowser {
    $master = Read-IdSet $MasterFile
    $sent = Read-IdSet $SentFile
    $toSend = @($master | Where-Object { -not $sent.Contains($_) } | Sort-Object)
    if ($toSend.Count -eq 0) { return }
    $url = $ImportUrl + ($toSend -join ',')
    if ($DryRun) { [IO.File]::WriteAllText((Join-Path $StateDir 'import-url.txt'), $url, $Utf8NoBom) }
    else { Start-Process $url }
    foreach ($id in $toSend) { [void]$sent.Add($id) }
    Write-IdSet $SentFile $sent
    Write-Log "$(if ($DryRun) { 'would send' } else { 'sent' }) $($toSend.Count) players to the browser for blocking"
}

# ---------- CS2 config: alias q = save settings, then quit ----------
function Set-QuitAlias {
    $cfg = Join-Path (Get-SteamPath) 'steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg'
    if (-not (Test-Path $cfg)) {
        # CS2 installed in another Steam library: look it up in libraryfolders.vdf
        $vdf = Join-Path (Get-SteamPath) 'steamapps\libraryfolders.vdf'
        if (Test-Path $vdf) {
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($vdf), '"path"\s*"([^"]+)"')) {
                $c = Join-Path ($m.Groups[1].Value -replace '\\\\', '\') 'steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg'
                if (Test-Path $c) { $cfg = $c; break }
            }
        }
    }
    if (-not (Test-Path $cfg)) { Write-Log 'CS2 cfg folder not found, alias q not added'; return }
    $autoexec = Join-Path $cfg 'autoexec.cfg'
    $text = if (Test-Path $autoexec) { [IO.File]::ReadAllText($autoexec) } else { '' }
    if ($text -match [regex]::Escape($AliasLine)) { return }
    if ($DryRun) { Write-Log "would add alias q to $autoexec"; return }
    if ($text -and -not $text.EndsWith("`n")) { $text += "`r`n" }
    [IO.File]::WriteAllText($autoexec, $text + $AliasLine + "`r`n", $Utf8NoBom)
    Write-Log "added alias q to $autoexec"
}

# ---------- Steam startup entry ----------
function Get-RunValue { (Get-ItemProperty $RunKey -Name $RunName -ErrorAction SilentlyContinue).$RunName }
function Set-RunToSelf {
    $current = Get-RunValue
    if ($current -eq $SelfCommand) { return }
    if ($current -and $current -notmatch 'cs2-mute-sync') { [IO.File]::WriteAllText($OriginalRunFile, $current, $Utf8NoBom) }
    Set-ItemProperty $RunKey -Name $RunName -Value $SelfCommand
    Write-Log "startup entry '$RunName' now runs cs2-mute-sync (was: $current)"
}

function Install {
    # start from a clean state; earlier state files are kept in a folder next to them
    $old = Join-Path $DataDir ('old-state-{0:yyyyMMdd-HHmmss}' -f (Get-Date))
    $stateFiles = @(Get-ChildItem $DataDir -File | Where-Object { $_.Name -match '^(muted|sent|block-seen|seen-\d+)\.txt$' })
    if ($stateFiles.Count) { New-Item -ItemType Directory -Force -Path $old | Out-Null; $stateFiles | Move-Item -Destination $old }

    Set-RunToSelf
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Steam (sync).lnk'))
    $lnk.TargetPath = 'powershell.exe'
    $lnk.Arguments = $SelfArgs
    $lnk.IconLocation = "$(Get-SteamExe),0"
    $lnk.WindowStyle = 7
    $lnk.Save()
    Write-Log 'created desktop shortcut "Steam (sync)"'
    Set-QuitAlias
}

function Uninstall {
    $orig = if (Test-Path $OriginalRunFile) { [IO.File]::ReadAllText($OriginalRunFile) } else { "`"$(Get-SteamExe)`" -silent" }
    Set-ItemProperty $RunKey -Name $RunName -Value $orig
    Remove-Item (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Steam (sync).lnk') -ErrorAction SilentlyContinue
    Write-Log "startup entry '$RunName' restored to: $orig"
}

# ---------- Main ----------
if ($Mode -eq '-Install')   { Install; exit }
if ($Mode -eq '-Uninstall') { Uninstall; exit }

Write-Log '---- start'
if ($DryRun) {
    try { Invoke-Sync; Send-ToBrowser; Set-QuitAlias } catch { Write-Log "error: $_" }
    Write-Log '---- end'
    exit
}

try {
    if (Test-Cs2Running) { Write-Log 'CS2 is running, skipping sync' }
    elseif (Stop-Steam) { Invoke-Sync }
    else { Write-Log 'Steam did not close in time, skipping sync' }
} catch { Write-Log "error: $_" }

# Whatever happened above, Steam must end up running
try { Start-Steam } catch { Write-Log "could not start Steam: $_" }
try { Send-ToBrowser } catch { Write-Log "browser error: $_" }
try { Set-QuitAlias } catch { Write-Log "alias error: $_" }

# Steam may put its own startup entry back; take it over again once Steam is up
try { Start-Sleep -Seconds 60; Set-RunToSelf } catch { Write-Log "startup entry error: $_" }
Write-Log '---- end'
