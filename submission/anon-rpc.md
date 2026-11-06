# Protected USDC × anon-rpc

**Every chain read the Protected USDC web app makes goes through anon-rpc's Nox mixnet by default, because for this app,
"who is looking at which wallet" is exactly what an attacker wants to know.**

Main write-up: [main.md](main.md) · Code: [`frontend/src/lib/anonRpc.ts`](../frontend/src/lib/anonRpc.ts) · Live: https://protected-usdc.vercel.app

---

## Why a theft-protection app needs private reads

Protected USDC defends against key theft and **wrench attacks** (physical coercion). Its safety net is a **backup wallet**,
usually held by a second person or kept in a second place, that can cancel transfers and trigger the emergency lock.

The link between the two *addresses* is public on-chain by design (the backup is set in `protect()`). What the chain does
**not** reveal is the **people and places** behind them. A normal RPC provider sees every lookup with the requester's IP:

- the backup holder opens the "I'm a backup" view and checks the protected wallet: the provider learns *this IP, at this
  location, is the backup for that wallet*;
- the owner checks their balance and protection settings: the provider learns *this IP owns this much pUSDC*.

For a wrench attacker, that's a map of who to visit and who to visit next. RPC logs get breached, subpoenaed and sold.
Routing reads through a mixnet means the provider sees the query but not who asked.

## How it's integrated

| | |
| --- | --- |
| **On by default** | Users don't have to know anon-rpc exists to be protected by it. Turning it off is a deliberate choice in the header. [`anonRpc.ts#L31`](../frontend/src/lib/anonRpc.ts#L31) |
| **Every app read** | The worker plugs in as viem's `fetchFn`, so balances, protection state, scheduled transfers, backup lookups and watched wallets all go through it, with JSON-RPC batching kept. [`config.ts`](../frontend/src/config.ts) (`http(RPC_URL, { fetchFn: privateFetch, batch: true })`) |
| **Nox worker** | Sphinx packets through entry, mix and exit nodes; TLS to the RPC terminates inside the sandboxed worker. Only the method, headers and body cross into it. [`anonRpc.ts#L62-L73`](../frontend/src/lib/anonRpc.ts#L62-L73) |
| **Warm-up on page load** | The ~15 s mixnet bootstrap starts immediately and overlaps with the welcome screen. [`main.tsx#L12`](../frontend/src/main.tsx#L12) |
| **Honest status** | The header shows "Private connection" / "Connecting privately…" / "Standard connection", and the dashboard explains the wait. |
| **No silent downgrade** | If the mixnet fails, the app falls back to a normal connection **and says so** in a banner with "Try private again". [`App.tsx`](../frontend/src/App.tsx) (`PrivacyPill`) |

## How we checked it

- In a headless browser against live Base Sepolia, the page made **no direct requests to the RPC**. The only outside
  requests were the one-time specifier read (bootstrap) and the hash-checked worker bundle download.
- First load takes about 15–20 s while the mixnet connects; after that, reads take 1–3 s each.
- We also tried the Nym and Tor (demo gateway) workers. From our test environment neither connected within 3 minutes
  (no gateway / no Tor directory), so we shipped Nox.

## Limits (stated plainly)

- **The bootstrap read is not anonymized.** One call to a public Sepolia RPC reads the Nox specifier contract. It reveals
  only "this page uses Nox", never an address. [`anonRpc.ts#L17-L18`](../frontend/src/lib/anonRpc.ts#L17-L18)
- **Transactions aren't covered.** The user's wallet extension (e.g. MetaMask) sends transactions and does its own lookups
  through its own RPC.
- **Our Chrome extension doesn't use anon-rpc yet.** Its Guard polls watched wallets through a normal RPC every minute,
  which is exactly the pattern anon-rpc should hide. Moving the extension's reads onto the same worker is our next step.
- **Dev test mode** (a local anvil) can't be anonymized and uses a normal connection.

## Developer notes for the anon-rpc team

- Plugging in as viem's `fetchFn` was the right shape: one function and every read in a wagmi app is covered.
- The 15–20 s cold start is the main UX cost. Warming up on page load hides most of it; a documented warm-up/ready
  pattern in the README would help other integrators.
- We couldn't get Nym or Tor workers to connect from our environment; a status page or a quick "is this worker reachable"
  check would have saved time.
