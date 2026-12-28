// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimeLockMerkleDropBase} from "../src/TimeLockMerkleDropBase.sol";
import {TimeLockMerkleDropH09} from "../src/TimeLockMerkleDropH09.sol";

/// @dev Same logic and same window as H09, but with a root built in the test so valid proofs exist.
contract DropHarness is TimeLockMerkleDropBase {
    constructor(address owner_, bytes32 root_) TimeLockMerkleDropBase(owner_, 9, 1798682400, 1798768800, root_) {}

    function symbol() public pure override returns (string memory) {
        return "TLMD09";
    }
}

contract RejectingReceiver {
    receive() external payable {
        revert("no");
    }
}

contract ReentrantReceiver {
    TimeLockMerkleDropBase public drop;
    bool public reentered;
    bool public reentryBlocked;

    function setDrop(TimeLockMerkleDropBase d) external {
        drop = d;
    }

    receive() external payable {
        if (!reentered) {
            reentered = true;
            try drop.sweepAfterExpiry(payable(address(this))) {}
            catch {
                reentryBlocked = true;
            }
        }
    }
}

contract TimeLockMerkleDropH09Test is Test {
    uint64 constant UNLOCK_AT = 1798682400;
    uint64 constant EXPIRES_AT = 1798768800;
    bytes32 constant ROOT = 0xf8bb0e476f5f3a25a28efc80259018f00f923f9b42171daf3ad5e9d156cbcefd;
    address constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    TimeLockMerkleDropH09 internal h09;
    DropHarness internal drop;
    bytes32[4] internal leaves;
    bytes32 internal testRoot;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory p) {
        p = new bytes32[](2);
        p[0] = leaves[i ^ 1];
        p[1] = i < 2 ? _hashPair(leaves[2], leaves[3]) : _hashPair(leaves[0], leaves[1]);
    }

    function setUp() public {
        for (uint256 i; i < 4; ++i) {
            leaves[i] = keccak256(bytes.concat(keccak256(abi.encode(i, address(uint160(0x1000 + i))))));
        }
        testRoot = _hashPair(_hashPair(leaves[0], leaves[1]), _hashPair(leaves[2], leaves[3]));
        h09 = new TimeLockMerkleDropH09();
        drop = new DropHarness(OWNER, testRoot);
    }

    // ----- constants and views -----

    function test_constants() public view {
        assertEq(h09.DROP_HOUR(), 9);
        assertEq(h09.UNLOCK_AT(), UNLOCK_AT);
        assertEq(h09.EXPIRES_AT(), EXPIRES_AT);
        assertEq(h09.EXPIRES_AT() - h09.UNLOCK_AT(), 86400);
        assertEq(h09.MERKLE_ROOT(), ROOT);
        assertEq(h09.symbol(), "TLMD09");
        assertEq(h09.totalSupply(), 0);
        assertEq(h09.owner(), OWNER);
        assertTrue(h09.owner() != address(this));
    }

    function testFuzz_constructorNeverRevertsOnTimestamp(uint256 ts) public {
        vm.warp(ts);
        TimeLockMerkleDropH09 d = new TimeLockMerkleDropH09();
        assertEq(d.UNLOCK_AT(), UNLOCK_AT);
        assertEq(d.isWindowOpen(), ts >= UNLOCK_AT && ts < EXPIRES_AT);
    }

    function test_windowBoundaries() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(h09.isWindowOpen());
        vm.warp(UNLOCK_AT);
        assertTrue(h09.isWindowOpen());
        vm.warp(EXPIRES_AT - 1);
        assertTrue(h09.isWindowOpen());
        vm.warp(EXPIRES_AT);
        assertFalse(h09.isWindowOpen());
    }

    function test_verifyLeaf() public view {
        for (uint256 i; i < 4; ++i) {
            assertTrue(drop.verifyLeaf(leaves[i], _proof(i)));
        }
        assertFalse(drop.verifyLeaf(leaves[0], _proof(1)));
        assertFalse(h09.verifyLeaf(leaves[0], _proof(0)));
    }

    // ----- claim timing -----

    function test_claimRevertsAtUnlockMinusOne() public {
        vm.warp(UNLOCK_AT - 1);
        bytes32[] memory p = _proof(0);
        vm.expectRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector);
        drop.claim(0, leaves[0], p);
        vm.expectRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector);
        h09.claim(0, leaves[0], p);
    }

    function test_claimAtUnlock() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(9, 0, alice, leaves[0], UNLOCK_AT);
        vm.prank(alice);
        drop.claim(0, leaves[0], p);
        assertTrue(drop.isClaimed(0));
        assertFalse(drop.isClaimed(1));
        (address c, bytes32 l, uint64 at) = drop.claimRecord(0);
        assertEq(c, alice);
        assertEq(l, leaves[0]);
        assertEq(at, UNLOCK_AT);
    }

    function test_claimAtExpiresMinusOne() public {
        vm.warp(EXPIRES_AT - 1);
        bytes32[] memory p = _proof(3);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(9, 3, bob, leaves[3], EXPIRES_AT - 1);
        vm.prank(bob);
        drop.claim(3, leaves[3], p);
        (address c,, uint64 at) = drop.claimRecord(3);
        assertEq(c, bob);
        assertEq(at, EXPIRES_AT - 1);
    }

    function test_claimRevertsAtExpiry() public {
        vm.warp(EXPIRES_AT);
        bytes32[] memory p = _proof(0);
        vm.expectRevert(TimeLockMerkleDropBase.DropExpired.selector);
        drop.claim(0, leaves[0], p);
        vm.expectRevert(TimeLockMerkleDropBase.DropExpired.selector);
        h09.claim(0, leaves[0], p);
    }

    function test_duplicateClaimReverts() public {
        vm.warp(UNLOCK_AT + 100);
        bytes32[] memory p = _proof(1);
        vm.prank(alice);
        drop.claim(1, leaves[1], p);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector);
        drop.claim(1, leaves[1], p);
        (address c,,) = drop.claimRecord(1);
        assertEq(c, alice);
    }

    function test_invalidProofReverts() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(0, leaves[1], p);
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        h09.claim(0, leaves[0], p);
        assertFalse(drop.isClaimed(0));
    }

    function test_allLeavesClaimable() public {
        vm.warp(UNLOCK_AT + 1);
        for (uint256 i; i < 4; ++i) {
            drop.claim(i, leaves[i], _proof(i));
            assertTrue(drop.isClaimed(i));
        }
    }

    // ----- fuzz -----

    function testFuzz_claimOutsideWindowReverts(uint256 ts) public {
        vm.assume(ts < UNLOCK_AT || ts >= EXPIRES_AT);
        vm.warp(ts);
        bytes32[] memory p = _proof(2);
        vm.expectRevert(
            ts < UNLOCK_AT
                ? TimeLockMerkleDropBase.NotYetUnlocked.selector
                : TimeLockMerkleDropBase.DropExpired.selector
        );
        drop.claim(2, leaves[2], p);
    }

    function testFuzz_claimInsideWindow(uint256 ts, uint256 index, address caller) public {
        ts = bound(ts, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(ts);
        uint256 i = index % 4;
        // The leaf is checked against the proof, not the index: any unclaimed index records it.
        vm.prank(caller);
        drop.claim(index, leaves[i], _proof(i));
        assertTrue(drop.isClaimed(index));
        (address c, bytes32 l, uint64 at) = drop.claimRecord(index);
        assertEq(c, caller);
        assertEq(l, leaves[i]);
        assertEq(at, uint64(ts));
        vm.expectRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector);
        drop.claim(index, leaves[i], _proof(i));
    }

    function testFuzz_bitmapIsolation(uint256 a, uint256 b) public {
        vm.assume(a != b);
        vm.warp(UNLOCK_AT);
        drop.claim(a, leaves[0], _proof(0));
        assertTrue(drop.isClaimed(a));
        assertFalse(drop.isClaimed(b));
        drop.claim(b, leaves[1], _proof(1));
        assertTrue(drop.isClaimed(b));
    }

    function testFuzz_randomLeafRejected(bytes32 leaf) public {
        for (uint256 i; i < 4; ++i) {
            vm.assume(leaf != leaves[i]);
        }
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(0, leaf, p);
    }

    // ----- sweep -----

    function test_sweepBeforeExpiryReverts() public {
        vm.deal(address(h09), 1 ether);
        vm.warp(EXPIRES_AT - 1);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
        h09.sweepAfterExpiry(payable(OWNER));
        assertEq(address(h09).balance, 1 ether);
    }

    function test_sweepByNonOwnerReverts() public {
        vm.deal(address(h09), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        h09.sweepAfterExpiry(payable(alice));
    }

    function test_sweepAtExpiry() public {
        vm.prank(alice);
        (bool ok,) = address(h09).call{value: 0}("");
        assertTrue(ok);
        vm.deal(alice, 2 ether);
        vm.prank(alice);
        (ok,) = address(h09).call{value: 2 ether}("");
        assertTrue(ok);
        vm.warp(EXPIRES_AT);
        uint256 before = bob.balance;
        vm.prank(OWNER);
        h09.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance - before, 2 ether);
        assertEq(address(h09).balance, 0);
    }

    function test_sweepZeroRecipientReverts() public {
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropBase.ZeroRecipient.selector);
        h09.sweepAfterExpiry(payable(address(0)));
    }

    function test_sweepFailedTransferReverts() public {
        RejectingReceiver r = new RejectingReceiver();
        vm.deal(address(h09), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropBase.SweepFailed.selector);
        h09.sweepAfterExpiry(payable(address(r)));
        assertEq(address(h09).balance, 1 ether);
    }

    function test_sweepReentrancyBlocked() public {
        ReentrantReceiver r = new ReentrantReceiver();
        DropHarness d = new DropHarness(address(r), testRoot);
        r.setDrop(d);
        vm.deal(address(d), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(address(r));
        d.sweepAfterExpiry(payable(address(r)));
        assertTrue(r.reentered());
        assertTrue(r.reentryBlocked());
        assertEq(address(r).balance, 1 ether);
    }

    function testFuzz_sweepGating(uint256 ts, uint96 amount) public {
        vm.warp(ts);
        vm.deal(address(h09), amount);
        vm.prank(OWNER);
        if (ts < EXPIRES_AT) {
            vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
            h09.sweepAfterExpiry(payable(bob));
            assertEq(address(h09).balance, amount);
        } else {
            uint256 before = bob.balance;
            h09.sweepAfterExpiry(payable(bob));
            assertEq(bob.balance - before, amount);
            assertEq(address(h09).balance, 0);
        }
    }

    function test_ownerTransferMovesSweepPower() public {
        vm.prank(OWNER);
        h09.transferOwnership(alice);
        vm.deal(address(h09), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, OWNER));
        h09.sweepAfterExpiry(payable(OWNER));
        vm.prank(alice);
        h09.sweepAfterExpiry(payable(alice));
        assertEq(alice.balance, 1 ether);
    }
}
