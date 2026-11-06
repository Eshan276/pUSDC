# Protected USDC

**Crypto transfers are instant and final. Protected USDC makes large transfers recoverable for holders who choose it, without breaking ERC-20.**

Built at ETHGlobal Mumbai 2026 · Live on Base Sepolia · MIT

- Live app: https://protected-usdc.vercel.app
- Repo: https://github.com/Eshan276/pUSDC
- Track write-ups: [anon-rpc](anon-rpc.md) · [CROPS](crops.md)

---

## The problem

If your key leaks, or someone threatens you in person (a "wrench attack"), your wallet can be emptied in a single block, and
there is nothing anyone can do about it. Banks solve this with holds, limits and fraud desks, which also means a company
that can freeze you. We wanted the safety of a bank hold **without anyone having admin power over your money**.

## The idea

Each holder can switch on a public, on-chain **protected** flag for their own account. Once it's on:

| Rule | What it means |
| --- | --- |
| **Daily limit** | Small sends are instant, like any token. |
| **Big sends are scheduled** | Anything over the limit waits for a hold window you picked. During the hold, you or your **backup wallet** can cancel it. |
| **Tightening is instant, loosening is slow** | Lowering the limit or lengthening a delay applies right away. Raising the limit, shortening a delay, changing the backup or turning protection off waits for the off-delay (at least 7 days on a production deployment). A thief with your key can't quietly switch the protection off. |
| **Emergency button: `stress()`** | Cancels everything pending, moves your whole balance to the backup and locks it there for a set time. Nobody can release it early, including you, so there's nothing to extract by coercion. |
| **Fast lane (opt-in)** | The backup can approve a scheduled transfer so it goes out immediately. Big payments never require switching protection off. |
| **Incoming is always instant** | Receiving is never delayed. |
| **Unprotected = plain ERC-20** | Accounts that don't opt in behave byte-for-byte like a normal token, including the standard revert errors. |

`ProtectedWrapper` wraps any existing ERC-20 1:1, so **USDC → pUSDC** works today without asking Circle for anything.

### Works with existing wallets and DEXs

- **Send from MetaMask just works.** An over-limit `transfer()` from a normal wallet is scheduled automatically and returns
  `true`. The `Transfer` event is only emitted when the transfer actually executes, so explorers and exchanges don't credit it early.
- **Contracts never get fooled.** `transferFrom` and transfers from contracts or EIP-7702 accounts revert instead of being
  scheduled, because a contract might treat `true` as "tokens arrived".
- **Big swaps on Uniswap v4 without switching protection off.** `ScheduledSwap` lets a protected holder queue a swap that goes
  through the same hold and cancel rules, and always pays the output to the owner, whoever triggers it.

## What we built

| Part | Path | What it does |
| --- | --- | --- |
| Core token | [`src/ProtectedERC20.sol`](../src/ProtectedERC20.sol) | Every rule above. No owner, no admin, no upgradeability, no fees. All outgoing paths go through one `_update` check. |
| Wrapper | [`src/ProtectedWrapper.sol`](../src/ProtectedWrapper.sol) | 1:1 wrap of any ERC-20 (pUSDC). Big unwraps go through the same hold. |
| v4 swaps | [`src/ScheduledSwap.sol`](../src/ScheduledSwap.sol) | Protected big swaps on Uniswap v4 with flash accounting (`unlock` → `swap` → `settle` → `take` to the owner). Hookless pools only, `minOut` required. |
| Web app | [`frontend/`](../frontend) | Static React app: 3-step protection setup, instant-vs-scheduled preview before every send, countdowns, an "I'm a backup" view, a hold-to-confirm emergency button. Chain reads go through **anon-rpc** by default. |
| Wallet | [`extension/`](../extension) | Chrome wallet with the rules built in: protection wizard, a Guard that watches your wallets every minute, and an **emergency PIN** that calls `stress()` on every protected account and then opens an empty decoy wallet. |

## Demo flow

1. Get test USDC from the faucet in the app, wrap it to pUSDC.
2. Turn on protection: choose a backup wallet and the "Quick demo" preset (1-minute hold on the testnet deployment).
3. Send a small amount: instant.
4. Send a big amount from MetaMask: it shows as sent, but is scheduled with a countdown.
5. Switch to the backup wallet: "I'm a backup" shows the scheduled transfer. Cancel it, or approve it through the fast lane.
6. Hit the emergency button: everything moves to the backup and locks.

The whole story also runs in a terminal on a local mainnet fork with real USDC and Uniswap V2: `./script/demo.sh`.

## Evidence

- **Contracts:** 95 Foundry tests: 65 for the core token, 15 for the wrapper, 14 for `ScheduledSwap` against the real v4
  PoolManager on a Base Sepolia fork, plus an end-to-end demo scenario on a mainnet fork.
- **Wallet:** three end-to-end suites (18 + 18 + 6 checks) drive real Chromium against an anvil fork and check every result on-chain with `cast`.
- **Live on Base Sepolia:** pUSDC [`0x033B36fE…BBab`](https://sepolia.basescan.org/address/0x033B36fE536e97d312Ece98750A0302eF31CBBab),
  ScheduledSwap [`0x3aa82e9d…4158`](https://sepolia.basescan.org/address/0x3aa82e9d481FDdf1913381ae2692c3FF272e4158). A real
  5,000 pUSDC scheduled swap was [queued](https://sepolia.basescan.org/tx/0x1a6e88d5b002a5c5d2295d3a280bd6f756af98817ca1b35ab92e2adba57d3c85),
  refused during the hold, then [executed by a different wallet](https://sepolia.basescan.org/tx/0x35ec84612f3b0ff8f693132ead34775b7bfcff8d106070e4b3026e8323f233f2)
  with the output paid to the owner.

## What it does not protect against

We'd rather say this up front than have a judge find it:

- **A key that leaked before protection was switched on.** Protection isn't retroactive, and an attacker could front-run
  `protect()` with their own backup. Set it up on a fresh wallet before funding it (the app says so).
- **Both the main key and the backup key compromised.** The backup is the root of trust.
- **Scheduled sends aren't for payments that must arrive now.** That's what the daily limit and the fast lane are for.
- **The underlying asset's own rules still apply.** pUSDC wraps USDC, so Circle can still freeze the wrapper's USDC.
- **No independent security audit yet.** This is a hackathon build.

## Built with

Solidity 0.8.28 · Foundry · OpenZeppelin v5 · Uniswap v4 core · React 19 · wagmi · viem · anon-rpc (Nox) · Base Sepolia
