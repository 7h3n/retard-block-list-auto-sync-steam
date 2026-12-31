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
$Port            = 27186  # the userscript sends the Steam block list to this port, on this PC only
$DataDir         = Join-Path $env:APPDATA 'cs2-mute-sync'
$BackupDir       = Join-Path $DataDir 'backup'
$LogFile         = Join-Path $DataDir 'log.txt'
$RunKey          = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$RunName         = 'Steam'
$OriginalRunFile = Join-Path $DataDir 'steam-run-original.txt'
$Kv3Header       = '<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:generic:version{7412167c-06e9-4698-aff2-e63eb59037e7} -->'
$ImportUrl       = 'https://steamcommunity.com/my/friends/#import='
$Utf8NoBom       = New-Object System.Text.UTF8Encoding $false
$ScriptPath      = $PSCommandPath
# Windows Terminal ignores -WindowStyle Hidden, so run inside a console host that has no window at all
$SelfExe         = Join-Path $env:SystemRoot 'System32\conhost.exe'
$SelfArgs        = "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`""
$SelfCommand     = "$SelfExe $SelfArgs"

New-Item -ItemType Directory -Force -Path $DataDir, $BackupDir | Out-Null
$StateDir = if ($DryRun) { Join-Path $DataDir 'dryrun' } else { $DataDir }
if ($DryRun) {
    # a dry run starts from a copy of the real state and writes only into the dryrun folder
    if (Test-Path $StateDir) { Remove-Item -Recurse -Force $StateDir }
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    Get-ChildItem $DataDir -File -Filter '*.txt' | Where-Object { $_.Name -ne 'log.txt' } | Copy-Item -Destination $StateDir
}
$MasterFile    = Join-Path $StateDir 'muted.txt'        # shared mute list (SteamID64, one per line)
$BlockListFile = Join-Path $StateDir 'block-list.txt'   # Steam block list, last one received from the userscript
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

# Steam block list received from the userscript -> mute them too (only IDs not taken before,
# so an in-game unmute is not undone)
function Merge-BlockList($Master) {
    if (-not (Test-Path $BlockListFile)) { return }
    $seen = Read-IdSet $BlockSeenFile
    $added = 0
    foreach ($id in (Read-IdSet $BlockListFile)) {
        if ($seen.Add($id) -and $Master.Add($id)) { $added++ }
    }
    Write-IdSet $BlockSeenFile $seen
    if ($added) { Write-Log "Steam block list: +$added new mutes" }
}

# Build the shared list and work out what each account's file should contain
function Get-SyncPlan {
    $master = Read-IdSet $MasterFile
    $accounts = @(Get-AccountIds)
    foreach ($acct in $accounts) { Merge-Account $acct (Read-VoiceBan (Get-VoiceBanPath $acct)) $master }
    Merge-BlockList $master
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
    return [pscustomobject]@{ Master = $master; Plan = $plan }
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
}

# Players muted in game who are not on the received Steam block list yet -> open the userscript's import page.
# Being opened in the browser proves nothing: they count as done only once the userscript sends a block list with them in it,
# so anyone you did not block is sent again on the next run.
# Windows only opens links up to about 2048 characters, so open a small local page that forwards to the long link.
function Send-ToBrowser {
    $master = Read-IdSet $MasterFile
    $blocked = Read-IdSet $BlockSeenFile
    $blocked.UnionWith((Read-IdSet $BlockListFile))
    $pending = @($master | Where-Object { -not $blocked.Contains($_) } | Sort-Object)
    if ($pending.Count -eq 0) { return }
    $url = $ImportUrl + ($pending -join ',')
    $page = Join-Path $StateDir 'import.html'
    [IO.File]::WriteAllText($page, "<!DOCTYPE html><meta charset=`"utf-8`"><title>cs2-mute-sync</title><script>location.replace(`"$url`")</script>", $Utf8NoBom)
    if (-not $DryRun) { Start-Process $page }
    Write-Log "$(if ($DryRun) { 'would open' } else { 'opened' }) the browser with $($pending.Count) muted players not blocked on Steam yet"
}

