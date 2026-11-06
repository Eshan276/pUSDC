# Protected USDC × CROPS

**Bank-style protection (holds, limits, an emergency lock) without a bank: no admin, no freeze button, no company that can say no.**

Main write-up: [main.md](main.md) · Live: https://protected-usdc.vercel.app · Repo: https://github.com/Eshan276/pUSDC

---

The usual answer to "crypto theft is irreversible" is custody: an exchange, a bank, a company with a freeze button. That
trades one risk for another. Protected USDC gives each holder the safety features of a custodian while keeping every
decision with the holder and the people they chose.

## Censorship resistance

- **No owner, no admin, no pause, no blacklist, no upgrades, no fees.** The only privileged roles are the ones each holder
  picks for their own account (their backup wallet). [`ProtectedERC20.sol`](../src/ProtectedERC20.sol)
- **Rules can't be changed after deployment.** The minimum delays are `immutable`, set once in the constructor.
  [`ProtectedERC20.sol#L136-L138`](../src/ProtectedERC20.sol#L136-L138)
- **Nobody needs to be online for you.** Anyone can execute a scheduled transfer after its hold, and anyone can run a
  scheduled swap, so there's no keeper or relayer that can stall your funds. Delayed setting changes apply on their own.
- **Opt-in and invisible to others.** Unprotected accounts behave exactly like a plain ERC-20, and incoming transfers are
  always instant. It works with unmodified Uniswap.
- **Hostable anywhere.** The web app is a static build with no backend, so it can run from IPFS + ENS or a local copy.

## Open source

- MIT licensed: contracts, web app, Chrome wallet, tests and demo scripts.
- Built on open infrastructure: OpenZeppelin, Uniswap v4 core, Foundry, viem, anon-rpc.
- Every design trade-off is written down in the contract itself (15 numbered design notes at the top of
  [`ProtectedERC20.sol`](../src/ProtectedERC20.sol)), and our Uniswap v4 developer feedback is in [`FEEDBACK.md`](../FEEDBACK.md).

## Privacy

- **Private chain reads by default** through anon-rpc's Nox mixnet, so an RPC provider can't tie a person's IP to the wallet
  they own or protect. Details: [anon-rpc.md](anon-rpc.md).
- **No trackers, no analytics, no WalletConnect relay.** The web app only talks to browser-extension wallets.
- **Keys stay on the device.** The Chrome wallet encrypts the seed with AES-GCM under a password-derived key (PBKDF2-SHA256,
  600k iterations), and decrypted keys live only in session storage.

## Security

This is the core of the project: security for the holder, not just of the contract.

- **Theft:** a stolen key can move at most the daily limit. Anything bigger is scheduled and cancellable, and every attempt to
  weaken protection waits for the off-delay (7+ days on production deployments).
- **Coercion:** `stress()` moves everything to the backup and locks it, so there's nothing left to extract. Re-triggering it
  can never extend the lock, so an attacker can't use it to freeze your funds forever.
  [`ProtectedERC20.sol#L518-L552`](../src/ProtectedERC20.sol#L518-L552)
- **Emergency PIN with a decoy:** in the Chrome wallet, unlocking with the PIN calls `stress()` on every protected account
  and opens an empty wallet with no keys and no account list.
- **One choke point:** every balance change (transfer, `transferFrom`, permit spends, burns, scheduled executes, stress)
  goes through a single `_update` check. [`ProtectedERC20.sol#L651-L668`](../src/ProtectedERC20.sol#L651-L668)
- **Tested:** 95 Foundry tests, including fork tests against the real Uniswap v4 PoolManager, plus wallet end-to-end
  suites that check every result on-chain.

## Limits (stated plainly)

- **pUSDC wraps USDC, so Circle can still freeze the USDC held by the wrapper.** The protection layer is permissionless;
  the underlying asset isn't. `ProtectedERC20` can also be used directly for tokens without an issuer freeze.
- **The live app currently runs on Vercel.** It's a static build ready for IPFS + ENS, but we haven't pinned it yet.
- **The protected flag and the backup address are public on-chain.** That's intentional (it deters attackers), but it
  does reveal which address backs which.
- **Our Chrome wallet doesn't route its reads through anon-rpc yet** (the web app does).
- **No independent audit yet.**
