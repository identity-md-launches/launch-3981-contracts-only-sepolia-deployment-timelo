// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropBase} from "./TimeLockMerkleDropBase.sol";

/// @title TimeLockMerkleDropH09 (TLMD09)
/// @notice Hour 09 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
///         "Hour 09 — DIDWord: 120 Bits Hiding Inside xb2urvqt5f4zzccjs46hysbf".
///         Window: 2026-12-31T02:00:00Z (inclusive) to 2027-01-01T02:00:00Z (exclusive), 86400 s.
/// @dev Zero constructor arguments; every parameter is a constant.
contract TimeLockMerkleDropH09 is TimeLockMerkleDropBase {
    uint8 internal constant HOUR = 9;
    uint64 internal constant UNLOCK = 1798682400; // 2026-12-31T02:00:00Z
    uint64 internal constant EXPIRES = 1798768800; // 2027-01-01T02:00:00Z
    bytes32 internal constant ROOT = 0xf8bb0e476f5f3a25a28efc80259018f00f923f9b42171daf3ad5e9d156cbcefd;
    /// @notice The launch owner, sole holder of `sweepAfterExpiry`.
    address public constant INITIAL_OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    constructor() TimeLockMerkleDropBase(INITIAL_OWNER, HOUR, UNLOCK, EXPIRES, ROOT) {}

    function symbol() public pure override returns (string memory) {
        return "TLMD09";
    }
}
