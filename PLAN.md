# Plan: v2 of Protected Token

This plan collects the feedback from the Ethereum Magicians thread (the main reviewer, ted0x,
Anzus_GemWallet, Zealynx and emmarobinson) and the design work that followed.

## Status (branch `v2-safe-trigger-boost`)

| Part | Status |
|---|---|
| 1.1–1.5 contract: acceptance, trigger/safe split, Safe-confirmed backup change, per-account locks, release, boost | Done in `src/ProtectedERC20.sol` |
| 2 tests | Done: 109 local + 14 Base Sepolia fork + 1 mainnet fork demo, all passing |
| Demo scripts (`demo.sh`, `testnet-demo.sh`) | Updated for acceptance; they use backup = safe |
| 1.7 ScheduledSwap pool pinning | Not started |
| 3 ERC draft | Not started |
| 4 frontend | Not started; the app still targets the v1 deployment |
| 5 redeploy, PR #3 | Not started; PR #3's `setUp` needs `_protectAs` from `test/helpers/ProtectHelper.sol` |

Contract size: 23,008 bytes (limit 24,576).

## Goal

pUSDC should stay a normal wallet. Everyday use (MetaMask, any dApp, any DEX) works exactly as
it does today, up to the daily limit. Only big amounts need time or the backup's approval. There
is no escrow and no multisig, and funds never leave addresses the user controls.

## Guiding rule for the spec

> A weakening takes effect after `offDelay`, or immediately and temporarily with the backup's
> approval.

- The fast lane (already built) is the backup approving one transfer.
- The limit boost (new) is the backup approving a temporary limit increase.

---

## 1. Contract changes

### 1.1 Backup acceptance (reviewer, MUST)
- A backup must accept an account before `protect` or a backup change can use it.
- This stops squatting (strangers attaching themselves to your backup) and typos (sweeping to an
  address nobody controls).
- Prefer a signed acceptance (EIP-712, ERC-1271 for smart-wallet backups), so a cold backup
  needs no gas.

### 1.2 Separate trigger and destination (option D)
- **Backup (trigger):** can call `stress`, cancel queued transfers and approve fast-lane
  transfers. It receives nothing.
- **Safe (destination):** a cold address, set at `protect` and accepted once. `stress` always
  sweeps there, under the lock. Changing the safe is a weakening change: it is delayed, and
  `stress` cancels it.
- The owner can also call `stress`.
- Setting safe = backup gives today's behaviour, as an explicit choice.

**Trigger change (Zealynx, emmarobinson):**
- The owner requests a trigger change and the Safe confirms it. It takes effect immediately, with
  no `offDelay`.
- The confirmation is an EIP-712 signature over (account, old trigger, new trigger, nonce). It
  works once, so it can't be replayed after the owner rotates back to an earlier trigger. The Safe
  needs no gas; ERC-1271 covers contract Safes.
- Why: if `stress` could cancel trigger changes, a leaked trigger could call `stress` every time
  the owner tried to replace it. The account would be stuck: no new trigger, no flag-off, every
  queued transfer cancelled. The Safe is the cold key that neither a phone thief nor a leaked
  trigger holds.
- The Safe confirms **only** trigger changes. Settings (dailyLimit, holdWindow, offDelay,
  lockDuration) stay behind the normal delay, so losing the Safe doesn't freeze risk tuning.

**What `stress` cancels:**
- Cancels: flag-off, loosening setting changes, a pending fast-lane enable, a pending Safe
  change, and any boost request or active boost.
- Does **not** cancel: a trigger change.
- A leaked trigger can still block these, but only until the owner rotates the trigger, which is
  now instant with the Safe.

**Safe change (open, see D7):**
- Proposed: a delayed change (`offDelay`) that `stress` can cancel, so a phone thief can't
  redirect it.
- Known double failure: a lost Safe plus a leaked trigger leaves the account stuck. Nothing can be
  stolen. Document it.

| Situation | Outcome |
|---|---|
| Stolen phone (thief has the only main key) | The backup sweeps everything to the safe. The thief keeps at most one day's limit. |
| Leaked backup key | It can only push funds into the owner's own safe: griefing, not theft |
| Leaked safe key alone | Nothing; it can't trigger anything |
| Lost phone | The backup rescues the funds into the safe |
| Wrench attack | The funds go to a safe that isn't on you, locked for `lockDuration` |
| Any two keys stolen | Lost. This is the limit of any two-party design. |
| Leaked trigger blocks its own replacement | Not possible: the owner and the Safe rotate it instantly |
| Lost Safe and leaked trigger | Stuck, but nothing stolen (documented double failure) |

This removes the need for separate backup veto functions, because `stress` already cancels every
pending weakening change except a trigger change.

### 1.3 Per-account locks, no escrow (reviewer, rule)
- Rule: a lock's length MUST come only from the stressed account's own `lockDuration`,
  regardless of who else uses the same safe.
- Implementation: one lock per stressed account inside the safe's own balance,
  `_locks[safe][account] = {amount, until}`.
- The safe's spendable balance is its balance minus its active locks.
- Cap: 8 accounts per safe, which bounds the loop.
- Prune expired entries, so they stop costing gas.
- A gas prototype exists in `/tmp/gas-plan` (scratch copy, not committed). Normal transfers were
  unchanged (+12 gas). Each active lock added about 2.6k gas, and only to the safe's own sends.

### 1.4 Release (reviewer)
- When a backup or safe change matures, or protection is turned off, the old address is released
  and can accept other accounts.
- An address that still holds an active lock for the account can't be released early.

