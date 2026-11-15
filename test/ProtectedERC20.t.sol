// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ProtectedERC20} from "../src/ProtectedERC20.sol";
import {TestProtectedToken} from "./mocks/TestProtectedToken.sol";
import {ProtectHelper} from "./helpers/ProtectHelper.sol";

contract ProtectedERC20Test is ProtectHelper {
    TestProtectedToken token;

    address alice; // protected holder
    uint256 aliceKey;
    address bob; // alice's backup wallet (the trigger)
    uint256 bobKey;
    address sam; // alice's safe (the cold destination)
    uint256 samKey;
    address carol = makeAddr("carol"); // ordinary recipient / spender
    address mallory = makeAddr("mallory"); // attacker / stranger

    uint256 constant LIMIT = 100e18;
    uint64 constant HOLD = 3 days;
    uint64 constant OFF = 7 days;
    uint64 constant LOCK = 14 days;
    uint256 constant START = 1_700_000_000;

    function setUp() public {
        vm.warp(START);
        (alice, aliceKey) = makeAddrAndKey("alice");
        (bob, bobKey) = makeAddrAndKey("bob");
        (sam, samKey) = makeAddrAndKey("sam");
        token = new TestProtectedToken();
        token.mint(alice, 1_000e18);
    }

    // ───────────── helpers ─────────────

    function _protect() internal {
        _protectAs(token, alice, bob, sam, LIMIT, HOLD, OFF, LOCK, false);
    }

    function _settings(address backup, address safe) internal pure returns (ProtectedERC20.Settings memory) {
        return ProtectedERC20.Settings(backup, safe, LIMIT, HOLD, OFF, LOCK, false);
    }

    function _queue(uint256 amount) internal returns (uint256 id) {
        vm.prank(alice);
        id = token.queueTransfer(mallory, amount);
    }

    function _errLimit(uint256 amount, uint256 remaining) internal view returns (bytes memory) {
        return abi.encodeWithSelector(ProtectedERC20.ExceedsDailyLimit.selector, alice, amount, remaining);
    }

    function _errLocked(address who, uint256 amount, uint256 available) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ProtectedERC20.InsufficientUnlockedBalance.selector, who, amount, available);
    }

    // ═════════════ rule 7: unflagged = plain ERC-20 ═════════════

    function test_Unflagged_BehavesLikeERC20() public {
        assertFalse(token.isProtected(alice));
        assertEq(token.dailyLimitRemaining(alice), type(uint256).max);

        vm.prank(alice);
        token.transfer(carol, 900e18);
        assertEq(token.balanceOf(carol), 900e18);

        vm.prank(alice);
        token.approve(carol, 100e18);
        vm.prank(carol);
        token.transferFrom(alice, carol, 100e18);
        assertEq(token.balanceOf(alice), 0);
    }

    function test_Unflagged_OverBalanceRevertsWithStandardError() public {
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 1_000e18, 1_001e18)
        );
        token.transfer(carol, 1_001e18);
    }

    // ═════════════ rule 1: flag on is instant ═════════════

    function test_Protect_IsInstant() public {
        _approveAccept(token, bob, alice, ROLE_BACKUP, START + 1 hours);
        _approveAccept(token, sam, alice, ROLE_SAFE, START + 1 hours);
        vm.expectEmit(address(token));
        emit ProtectedERC20.FlagOn(alice, bob, sam, LIMIT, HOLD, OFF, LOCK, false);
        vm.prank(alice);
        token.protect(_settings(bob, sam), _none(START + 1 hours), _none(START + 1 hours));

        assertTrue(token.isProtected(alice));
        ProtectedERC20.ProtectionView memory v = token.protectionOf(alice);
        assertEq(v.backup, bob);
        assertEq(v.safe, sam);
        assertEq(v.dailyLimit, LIMIT);
        assertEq(v.holdWindow, HOLD);
        assertEq(v.offDelay, OFF);
        assertEq(v.lockDuration, LOCK);
        assertEq(v.flagOffAt, 0);
    }

    function test_Protect_RevertsOnBadBackupOrSafe() public {
        ProtectedERC20.Consent memory n = _none(block.timestamp);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidBackup.selector, address(0)));
        token.protect(_settings(address(0), sam), n, n);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidBackup.selector, alice));
        token.protect(_settings(alice, sam), n, n);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidBackup.selector, address(token)));
        token.protect(_settings(address(token), sam), n, n);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidSafe.selector, address(0)));
        token.protect(_settings(bob, address(0)), n, n);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidSafe.selector, alice));
        token.protect(_settings(bob, alice), n, n);
        vm.stopPrank();
    }

    function test_Protect_RevertsOnOutOfBoundsParams() public {
        ProtectedERC20.Consent memory n = _none(block.timestamp);
        vm.startPrank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(ProtectedERC20.InvalidParam.selector, ProtectedERC20.Param.HoldWindow, 1 hours)
        );
        token.protect(ProtectedERC20.Settings(bob, sam, LIMIT, 1 hours, OFF, LOCK, false), n, n);
        vm.expectRevert(
            abi.encodeWithSelector(ProtectedERC20.InvalidParam.selector, ProtectedERC20.Param.OffDelay, 6 days)
        );
        token.protect(ProtectedERC20.Settings(bob, sam, LIMIT, HOLD, 6 days, LOCK, false), n, n);
        vm.expectRevert(
            abi.encodeWithSelector(ProtectedERC20.InvalidParam.selector, ProtectedERC20.Param.LockDuration, 366 days)
        );
        token.protect(ProtectedERC20.Settings(bob, sam, LIMIT, HOLD, OFF, 366 days, false), n, n);
        vm.stopPrank();
    }

    function test_Protect_RevertsIfAlreadyProtected() public {
        _protect();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.AlreadyProtected.selector, alice));
        token.protect(_settings(carol, sam), _none(block.timestamp), _none(block.timestamp));
    }

    // ═════════════ rule 1: flag off is delayed ═════════════

    function test_FlagOff_TakesFullDelay() public {
        _protect();
        vm.expectEmit(address(token));
        emit ProtectedERC20.FlagOffRequested(alice, uint64(START + OFF));
        vm.prank(alice);
        token.requestFlagOff();
        assertEq(token.flagOffTime(alice), START + OFF);

        // One second before the delay ends: still fully protected.
        vm.warp(START + OFF - 1);
        assertTrue(token.isProtected(alice));
        vm.prank(alice);
        vm.expectRevert(_errLimit(500e18, LIMIT));
        token.transfer(carol, 500e18);

        // Delay over: views flip immediately and a large transfer goes through (FlagOff emitted lazily).
        vm.warp(START + OFF);
        assertFalse(token.isProtected(alice));
        assertEq(token.dailyLimitRemaining(alice), type(uint256).max);
        vm.expectEmit(address(token));
        emit ProtectedERC20.FlagOff(alice);
        vm.prank(alice);
        token.transfer(carol, 500e18);
        assertEq(token.balanceOf(carol), 500e18);
    }

    function test_FlagOff_CanBeCancelledInstantly() public {
        _protect();
        vm.startPrank(alice);
        token.requestFlagOff();
        token.cancelFlagOff();
        vm.stopPrank();
        vm.warp(START + OFF + 1);
        assertTrue(token.isProtected(alice));
        assertEq(token.flagOffTime(alice), 0);
    }

    function test_FlagOff_SyncCallableByAnyone() public {
        _protect();
        vm.prank(alice);
        token.requestFlagOff();
        vm.warp(START + OFF);
        vm.expectEmit(address(token));
        emit ProtectedERC20.FlagOff(alice);
        vm.prank(mallory);
        token.sync(alice);
    }

    function test_FlagOff_ThenReprotectWithNewConfigIsInstant() public {
        _protect();
        vm.prank(alice);
        token.requestFlagOff();
        vm.warp(START + OFF);
        _protectAs(token, alice, carol, sam, 1e18, HOLD, OFF, LOCK, false);
        assertTrue(token.isProtected(alice));
        assertEq(token.protectionOf(alice).backup, carol);
        assertEq(token.safeAccountCount(sam), 1); // released at flag-off, bound again
    }

    function test_BackupCannotCancelFlagOff() public {
        _protect();
        vm.prank(alice);
        token.requestFlagOff();
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.NotProtected.selector, bob));
        token.cancelFlagOff(); // acts on bob's own (unprotected) account, never alice's
    }

    // ═════════════ rule 1: protection-decreasing changes are delayed ═════════════

    function test_Params_IncreasesAreInstant() public {
        _protect();
        vm.startPrank(alice);
        token.setParam(ProtectedERC20.Param.DailyLimit, 10e18);
        token.setParam(ProtectedERC20.Param.HoldWindow, 5 days);
        token.setParam(ProtectedERC20.Param.OffDelay, 30 days);
        token.setParam(ProtectedERC20.Param.LockDuration, 60 days);
        vm.stopPrank();

        ProtectedERC20.ProtectionView memory v = token.protectionOf(alice);
        assertEq(v.dailyLimit, 10e18);
        assertEq(v.holdWindow, 5 days);
        assertEq(v.offDelay, 30 days);
        assertEq(v.lockDuration, 60 days);
    }

    function test_Params_DecreasesAreDelayed() public {
        _protect();
        vm.startPrank(alice);
        token.setParam(ProtectedERC20.Param.DailyLimit, 1_000e18); // raise = weaker
        token.setParam(ProtectedERC20.Param.HoldWindow, 1 days); // shorter = weaker
        token.setParam(ProtectedERC20.Param.LockDuration, 1 days); // shorter = weaker
        vm.stopPrank();

        (uint256 val, uint64 at) = token.pendingParamChange(alice, ProtectedERC20.Param.DailyLimit);
        assertEq(val, 1_000e18);
        assertEq(at, START + OFF);

        vm.warp(START + OFF - 1);
        ProtectedERC20.ProtectionView memory v = token.protectionOf(alice);
        assertEq(v.dailyLimit, LIMIT);
        assertEq(v.holdWindow, HOLD);
        assertEq(v.lockDuration, LOCK);
        vm.prank(alice);
        vm.expectRevert(_errLimit(500e18, LIMIT));
        token.transfer(carol, 500e18);

        vm.warp(START + OFF);
        v = token.protectionOf(alice);
        assertEq(v.dailyLimit, 1_000e18);
        assertEq(v.holdWindow, 1 days);
        assertEq(v.lockDuration, 1 days);
        vm.prank(alice);
        token.transfer(carol, 500e18);
    }

    function test_Params_ShorteningOffDelayWaitsForOldDelay() public {
        _protect();
        vm.startPrank(alice);
        token.setParam(ProtectedERC20.Param.OffDelay, 30 days); // instant
        token.setParam(ProtectedERC20.Param.OffDelay, 7 days); // waits 30 days
        vm.stopPrank();
        (, uint64 at) = token.pendingParamChange(alice, ProtectedERC20.Param.OffDelay);
        assertEq(at, START + 30 days);

        vm.warp(START + 29 days);
        assertEq(token.protectionOf(alice).offDelay, 30 days);
        vm.warp(START + 30 days);
        assertEq(token.protectionOf(alice).offDelay, 7 days);
    }

    function test_Params_InstantIncreaseClearsPendingDecrease() public {
        _protect();
        vm.startPrank(alice);
        token.setParam(ProtectedERC20.Param.DailyLimit, 1_000e18); // pending
        token.setParam(ProtectedERC20.Param.DailyLimit, 50e18); // instant, clears pending
        vm.stopPrank();
        vm.warp(START + OFF + 1);
        assertEq(token.protectionOf(alice).dailyLimit, 50e18);
    }

    function test_Params_CancelPendingDecrease() public {
        _protect();
        vm.startPrank(alice);
        token.setParam(ProtectedERC20.Param.HoldWindow, 1 days);
        token.cancelParamChange(ProtectedERC20.Param.HoldWindow);
        vm.expectRevert(ProtectedERC20.NothingPending.selector);
        token.cancelParamChange(ProtectedERC20.Param.HoldWindow);
        vm.stopPrank();
        vm.warp(START + OFF + 1);
        assertEq(token.protectionOf(alice).holdWindow, HOLD);
    }

    function test_Params_RequireProtection() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.NotProtected.selector, alice));
        token.setParam(ProtectedERC20.Param.DailyLimit, 1);
    }

    // ═════════════ rules 2 + 5: daily limit ═════════════

    function test_DailyLimit_SmallTransferPasses() public {
        _protect();
        vm.prank(alice);
        token.transfer(carol, LIMIT);
        assertEq(token.balanceOf(carol), LIMIT);
        assertEq(token.dailyLimitRemaining(alice), 0);
    }

    function test_DailyLimit_LargePlainTransferReverts() public {
        _protect();
        vm.prank(alice);
        vm.expectRevert(_errLimit(LIMIT + 1, LIMIT));
        token.transfer(carol, LIMIT + 1);
        assertEq(token.balanceOf(alice), 1_000e18); // never silently held
    }

    function test_DailyLimit_AccumulatesAndResetsAfter24h() public {
        _protect();
        vm.startPrank(alice);
        token.transfer(carol, 60e18);
        vm.warp(START + 12 hours);
        token.transfer(carol, 40e18);
        vm.expectRevert(_errLimit(1, 0));
        token.transfer(carol, 1);

        vm.warp(START + 1 days - 1); // window opened at START, still open
        vm.expectRevert(_errLimit(1, 0));
        token.transfer(carol, 1);
        assertEq(token.dailyLimitRemaining(alice), 0);

        vm.warp(START + 1 days); // window over
        assertEq(token.dailyLimitRemaining(alice), LIMIT);
        token.transfer(carol, LIMIT);
        vm.stopPrank();
    }

    function test_DailyLimit_LoweringMidWindowAppliesInstantly() public {
        _protect();
        vm.startPrank(alice);
        token.transfer(carol, 30e18);
        token.setParam(ProtectedERC20.Param.DailyLimit, 40e18);
        assertEq(token.dailyLimitRemaining(alice), 10e18);
        vm.expectRevert(_errLimit(11e18, 10e18));
        token.transfer(carol, 11e18);
        vm.stopPrank();
    }

    function test_DailyLimit_BurnCounts() public {
        _protect();
        vm.prank(alice);
        vm.expectRevert(_errLimit(LIMIT + 1, LIMIT));
        token.burn(LIMIT + 1);
    }

    function testFuzz_DailyLimit(uint256 amount) public {
        amount = bound(amount, 0, 1_000e18);
        _protect();
        vm.prank(alice);
        if (amount > LIMIT) vm.expectRevert(_errLimit(amount, LIMIT));
        token.transfer(carol, amount);
    }

    // ═════════════ rule 8: transferFrom + permit go through the same checks ═════════════

    function test_TransferFrom_CountsAsOutgoingFromOwner() public {
        _protect();
        vm.prank(alice);
        token.approve(carol, type(uint256).max); // approving is not restricted

        vm.startPrank(carol);
        vm.expectRevert(_errLimit(500e18, LIMIT));
        token.transferFrom(alice, carol, 500e18);
        token.transferFrom(alice, carol, 70e18);
        vm.expectRevert(_errLimit(31e18, 30e18));
        token.transferFrom(alice, carol, 31e18);
        vm.stopPrank();
        assertEq(token.dailyLimitRemaining(alice), 30e18);
    }

    function test_Permit_SpendGoesThroughChecks() public {
        _protect();
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                alice,
                carol,
                type(uint256).max,
                token.nonces(alice),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(aliceKey, keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash)));
        token.permit(alice, carol, type(uint256).max, deadline, v, r, s);
        assertEq(token.allowance(alice, carol), type(uint256).max);

        vm.startPrank(carol);
        vm.expectRevert(_errLimit(1_000e18, LIMIT));
        token.transferFrom(alice, carol, 1_000e18);
        token.transferFrom(alice, carol, LIMIT);
        vm.stopPrank();
    }

    function test_TransferFrom_CannotSpendReserved() public {
        _protect();
        _queue(950e18);
        vm.prank(alice);
        token.approve(carol, type(uint256).max);
        vm.prank(carol);
        vm.expectRevert(_errLocked(alice, 60e18, 50e18));
        token.transferFrom(alice, carol, 60e18);
    }

    // ═════════════ rule 6: incoming always instant ═════════════

    function test_Incoming_AlwaysInstant() public {
        _protect();
        token.mint(carol, 10_000e18);
        vm.prank(carol);
        token.transfer(alice, 10_000e18);
        assertEq(token.balanceOf(alice), 11_000e18);
        assertEq(token.availableBalanceOf(alice), 11_000e18);
        assertEq(token.dailyLimitRemaining(alice), LIMIT); // incoming does not touch the limit
    }

    function test_Incoming_ToLockedAccountIsSpendable() public {
        _protect();
        vm.prank(alice);
        token.stress(alice);
        token.mint(carol, 5e18);
        vm.prank(carol);
        token.transfer(sam, 5e18);
        vm.prank(sam);
        token.transfer(carol, 5e18); // only the stressed amount is locked
        vm.prank(sam);
        vm.expectRevert(_errLocked(sam, 1, 0));
        token.transfer(carol, 1);
    }

    // ═════════════ rules 2 + 3: queue / cancel / execute ═════════════

    function test_Queue_ReservesButKeepsBalance() public {
        _protect();
        uint64 execAt = uint64(START + HOLD);
        vm.expectEmit(address(token));
        emit ProtectedERC20.TransferQueued(1, alice, mallory, 900e18, execAt);
        uint256 id = _queue(900e18);
        assertEq(id, 1);

        assertEq(token.balanceOf(alice), 1_000e18);
        assertEq(token.reservedOf(alice), 900e18);
        assertEq(token.availableBalanceOf(alice), 100e18);
        uint256[] memory ids = token.pendingTransferIds(alice);
        assertEq(ids.length, 1);
        assertEq(ids[0], 1);

        // Reserved tokens cannot leave through a plain transfer, even within the daily limit.
        vm.prank(alice);
        vm.expectRevert(_errLocked(alice, 100e18 + 1, 100e18));
        token.transfer(carol, 100e18 + 1);
    }

    function test_Queue_Validation() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.NotProtected.selector, alice));
        token.queueTransfer(carol, 1);

        _protect();
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidRecipient.selector, address(0)));
        token.queueTransfer(address(0), 1);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidRecipient.selector, alice));
        token.queueTransfer(alice, 1);
        vm.expectRevert(ProtectedERC20.ZeroAmount.selector);
        token.queueTransfer(carol, 0);
        token.queueTransfer(carol, 600e18);
        vm.expectRevert(_errLocked(alice, 500e18, 400e18));
        token.queueTransfer(carol, 500e18); // cannot double-reserve
        vm.stopPrank();
    }

    function test_Execute_OnlyAfterHold_ByAnyone_NoLimitUsed() public {
        _protect();
        uint256 id = _queue(900e18);

        vm.warp(START + HOLD - 1);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.HoldNotExpired.selector, id, uint64(START + HOLD)));
        token.executeTransfer(id);

        vm.warp(START + HOLD);
        vm.expectEmit(address(token));
        emit ProtectedERC20.TransferExecuted(id, carol);
        vm.prank(carol);
        token.executeTransfer(id);

        assertEq(token.balanceOf(mallory), 900e18);
        assertEq(token.reservedOf(alice), 0);
        assertEq(token.dailyLimitRemaining(alice), LIMIT);

        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.TransferNotPending.selector, id));
        token.executeTransfer(id);
    }

    function test_Cancel_ByBackup() public {
        _protect();
        uint256 id = _queue(900e18);
        vm.warp(START + HOLD - 1);
        vm.expectEmit(address(token));
        emit ProtectedERC20.TransferCancelled(id, bob);
        vm.prank(bob);
        token.cancelTransfer(id);

        assertEq(token.reservedOf(alice), 0);
        assertEq(token.availableBalanceOf(alice), 1_000e18);
        assertEq(token.pendingTransferIds(alice).length, 0);

        vm.warp(START + HOLD);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.TransferNotPending.selector, id));
        token.executeTransfer(id);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.TransferNotPending.selector, id));
        token.cancelTransfer(id);
    }

    function test_Cancel_ByOwnerOk_ByStrangerReverts() public {
        _protect();
        uint256 id = _queue(900e18);
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, mallory));
        token.cancelTransfer(id);
        vm.prank(alice);
        token.cancelTransfer(id);
    }

    function test_Cancel_StillPossibleAfterHoldUntilExecuted() public {
        _protect();
        uint256 id = _queue(900e18);
        vm.warp(START + HOLD + 1 days);
        vm.prank(bob);
        token.cancelTransfer(id);
        assertEq(token.balanceOf(alice), 1_000e18);
    }

    function test_Queue_UsesHoldWindowAtQueueTime() public {
        _protect();
        uint256 id = _queue(500e18);
        vm.prank(alice);
        token.setParam(ProtectedERC20.Param.HoldWindow, 10 days); // later change doesn't move existing ids
        (ProtectedERC20.QueuedTransfer memory q, bool pending) = token.getQueuedTransfer(id);
        assertTrue(pending);
        assertEq(q.executableAt, START + HOLD);
    }

    function test_Execute_StillWorksAfterFlagOff() public {
        _protect();
        uint256 id = _queue(500e18);
        vm.prank(alice);
        token.requestFlagOff();
        vm.warp(START + OFF);
        token.sync(alice);
        assertFalse(token.isProtected(alice));
        assertEq(token.availableBalanceOf(alice), 500e18); // still reserved while unprotected
        token.executeTransfer(id);
        assertEq(token.balanceOf(mallory), 500e18);
    }

    // ═════════════ rule 4: stress ═════════════

    function test_Stress_MovesBalanceAndPending() public {
        _protect();
        uint256 id1 = _queue(400e18);
        uint256 id2 = _queue(300e18);
        vm.prank(alice);
        token.requestFlagOff();
        vm.prank(alice);
        token.setParam(ProtectedERC20.Param.DailyLimit, 1_000e18);
        _approveAccept(token, carol, alice, ROLE_SAFE, START + 1 hours);
        vm.prank(alice);
        token.requestSafeChange(carol, _none(START + 1 hours));

        vm.expectEmit(address(token));
        emit ProtectedERC20.StressTriggered(alice, sam, bob, 1_000e18, uint64(START + LOCK));
        vm.prank(bob);
        token.stress(alice);

        assertEq(token.balanceOf(alice), 0);
        assertEq(token.balanceOf(bob), 0); // the backup receives nothing
        assertEq(token.balanceOf(sam), 1_000e18);
        assertEq(token.reservedOf(alice), 0);
        assertEq(token.pendingTransferIds(alice).length, 0);
        (uint256 locked, uint64 until) = token.lockOf(sam);
        assertEq(locked, 1_000e18);
        assertEq(until, START + LOCK);

        // All pending decreases were cancelled and the account stays protected.
        vm.warp(START + OFF + HOLD);
        assertTrue(token.isProtected(alice));
        ProtectedERC20.ProtectionView memory v = token.protectionOf(alice);
        assertEq(v.backup, bob);
        assertEq(v.safe, sam); // the pending safe change was cancelled
        assertEq(token.safeAccountCount(carol), 0);
        assertEq(v.dailyLimit, LIMIT);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.TransferNotPending.selector, id1));
        token.executeTransfer(id1);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.TransferNotPending.selector, id2));
        token.executeTransfer(id2);
    }

    function test_Stress_ByOwnerOk_ByStrangerReverts() public {
        _protect();
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, mallory));
        token.stress(alice);
        vm.prank(alice);
        token.stress(alice);
        assertEq(token.balanceOf(sam), 1_000e18);
    }

    function test_Stress_RequiresProtection() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.NotProtected.selector, alice));
        token.stress(alice);
    }

    function test_Stress_IgnoresDailyLimit() public {
        _protectAs(token, alice, bob, sam, 0, HOLD, OFF, LOCK, false); // zero daily limit
        vm.prank(alice);
        token.stress(alice);
        assertEq(token.balanceOf(sam), 1_000e18);
    }

    function test_Stress_ManyQueuedTransfersStillCheap() public {
        _protect();
        for (uint256 i; i < 200; ++i) {
            _queue(1e18);
        }
        uint256 g = gasleft();
        vm.prank(bob);
        token.stress(alice);
        assertLt(g - gasleft(), 300_000); // O(1): no loop over queued transfers
        assertEq(token.balanceOf(sam), 1_000e18);
    }

    // ═════════════ rule 4: lock enforcement ═════════════

    function test_Lock_BlocksEveryPath() public {
        _protect();
        vm.prank(bob);
        token.stress(alice); // swept into sam

        vm.startPrank(sam);
        vm.expectRevert(_errLocked(sam, 1, 0));
        token.transfer(carol, 1);
        token.approve(carol, type(uint256).max);
        vm.stopPrank();

        vm.prank(carol);
        vm.expectRevert(_errLocked(sam, 1, 0));
        token.transferFrom(sam, carol, 1);

        // Sam protecting himself and queueing doesn't help either.
        _protectAs(token, sam, carol, carol, LIMIT, HOLD, OFF, LOCK, false);
        vm.startPrank(sam);
        vm.expectRevert(_errLocked(sam, 1, 0));
        token.queueTransfer(carol, 1);
        token.stress(sam); // moves nothing: locked funds stay put
        vm.stopPrank();
        assertEq(token.balanceOf(sam), 1_000e18);
        assertEq(token.balanceOf(carol), 0);

        vm.prank(sam);
        vm.expectRevert(_errLocked(sam, 1, 0));
        token.burn(1);
    }

    function test_Lock_ExpiresAtTimestamp() public {
        _protect();
        vm.prank(bob);
        token.stress(alice); // swept into sam

        vm.warp(START + LOCK - 1);
        vm.prank(sam);
        vm.expectRevert(_errLocked(sam, 1_000e18, 0));
        token.transfer(carol, 1_000e18);

        vm.warp(START + LOCK);
        (uint256 locked,) = token.lockOf(sam);
        assertEq(locked, 0);
        vm.prank(sam);
        token.transfer(carol, 1_000e18);
        assertEq(token.balanceOf(carol), 1_000e18);
    }

    function test_Lock_RepeatStressDoesNotExtend() public {
        _protect();
        vm.prank(alice);
        token.stress(alice);

        // Attacker with alice's key tries to keep bob frozen by re-stressing dust.
        vm.warp(START + LOCK - 1 hours);
        token.mint(alice, 1);
        vm.prank(alice);
        token.stress(alice);
        (uint256 locked, uint64 until) = token.lockOf(sam);
        assertEq(locked, 1_000e18 + 1);
        assertEq(until, START + LOCK);

        vm.warp(START + LOCK);
        vm.prank(sam);
        token.transfer(carol, 1_000e18 + 1);
    }

    function test_Lock_NewStressAfterExpiryStartsFreshLock() public {
        _protect();
        vm.prank(alice);
        token.stress(alice);
        vm.warp(START + LOCK + 1);

        token.mint(alice, 50e18);
        vm.prank(alice);
        token.stress(alice);
        (uint256 locked, uint64 until) = token.lockOf(sam);
        assertEq(locked, 50e18); // old 1000 are free
        assertEq(until, START + LOCK + 1 + LOCK);
        vm.prank(sam);
        token.transfer(carol, 1_000e18);
    }

    // ═════════════ fast lane: backup approves a queued transfer for immediate execution ═════════════

    function _protectFast() internal {
        _protectAs(token, alice, bob, sam, LIMIT, HOLD, OFF, LOCK, true);
    }

    function test_FastLane_OffByDefault() public {
        _protect();
        assertFalse(token.protectionOf(alice).fastLane);
        uint256 id = _queue(500e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.FastLaneOff.selector, alice));
        token.approveTransfer(id);
    }

    function test_FastLane_BackupApprovalExecutesImmediately() public {
        _protectFast();
        assertTrue(token.protectionOf(alice).fastLane);
        uint256 id = _queue(900e18);

        vm.expectEmit(address(token));
        emit ProtectedERC20.TransferApproved(id, bob);
        vm.prank(bob);
        token.approveTransfer(id);

        assertEq(token.balanceOf(mallory), 900e18);
        assertEq(token.reservedOf(alice), 0);
        assertEq(token.dailyLimitRemaining(alice), LIMIT); // doesn't use the daily limit
        (, bool pending) = token.getQueuedTransfer(id);
        assertFalse(pending);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.TransferNotPending.selector, id));
        token.executeTransfer(id);
    }

    function test_FastLane_MainKeyOrStrangerCannotApprove() public {
        _protectFast();
        uint256 id = _queue(900e18);
        vm.prank(alice); // attacker holding only the main key
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, alice));
        token.approveTransfer(id);
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, mallory));
        token.approveTransfer(id);
    }

    function test_FastLane_CannotApproveCancelled() public {
        _protectFast();
        uint256 id = _queue(900e18);
        vm.prank(bob);
        token.cancelTransfer(id);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.TransferNotPending.selector, id));
        token.approveTransfer(id);
    }

    function test_FastLane_EnablingLaterIsDelayed() public {
        _protect();
        vm.expectEmit(address(token));
        emit ProtectedERC20.FastLaneChangeRequested(alice, uint64(START + OFF));
        vm.prank(alice);
        token.setFastLane(true);

        ProtectedERC20.ProtectionView memory v = token.protectionOf(alice);
        assertFalse(v.fastLane);
        assertEq(v.fastLaneAt, START + OFF);

        uint256 id = _queue(500e18);
        vm.warp(START + OFF - 1);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.FastLaneOff.selector, alice));
        token.approveTransfer(id);

        vm.warp(START + OFF);
        assertTrue(token.protectionOf(alice).fastLane);
        id = _queue(100e18);
        vm.prank(bob);
        token.approveTransfer(id);
        assertEq(token.balanceOf(mallory), 100e18);
    }

    function test_FastLane_DisablingIsInstant() public {
        _protectFast();
        vm.expectEmit(address(token));
        emit ProtectedERC20.FastLaneUpdated(alice, false);
        vm.prank(alice);
        token.setFastLane(false);
        uint256 id = _queue(500e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.FastLaneOff.selector, alice));
        token.approveTransfer(id);
    }

    function test_FastLane_DisablingCancelsPendingEnable() public {
        _protect();
        vm.startPrank(alice);
        token.setFastLane(true);
        token.setFastLane(false);
        vm.stopPrank();
        vm.warp(START + OFF + 1);
        assertFalse(token.protectionOf(alice).fastLane);
    }

    function test_FastLane_StressCancelsPendingEnable() public {
        _protect();
        vm.prank(alice); // attacker tries to open the fast lane for later
        token.setFastLane(true);
        vm.prank(bob);
        token.stress(alice);
        vm.warp(START + OFF + 1);
        ProtectedERC20.ProtectionView memory v = token.protectionOf(alice);
        assertFalse(v.fastLane);
        assertEq(v.fastLaneAt, 0);
    }

    function test_FastLane_EndsWithFlagOff() public {
        _protectFast();
        uint256 id = _queue(500e18);
        vm.prank(alice);
        token.requestFlagOff();
        vm.warp(START + OFF);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.NotProtected.selector, alice));
        token.approveTransfer(id);
        token.executeTransfer(id); // the normal path still works after the hold
        assertEq(token.balanceOf(mallory), 500e18);
    }

    function test_FastLane_LockedFundsStillCannotMove() public {
        // Sam protects himself with a fast lane, but funds locked in his wallet by a stress stay locked.
        _protect();
        vm.prank(bob);
        token.stress(alice);
        _protectAs(token, sam, carol, carol, LIMIT, HOLD, OFF, LOCK, true);
        vm.prank(sam);
        vm.expectRevert(_errLocked(sam, 1, 0));
        token.queueTransfer(mallory, 1);
    }

    // ═════════════ auto-scheduling: an over-limit plain send from a wallet is queued, not reverted ═════════════

    bytes32 constant TRANSFER_SIG = keccak256("Transfer(address,address,uint256)");

    function test_AutoQueue_WalletSendOverLimitIsScheduled() public {
        _protect();
        vm.recordLogs();
        vm.prank(alice, alice); // a normal wallet sending its own transaction (like MetaMask "Send")
        assertTrue(token.transfer(carol, 500e18));

        // Nothing moved yet and no Transfer event was emitted; it's a pending scheduled transfer.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != TRANSFER_SIG, "no Transfer event until execution");
        }
        assertEq(token.balanceOf(carol), 0);
        assertEq(token.balanceOf(alice), 1_000e18);
        assertEq(token.reservedOf(alice), 500e18);
        assertEq(token.dailyLimitRemaining(alice), LIMIT); // limit untouched
        uint256[] memory ids = token.pendingTransferIds(alice);
        assertEq(ids.length, 1);

        vm.warp(START + HOLD);
        token.executeTransfer(ids[0]);
        assertEq(token.balanceOf(carol), 500e18);
    }

    function test_AutoQueue_WithinLimitIsInstant() public {
        _protect();
        vm.prank(alice, alice);
        token.transfer(carol, 60e18);
        assertEq(token.balanceOf(carol), 60e18);
        assertEq(token.reservedOf(alice), 0);
    }

    function test_AutoQueue_BackupCanCancel() public {
        _protect();
        vm.prank(alice, alice); // attacker using the stolen key in a wallet app
        token.transfer(mallory, 900e18);
        uint256 id = token.pendingTransferIds(alice)[0];
        vm.prank(bob);
        token.cancelTransfer(id);
        vm.warp(START + HOLD);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.TransferNotPending.selector, id));
        token.executeTransfer(id);
        assertEq(token.balanceOf(mallory), 0);
    }

    function test_AutoQueue_TransferFromStillReverts() public {
        _protect();
        vm.prank(alice);
        token.approve(carol, type(uint256).max);
        vm.prank(carol, carol);
        vm.expectRevert(_errLimit(500e18, LIMIT));
        token.transferFrom(alice, carol, 500e18);
        assertEq(token.reservedOf(alice), 0);
    }

    function test_AutoQueue_ContractCallersStillRevert() public {
        _protect();
        // msg.sender != tx.origin: a contract (or anything not sending its own transaction) gets a clean revert.
        vm.prank(alice);
        vm.expectRevert(_errLimit(500e18, LIMIT));
        token.transfer(carol, 500e18);

        // An account with code (smart wallet / EIP-7702 delegation) also gets a revert.
        vm.etch(alice, hex"00");
        vm.prank(alice, alice);
        vm.expectRevert(_errLimit(500e18, LIMIT));
        token.transfer(carol, 500e18);
    }

    function test_AutoQueue_MoreThanAvailableReverts() public {
        _protect();
        _queue(950e18); // 50 left
        vm.prank(alice, alice);
        vm.expectRevert(_errLocked(alice, 60e18, 50e18));
        token.transfer(carol, 60e18);
    }

    function test_AutoQueue_UnprotectedIsUnaffected() public {
        vm.prank(alice, alice);
        token.transfer(carol, 900e18);
        assertEq(token.balanceOf(carol), 900e18);
    }

    function test_AutoQueue_InvalidRecipientReverts() public {
        _protect();
        vm.prank(alice, alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidRecipient.selector, alice));
        token.transfer(alice, 500e18);
    }

    // ═════════════ acceptance: backup and safe must agree (design note 16) ═════════════

    function test_Accept_RequiredForBothRoles() public {
        uint256 dl = START + 1 hours;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, bob));
        token.protect(_settings(bob, sam), _none(dl), _none(dl));

        _approveAccept(token, bob, alice, ROLE_BACKUP, dl);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, sam));
        token.protect(_settings(bob, sam), _none(dl), _none(dl));

        _approveAccept(token, sam, alice, ROLE_SAFE, dl);
        vm.prank(alice);
        token.protect(_settings(bob, sam), _none(dl), _none(dl));
        assertTrue(token.isProtected(alice));
    }

    function test_Accept_StrangerCannotSquatOnSomeonesWallet() public {
        // mallory names alice's hardware wallet (sam) as her own safe: without sam's consent it fails.
        _approveAccept(token, carol, mallory, ROLE_BACKUP, START + 1 hours);
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, sam));
        token.protect(_settings(carol, sam), _none(START + 1 hours), _none(START + 1 hours));
    }

    function test_Accept_SignaturePath() public {
        uint256 dl = START + 30 days;
        ProtectedERC20.Consent memory b = _signedAccept(token, bobKey, alice, ROLE_BACKUP, dl);
        ProtectedERC20.Consent memory sf = _signedAccept(token, samKey, alice, ROLE_SAFE, dl);
        vm.prank(alice);
        token.protect(_settings(bob, sam), b, sf);
        assertEq(token.consentNonce(bob), 1);
        assertEq(token.consentNonce(sam), 1);

        // The same signatures can't be replayed after a flag-off and re-protect.
        vm.prank(alice);
        token.requestFlagOff();
        vm.warp(START + OFF);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, bob));
        token.protect(_settings(bob, sam), b, sf);
    }

    function test_Accept_WrongSignerOrRoleOrAccountFails() public {
        uint256 dl = START + 1 hours;
        ProtectedERC20.Consent memory forged = _signedAccept(token, aliceKey, alice, ROLE_BACKUP, dl); // alice signs for bob
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, bob));
        token.protect(_settings(bob, sam), forged, _none(dl));

        ProtectedERC20.Consent memory asSafe = _signedAccept(token, bobKey, alice, ROLE_SAFE, dl); // wrong role
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, bob));
        token.protect(_settings(bob, sam), asSafe, _none(dl));

        ProtectedERC20.Consent memory forCarol = _signedAccept(token, bobKey, carol, ROLE_BACKUP, dl); // other account
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, bob));
        token.protect(_settings(bob, sam), forCarol, _none(dl));
    }

    function test_Accept_Expired() public {
        uint256 dl = START + 1 hours;
        _approveAccept(token, bob, alice, ROLE_BACKUP, dl);
        _approveAccept(token, sam, alice, ROLE_SAFE, dl);
        vm.warp(dl + 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.ConsentExpired.selector, bob));
        token.protect(_settings(bob, sam), _none(dl), _none(dl));
    }

    function test_Accept_SameAddressNeedsBothRoles() public {
        uint256 dl = START + 1 hours;
        _approveAccept(token, bob, alice, ROLE_BACKUP, dl);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, bob));
        token.protect(_settings(bob, bob), _none(dl), _none(dl));

        _approveAccept(token, bob, alice, ROLE_BOTH, dl);
        vm.prank(alice);
        token.protect(_settings(bob, bob), _none(dl), _none(dl));
        vm.prank(bob);
        token.stress(alice); // classic two-key setup: the backup receives
        assertEq(token.balanceOf(bob), 1_000e18);
    }

    function test_Accept_InvalidateConsents() public {
        uint256 dl = START + 1 hours;
        _approveAccept(token, bob, alice, ROLE_BACKUP, dl);
        _approveAccept(token, sam, alice, ROLE_SAFE, dl);
        vm.prank(bob);
        token.invalidateConsents();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, bob));
        token.protect(_settings(bob, sam), _none(dl), _none(dl));
    }

    function test_Safe_AccountCapAndRelease() public {
        for (uint256 i; i < 8; ++i) {
            _protectAs(token, address(uint160(0x1000 + i)), bob, sam, LIMIT, HOLD, OFF, LOCK, false);
        }
        assertEq(token.safeAccountCount(sam), 8);
        uint256 dl = START + 1 hours;
        _approveAccept(token, bob, alice, ROLE_BACKUP, dl);
        _approveAccept(token, sam, alice, ROLE_SAFE, dl);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.TooManyAccounts.selector, sam));
        token.protect(_settings(bob, sam), _none(dl), _none(dl));

        // One account turns protection off: its slot is released.
        address first = address(uint160(0x1000));
        vm.prank(first);
        token.requestFlagOff();
        vm.warp(START + OFF);
        token.sync(first);
        assertEq(token.safeAccountCount(sam), 7);
        _protect();
        assertEq(token.safeAccountCount(sam), 8);
    }

    // ═════════════ the reviewer's three attacks, now failing ═════════════

    function test_Attack_StrangerCannotStretchYourLock() public {
        // Even when one safe backs two accounts, each lock keeps its own length.
        _protectAs(token, alice, bob, sam, LIMIT, HOLD, OFF, 1 days, false);
        address g = makeAddr("griefer");
        token.mint(g, 1e18);
        _protectAs(token, g, carol, sam, LIMIT, HOLD, OFF, 365 days, false);
        vm.prank(g);
        token.stress(g); // 365-day lock on g's own entry

        vm.warp(START + 10 days);
        vm.prank(alice);
        token.stress(alice);
        (uint256 amt, uint64 until) = token.accountLockOf(sam, alice);
        assertEq(amt, 1_000e18);
        assertEq(until, START + 10 days + 1 days); // alice's own 1-day lock, not 365 days

        vm.warp(START + 11 days);
        vm.prank(sam);
        token.transfer(carol, 1_000e18); // alice's funds are free
        vm.prank(sam);
        vm.expectRevert(_errLocked(sam, 1, 0));
        token.transfer(carol, 1); // g's dust is still locked, separately
    }

    function test_Attack_CoercerCannotShortenYourLock() public {
        _protectAs(token, alice, bob, sam, LIMIT, HOLD, OFF, 30 days, false);
        address g = makeAddr("coercer-dummy");
        token.mint(g, 1e18);
        _protectAs(token, g, carol, sam, LIMIT, HOLD, OFF, 1 days, false);
        vm.prank(g);
        token.stress(g); // 1-day lock, about to end

        vm.warp(START + 1 days - 60);
        vm.prank(alice);
        token.stress(alice);
        vm.warp(START + 1 days + 1);
        vm.prank(sam);
        token.transfer(carol, 1e18); // only g's 1e18 is free
        vm.prank(sam);
        vm.expectRevert(_errLocked(sam, 1, 0));
        token.transfer(mallory, 1); // alice's 30-day lock holds
        (, uint64 until) = token.accountLockOf(sam, alice);
        assertEq(until, START + 1 days - 60 + 30 days);
    }

    function test_Attack_BackupAloneCannotTakeFunds() public {
        _protect();
        vm.prank(bob); // leaked backup key
        token.stress(alice);
        assertEq(token.balanceOf(bob), 0);
        assertEq(token.balanceOf(sam), 1_000e18); // pushed into alice's own safe

        vm.warp(START + LOCK + 1);
        vm.prank(bob);
        vm.expectRevert(); // bob has nothing to send
        token.transfer(mallory, 1);
        assertEq(token.balanceOf(mallory), 0);
    }

    // ═════════════ safe change: delayed, cancelled by stress ═════════════

    function test_SafeChange_IsDelayedAndNeedsAcceptance() public {
        _protect();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, carol));
        token.requestSafeChange(carol, _none(START + 1 hours));

        _approveAccept(token, carol, alice, ROLE_SAFE, START + 1 hours);
        vm.prank(alice);
        token.requestSafeChange(carol, _none(START + 1 hours));
        (address ns, uint64 at) = token.pendingSafeChange(alice);
        assertEq(ns, carol);
        assertEq(at, START + OFF);

        vm.warp(START + OFF - 1);
        assertEq(token.protectionOf(alice).safe, sam);
        vm.warp(START + OFF);
        assertEq(token.protectionOf(alice).safe, carol);
        vm.prank(bob);
        token.stress(alice);
        assertEq(token.balanceOf(carol), 1_000e18);
        assertEq(token.safeAccountCount(sam), 0); // old safe released
        assertEq(token.safeAccountCount(carol), 1);
    }

    function test_SafeChange_CancelledByOwnerOrStress() public {
        _protect();
        _approveAccept(token, carol, alice, ROLE_SAFE, START + 1 hours);
        vm.prank(alice);
        token.requestSafeChange(carol, _none(START + 1 hours));
        vm.prank(alice);
        token.cancelSafeChange();
        assertEq(token.safeAccountCount(carol), 0);

        // A phone thief tries to redirect the safe; the backup answers with stress.
        _approveAccept(token, mallory, alice, ROLE_SAFE, START + 1 hours);
        vm.prank(alice);
        token.requestSafeChange(mallory, _none(START + 1 hours));
        vm.prank(bob);
        token.stress(alice);
        vm.warp(START + OFF + 1);
        assertEq(token.protectionOf(alice).safe, sam);
        assertEq(token.balanceOf(sam), 1_000e18);
    }

    // ═════════════ backup change: instant with the safe's confirmation (design note 17) ═════════════

    function test_BackupChange_WithSafeConfirmationIsInstant() public {
        _protect();
        uint256 dl = START + 1 hours;
        ProtectedERC20.Consent memory newOk = _signedAccept(token, _carolKey(), alice, ROLE_BACKUP, dl);
        ProtectedERC20.Consent memory safeOk = _signedBackupChange(token, samKey, alice, carol, dl);
        vm.expectEmit(address(token));
        emit ProtectedERC20.BackupChanged(alice, bob, carol);
        vm.prank(alice);
        token.changeBackup(carol, newOk, safeOk);
        assertEq(token.protectionOf(alice).backup, carol);

        uint256 id = _queue(500e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, bob));
        token.cancelTransfer(id);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, bob));
        token.stress(alice);
        vm.prank(carol);
        token.cancelTransfer(id);
    }

    function test_BackupChange_PhoneThiefCannotWithoutSafe() public {
        _protect();
        _approveAccept(token, mallory, alice, ROLE_BACKUP, START + 1 hours);
        vm.prank(alice); // thief holding only the main key
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, sam));
        token.changeBackup(mallory, _none(START + 1 hours), _none(START + 1 hours));
    }

    function test_BackupChange_LeakedBackupCannotBlockItsReplacement() public {
        // Zealynx's scenario: the leaked backup stresses again and again; the owner and the safe still rotate it.
        _protect();
        vm.prank(bob);
        token.stress(alice);
        token.mint(alice, 10e18);
        vm.prank(bob);
        token.stress(alice);

        uint256 dl = block.timestamp + 1 hours;
        ProtectedERC20.Consent memory newOk = _signedAccept(token, _carolKey(), alice, ROLE_BACKUP, dl);
        ProtectedERC20.Consent memory safeOk = _signedBackupChange(token, samKey, alice, carol, dl);
        vm.prank(alice);
        token.changeBackup(carol, newOk, safeOk);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, bob));
        token.stress(alice);
    }

    function test_BackupChange_ConfirmationIsSingleUse() public {
        _protect();
        uint256 dl = START + 1 hours;
        ProtectedERC20.Consent memory toCarol = _signedBackupChange(token, samKey, alice, carol, dl);
        _approveAccept(token, carol, alice, ROLE_BACKUP, dl);
        vm.prank(alice);
        token.changeBackup(carol, _none(dl), toCarol);

        // Rotate back to bob (fresh confirmation), then try to replay the old bob->carol confirmation.
        _approveAccept(token, bob, alice, ROLE_BACKUP, dl);
        ProtectedERC20.Consent memory toBob = _signedBackupChange(token, samKey, alice, bob, dl);
        vm.prank(alice);
        token.changeBackup(bob, _none(dl), toBob);
        _approveAccept(token, carol, alice, ROLE_BACKUP, dl);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, sam));
        token.changeBackup(carol, _none(dl), toCarol);
    }

    function test_BackupChange_ConfirmationBoundToAccount() public {
        _protect();
        address other = makeAddr("other");
        _protectAs(token, other, bob, sam, LIMIT, HOLD, OFF, LOCK, false);
        uint256 dl = START + 1 hours;
        ProtectedERC20.Consent memory forAlice = _signedBackupChange(token, samKey, alice, carol, dl);
        _approveAccept(token, carol, other, ROLE_BACKUP, dl);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.InvalidConsent.selector, sam));
        token.changeBackup(carol, _none(dl), forAlice);
    }

    function test_BackupChange_ToTheSafeNeedsOnlyTheSafe() public {
        _protect();
        uint256 dl = START + 1 hours;
        ProtectedERC20.Consent memory safeOk = _signedBackupChange(token, samKey, alice, sam, dl);
        vm.prank(alice);
        token.changeBackup(sam, _none(dl), safeOk);
        assertEq(token.protectionOf(alice).backup, sam);
    }

    // ═════════════ limit boost: owner requests, backup approves (design note 18) ═════════════

    function _boost(uint256 extra, uint64 dur) internal {
        vm.prank(alice);
        token.requestBoost(extra, dur);
        vm.prank(bob);
        token.approveBoost(alice, extra, dur);
    }

    function test_Boost_NeedsFastLane() public {
        _protect();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.FastLaneOff.selector, alice));
        token.requestBoost(500e18, 1 hours);
    }

    function test_Boost_RequestAloneDoesNothing() public {
        _protectFast();
        vm.prank(alice); // phone thief
        token.requestBoost(900e18, 1 hours);
        assertEq(token.dailyLimitRemaining(alice), LIMIT);
        vm.prank(alice);
        token.approve(carol, type(uint256).max);
        vm.prank(carol);
        vm.expectRevert(_errLimit(500e18, LIMIT));
        token.transferFrom(alice, carol, 500e18);
    }

    function test_Boost_LetsDexPullBeyondTheLimit() public {
        _protectFast();
        _boost(400e18, 1 hours);
        assertEq(token.dailyLimitRemaining(alice), LIMIT + 400e18);

        vm.prank(alice);
        token.approve(carol, type(uint256).max);
        vm.prank(carol); // a DEX router pulling with transferFrom
        token.transferFrom(alice, carol, 450e18);
        assertEq(token.dailyLimitRemaining(alice), 50e18);
        vm.prank(carol);
        vm.expectRevert(_errLimit(51e18, 50e18));
        token.transferFrom(alice, carol, 51e18);
        vm.prank(carol);
        token.transferFrom(alice, carol, 50e18);
        assertEq(token.balanceOf(carol), 500e18);
    }

    function test_Boost_PlainWalletSendWithinBoostIsInstant() public {
        _protectFast();
        _boost(400e18, 1 hours);
        vm.prank(alice, alice);
        token.transfer(carol, 500e18);
        assertEq(token.balanceOf(carol), 500e18); // not scheduled
        assertEq(token.reservedOf(alice), 0);
    }

    function test_Boost_ExpiresAfterDuration() public {
        _protectFast();
        _boost(400e18, 1 hours);
        vm.warp(START + 1 hours);
        assertEq(token.dailyLimitRemaining(alice), LIMIT);
        vm.prank(alice);
        vm.expectRevert(_errLimit(500e18, LIMIT));
        token.transfer(carol, 500e18);
    }

    function test_Boost_ApprovalMustMatchExactly() public {
        _protectFast();
        vm.prank(alice);
        token.requestBoost(900e18, 1 hours);
        vm.prank(bob);
        vm.expectRevert(ProtectedERC20.BoostMismatch.selector);
        token.approveBoost(alice, 100e18, 1 hours); // backup saw an older, smaller request
        vm.prank(bob);
        vm.expectRevert(ProtectedERC20.BoostMismatch.selector);
        token.approveBoost(alice, 900e18, 2 hours);
    }

    function test_Boost_OnlyBackupApproves() public {
        _protectFast();
        vm.prank(alice);
        token.requestBoost(500e18, 1 hours);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, alice));
        token.approveBoost(alice, 500e18, 1 hours);
        vm.prank(sam); // the safe doesn't approve boosts either
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, sam));
        token.approveBoost(alice, 500e18, 1 hours);
    }

    function test_Boost_RequestExpires() public {
        _protectFast();
        vm.prank(alice);
        token.requestBoost(500e18, 1 hours);
        vm.warp(START + 1 hours); // BOOST_REQUEST_TTL
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.NoBoostRequest.selector, alice));
        token.approveBoost(alice, 500e18, 1 hours);
    }

    function test_Boost_InvalidParams() public {
        _protectFast();
        vm.startPrank(alice);
        vm.expectRevert(ProtectedERC20.InvalidBoost.selector);
        token.requestBoost(0, 1 hours);
        vm.expectRevert(ProtectedERC20.InvalidBoost.selector);
        token.requestBoost(1, 0);
        vm.expectRevert(ProtectedERC20.InvalidBoost.selector);
        token.requestBoost(1, 1 days + 1);
        vm.stopPrank();
    }

    function test_Boost_CancelByEitherKey() public {
        _protectFast();
        _boost(400e18, 1 hours);
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(ProtectedERC20.Unauthorized.selector, mallory));
        token.cancelBoost(alice);
        vm.prank(bob);
        token.cancelBoost(alice);
        assertEq(token.dailyLimitRemaining(alice), LIMIT);

        _boost(400e18, 1 hours);
        vm.prank(alice);
        token.cancelBoost(alice);
        assertEq(token.dailyLimitRemaining(alice), LIMIT);
    }

    function test_Boost_WipedByStressFastLaneOffBackupChangeAndFlagOff() public {
        _protectFast();
        _boost(400e18, 1 hours);
        vm.prank(bob);
        token.stress(alice);
        (, ProtectedERC20.Boost memory active) = token.boostOf(alice);
        assertEq(active.amount, 0);

        _boost(400e18, 1 hours);
        vm.prank(alice);
        token.setFastLane(false);
        (, active) = token.boostOf(alice);
        assertEq(active.amount, 0);
    }

    function test_Boost_WipedByBackupChange() public {
        _protectFast();
        _boost(400e18, 1 hours);
        uint256 dl = START + 1 hours;
        _approveAccept(token, carol, alice, ROLE_BACKUP, dl);
        ProtectedERC20.Consent memory safeOk = _signedBackupChange(token, samKey, alice, carol, dl);
        vm.prank(alice);
        token.changeBackup(carol, _none(dl), safeOk);
        assertEq(token.dailyLimitRemaining(alice), LIMIT);
    }

    function _carolKey() internal returns (uint256 key) {
        (, key) = makeAddrAndKey("carol");
    }
}
