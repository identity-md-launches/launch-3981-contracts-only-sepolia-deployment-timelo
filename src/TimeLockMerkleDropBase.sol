// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/// @title TimeLockMerkleDropBase
/// @notice Shared logic of a non-token, time-locked Merkle claim vault. A claim records that a
///         Merkle leaf was claimed under an index during [UNLOCK_AT, EXPIRES_AT). It moves no tokens.
/// @dev Abstract: the deployable contract fixes every parameter as a constant. Non-pausable,
///      non-upgradeable, no fees. The owner's only power is `sweepAfterExpiry` (plus Ownable's
///      transfer/renounce of that power).
abstract contract TimeLockMerkleDropBase is Ownable, ReentrancyGuard {
    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    uint8 public immutable DROP_HOUR;
    uint64 public immutable UNLOCK_AT;
    uint64 public immutable EXPIRES_AT;
    bytes32 public immutable MERKLE_ROOT;

    /// @dev Packed claim bitmap: bit (index & 255) of word (index >> 8).
    mapping(uint256 => uint256) private _claimedBitmap;
    mapping(uint256 => ClaimRecord) private _records;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error NotExpired();
    error ZeroRecipient();
    error SweepFailed();

    constructor(address owner_, uint8 dropHour_, uint64 unlockAt_, uint64 expiresAt_, bytes32 merkleRoot_)
        Ownable(owner_)
    {
        // No check against block.timestamp: the constructor must never revert on the clock.
        DROP_HOUR = dropHour_;
        UNLOCK_AT = unlockAt_;
        EXPIRES_AT = expiresAt_;
        MERKLE_ROOT = merkleRoot_;
    }

    /// @notice Accepts optional native ETH, recoverable only through `sweepAfterExpiry`.
    receive() external payable {}

    function symbol() public pure virtual returns (string memory);

    /// @notice Always 0: this vault issues no token.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function isWindowOpen() public view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        return (_claimedBitmap[index >> 8] >> (index & 0xff)) & 1 == 1;
    }

    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage r = _records[index];
        return (r.claimant, r.leaf, r.claimedAt);
    }

    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public view returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @notice Claims `index` for `leaf`. Anyone holding a valid proof may submit it; the caller is
    ///         recorded as claimant.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index)) revert AlreadyClaimed();
        if (!verifyLeaf(leaf, proof)) revert InvalidProof();

        _claimedBitmap[index >> 8] |= uint256(1) << (index & 0xff);
        uint64 nowTs = uint64(block.timestamp);
        _records[index] = ClaimRecord({claimant: msg.sender, claimedAt: nowTs, leaf: leaf});

        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, nowTs);
    }

    /// @notice Sends the whole native ETH balance to `to`, only once the drop has expired.
    function sweepAfterExpiry(address payable to) external onlyOwner nonReentrant {
        if (block.timestamp < EXPIRES_AT) revert NotExpired();
        if (to == address(0)) revert ZeroRecipient();
        uint256 amount = address(this).balance;
        emit Swept(to, amount);
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert SweepFailed();
    }
}