### 1.5 Limit boost (new)
Flow:
1. Owner: `requestBoost(extra, duration)`. This does nothing by itself.
2. Backup: `approveBoost(account, extra, duration)`. The values must match the request exactly.
3. For that window, `dailyLimitRemaining` includes the boost, so MetaMask sends and DEX
   `transferFrom` pulls both just work.

Rules:
- Available only when the fast lane is on (same opt-in, same wrench-attack warning).
- Requests expire. The default is open (decision D2).
- Either key can cancel a request or a boost instantly. `stress`, flag-off and a backup change
  wipe both.
- A request the owner didn't make works as an alarm for the backup: the main key has leaked.
- Known risk: while a real boost is active, a thief who also has the main key can race for it.
  The loss is limited to that amount and that time.
- Start with on-chain approval. A signed approval (backup needs no gas) can come later.

### 1.6 Kept as-is
- **7702 / code-bearing accounts (ted0x):** over-limit sends keep reverting; they use
  `queueTransfer` explicitly.
- **Flag-off (Gem Wallet):** delay only, no backup approval.

### 1.7 ScheduledSwap
- Pin it to the official pool, and enforce an on-chain minimum output. Today, whoever registers
  chooses the pool, so a rigged pool is possible.

---

## 2. Tests
- The reviewer's three attack tests (`griefLongLock`, `coercerShortLock`, `backupAlone`), flipped
  so they assert that the attacks fail.
- Acceptance: required, signature replay, cap of 8 accounts.
- Release on backup or safe change and on flag-off. No release while locked.
- Per-account locks: independent timers, pruning, a safe shared by several accounts.
- Safe: `stress` sweeps to the safe; a safe change is delayed and cancelled by `stress`.
- Trigger change: needs the Safe's signature; instant; `stress` doesn't cancel it; a signature
  can't be replayed (nonce), can't be used for another account, and can't be used with a
  different old or new trigger.
- Zealynx's lock-in scenario: a leaked trigger stresses repeatedly, and the owner plus Safe still
  rotate it.
- Boost: request alone does nothing; exact-match approval; expiry; cancel by either key; wiped by
  `stress`; DEX `transferFrom` works within the boost.
- Fast lane plus unwrap: queue to the pUSDC contract, backup approves, USDC arrives instantly.
- Update PR #3's `setUp` for acceptance. All 9 of its tests pass today.

## 3. ERC draft (`ERCS/erc-draft_protected_accounts.md` in the ERCs fork)
- State the rules rather than mechanisms: lock length, acceptance as a MUST, release, the
  trigger/safe split.
- Add the unified weakening rule (delay, or backup approval).
- Add the limit boost as an optional extension.
- Note that code-bearing accounts revert over the limit and MUST use `queueTransfer`.
- Wallets SHOULD show pending flag-offs, backup and safe changes, and boost requests, with their
  effective times, and SHOULD alert on them.
- Security considerations:
  - The two-key symmetry (the contract can't tell which key is the thief).
  - Two keys stolen means funds are lost.
  - The boost race.
  - Protection isn't retroactive: set it up on a fresh wallet before funding it.
  - Turning protection off is only safe if the key isn't compromised.
- Point to guardian or M-of-N recovery as an optional extension for a tie-breaker.
- Fix `discussions-to` (still `TODO`).

## 4. Frontend
- Setup: accept screens for the backup and the safe.
- Boost: a "Request boost" screen for the owner, and an "Approve boost" button on the backup page
  showing the exact amount and duration, with a warning: "Only approve if you spoke to them."
- A "Guardian mode" preset: daily limit 0 plus the fast lane.
- A flag-off warning, with a "Move everything to a new wallet" option.
- The backup page shows the pool and minimum output before approving a scheduled swap.
- Later: notifications for `TransferQueued`, `FlagOffRequested` and boost requests.

## 5. Repo and deploy
- Merge PR #3 together with the acceptance change, and adapt its `setUp`.
- Push the local commit `c43f48b` (main is one commit ahead of origin).
- Redeploy pUSDC and ScheduledSwap to Base Sepolia. Update the app, scripts and README with the
  new addresses.

## 6. Magicians replies
- Main reviewer: the reply covers acceptance as a MUST, the rule wording, per-account locks
  instead of escrow, release, and option D.
- Zealynx and emmarobinson: agree with Safe-confirmed trigger changes (single-use signature
  bound to the account, old trigger, new trigger and nonce), and ask how to rotate the Safe.
- ted0x: agree on 7702, and thank them for PR #3.
- Anzus_GemWallet: agree on flag-off without approval; the app already shows the countdown.
- New post: the adoption question.

---

## Open decisions

Built with these defaults; each is a constant or a small change if you decide otherwise.

| # | Decision | Built as |
|---|---|---|
| D1 | Maximum boost duration | `MAX_BOOST_DURATION` = 1 day |
| D2 | Boost request expiry | `BOOST_REQUEST_TTL` = 1 hour |
| D3 | Gate the boost behind the fast lane | Yes |
| D4 | Boost approval: on-chain first, signature later | On-chain `approveBoost` |
| D5 | Acceptance: on-chain call or EIP-712 signature | Both: an EIP-712 signature, or `approveDigest` on-chain for wallets that can't sign. Same for the Safe's backup-change confirmation. |
| D6 | Maximum accounts per safe | `MAX_ACCOUNTS_PER_SAFE` = 8, plus `MAX_LOCKS_PER_SAFE` = 16 lock entries (expired ones are reused) |
| D7 | How the Safe itself is changed | Delayed by `offDelay`, cancellable by `stress` (still asked on Magicians) |
