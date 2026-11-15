// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ProtectedERC20} from "../../src/ProtectedERC20.sol";

/// @dev Shared setup for protected accounts: backup and safe acceptance, by on-chain approval or EIP-712 signature.
abstract contract ProtectHelper is Test {
    uint8 constant ROLE_BACKUP = 1;
    uint8 constant ROLE_SAFE = 2;
    uint8 constant ROLE_BOTH = 3;

    function _none(uint256 deadline) internal pure returns (ProtectedERC20.Consent memory) {
        return ProtectedERC20.Consent(deadline, "");
    }

    /// @dev `signer` accepts `role` for `account` with an on-chain approveDigest.
    function _approveAccept(ProtectedERC20 t, address signer, address account, uint8 role, uint256 deadline) internal {
        bytes32 d = t.acceptDigest(account, signer, role, deadline);
        vm.prank(signer);
        t.approveDigest(d);
    }

    /// @dev Protect `account` with both roles accepted on-chain. One address may be both backup and safe.
    function _protectAs(
        ProtectedERC20 t,
        address account,
        address backup,
        address safe,
        uint256 limit,
        uint64 hold,
        uint64 off,
        uint64 lock,
        bool fast
    ) internal {
        uint256 dl = block.timestamp + 1 hours;
        if (backup == safe) {
            _approveAccept(t, backup, account, ROLE_BOTH, dl);
        } else {
            _approveAccept(t, backup, account, ROLE_BACKUP, dl);
            _approveAccept(t, safe, account, ROLE_SAFE, dl);
        }
        vm.prank(account);
        t.protect(ProtectedERC20.Settings(backup, safe, limit, hold, off, lock, fast), _none(dl), _none(dl));
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @dev A signed acceptance by `key`'s address of `role` for `account`.
    function _signedAccept(ProtectedERC20 t, uint256 key, address account, uint8 role, uint256 deadline)
        internal
        view
        returns (ProtectedERC20.Consent memory)
    {
        bytes32 d = t.acceptDigest(account, vm.addr(key), role, deadline);
        return ProtectedERC20.Consent(deadline, _sign(key, d));
    }

    /// @dev The safe's (`safeKey`) signed confirmation that `account` may switch its backup to `newBackup`.
    function _signedBackupChange(
        ProtectedERC20 t,
        uint256 safeKey,
        address account,
        address newBackup,
        uint256 deadline
    ) internal view returns (ProtectedERC20.Consent memory) {
        bytes32 d = t.backupChangeDigest(account, newBackup, deadline);
        return ProtectedERC20.Consent(deadline, _sign(safeKey, d));
    }
}
