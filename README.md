# How it works

Userscript that syncs your block list across multiple Steam accounts. Block or unblock someone on one account, hit Sync on the other, and it gets blocked or unblocked there too. Anyone blocked who is still on your friend list gets unfriended.

## Install
1. Install a userscript manager: [Tampermonkey](https://www.tampermonkey.net/) or [Violentmonkey](https://violentmonkey.github.io/).
2. Open [`steam-block-sync.user.js`](steam-block-sync.user.js) → click **Raw** → confirm the install.

## Usage
1. Account 1: steamcommunity.com → Profile → **Friends** → click **Sync** in the panel (bottom right).
2. Switch to account 2 in the same browser → **Friends** → **Sync**.
3. Whenever you block someone new, Sync again on both accounts.

If the two accounts are in different browsers, on different PCs, or use different userscript managers: **Export** on one side, **Import** on the other, then **Sync**.

## Notes
- Only Steam blocks are synced (profile → More → Block all communication). Muting someone from the CS2 scoreboard doesn't count, unless you use the bonus script below.
- After a Sync, the script downloads `steam-block-list.json` if the shared list changed. It is only used by the bonus script; you can delete it if you don't use that.
- The script always asks for confirmation before blocking or unblocking anyone.

## Bonus: CS2 mute sync (Windows)
[`cs2-mute-sync.ps1`](cs2-mute-sync.ps1) syncs your CS2 mute list across every Steam account on the PC:
- Everyone on your Steam block list gets muted in CS2.
- Everyone you mute in CS2 gets sent to the userscript, which asks before blocking them on Steam.

### Install
1. Install the userscript above (1.3.0 or newer).
2. Download `cs2-mute-sync.ps1` and put it in a folder you won't move or delete, for example `C:\Tools\cs2-mute-sync`.
3. Open PowerShell in that folder and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\cs2-mute-sync.ps1 -Install
```

### How it works
- It replaces Steam's startup entry: when Windows starts, it syncs first, then opens Steam. This is needed because CS2 only accepts a changed mute list while Steam is closed.
- To sync at any other time, open the **Steam (sync)** desktop shortcut. It closes Steam, syncs, then opens it again. If CS2 is running, it skips the sync.
- It adds `alias q "host_writeconfig; quit"` to CS2's `autoexec.cfg`.
- Backups of the mute lists and a log are in `%APPDATA%\cs2-mute-sync`.

### Uninstall
```powershell
powershell -ExecutionPolicy Bypass -File .\cs2-mute-sync.ps1 -Uninstall
```
This gives Steam its startup entry back. The `alias q` line stays in `autoexec.cfg`; delete it by hand if you don't want it.
