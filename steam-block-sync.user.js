// ==UserScript==
// @name         Steam Block List Sync
// @namespace    the-end.steam-block-sync
// @version      1.4.0
// @description  Sync block lists across multiple Steam accounts: saves the current account's block list to a shared list, then blocks anyone this account is missing.
// @match        https://steamcommunity.com/id/*/friends*
// @match        https://steamcommunity.com/profiles/*/friends*
// @downloadURL  https://raw.githubusercontent.com/7h3n/retard-block-list-auto-sync-steam/main/steam-block-sync.user.js
// @updateURL    https://raw.githubusercontent.com/7h3n/retard-block-list-auto-sync-steam/main/steam-block-sync.user.js
// @grant        GM_getValue
// @grant        GM_setValue
// @grant        GM_xmlhttpRequest
// @grant        unsafeWindow
// @connect      127.0.0.1
// @run-at       document-idle
// ==/UserScript==

(function () {
  'use strict';

  const esc = t => t.replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
  const STORE_KEY = 'blockSyncStore_v1';
  const BATCH_SIZE = 30;      // users blocked/unblocked per request
  const BATCH_DELAY_MS = 2500; // pause between requests to avoid Steam rate limits

  // ---------- Shared store (kept in the userscript manager, shared by every account in the same browser) ----------
  // users:    { steamid: { name, addedAt, addedBy } }   -> shared block list
  // accounts: { mySteamId: { name, lastSeen: [steamid...] } } -> who this account had blocked at its last sync
  function loadStore() {
    const s = GM_getValue(STORE_KEY, null);
    if (s && s.users && s.accounts) return s;
    return { users: {}, accounts: {} };
  }
  function saveStore(s) { GM_setValue(STORE_KEY, s); }

  // ---------- Logged-in account info ----------
  function getMe() {
    const w = unsafeWindow;
    let steamId = w.g_steamID;
    let sessionId = w.g_sessionID;
    const html = document.documentElement.innerHTML;
    if (!steamId) { const m = html.match(/g_steamID\s*=\s*"(\d{17})"/); if (m) steamId = m[1]; }
    if (!sessionId) { const m = html.match(/g_sessionID\s*=\s*"([0-9a-f]+)"/i); if (m) sessionId = m[1]; }
    if (!sessionId) { const m = document.cookie.match(/(?:^|;\s*)sessionid=([^;]+)/); if (m) sessionId = m[1]; }
    const nameEl = document.querySelector('#account_pulldown, .persona_name_text_content');
    return { steamId, sessionId, name: nameEl ? nameEl.textContent.trim() : '' };
  }

  // ---------- Read the current block list from the page ----------
  function readBlockedFromDoc(doc, mySteamId) {
    let rows = doc.querySelectorAll('.friend_block_v2[data-steamid]');
    if (!rows.length) {
      const scope = doc.querySelector('#search_results, .profile_friends, #friends_list') || doc.body;
      rows = scope.querySelectorAll('[data-steamid]');
    }
    const result = new Map();
    rows.forEach(el => {
      const id = el.getAttribute('data-steamid');
      if (!/^\d{17}$/.test(id) || id === mySteamId) return;
      if (el.closest('#global_header')) return;
      const nameEl = el.querySelector('.friend_block_content');
      const name = nameEl ? nameEl.childNodes[0].textContent.trim() : '';
      if (!result.has(id)) result.set(id, name);
    });
    return result; // Map<steamid, name>
  }

  async function fetchBlocked(me) {
    const res = await fetch(`https://steamcommunity.com/profiles/${me.steamId}/friends/blocked/`, { credentials: 'include' });
    if (!res.ok) throw new Error('Could not load the Blocked page: HTTP ' + res.status);
    const doc = new DOMParser().parseFromString(await res.text(), 'text/html');
    const fetched = readBlockedFromDoc(doc, me.steamId);
    if (fetched.size) return fetched;
    // Fallback: read the Blocked page if that is the page currently open
    if (/\/friends\/blocked/.test(location.pathname)) return readBlockedFromDoc(document, me.steamId);
    return fetched;
  }

  // ---------- Read the friend list (same row markup as the Blocked page) ----------
  async function fetchFriends(me) {
    const res = await fetch(`https://steamcommunity.com/profiles/${me.steamId}/friends/`, { credentials: 'include' });
    if (!res.ok) throw new Error('Could not load the Friends page: HTTP ' + res.status);
    const doc = new DOMParser().parseFromString(await res.text(), 'text/html');
    return readBlockedFromDoc(doc, me.steamId); // Map<steamid, name>
  }

  // ---------- Send block / unblock / remove requests (same endpoint Steam's Friends page uses) ----------
  async function friendsAction(me, action, ids, log) {
    const done = [];
    for (let i = 0; i < ids.length; i += BATCH_SIZE) {
      const chunk = ids.slice(i, i + BATCH_SIZE);
      const body = new URLSearchParams();
      body.append('sessionid', me.sessionId);
      body.append('steamid', me.steamId);
      body.append('ajax', '1');
      body.append('action', action);
      chunk.forEach(id => body.append('steamids[]', id));
      try {
        const res = await fetch(`https://steamcommunity.com/profiles/${me.steamId}/friends/action`, {
          method: 'POST',
          credentials: 'include',
          headers: {
            'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
            'X-Requested-With': 'XMLHttpRequest',
          },
          body: body.toString(),
        });
        let ok = res.ok;
        try { const j = await res.clone().json(); if (j && j.success !== undefined) ok = ok && (j.success === 1 || j.success === true); } catch (_) {}
        if (ok) { done.push(...chunk); log(`✔ ${action} ${chunk.length} users (${done.length}/${ids.length})`); }
        else log(`✘ ${action} failed: HTTP ${res.status} for ${chunk.length} users`);
      } catch (e) {
        log(`✘ ${action} network error: ${e.message}`);
      }
      if (i + BATCH_SIZE < ids.length) await new Promise(r => setTimeout(r, BATCH_DELAY_MS));
    }
    return done;
  }

  // ---------- Logic sync ----------
  async function sync(log) {
    const me = getMe();
    if (!me.steamId || !me.sessionId) { log('Could not get SteamID/sessionid. Are you logged in?'); return; }
    log(`Current account: ${me.name || ''} (${me.steamId})`);

    const store = loadStore();
    const acc = store.accounts[me.steamId] || { name: me.name, lastSeen: null };
    const prev = new Set(acc.lastSeen || []);
    const hadPrev = Array.isArray(acc.lastSeen);

    const current = await fetchBlocked(me);
    log(`This account currently blocks ${current.size} users.`);

    let friends = new Map();
    try { friends = await fetchFriends(me); log(`This account has ${friends.size} friends.`); }
    catch (e) { log('Could not read friend list, skipping unfriend step: ' + e.message); }

    const myAccounts = new Set(Object.keys(store.accounts).concat(me.steamId));

    const newLocal = [];      // newly blocked on this account -> add to shared list
    const toUnblock = [];     // unblocked on another account (removed from list) -> unblock here too
    const removedHere = [];   // unblocked on this account since last sync -> remove from shared list

    for (const [id, name] of current) {
      if (store.users[id]) { if (name && !store.users[id].name) store.users[id].name = name; continue; }
      if (hadPrev && prev.has(id)) toUnblock.push(id);
      else newLocal.push([id, name]);
    }
    if (hadPrev) for (const id of prev) if (!current.has(id) && store.users[id]) removedHere.push(id);

    // Never block your own accounts
    const toBlock = Object.keys(store.users).filter(id => !current.has(id) && !removedHere.includes(id) && !myAccounts.has(id));

    const willBeBlocked = id => (current.has(id) && !toUnblock.includes(id)) || toBlock.includes(id);
    const toUnfriend = [...friends.keys()].filter(id => willBeBlocked(id) && !myAccounts.has(id));

    await fillNames(toBlock.filter(id => store.users[id] && !store.users[id].name), store, log);

    const nameOf = id => (store.users[id] && store.users[id].name) || current.get(id) || friends.get(id) || '(unknown name)';
    // Each user is shown by display name only; the name is a link to their profile (opens a new tab)
    const line = id => `  - <a href="https://steamcommunity.com/profiles/${id}" target="_blank" rel="noopener" style="color:#66c0f4">${esc(nameOf(id))}</a>`;
    const section = (title, ids) => `<b>${esc(title)}: ${ids.length}</b>` + (ids.length ? '\n' + ids.map(line).join('\n') : '');
    const sections = [
      ['Add to shared list', newLocal.map(([id]) => id)],
      ['Remove from shared list (unblocked on this account)', removedHere],
      ['Will BLOCK on this account', toBlock],
      ['Will UNBLOCK on this account (unblocked on another account)', toUnblock],
      ['Will UNFRIEND on this account (blocked but still a friend)', toUnfriend],
    ];
    logHTML(sections.map(([t, ids]) => section(t, ids)).join('\n'));
    const nothingToDo = sections.every(([, ids]) => !ids.length);
    if (!nothingToDo && !(await askConfirm())) { log('Cancelled, nothing changed.'); return; }

    // 1) Update the shared list
    const now = new Date().toISOString();
    for (const [id, name] of newLocal) store.users[id] = { name, addedAt: now, addedBy: me.steamId };
    for (const id of removedHere) delete store.users[id];

    // 2) Block / unblock on the current account
    const blocked = toBlock.length ? await friendsAction(me, 'block', toBlock, log) : [];
    const unblocked = toUnblock.length ? await friendsAction(me, 'unblock', toUnblock, log) : [];
    const unfriendNow = toUnfriend.filter(id => (current.has(id) && !toUnblock.includes(id)) || blocked.includes(id));
    const unfriended = unfriendNow.length ? await friendsAction(me, 'remove', unfriendNow, log) : [];

    // 3) Remember who this account blocks (to detect new blocks/unblocks next time)
    const seen = new Set(current.keys());
    blocked.forEach(id => seen.add(id));
    unblocked.forEach(id => seen.delete(id));
    store.accounts[me.steamId] = { name: me.name, lastSeen: [...seen] };
    saveStore(store);
    sendBlockList(store, log);

    log(`Done. Shared list has ${Object.keys(store.users).length} users. Block ${blocked.length}/${toBlock.length}, unblock ${unblocked.length}/${toUnblock.length}, unfriend ${unfriended.length}/${toUnfriend.length}.`);
    log('→ Now log in to your other account, open its Friends page and click Sync.');
  }

  // ---------- Look up display names for SteamIDs we only know by number ----------
  async function fillNames(ids, store, log) {
    if (!ids.length) return;
    log(`Looking up names for ${ids.length} users...`);
    let i = 0, done = 0, stop = false;
    const worker = async () => {
      while (!stop && i < ids.length) {
        const id = ids[i++];
        try {
          const res = await fetch(`https://steamcommunity.com/profiles/${id}/?xml=1`, { credentials: 'include' });
          if (res.status === 429) { stop = true; log('Steam is rate limiting name lookups, showing the rest as unknown.'); break; }
          const m = (await res.text()).match(/<steamID><!\[CDATA\[([\s\S]*?)\]\]><\/steamID>/);
          if (m && m[1]) store.users[id].name = m[1];
        } catch (_) {}
        if (++done % 50 === 0) log(`  ${done}/${ids.length}`);
        await new Promise(r => setTimeout(r, 300));
      }
    };
    await Promise.all([worker(), worker(), worker(), worker()]);
    saveStore(store);
  }

  // ---------- Bridge to cs2-mute-sync ----------
  // Send the shared block list to cs2-mute-sync on this PC, so it can mute these players in CS2.
  // If it isn't running, the list is sent the next time a Friends page is opened.
  const listKey = store => Object.keys(store.users).sort().join(',');
  function sendBlockList(store, log) {
    const key = listKey(store);
    if (!key || store.lastSentList === key) return;
    GM_xmlhttpRequest({
      method: 'POST',
      url: 'http://127.0.0.1:27186/block-list',
      headers: { 'X-Cs2-Mute-Sync': '1', 'Content-Type': 'text/plain' },
      data: key,
      timeout: 10000,
      onload: res => {
        if (res.status !== 200) return;
        const s = loadStore();
        s.lastSentList = key;
        saveStore(s);
        log(`Sent the block list to cs2-mute-sync (${key.split(',').length} users).`);
      },
    });
  }

  // cs2-mute-sync opens .../friends/#import=<id>,<id>,... with players muted in CS2.
  // Add them to the shared list; the Sync that follows asks before blocking anyone.
  function takeImportFromUrl(log) {
    const m = location.hash.match(/^#import=([\d,]+)$/);
    if (!m) return false;
    history.replaceState(null, '', location.pathname + location.search);
    const store = loadStore();
    const now = new Date().toISOString();
    let added = 0;
    for (const id of m[1].split(',')) {
      if (/^\d{17}$/.test(id) && !store.users[id]) { store.users[id] = { name: '', addedAt: now, addedBy: 'cs2-mute-sync' }; added++; }
    }
    delete store.lastSentList; // cs2-mute-sync doesn't know yet that these are blocked: send the list again after this Sync
    saveStore(store);
    log(`Imported ${added} players muted in CS2.`);
    return true;
  }

  // ---------- Export / Import (for accounts in different browsers/PCs) ----------
  function exportStore(log) {
    const blob = new Blob([JSON.stringify(loadStore(), null, 2)], { type: 'application/json' });
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = 'steam-block-sync.json';
    a.click();
    log('Exported steam-block-sync.json');
  }
  function importStore(log) {
    const input = document.createElement('input');
    input.type = 'file';
    input.accept = '.json,application/json';
    input.onchange = async () => {
      try {
        const data = JSON.parse(await input.files[0].text());
        const store = loadStore();
        let added = 0;
        for (const [id, v] of Object.entries(data.users || {})) if (!store.users[id]) { store.users[id] = v; added++; }
        for (const [id, v] of Object.entries(data.accounts || {})) if (!store.accounts[id]) store.accounts[id] = { name: v.name, lastSeen: null };
        saveStore(store);
        log(`Imported: added ${added} users to the shared list. Click Sync to block them.`);
      } catch (e) { log('Invalid file: ' + e.message); }
    };
    input.click();
  }

  // ---------- UI ----------
  const panel = document.createElement('div');
  panel.style.cssText = 'position:fixed;right:16px;bottom:16px;z-index:99999;width:380px;background:#1b2838;color:#c7d5e0;border:1px solid #66c0f4;border-radius:6px;font:12px/1.4 Arial,sans-serif;box-shadow:0 4px 16px #0008';
  panel.innerHTML = `
    <div style="padding:8px 10px;background:#171a21;font-weight:bold;color:#66c0f4">Steam Block Sync</div>
    <div style="padding:8px 10px;display:flex;gap:6px;flex-wrap:wrap">
      <button data-a="sync">Sync</button>
      <button data-a="export">Export</button>
      <button data-a="import">Import</button>
      <button data-a="list">View shared list</button>
    </div>
    <pre style="margin:0;padding:8px 10px;max-height:360px;overflow:auto;white-space:pre-wrap;border-top:1px solid #2a475e"></pre>`;
  panel.querySelectorAll('button').forEach(b => b.style.cssText = 'background:#2a475e;color:#fff;border:0;padding:5px 10px;border-radius:3px;cursor:pointer');
  document.body.appendChild(panel);
  const out = panel.querySelector('pre');
  // Log text into the panel; profile URLs become clickable links
  // Plain text log, and HTML log for lines that contain profile links
  const logHTML = html => { out.insertAdjacentHTML('beforeend', html + '\n'); out.scrollTop = out.scrollHeight; };
  const log = msg => logHTML(esc(String(msg)));

  // In-panel confirmation (the browser's confirm() box can't show clickable links)
  function askConfirm() {
    return new Promise(resolve => {
      const box = document.createElement('div');
      box.style.cssText = 'padding:8px 10px;border-top:1px solid #2a475e;display:flex;gap:6px;align-items:center';
      box.innerHTML = '<span style="flex:1">Continue?</span><button data-c="1">Continue</button><button data-c="0">Cancel</button>';
      box.querySelectorAll('button').forEach(b => b.style.cssText = 'background:#2a475e;color:#fff;border:0;padding:5px 10px;border-radius:3px;cursor:pointer');
      box.querySelector('[data-c="1"]').style.background = '#5c7e10';
      box.addEventListener('click', e => {
        const c = e.target.getAttribute && e.target.getAttribute('data-c');
        if (c === null) return;
        box.remove();
        resolve(c === '1');
      });
      panel.appendChild(box);
      out.scrollTop = out.scrollHeight;
    });
  }

  let busy = false;
  panel.addEventListener('click', async e => {
    const a = e.target.getAttribute && e.target.getAttribute('data-a');
    if (!a || busy) return;
    busy = true;
    try {
      if (a === 'sync') await sync(log);
      else if (a === 'export') exportStore(log);
      else if (a === 'import') importStore(log);
      else if (a === 'list') {
        const s = loadStore();
        const ids = Object.keys(s.users);
        logHTML(`<b>Shared list (${ids.length}):</b>\n` + ids.map(id => `  - <a href="https://steamcommunity.com/profiles/${id}" target="_blank" rel="noopener" style="color:#66c0f4">${esc(s.users[id].name || '(unknown name)')}</a>`).join('\n'));
        log(`Synced accounts: ${Object.entries(s.accounts).map(([id, v]) => (v.name || '?') + ' ' + id).join(', ')}`);
      }
    } catch (err) { log('Error: ' + err.message); }
    busy = false;
  });

  log('Ready. Click Sync on this account, then switch to your other account and Sync again.');

  // Opened by cs2-mute-sync: import the muted players, then start a Sync right away
  if (takeImportFromUrl(log)) {
    busy = true;
    sync(log).catch(err => log('Error: ' + err.message)).finally(() => { busy = false; });
  } else {
    sendBlockList(loadStore(), log); // in case cs2-mute-sync wasn't running after the last Sync
  }
})();
