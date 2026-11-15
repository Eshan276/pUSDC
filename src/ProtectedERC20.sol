// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
 * ProtectedERC20: an opt-in, account-level "recoverable transfer" flag for ERC-20s.
 *
 * ─────────────────────────────────────────────────────────────────────────────
 *  DESIGN AMBIGUITIES AND THE CHOICES MADE HERE
 * ─────────────────────────────────────────────────────────────────────────────
 *  1. "Daily allowance" naming. ERC-20 already has `allowance`/`approve`, so this
 *     contract calls the per-day bypass amount the DAILY LIMIT (`dailyLimit`).
 *
 *  2. Daily limit window. A fixed 24h window starts at the first protected
 *     outgoing transfer after the previous window ended. It is not a rolling
 *     sum: it costs O(1) and is easy to explain ("resets 24h after you started
 *     spending").
 *
 *  3. What uses up the daily limit. Every outgoing path from a protected account
 *     except `executeTransfer` and `stress`: `transfer`, `transferFrom` (allowance
 *     and permit spenders included), and burns (wrapper withdrawals). Queued
 *     transfers already waited out the hold, so executing one does not use the
 *     limit. Approvals are NOT restricted: approving is harmless because spending
 *     the approval is what gets checked (rule 8).
 *
 *  4. Where queued funds live. They stay in the sender's balance (DEXs and
 *     explorers keep seeing them) but are RESERVED: a plain transfer cannot spend
 *     them. Locked funds are held back the same way. Spendable =
 *     balance - reserved - locked. Every path checks this, protected or not, so
 *     reserved and locked tokens can never move, even after the flag is off.
 *
 *  5. Increase vs decrease of protection, one parameter at a time:
 *       dailyLimit    lower  = instant | higher  = delayed
 *       holdWindow    longer = instant | shorter = delayed
 *       offDelay      longer = instant | shorter = delayed
 *       lockDuration  longer = instant | shorter = delayed
 *       safe          any change is delayed
 *       backup        instant, but only with the safe's confirmation (note 17)
 *       flag on       instant          | flag off = delayed
 *     A delayed change waits for the offDelay in force WHEN IT IS REQUESTED, so
 *     shortening offDelay itself waits for the old, longer delay. Each parameter
 *     has one pending slot. A new request replaces the old one and restarts its
 *     timer. Applying an instant increase also clears that parameter's pending
 *     decrease, so a decrease queued earlier cannot later override it.
 *
 *  6. Applying delayed changes is lazy. Nobody has to call "apply". Once the
 *     time passes, every view reports the new value, and the next state-changing
 *     call that touches the account writes it to storage and emits the event
 *     (`FlagOff`, `SafeChanged`, `ParamUpdated`). Anyone can force this with
 *     `sync(account)`.
 *
 *  7. Who may cancel what. The owner OR the backup can cancel a queued transfer.
 *     Only the owner can cancel its own pending flag-off, decrease or safe
 *     change. The backup's answer to a malicious request is `stress()`, which
 *     cancels all of them at once.
 *
 *  8. What `stress()` does. Callable by the owner or the backup while the
 *     account is protected. It (a) cancels every pending queued transfer in O(1)
 *     by bumping a per-account epoch, so an attacker cannot block it by queueing
 *     thousands of transfers, (b) cancels every pending protection decrease:
 *     flag-off, parameter decreases, a fast-lane enable, a safe change and any
 *     limit boost, (c) moves the owner's whole spendable balance to the SAFE and
 *     (d) locks it there for the owner's preconfigured `lockDuration`. The
 *     duration is set in advance, never passed to stress(), so a coerced caller
 *     cannot pick "0". The owner stays protected afterwards. It does NOT touch
 *     the backup: backup changes need the safe instead (note 17), so a leaked
 *     backup cannot use stress() to block its own replacement.
 *
 *  9. Lock accounting. Locks live in the safe's balance, ONE PER STRESSED
 *     ACCOUNT: `_locks[safe]` holds an entry {amount, until} per account, and
 *     each entry's length comes only from that account's own `lockDuration`. A
 *     stranger sharing the same safe can neither stretch nor shorten your lock.
 *     A repeat stress while your entry is active ADDS to it but does NOT extend
 *     `until`, so dust re-stresses cannot keep recovered funds frozen. Funds the
 *     safe receives from other sources stay spendable. Spendable = balance -
 *     reserved - sum of active lock entries. Entries are reused once expired,
 *     and their number is capped (MAX_LOCKS_PER_SAFE) so the sum stays cheap.
 *
 * 10. Queued-transfer recipient. Anything except address(0) or the sender. The
 *     wrapper treats a transfer to the token contract itself as "unwrap to the
 *     sender", which is also how a large unwrap is queued.
 *
 * 11. Flag-off cleanup. When the flag turns off, pending decreases, a pending
 *     safe change and any boost are dropped and the safe is released, but
 *     already-queued transfers stay valid: they can still be executed after
 *     their hold, or cancelled by the owner or the last backup.
 *
 * 12. Bounds. Minimums stop protection from being meaningless (a 0s hold or
 *     delay). Maximums stop a typo or a coerced user from freezing funds for
 *     decades. Maximums are constants. Minimums are set once in the constructor
 *     (immutable, no admin): production deployments use the DEFAULT_MIN_*
 *     values (1-day hold, 7-day off-delay, 1-day lock); a test/demo deployment
 *     may use minutes so the whole flow can be shown live. Every duration is in
 *     seconds, so minutes, hours and days all work.
 *
 * 13. Revert errors. For accounts with nothing reserved or locked, an
 *     over-balance transfer still reverts with OpenZeppelin's standard
 *     `ERC20InsufficientBalance`, so unprotected accounts behave byte-for-byte
 *     like a plain ERC-20. Our own errors appear only when the protection rules
 *     cause the revert.
 *
 * 14. Fast lane (opt-in). If the holder enables `fastLane`, the backup wallet
 *     can `approveTransfer(id)` to execute a queued transfer immediately, and
 *     can approve limit boosts (note 18), so a big payment never needs
 *     protection switched off. An attacker holding only the main key can't get
 *     the approval. Trade-off: if one person holds both keys (e.g. two wallets
 *     on the same phone), a physical attacker can force both, so it's off by
 *     default. Enabling it later is a loosening (delayed by offDelay); disabling
 *     it is instant and also drops any boost; stress() cancels a pending enable.
 *     Choosing it in protect() is instant, like the rest of the initial setup.
 *
 * 15. Over-limit plain sends from a wallet are scheduled, not reverted. When a
 *     protected EOA calls `transfer()` directly (msg.sender == tx.origin, no
 *     code) with more than its remaining daily limit, the transfer is queued
 *     exactly like `queueTransfer` and `true` is returned, so "Send" in any
 *     wallet app just works (the recipient gets it after the hold). No
 *     `Transfer` event is emitted until execution, so off-chain indexers don't
 *     credit it early. `transferFrom`, and `transfer` from any contract or
 *     code-bearing account (EIP-7702 included), still revert with
 *     ExceedsDailyLimit. A contract may treat `true` as "tokens moved" (e.g. a
 *     lender crediting a deposit), and a holder who is also their own backup
 *     could then cancel and keep both.
 *
 * 16. Three roles: owner, backup (trigger) and safe (destination). The backup
 *     can press stress() and cancel queued transfers but never receives
 *     anything. The safe is a cold address that only receives: stress() always
 *     sweeps there. A leaked backup can only push funds into the owner's own
 *     safe; a leaked safe alone can't trigger anything; stealing needs two keys.
 *     Setting safe == backup gives the classic two-key setup on purpose. Both
 *     roles must ACCEPT (an EIP-712 signature, or an on-chain `approveDigest`
 *     for wallets that can't sign), which stops strangers squatting on someone's
 *     wallet and typos sweeping funds into an address nobody controls. A safe
 *     can serve at most MAX_ACCOUNTS_PER_SAFE accounts; it is released when a
 *     safe change matures or the flag goes off.
 *
 * 17. Backup changes are confirmed by the safe, not delayed. The owner calls
 *     `changeBackup` with the new backup's acceptance and the safe's signed
 *     confirmation over (account, old backup, new backup, nonce); it applies
 *     instantly. A phone thief (main key only) can't produce the confirmation,
 *     and a leaked backup can't block it, because stress() no longer cancels
 *     backup changes. Every consent signature carries the signer's nonce, so it
 *     works once and can't be replayed after rotating back to an earlier backup.
 *     Only backup changes need the safe: settings stay behind the normal delay,
 *     so losing the safe doesn't freeze risk tuning.
 *
 * 18. Limit boost (needs the fast lane). The owner requests "+X for D seconds";
 *     the backup approves the exact same values before the request expires.
 *     While it lasts, sends and DEX pulls beyond the daily limit draw from the
 *     boost, so any dApp works normally for that window. Neither key alone can
 *     create one. Known risk: a thief who ALSO has the main key can race the
 *     owner for an active boost; the loss is bounded by its amount and time.
 *     Either key can cancel; stress(), flag-off, a backup change and disabling
 *     the fast lane wipe it.
 *
 * No owner, no admin, no upgradeability, no fees.
 */

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

abstract contract ProtectedERC20 is ERC20Permit, ReentrancyGuard {
    using SafeCast for uint256;

    // ───────────────────────────── constants ─────────────────────────────

    uint64 public constant LIMIT_PERIOD = 1 days;
    uint64 public constant MAX_OFF_DELAY = 365 days;
    uint64 public constant MAX_HOLD_WINDOW = 30 days;
    uint64 public constant MAX_LOCK_DURATION = 365 days;
    uint64 public constant MAX_BOOST_DURATION = 1 days;
    uint64 public constant BOOST_REQUEST_TTL = 1 hours;
    uint256 public constant MAX_ACCOUNTS_PER_SAFE = 8;
    uint256 public constant MAX_LOCKS_PER_SAFE = 16;

    /// @notice Role bits used in acceptance signatures.
    uint8 public constant ROLE_BACKUP = 1;
    uint8 public constant ROLE_SAFE = 2;

    bytes32 public constant ACCEPT_TYPEHASH =
        keccak256("Accept(address account,uint8 role,uint256 nonce,uint256 deadline)");
    bytes32 public constant BACKUP_CHANGE_TYPEHASH =
        keccak256("BackupChange(address account,address oldBackup,address newBackup,uint256 nonce,uint256 deadline)");

    /// @notice Recommended minimums for production deployments.
    uint64 public constant DEFAULT_MIN_HOLD_WINDOW = 1 days;
    uint64 public constant DEFAULT_MIN_OFF_DELAY = 7 days;
    uint64 public constant DEFAULT_MIN_LOCK_DURATION = 1 days;

    /// @notice This deployment's minimums (seconds), fixed at construction (design note 12).
    uint64 public immutable MIN_HOLD_WINDOW;
    uint64 public immutable MIN_OFF_DELAY;
    uint64 public immutable MIN_LOCK_DURATION;

    // ─────────────────────────────── types ───────────────────────────────

    /// @notice Tunable protection parameters. Index into `Protection.params`.
    enum Param {
        DailyLimit,
        HoldWindow,
        OffDelay,
        LockDuration
    }

    uint256 private constant PARAM_COUNT = 4;

    /// @notice Per-deployment minimum durations, in seconds.
    struct Minimums {
        uint64 holdWindow;
        uint64 offDelay;
        uint64 lockDuration;
    }

    /// @notice Initial settings passed to `protect`.
    struct Settings {
        address backup;
        address safe;
        uint256 dailyLimit;
        uint64 holdWindow;
        uint64 offDelay;
        uint64 lockDuration;
        bool fastLane;
    }

    /// @notice A role holder's consent: an EIP-712 signature, or empty to use an on-chain `approveDigest`.
    struct Consent {
        uint256 deadline;
        bytes signature;
    }

    enum TransferStatus {
        None,
        Pending,
        Executed,
        Cancelled
    }

    struct PendingChange {
        uint256 value;
        uint64 effectiveAt; // 0 = nothing pending
    }

    struct Protection {
        bool active;
        uint64 flagOffAt; // 0 = no flag-off pending
        bool fastLane; // backup may approve queued transfers and boosts
        uint64 fastLaneAt; // 0 = no fast-lane enable pending
        address backup;
        address safe;
        address pendingSafe;
        uint64 pendingSafeAt; // 0 = no safe change pending
        uint256[PARAM_COUNT] params;
        PendingChange[PARAM_COUNT] pending;
    }

    struct SpendWindow {
        uint64 start;
        uint256 spent;
    }

    struct Lock {
        uint128 amount;
        uint64 until;
    }

    struct Boost {
        uint128 amount; // still unspent
        uint64 until;
    }

    struct BoostRequest {
        uint128 extra;
        uint64 duration;
        uint64 expiresAt; // 0 = no request
    }

    struct QueuedTransfer {
        address from;
        uint64 executableAt;
        address to;
        uint64 epoch;
        uint256 amount;
        TransferStatus status;
    }

    /// @notice Effective protection settings for an account, as returned by `protectionOf`.
    struct ProtectionView {
        bool active;
        address backup;
        address safe;
        uint256 dailyLimit;
        uint64 holdWindow;
        uint64 offDelay;
        uint64 lockDuration;
        uint64 flagOffAt;
        bool fastLane;
        uint64 fastLaneAt; // pending enable time, 0 if none
    }

    // ────────────────────────────── storage ──────────────────────────────

    mapping(address => Protection) private _protection;
    mapping(address => SpendWindow) private _spend;
    mapping(address => uint256) private _reserved;
    mapping(address => uint64) private _epoch;
    mapping(uint256 => QueuedTransfer) private _queued;
    mapping(address => uint256[]) private _queuedIds;

    mapping(address => Lock[]) private _locks; // safe => one entry per stressed account
    mapping(address => address[]) private _lockOwner; // safe => account owning each entry
    mapping(address => mapping(address => uint256)) private _lockSlot; // safe => account => index + 1

    mapping(address => Boost) private _boost;
    mapping(address => BoostRequest) private _boostRequest;

    /// @notice Number of accounts (active or pending) that use this address as their safe.
    mapping(address => uint256) public safeAccountCount;
    /// @notice Next nonce each role holder's consent must carry. Using a consent increments it.
    mapping(address => uint256) public consentNonce;
    /// @notice EIP-712 digests a role holder approved on-chain instead of signing.
    mapping(address => mapping(bytes32 => bool)) public approvedDigest;

    /// @notice Number of transfers ever queued. Ids start at 1.
    uint256 public queuedTransferCount;

    /// @dev Set only while `executeTransfer`/`stress` move funds, to skip the daily-limit check.
    bool private _skipDailyLimit;

    // ────────────────────────────── events ───────────────────────────────

    event FlagOn(
        address indexed account,
        address indexed backup,
        address indexed safe,
        uint256 dailyLimit,
        uint64 holdWindow,
        uint64 offDelay,
        uint64 lockDuration,
        bool fastLane
    );
    event FlagOffRequested(address indexed account, uint64 effectiveAt);
    event FlagOffCancelled(address indexed account);
    event FlagOff(address indexed account);

    event ParamUpdated(address indexed account, Param indexed param, uint256 value);
    event ParamChangeRequested(address indexed account, Param indexed param, uint256 value, uint64 effectiveAt);
    event ParamChangeCancelled(address indexed account, Param indexed param);

    event BackupChanged(address indexed account, address indexed oldBackup, address indexed newBackup);
    event SafeChangeRequested(address indexed account, address indexed newSafe, uint64 effectiveAt);
    event SafeChangeCancelled(address indexed account);
    event SafeChanged(address indexed account, address indexed oldSafe, address indexed newSafe);
    event DigestApproved(address indexed signer, bytes32 indexed digest);
    event ConsentsInvalidated(address indexed signer, uint256 newNonce);

    event TransferQueued(
        uint256 indexed id, address indexed from, address indexed to, uint256 amount, uint64 executableAt
    );
    event TransferCancelled(uint256 indexed id, address indexed by);
    event TransferExecuted(uint256 indexed id, address indexed by);
    event TransferApproved(uint256 indexed id, address indexed backup);

    event FastLaneUpdated(address indexed account, bool enabled);
    event FastLaneChangeRequested(address indexed account, uint64 effectiveAt);

    event BoostRequested(address indexed account, uint256 extra, uint64 duration, uint64 expiresAt);
    event BoostApproved(address indexed account, address indexed backup, uint256 amount, uint64 until);
    event BoostCancelled(address indexed account, address indexed by);

    event StressTriggered(
        address indexed account, address indexed safe, address indexed by, uint256 amount, uint64 lockedUntil
    );

    // ────────────────────────────── errors ───────────────────────────────

    error AlreadyProtected(address account);
    error NotProtected(address account);
    error InvalidBackup(address backup);
    error InvalidSafe(address safe);
    error InvalidParam(Param param, uint256 value);
    error InvalidRecipient(address to);
    error ZeroAmount();
    error NothingPending();
    error Unauthorized(address caller);
    error ExceedsDailyLimit(address account, uint256 amount, uint256 remaining);
    error InsufficientUnlockedBalance(address account, uint256 amount, uint256 available);
    error TransferNotPending(uint256 id);
    error HoldNotExpired(uint256 id, uint64 executableAt);
    error FastLaneOff(address account);
    error InvalidMinimums();
    error ConsentExpired(address signer);
    error InvalidConsent(address signer);
    error TooManyAccounts(address safe);
    error TooManyLocks(address safe);
    error InvalidBoost();
    error NoBoostRequest(address account);
    error BoostMismatch();

    constructor(string memory name_, string memory symbol_, Minimums memory mins)
        ERC20(name_, symbol_)
        ERC20Permit(name_)
    {
        if (
            mins.holdWindow == 0 || mins.holdWindow > MAX_HOLD_WINDOW || mins.offDelay == 0
                || mins.offDelay > MAX_OFF_DELAY || mins.lockDuration == 0 || mins.lockDuration > MAX_LOCK_DURATION
        ) revert InvalidMinimums();
        MIN_HOLD_WINDOW = mins.holdWindow;
        MIN_OFF_DELAY = mins.offDelay;
        MIN_LOCK_DURATION = mins.lockDuration;
    }

    // ═════════════════════════════ consent ═════════════════════════════

    /// @notice Approve an EIP-712 digest on-chain instead of signing it (for wallets that can't sign typed data).
    ///         Compute it with `acceptDigest` or `backupChangeDigest`.
    function approveDigest(bytes32 digest) external {
        approvedDigest[msg.sender][digest] = true;
        emit DigestApproved(msg.sender, digest);
    }

    /// @notice Invalidate every consent signature or approval the caller has given but that hasn't been used yet.
    function invalidateConsents() external {
        uint256 n = ++consentNonce[msg.sender];
        emit ConsentsInvalidated(msg.sender, n);
    }

    /// @notice Digest `signer` must sign (or approve) to accept `role` for `account`, valid until `deadline`.
    ///         `role` is ROLE_BACKUP, ROLE_SAFE, or both bits when one address is both.
    function acceptDigest(address account, address signer, uint8 role, uint256 deadline)
        external
        view
        returns (bytes32)
    {
        return _hashTypedDataV4(_acceptHash(account, role, consentNonce[signer], deadline));
    }

    /// @notice Digest `account`'s current safe must sign (or approve) to confirm switching the backup to `newBackup`.
    function backupChangeDigest(address account, address newBackup, uint256 deadline) external view returns (bytes32) {
        Protection storage p = _protection[account];
        address safe = _effectiveSafe(p);
        return _hashTypedDataV4(_backupChangeHash(account, p.backup, newBackup, consentNonce[safe], deadline));
    }

    // ═════════════════════════ protection settings ═════════════════════════

    /// @notice Turn protection on for `msg.sender`. Instant, including the initial fast-lane choice.
    ///         The backup and the safe must both accept. If they're the same address, pass one consent
    ///         (with both role bits) as `backupOk`; `safeOk` is then ignored.
    function protect(Settings calldata s, Consent calldata backupOk, Consent calldata safeOk) external {
        _sync(msg.sender);
        Protection storage p = _protection[msg.sender];
        if (p.active) revert AlreadyProtected(msg.sender);
        if (!_validRole(msg.sender, s.backup)) revert InvalidBackup(s.backup);
        if (!_validRole(msg.sender, s.safe)) revert InvalidSafe(s.safe);
        _checkParam(Param.DailyLimit, s.dailyLimit);
        _checkParam(Param.HoldWindow, s.holdWindow);
        _checkParam(Param.OffDelay, s.offDelay);
        _checkParam(Param.LockDuration, s.lockDuration);

        if (s.backup == s.safe) {
            _useAccept(s.backup, msg.sender, ROLE_BACKUP | ROLE_SAFE, backupOk);
        } else {
            _useAccept(s.backup, msg.sender, ROLE_BACKUP, backupOk);
            _useAccept(s.safe, msg.sender, ROLE_SAFE, safeOk);
        }
        _bindSafe(s.safe);

        p.active = true;
        p.flagOffAt = 0;
        p.fastLane = s.fastLane;
        p.fastLaneAt = 0;
        p.backup = s.backup;
        p.safe = s.safe;
        p.pendingSafe = address(0);
        p.pendingSafeAt = 0;
        p.params[uint256(Param.DailyLimit)] = s.dailyLimit;
        p.params[uint256(Param.HoldWindow)] = s.holdWindow;
        p.params[uint256(Param.OffDelay)] = s.offDelay;
        p.params[uint256(Param.LockDuration)] = s.lockDuration;
        delete p.pending;
        delete _spend[msg.sender];
        delete _boost[msg.sender];
        delete _boostRequest[msg.sender];

        emit FlagOn(msg.sender, s.backup, s.safe, s.dailyLimit, s.holdWindow, s.offDelay, s.lockDuration, s.fastLane);
    }

    /// @notice Schedule turning protection off after the current `offDelay`.
    function requestFlagOff() external {
        Protection storage p = _requireActive(msg.sender);
        uint64 at = uint64(block.timestamp) + uint64(p.params[uint256(Param.OffDelay)]);
        p.flagOffAt = at;
        emit FlagOffRequested(msg.sender, at);
    }

    /// @notice Cancel a pending flag-off. Instant, because it increases protection.
    function cancelFlagOff() external {
        Protection storage p = _requireActive(msg.sender);
        if (p.flagOffAt == 0) revert NothingPending();
        p.flagOffAt = 0;
        emit FlagOffCancelled(msg.sender);
    }

    /// @notice Change a parameter. Instant if it increases protection, else scheduled after `offDelay`.
    function setParam(Param param, uint256 value) external {
        Protection storage p = _requireActive(msg.sender);
        _checkParam(param, value);
        uint256 i = uint256(param);
        if (_isIncrease(param, value, p.params[i])) {
            p.params[i] = value;
            delete p.pending[i];
            emit ParamUpdated(msg.sender, param, value);
        } else {
            uint64 at = uint64(block.timestamp) + uint64(p.params[uint256(Param.OffDelay)]);
            p.pending[i] = PendingChange(value, at);
            emit ParamChangeRequested(msg.sender, param, value, at);
        }
    }

    /// @notice Cancel a pending (protection-decreasing) parameter change.
    function cancelParamChange(Param param) external {
        Protection storage p = _requireActive(msg.sender);
        uint256 i = uint256(param);
        if (p.pending[i].effectiveAt == 0) revert NothingPending();
        delete p.pending[i];
        emit ParamChangeCancelled(msg.sender, param);
    }

    /// @notice Turn the fast lane off (instant, also drops any boost) or on (a loosening: scheduled after `offDelay`).
    function setFastLane(bool enabled) external {
        Protection storage p = _requireActive(msg.sender);
        if (!enabled) {
            p.fastLane = false;
            p.fastLaneAt = 0;
            _clearBoost(msg.sender);
            emit FastLaneUpdated(msg.sender, false);
        } else if (!p.fastLane) {
            uint64 at = uint64(block.timestamp) + uint64(p.params[uint256(Param.OffDelay)]);
            p.fastLaneAt = at;
            emit FastLaneChangeRequested(msg.sender, at);
        }
    }

    /// @notice Replace the backup immediately. Needs the new backup's acceptance (skipped when the new backup is the
    ///         safe itself) and the current safe's confirmation of exactly this change (design note 17).
    function changeBackup(address newBackup, Consent calldata newBackupOk, Consent calldata safeOk) external {
        Protection storage p = _requireActive(msg.sender);
        address old = p.backup;
        address safe = p.safe;
        if (!_validRole(msg.sender, newBackup) || newBackup == old) revert InvalidBackup(newBackup);
        if (newBackup != safe) _useAccept(newBackup, msg.sender, ROLE_BACKUP, newBackupOk);
        _useConsent(safe, _backupChangeHash(msg.sender, old, newBackup, consentNonce[safe], safeOk.deadline), safeOk);

        p.backup = newBackup;
        _clearBoost(msg.sender); // a pending request was meant for the old backup
        emit BackupChanged(msg.sender, old, newBackup);
    }

    /// @notice Schedule a safe change after `offDelay`. The new safe must accept. `stress()` cancels it.
    function requestSafeChange(address newSafe, Consent calldata newSafeOk) external {
        Protection storage p = _requireActive(msg.sender);
        if (!_validRole(msg.sender, newSafe) || newSafe == p.safe) revert InvalidSafe(newSafe);
        _useAccept(newSafe, msg.sender, ROLE_SAFE, newSafeOk);
        if (p.pendingSafeAt != 0) _unbindSafe(p.pendingSafe);
        _bindSafe(newSafe);
        uint64 at = uint64(block.timestamp) + uint64(p.params[uint256(Param.OffDelay)]);
        p.pendingSafe = newSafe;
        p.pendingSafeAt = at;
        emit SafeChangeRequested(msg.sender, newSafe, at);
    }

    /// @notice Cancel a pending safe change.
    function cancelSafeChange() external {
        Protection storage p = _requireActive(msg.sender);
        if (p.pendingSafeAt == 0) revert NothingPending();
        _dropPendingSafe(p);
        emit SafeChangeCancelled(msg.sender);
    }

    /// @notice Write any matured delayed changes for `account` to storage. Anyone can call this.
    function sync(address account) external {
        _sync(account);
    }

    // ═════════════════════════════ limit boost ═════════════════════════════

    /// @notice Ask your backup for `extra` on top of the daily limit for `duration` seconds (design note 18).
    ///         Does nothing until the backup approves; expires after BOOST_REQUEST_TTL. Replaces an older request.
    function requestBoost(uint256 extra, uint64 duration) external {
        Protection storage p = _requireActive(msg.sender);
        if (!p.fastLane) revert FastLaneOff(msg.sender);
        if (extra == 0 || duration == 0 || duration > MAX_BOOST_DURATION) revert InvalidBoost();
        uint64 expiresAt = uint64(block.timestamp) + BOOST_REQUEST_TTL;
        _boostRequest[msg.sender] = BoostRequest(extra.toUint128(), duration, expiresAt);
        emit BoostRequested(msg.sender, extra, duration, expiresAt);
    }

    /// @notice Backup only: approve `account`'s pending boost request. The values must match the request exactly, so
    ///         a request swapped in at the last moment can't be approved by accident. Replaces any active boost.
    function approveBoost(address account, uint256 extra, uint64 duration) external {
        Protection storage p = _requireActive(account);
        if (msg.sender != p.backup) revert Unauthorized(msg.sender);
        if (!p.fastLane) revert FastLaneOff(account);
        BoostRequest memory r = _boostRequest[account];
        if (r.expiresAt == 0 || block.timestamp >= r.expiresAt) revert NoBoostRequest(account);
        if (r.extra != extra || r.duration != duration) revert BoostMismatch();

        delete _boostRequest[account];
        uint64 until = uint64(block.timestamp) + duration;
        _boost[account] = Boost(r.extra, until);
        emit BoostApproved(account, msg.sender, extra, until);
    }

    /// @notice Owner or backup: drop `account`'s boost request and active boost. Instant (it tightens).
    function cancelBoost(address account) external {
        Protection storage p = _requireActive(account);
        if (msg.sender != account && msg.sender != p.backup) revert Unauthorized(msg.sender);
        BoostRequest storage r = _boostRequest[account];
        Boost storage b = _boost[account];
        if (r.expiresAt == 0 && b.until == 0) revert NothingPending();
        delete _boostRequest[account];
        delete _boost[account];
        emit BoostCancelled(account, msg.sender);
    }

    // ═════════════════════════ queued transfers ═════════════════════════

    /// @notice Schedule a transfer of `amount` to `to`. The tokens are reserved now and can be executed by
    ///         anyone after the hold window. No daily limit is used. Returns the transfer id.
    function queueTransfer(address to, uint256 amount) external nonReentrant returns (uint256 id) {
        return _queue(msg.sender, to, amount);
    }

    /// @notice Plain ERC-20 transfer, with one protected-account twist (design note 15): when a normal wallet (EOA)
    ///         sends directly and the amount is over its remaining daily limit, the transfer is scheduled exactly like
    ///         `queueTransfer` instead of reverting, and `true` is returned. No `Transfer` event is emitted until it
    ///         executes, so nobody (exchanges, explorers) sees the tokens as delivered early.
    ///         `transferFrom` never does this: DEXs and other contracts get a clean revert.
    function transfer(address to, uint256 value) public virtual override returns (bool) {
        address owner = _msgSender();
        if (_shouldAutoQueue(owner, value)) {
            _queue(owner, to, value);
            return true;
        }
        return super.transfer(to, value);
    }

    function _shouldAutoQueue(address owner, uint256 value) private returns (bool) {
        _sync(owner);
        if (!_protection[owner].active) return false;
        // Only a plain EOA sending its own transaction. Contracts and code-bearing accounts (incl. EIP-7702) get a
        // revert, because a contract caller might treat "returned true" as "tokens moved".
        if (owner != tx.origin || owner.code.length != 0) return false;
        return value > dailyLimitRemaining(owner) && value <= availableBalanceOf(owner);
    }

    function _queue(address from, address to, uint256 amount) private returns (uint256 id) {
        Protection storage p = _requireActive(from);
        if (to == address(0) || to == from) revert InvalidRecipient(to);
        if (amount == 0) revert ZeroAmount();
        uint256 available = availableBalanceOf(from);
        if (amount > available) revert InsufficientUnlockedBalance(from, amount, available);

        _reserved[from] += amount;
        id = ++queuedTransferCount;
        uint64 executableAt = uint64(block.timestamp) + uint64(p.params[uint256(Param.HoldWindow)]);
        _queued[id] = QueuedTransfer({
            from: from,
            executableAt: executableAt,
            to: to,
            epoch: _epoch[from],
            amount: amount,
            status: TransferStatus.Pending
        });
        _queuedIds[from].push(id);
        emit TransferQueued(id, from, to, amount, executableAt);
    }

    /// @notice Cancel a pending queued transfer. Callable by the sender or the sender's backup wallet.
    function cancelTransfer(uint256 id) external nonReentrant {
        QueuedTransfer storage q = _queued[id];
        if (!_isPending(q)) revert TransferNotPending(id);
        _sync(q.from);
        if (msg.sender != q.from && msg.sender != _protection[q.from].backup) revert Unauthorized(msg.sender);

        q.status = TransferStatus.Cancelled;
        _reserved[q.from] -= q.amount;
        emit TransferCancelled(id, msg.sender);
    }

    /// @notice Execute a queued transfer whose hold window has passed. Anyone can call this.
    function executeTransfer(uint256 id) external nonReentrant {
        QueuedTransfer storage q = _queued[id];
        if (!_isPending(q)) revert TransferNotPending(id);
        if (block.timestamp < q.executableAt) revert HoldNotExpired(id, q.executableAt);
        _executeQueued(id, q);
    }

    /// @notice Fast lane: the sender's backup wallet approves a queued transfer, which executes immediately.
    /// @dev Only works while the sender is protected and has the fast lane enabled (design note 14).
    function approveTransfer(uint256 id) external nonReentrant {
        QueuedTransfer storage q = _queued[id];
        if (!_isPending(q)) revert TransferNotPending(id);
        address from = q.from;
        _sync(from);
        Protection storage p = _protection[from];
        if (!p.active) revert NotProtected(from);
        if (msg.sender != p.backup) revert Unauthorized(msg.sender);
        if (!p.fastLane) revert FastLaneOff(from);
        emit TransferApproved(id, msg.sender);
        _executeQueued(id, q);
    }

    function _executeQueued(uint256 id, QueuedTransfer storage q) private {
        (address from, address to, uint256 amount) = (q.from, q.to, q.amount);
        q.status = TransferStatus.Executed;
        _reserved[from] -= amount;
        emit TransferExecuted(id, msg.sender);

        _skipDailyLimit = true;
        _transfer(from, to, amount);
        _skipDailyLimit = false;
    }

    // ═════════════════════════════ stress ═════════════════════════════

    /// @notice Emergency sweep: cancel everything pending, move the whole spendable balance of `account`
    ///         to its safe and lock it there for the account's `lockDuration`.
    /// @dev Callable by `account` itself or its backup (design notes 8 and 16).
    function stress(address account) external nonReentrant {
        Protection storage p = _requireActive(account);
        if (msg.sender != account && msg.sender != p.backup) revert Unauthorized(msg.sender);

        // (a) Cancel every pending queued transfer in O(1).
        unchecked {
            ++_epoch[account];
        }
        _reserved[account] = 0;

        // (b) Cancel every pending protection decrease. The backup itself is not touched (design note 17).
        p.flagOffAt = 0;
        p.fastLaneAt = 0;
        delete p.pending;
        if (p.pendingSafeAt != 0) _dropPendingSafe(p);
        _clearBoost(account);

        // (c) + (d) Lock the swept amount in the safe, in this account's own lock entry, then move it.
        address safe = p.safe;
        uint256 amount = availableBalanceOf(account);
        uint64 until;
        if (amount != 0) {
            until = _addLock(safe, account, amount, uint64(p.params[uint256(Param.LockDuration)]));
        }
        emit StressTriggered(account, safe, msg.sender, amount, until);

        if (amount != 0) {
            _skipDailyLimit = true;
            _transfer(account, safe, amount);
            _skipDailyLimit = false;
        }
    }

    // ═════════════════════════════ views ═════════════════════════════

    /// @notice Whether `account` is protected right now (counts a flag-off that matured but hasn't synced yet).
    function isProtected(address account) public view returns (bool) {
        return _isActiveNow(_protection[account]);
    }

    /// @notice Effective protection settings for `account`, with matured delayed changes applied.
    function protectionOf(address account) external view returns (ProtectionView memory v) {
        Protection storage p = _protection[account];
        v.active = _isActiveNow(p);
        v.backup = p.backup;
        v.safe = _effectiveSafe(p);
        v.dailyLimit = _effectiveParam(p, Param.DailyLimit);
        v.holdWindow = uint64(_effectiveParam(p, Param.HoldWindow));
        v.offDelay = uint64(_effectiveParam(p, Param.OffDelay));
        v.lockDuration = uint64(_effectiveParam(p, Param.LockDuration));
        v.flagOffAt = v.active ? p.flagOffAt : 0;
        bool laneMatured = p.fastLaneAt != 0 && block.timestamp >= p.fastLaneAt;
        v.fastLane = v.active && (p.fastLane || laneMatured);
        v.fastLaneAt = v.active && !laneMatured ? p.fastLaneAt : 0;
    }

    /// @notice Time at which a pending flag-off takes effect (0 if none is pending).
    function flagOffTime(address account) external view returns (uint64) {
        Protection storage p = _protection[account];
        return _isActiveNow(p) ? p.flagOffAt : 0;
    }

    /// @notice A pending (not yet matured) decrease for `param`, as (value, effectiveAt). (0, 0) if none.
    function pendingParamChange(address account, Param param)
        external
        view
        returns (uint256 value, uint64 effectiveAt)
    {
        Protection storage p = _protection[account];
        PendingChange storage c = p.pending[uint256(param)];
        if (_isActiveNow(p) && c.effectiveAt > block.timestamp) return (c.value, c.effectiveAt);
    }

    /// @notice A pending (not yet matured) safe change, as (newSafe, effectiveAt). (0, 0) if none.
    function pendingSafeChange(address account) external view returns (address newSafe, uint64 effectiveAt) {
        Protection storage p = _protection[account];
        if (_isActiveNow(p) && p.pendingSafeAt > block.timestamp) return (p.pendingSafe, p.pendingSafeAt);
    }

    /// @notice `account`'s boost: the open request (if not expired) and the active boost (if not over).
    function boostOf(address account) external view returns (BoostRequest memory request, Boost memory active) {
        if (!_isActiveNow(_protection[account])) return (request, active);
        request = _boostRequest[account];
        if (block.timestamp >= request.expiresAt) delete request;
        active = _boost[account];
        if (block.timestamp >= active.until) delete active;
    }

    /// @notice How much `account` can still send in plain transfers in the current 24h window, including an active
    ///         boost. `type(uint256).max` if the account is not protected.
    function dailyLimitRemaining(address account) public view returns (uint256) {
        Protection storage p = _protection[account];
        if (!_isActiveNow(p)) return type(uint256).max;
        uint256 limit = _effectiveParam(p, Param.DailyLimit);
        SpendWindow storage s = _spend[account];
        uint256 spent = block.timestamp >= uint256(s.start) + LIMIT_PERIOD ? 0 : s.spent;
        return (limit > spent ? limit - spent : 0) + _activeBoost(account);
    }

    /// @notice Total locked in `account`'s balance (it is a safe for stressed accounts) and the latest unlock time.
    function lockOf(address account) external view returns (uint256 amount, uint64 until) {
        Lock[] storage ls = _locks[account];
        for (uint256 i; i < ls.length; ++i) {
            if (block.timestamp < ls[i].until) {
                amount += ls[i].amount;
                if (ls[i].until > until) until = ls[i].until;
            }
        }
    }

    /// @notice The lock `account`'s last stress put on `safe`, as (amount, until). (0, 0) if none is active.
    function accountLockOf(address safe, address account) external view returns (uint256 amount, uint64 until) {
        uint256 slot = _lockSlot[safe][account];
        if (slot == 0) return (0, 0);
        Lock storage l = _locks[safe][slot - 1];
        if (block.timestamp < l.until) return (l.amount, l.until);
    }

    /// @notice Tokens in `account`'s balance reserved for pending queued transfers.
    function reservedOf(address account) external view returns (uint256) {
        return _reserved[account];
    }

    /// @notice Balance that is neither reserved for queued transfers nor locked.
    function availableBalanceOf(address account) public view returns (uint256) {
        uint256 bal = balanceOf(account);
        uint256 encumbered = _encumbered(account);
        return bal > encumbered ? bal - encumbered : 0;
    }

    /// @notice A queued transfer by id, plus whether it is still pending.
    function getQueuedTransfer(uint256 id) external view returns (QueuedTransfer memory q, bool pending) {
        q = _queued[id];
        pending = _isPending(_queued[id]);
    }

    /// @notice Ids of all still-pending queued transfers from `account`. Meant for off-chain use.
    function pendingTransferIds(address account) external view returns (uint256[] memory ids) {
        uint256[] storage all = _queuedIds[account];
        uint256 n = 0;
        ids = new uint256[](all.length);
        for (uint256 i; i < all.length; ++i) {
            if (_isPending(_queued[all[i]])) ids[n++] = all[i];
        }
        assembly ("memory-safe") {
            mstore(ids, n)
        }
    }

    // ═════════════════════════════ internals ═════════════════════════════

    /// @dev Every balance move goes through here, so every outgoing path (transfer, transferFrom, permit
    ///      spends, burns, queued executes, stress) is checked here.
    function _update(address from, address to, uint256 value) internal virtual override {
        if (from != address(0)) {
            _sync(from);

            // Reserved and locked tokens never move, protected or not.
            uint256 encumbered = _encumbered(from);
            if (encumbered != 0) {
                uint256 bal = balanceOf(from);
                // value > bal is left to OZ's standard ERC20InsufficientBalance (design note 13).
                if (value <= bal && value > bal - encumbered) {
                    revert InsufficientUnlockedBalance(from, value, bal - encumbered);
                }
            }

            if (!_skipDailyLimit && _protection[from].active) _consumeDailyLimit(from, value);
        }
        super._update(from, to, value);
    }

    function _consumeDailyLimit(address account, uint256 value) private {
        SpendWindow storage s = _spend[account];
        if (block.timestamp >= uint256(s.start) + LIMIT_PERIOD) {
            s.start = uint64(block.timestamp);
            s.spent = 0;
        }
        uint256 limit = _protection[account].params[uint256(Param.DailyLimit)];
        uint256 remaining = limit > s.spent ? limit - s.spent : 0;
        if (value <= remaining) {
            s.spent += value;
            return;
        }
        // Over the daily limit: the rest must come from an active boost.
        uint256 need = value - remaining;
        uint256 boost = _activeBoost(account);
        if (need > boost) revert ExceedsDailyLimit(account, value, remaining + boost);
        s.spent += remaining;
        _boost[account].amount -= uint128(need);
    }

    function _activeBoost(address account) private view returns (uint256) {
        Boost storage b = _boost[account];
        return block.timestamp < b.until ? b.amount : 0;
    }

    function _clearBoost(address account) private {
        if (_boostRequest[account].expiresAt != 0 || _boost[account].until != 0) {
            delete _boostRequest[account];
            delete _boost[account];
            emit BoostCancelled(account, msg.sender);
        }
    }

    /// @dev Write matured delayed changes for `account` to storage and emit their events.
    function _sync(address account) internal {
        Protection storage p = _protection[account];
        if (!p.active) return;

        if (p.flagOffAt != 0 && block.timestamp >= p.flagOffAt) {
            p.active = false;
            p.flagOffAt = 0;
            p.fastLane = false;
            p.fastLaneAt = 0;
            if (p.pendingSafeAt != 0) _dropPendingSafe(p);
            _unbindSafe(p.safe);
            delete p.pending;
            delete _boost[account];
            delete _boostRequest[account];
            emit FlagOff(account);
            return;
        }

        if (p.pendingSafeAt != 0 && block.timestamp >= p.pendingSafeAt) {
            address old = p.safe;
            _unbindSafe(old); // release (design note 16); the new safe was bound when requested
            p.safe = p.pendingSafe;
            p.pendingSafe = address(0);
            p.pendingSafeAt = 0;
            emit SafeChanged(account, old, p.safe);
        }

        if (p.fastLaneAt != 0 && block.timestamp >= p.fastLaneAt) {
            p.fastLane = true;
            p.fastLaneAt = 0;
            emit FastLaneUpdated(account, true);
        }

        for (uint256 i; i < PARAM_COUNT; ++i) {
            PendingChange storage c = p.pending[i];
            if (c.effectiveAt != 0 && block.timestamp >= c.effectiveAt) {
                p.params[i] = c.value;
                emit ParamUpdated(account, Param(i), c.value);
                delete p.pending[i];
            }
        }
    }

    function _requireActive(address account) private returns (Protection storage p) {
        _sync(account);
        p = _protection[account];
        if (!p.active) revert NotProtected(account);
    }

    function _isPending(QueuedTransfer storage q) private view returns (bool) {
        return q.status == TransferStatus.Pending && q.epoch == _epoch[q.from];
    }

    function _encumbered(address account) private view returns (uint256 total) {
        total = _reserved[account];
        Lock[] storage ls = _locks[account];
        uint256 n = ls.length;
        for (uint256 i; i < n; ++i) {
            Lock storage l = ls[i];
            if (block.timestamp < l.until) total += l.amount;
        }
    }

    /// @dev Add `amount` to `account`'s own lock entry in `safe`. An active entry grows without being extended;
    ///      otherwise the entry (or an expired one, or a new one) starts a fresh `dur`-long lock.
    function _addLock(address safe, address account, uint256 amount, uint64 dur) private returns (uint64) {
        Lock[] storage ls = _locks[safe];
        uint128 amt = amount.toUint128();
        uint64 until = uint64(block.timestamp) + dur;
        uint256 slot = _lockSlot[safe][account];
        if (slot != 0) {
            Lock storage own = ls[slot - 1];
            if (block.timestamp < own.until) {
                own.amount += amt; // join own active lock, never extend it
                return own.until;
            }
            ls[slot - 1] = Lock(amt, until);
            return until;
        }
        uint256 n = ls.length;
        for (uint256 i; i < n; ++i) {
            if (block.timestamp >= ls[i].until) {
                delete _lockSlot[safe][_lockOwner[safe][i]];
                ls[i] = Lock(amt, until);
                _lockOwner[safe][i] = account;
                _lockSlot[safe][account] = i + 1;
                return until;
            }
        }
        if (n >= MAX_LOCKS_PER_SAFE) revert TooManyLocks(safe);
        ls.push(Lock(amt, until));
        _lockOwner[safe].push(account);
        _lockSlot[safe][account] = n + 1;
        return until;
    }

    function _bindSafe(address safe) private {
        if (safeAccountCount[safe] >= MAX_ACCOUNTS_PER_SAFE) revert TooManyAccounts(safe);
        ++safeAccountCount[safe];
    }

    function _unbindSafe(address safe) private {
        if (safeAccountCount[safe] != 0) --safeAccountCount[safe];
    }

    function _dropPendingSafe(Protection storage p) private {
        _unbindSafe(p.pendingSafe);
        p.pendingSafe = address(0);
        p.pendingSafeAt = 0;
    }

    function _useAccept(address signer, address account, uint8 role, Consent calldata c) private {
        _useConsent(signer, _acceptHash(account, role, consentNonce[signer], c.deadline), c);
    }

    /// @dev Check `signer`'s consent to `structHash` (signature, or an on-chain approved digest) and burn its nonce.
    function _useConsent(address signer, bytes32 structHash, Consent calldata c) private {
        if (block.timestamp > c.deadline) revert ConsentExpired(signer);
        bytes32 digest = _hashTypedDataV4(structHash);
        if (c.signature.length == 0) {
            if (!approvedDigest[signer][digest]) revert InvalidConsent(signer);
            delete approvedDigest[signer][digest];
        } else if (!SignatureChecker.isValidSignatureNow(signer, digest, c.signature)) {
            revert InvalidConsent(signer);
        }
        ++consentNonce[signer];
    }

    function _acceptHash(address account, uint8 role, uint256 nonce, uint256 deadline) private pure returns (bytes32) {
        return keccak256(abi.encode(ACCEPT_TYPEHASH, account, role, nonce, deadline));
    }

    function _backupChangeHash(address account, address oldBackup, address newBackup, uint256 nonce, uint256 deadline)
        private
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(BACKUP_CHANGE_TYPEHASH, account, oldBackup, newBackup, nonce, deadline));
    }

    function _isActiveNow(Protection storage p) private view returns (bool) {
        return p.active && (p.flagOffAt == 0 || block.timestamp < p.flagOffAt);
    }

    function _effectiveParam(Protection storage p, Param param) private view returns (uint256) {
        PendingChange storage c = p.pending[uint256(param)];
        if (c.effectiveAt != 0 && block.timestamp >= c.effectiveAt) return c.value;
        return p.params[uint256(param)];
    }

    function _effectiveSafe(Protection storage p) private view returns (address) {
        if (p.pendingSafeAt != 0 && block.timestamp >= p.pendingSafeAt) return p.pendingSafe;
        return p.safe;
    }

    function _isIncrease(Param param, uint256 newValue, uint256 current) private pure returns (bool) {
        return param == Param.DailyLimit ? newValue <= current : newValue >= current;
    }

    function _validRole(address account, address who) private view returns (bool) {
        return who != address(0) && who != account && who != address(this);
    }

    function _checkParam(Param param, uint256 value) private view {
        if (param == Param.DailyLimit) return;
        (uint64 lo, uint64 hi) = param == Param.HoldWindow
            ? (MIN_HOLD_WINDOW, MAX_HOLD_WINDOW)
            : param == Param.OffDelay ? (MIN_OFF_DELAY, MAX_OFF_DELAY) : (MIN_LOCK_DURATION, MAX_LOCK_DURATION);
        if (value < lo || value > hi) revert InvalidParam(param, value);
    }
}
