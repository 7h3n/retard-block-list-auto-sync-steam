# retard block list auto sync steam

Tampermonkey userscript that syncs your block list across multiple Steam accounts. Block or unblock someone on one account, hit Sync on the other, and it gets blocked or unblocked there too.

## Install
1. Install the [Tampermonkey](https://www.tampermonkey.net/) extension.
2. Open [`steam-block-sync.user.js`](steam-block-sync.user.js) → click **Raw** → click **Install** when Tampermonkey asks.

## Usage
1. Account 1: steamcommunity.com → Profile → Friends → **Blocked** → click **Sync**.
2. Switch to account 2 in the same browser → **Blocked** page → **Sync**.
3. Whenever you block someone new, Sync again on both accounts.

If the two accounts are in different browsers or on different PCs: **Export** on one side, **Import** on the other, then **Sync**.

## Notes
- Only Steam blocks are synced (profile → More → Block all communication). Muting someone from the CS2 scoreboard doesn't count.
- The script always asks for confirmation before blocking or unblocking anyone.
