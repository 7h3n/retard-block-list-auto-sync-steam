# retard-block-list-auto-sync-steam

Userscript that syncs your block list across your Steam accounts. It also unfriends anyone you blocked.

## Install
1. Install [Tampermonkey](https://www.tampermonkey.net/) or [Violentmonkey](https://violentmonkey.github.io/).
2. Open [`steam-block-sync.user.js`](steam-block-sync.user.js) → **Raw** → confirm.

## Usage
1. On Steam, open your **Friends** page and click **Sync** (bottom right).
2. Switch to your other account and do the same.

It always asks before changing anything. Different browser or PC? **Export** on one, **Import** on the other, then **Sync**.

## Bonus: CS2 mute sync (Windows)
Mutes everyone you blocked on Steam in CS2, and lets you block everyone you muted in CS2.

1. Install the userscript above.
2. Put [`cs2-mute-sync.ps1`](cs2-mute-sync.ps1) in a folder you won't move, open PowerShell there and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\cs2-mute-sync.ps1 -Install
```

It syncs when Windows starts, then opens Steam and stays in the background. To sync at any other time, open **Steam (sync)** on your desktop (it restarts Steam).

Log and backups: `%APPDATA%\cs2-mute-sync`. To uninstall, run the same command with `-Uninstall`.
