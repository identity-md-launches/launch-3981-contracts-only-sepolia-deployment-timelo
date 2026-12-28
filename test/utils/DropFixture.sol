// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH09} from "../../src/TimeLockMerkleDropH09.sol";

/// @notice A 16-leaf sorted-pair Merkle tree whose leaves sit at the edges of the claim bitmap, and
///         the shipped H09 bytecode with only its root literal swapped for that tree's root.
/// @dev Nobody but the drop's operator has proofs for the real root, so the successful claim cannot be
///      exercised against it. Swapping the 32-byte literal in the deployed code keeps every other
///      instruction, constant and storage slot of the contract that ships.
abstract contract DropFixture is Test {
    uint64 internal constant UNLOCK_AT = 1798682400;
    uint64 internal constant EXPIRES_AT = 1798768800;
    bytes32 internal constant SHIPPED_ROOT = 0xf8bb0e476f5f3a25a28efc80259018f00f923f9b42171daf3ad5e9d156cbcefd;
    uint256 internal constant LEAVES = 16;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);

    /// @dev The drop index of the tree's `i`th leaf: both ends of a word, its neighbours, both ends of the type.
    function indexAt(uint256 i) public pure returns (uint256) {
        if (i < 3) return i; // 0, 1, 2
        if (i == 3) return 127;
        if (i == 4) return 128;
        if (i < 9) return 249 + i; // 254, 255, 256, 257
        if (i == 9) return 511;
        if (i == 10) return 512;
        if (i == 11) return uint256(1) << 128;
        if (i == 12) return uint256(1) << 255;
        if (i == 13) return type(uint256).max - 256;
        if (i == 14) return type(uint256).max - 1;
        return type(uint256).max;
    }

    /// @dev Double-hashed, as OpenZeppelin's StandardMerkleTree does.
    function leafAt(uint256 i) public pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(indexAt(i), address(uint160(0x1000 + i))))));
    }

    function treeRoot() public pure returns (bytes32) {
        bytes32[] memory level = _leaves();
        while (level.length > 1) level = _parents(level);
        return level[0];
    }

    function proofAt(uint256 i) public pure returns (bytes32[] memory proof) {
        proof = new bytes32[](4);
        bytes32[] memory level = _leaves();
        for (uint256 depth; depth < 4; ++depth) {
            proof[depth] = level[i ^ 1];
            level = _parents(level);
            i >>= 1;
        }
    }

    function _leaves() private pure returns (bytes32[] memory out) {
        out = new bytes32[](LEAVES);
        for (uint256 i; i < LEAVES; ++i) {
            out[i] = leafAt(i);
        }
    }

    function _parents(bytes32[] memory level) private pure returns (bytes32[] memory out) {
        out = new bytes32[](level.length / 2);
        for (uint256 i; i < out.length; ++i) {
            (bytes32 a, bytes32 b) = (level[2 * i], level[2 * i + 1]);
            out[i] = a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
        }
    }

    /// @dev Deploys H09 through its own constructor, then replaces the root literal in its runtime code.
    function deployWithTestRoot() internal returns (TimeLockMerkleDropH09 drop) {
        drop = new TimeLockMerkleDropH09();
        bytes memory code = address(drop).code;
        bytes32 root = treeRoot();
        uint256 swapped;
        for (uint256 at = 32; at <= code.length; ++at) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(code, at))
            }
            if (word == SHIPPED_ROOT) {
                assembly ("memory-safe") {
                    mstore(add(code, at), root)
                }
                ++swapped;
            }
        }
        require(swapped != 0, "fixture: the shipped root is not a literal in the runtime code");
        vm.etch(address(drop), code);
        require(drop.MERKLE_ROOT() == root, "fixture: root not swapped");
    }
}