# ---------- Receive the Steam block list from the userscript ----------
# A tiny HTTP server on 127.0.0.1. Requests need the X-Cs2-Mute-Sync header: a userscript can set it,
# but a random website can't without a CORS preflight, which is always refused here.
function Send-QuitToListener {
    try {
        $r = [Net.WebRequest]::Create("http://127.0.0.1:$Port/quit")
        $r.Method = 'POST'; $r.Timeout = 3000; $r.ContentLength = 0; $r.Proxy = $null
        $r.Headers.Add('X-Cs2-Mute-Sync', '1')
        $r.GetResponse().Close()
    } catch {}   # nothing was listening
}
function Start-Listener {
    Send-QuitToListener   # an earlier run may still be waiting in the background
    for ($i = 0; $i -lt 10; $i++) {
        try {
            $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), $Port
            $l.Start()
            return $l
        } catch { Start-Sleep -Milliseconds 500 }
    }
    Write-Log "port $Port is in use, can't receive block lists from the browser"
    return $null
}
# Handles one request. Returns $true when asked to quit.
function Receive-Request($Client) {
    $Client.ReceiveTimeout = 5000
    $Client.SendTimeout = 5000
    $stream = $Client.GetStream()
    $data = New-Object IO.MemoryStream
    $buffer = New-Object byte[] 65536
    $head = $null; $bodyStart = 0; $length = 0
    while ($true) {
        $n = $stream.Read($buffer, 0, $buffer.Length)
        if ($n -le 0) { break }
        $data.Write($buffer, 0, $n)
        if ($data.Length -gt 4MB) { break }
        $text = [Text.Encoding]::ASCII.GetString($data.ToArray())
        if ($null -eq $head) {
            $end = $text.IndexOf("`r`n`r`n")
            if ($end -lt 0) { continue }
            $head = $text.Substring(0, $end)
            $bodyStart = $end + 4
            $m = [regex]::Match($head, '(?im)^Content-Length:\s*(\d{1,9})')
            if ($m.Success) { $length = [int]$m.Groups[1].Value }
        }
        if ($text.Length -ge $bodyStart + $length) { break }
    }
    $status = '403 Forbidden'; $quit = $false
    if ($head -match '(?im)^X-Cs2-Mute-Sync:') {
        if ($head -match '^POST /quit ') { $status = '200 OK'; $quit = $true }
        elseif ($head -match '^POST /block-list ' -and $text.Length -ge $bodyStart + $length) {
            $ids = New-Object 'System.Collections.Generic.HashSet[string]'
            foreach ($m in [regex]::Matches($text.Substring($bodyStart, $length), '\b\d{17}\b')) { [void]$ids.Add($m.Value) }
            Write-IdSet $BlockListFile $ids
            Write-Log "received Steam block list: $($ids.Count) players"
            $status = '200 OK'
        }
    }
    $reply = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
    $stream.Write($reply, 0, $reply.Length)
    return $quit
}
function Wait-BlockList($Listener) {
    # Steam may put its own startup entry back; take it over again once Steam is up
    $takeOver = (Get-Date).AddSeconds(60)
    while ($true) {
        if ($takeOver -and (Get-Date) -gt $takeOver) {
            $takeOver = $null
            try { Set-RunToSelf } catch { Write-Log "startup entry error: $_" }
        }
        if (-not $Listener.Pending()) { Start-Sleep -Milliseconds 500; continue }
        $client = $Listener.AcceptTcpClient()
        try { if (Receive-Request $client) { return } } catch { Write-Log "request error: $_" } finally { $client.Close() }
    }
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
    Set-RunToSelf
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Steam (sync).lnk'))
    $lnk.TargetPath = $SelfExe
    $lnk.Arguments = $SelfArgs
    $lnk.IconLocation = "$(Get-SteamExe),0"
    $lnk.WindowStyle = 7
    $lnk.Save()
    Write-Log 'created desktop shortcut "Steam (sync)"'
}

function Uninstall {
    Send-QuitToListener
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
    try { Invoke-Sync; Send-ToBrowser } catch { Write-Log "error: $_" }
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
$listener = $null
try { $listener = Start-Listener } catch { Write-Log "listener error: $_" }
try { Send-ToBrowser } catch { Write-Log "browser error: $_" }

# Stay in the background and wait for block lists from the userscript
if ($listener) {
    try { Wait-BlockList $listener } catch { Write-Log "listener error: $_" } finally { $listener.Stop() }
} else {
    try { Start-Sleep -Seconds 60; Set-RunToSelf } catch { Write-Log "startup entry error: $_" }
}
Write-Log '---- end'
