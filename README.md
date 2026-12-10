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
- Only Steam blocks are synced (profile → More → Block all communication). Muting someone from the CS2 scoreboard doesn't count.
- The script always asks for confirmation before blocking or unblocking anyone.
