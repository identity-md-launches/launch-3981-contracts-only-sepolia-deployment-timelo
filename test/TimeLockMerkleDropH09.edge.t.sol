// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropBase as Base} from "../src/TimeLockMerkleDropBase.sol";
import {TimeLockMerkleDropH09} from "../src/TimeLockMerkleDropH09.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {WalletGas} from "./properties/WalletGas.sol";

/// @dev Does storage work and logs on receipt, so a payment cut short by gas would show.
contract BookkeepingReceiver {
    uint256 public received;
    uint256 public payments;

    event Received(uint256 amount);

    receive() external payable {
        received += msg.value;
        payments += 1;
        emit Received(msg.value);
    }
}

/// @dev Owner and recipient at once: re-enters while it is being paid and keeps the revert data.
contract ReentrantOwner {
    TimeLockMerkleDropH09 private immutable drop;
    bytes private reentry;
    bool public entered;
    bool public reentrySucceeded;
    bytes public reentryError;

    constructor(TimeLockMerkleDropH09 drop_) {
        drop = drop_;
    }

    function sweep(bytes calldata reentry_) external {
        reentry = reentry_;
        drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        if (entered) return;
        entered = true;
        (reentrySucceeded, reentryError) = address(drop).call(reentry);
    }
}

contract TogglingReceiver {
    bool public open;

    function setOpen(bool open_) external {
        open = open_;
    }

    receive() external payable {
        require(open, "closed");
    }
}

/// @dev Pays with the 2,300 gas stipend of `transfer`.
contract StipendPayer {
    function pay(address payable to) external payable {
        to.transfer(msg.value);
    }
}

contract TimeLockMerkleDropH09EdgeTest is DropFixture, WalletGas {
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev Exactly what ships.
    TimeLockMerkleDropH09 internal shipped;
    /// @dev What ships, with the root of a tree this test holds proofs for.
    TimeLockMerkleDropH09 internal drop;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        shipped = new TimeLockMerkleDropH09();
        drop = deployWithTestRoot();
    }

    function _claim(address who, uint256 i) internal {
        vm.prank(who);
        drop.claim(indexAt(i), leafAt(i), proofAt(i));
    }

    function _expectClaimRevert(address who, uint256 i, bytes4 selector) internal {
        bytes32[] memory proof = proofAt(i);
        vm.expectRevert(selector);
        vm.prank(who);
        drop.claim(indexAt(i), leafAt(i), proof);
    }

    function _assertUnclaimed(uint256 index) internal view {
        assertFalse(drop.isClaimed(index), "bit set");
        (address who, bytes32 leaf, uint64 at) = drop.claimRecord(index);
        assertEq(who, address(0), "claimant set");
        assertEq(leaf, bytes32(0), "leaf set");
        assertEq(at, 0, "time set");
    }

    function _assertRecord(uint256 i, address who, uint256 at) internal view {
        assertTrue(drop.isClaimed(indexAt(i)), "bit not set");
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(indexAt(i));
        assertEq(claimant, who, "claimant");
        assertEq(leaf, leafAt(i), "leaf");
        assertEq(claimedAt, at, "time");
    }

    // ----- deployment -----

    function test_deploymentRejectsEtherAndIgnoresTheDeployer() public {
        bytes memory code = type(TimeLockMerkleDropH09).creationCode;
        address withValue;
        address plain;
        vm.deal(address(this), 1);
        assembly ("memory-safe") {
            withValue := create(1, add(code, 32), mload(code))
            plain := create(0, add(code, 32), mload(code))
        }
        assertEq(withValue, address(0), "constructor took ETH");
        assertTrue(plain != address(0), "constructor failed");
        assertEq(TimeLockMerkleDropH09(payable(plain)).owner(), OWNER, "deployer gained ownership");
    }

    /// @dev Non-pausable, non-upgradeable, no token, no setters: none of the usual names answer, even for the owner.
    function test_noAdminTokenOrUpgradeEntryPoints() public {
        bytes[14] memory calls = [
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("unpause()"),
            abi.encodeWithSignature("paused()"),
            abi.encodeWithSignature("initialize()"),
            abi.encodeWithSignature("initialize(address)", OWNER),
            abi.encodeWithSignature("upgradeTo(address)", OWNER),
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", OWNER, ""),
            abi.encodeWithSignature("implementation()"),
            abi.encodeWithSignature("mint(address,uint256)", OWNER, 1),
            abi.encodeWithSignature("transfer(address,uint256)", OWNER, 0),
            abi.encodeWithSignature("setMerkleRoot(bytes32)", bytes32(0)),
            abi.encodeWithSignature("withdraw()"),
            abi.encodeWithSignature("sweep(address)", OWNER),
            bytes(hex"deadbeef")
        ];
        vm.deal(address(shipped), 1 ether);
        vm.warp(EXPIRES_AT);
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(OWNER);
            (bool ok,) = address(shipped).call(calls[i]);
            assertFalse(ok, string.concat("entry point answered: ", vm.toString(i)));
        }
        assertEq(address(shipped).balance, 1 ether);
    }

    // ----- the window, on the shipped bytecode and through to a real claim -----

    function test_oneClaimAcrossEveryBoundary() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(drop.isWindowOpen());
        _expectClaimRevert(alice, 0, Base.NotYetUnlocked.selector);
        _assertUnclaimed(indexAt(0));

        vm.warp(UNLOCK_AT);
        assertTrue(drop.isWindowOpen());
        vm.expectEmit(address(drop));
        emit DropClaimed(9, indexAt(0), alice, leafAt(0), UNLOCK_AT);
        _claim(alice, 0);
        _assertRecord(0, alice, UNLOCK_AT);

        vm.warp(EXPIRES_AT - 1);
        assertTrue(drop.isWindowOpen());
        vm.expectEmit(address(drop));
        emit DropClaimed(9, indexAt(15), bob, leafAt(15), EXPIRES_AT - 1);
        _claim(bob, 15);
        _assertRecord(15, bob, EXPIRES_AT - 1);

        vm.warp(EXPIRES_AT);
        assertFalse(drop.isWindowOpen());
        _expectClaimRevert(alice, 1, Base.DropExpired.selector);
        _assertUnclaimed(indexAt(1));
        // What was claimed stays on record after the window.
        _assertRecord(0, alice, UNLOCK_AT);
        _assertRecord(15, bob, EXPIRES_AT - 1);
    }

    function test_timeZeroAndTheEndOfTime() public {
        vm.warp(0);
        assertFalse(drop.isWindowOpen());
        _expectClaimRevert(alice, 0, Base.NotYetUnlocked.selector);
        // One past uint64: a clock narrowed before the comparison would wrap to a time before expiry.
        uint256[3] memory late = [uint256(type(uint64).max) + 1, uint256(1 << 64) + UNLOCK_AT, type(uint256).max];
        for (uint256 i; i < late.length; ++i) {
            vm.warp(late[i]);
            assertFalse(drop.isWindowOpen());
            _expectClaimRevert(alice, 0, Base.DropExpired.selector);
        }
    }

    /// @dev The brief's order of checks: the clock, then the bitmap, then the proof.
    function test_whichErrorWinsWhenSeveralApply() public {
        bytes32[] memory none = new bytes32[](0);
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(Base.NotYetUnlocked.selector);
        drop.claim(0, bytes32(0), none);

        vm.warp(UNLOCK_AT);
        _claim(alice, 0);
        vm.expectRevert(Base.AlreadyClaimed.selector);
        drop.claim(indexAt(0), bytes32(0), none);

        vm.warp(EXPIRES_AT);
        _expectClaimRevert(bob, 0, Base.DropExpired.selector); // claimed and expired
        vm.expectRevert(Base.DropExpired.selector);
        drop.claim(indexAt(1), bytes32(0), none);
    }

    // ----- duplicates and the bitmap -----

    function test_everyEdgeIndexClaimsOnceAndTouchesNoOther() public {
        vm.warp(UNLOCK_AT);
        for (uint256 i; i < LEAVES; ++i) {
            for (uint256 j = i; j < LEAVES; ++j) {
                _assertUnclaimed(indexAt(j));
            }
            address who = address(uint160(0xC0DE + i));
            _claim(who, i);
            _expectClaimRevert(who, i, Base.AlreadyClaimed.selector);
            _expectClaimRevert(bob, i, Base.AlreadyClaimed.selector);
        }
        for (uint256 i; i < LEAVES; ++i) {
            _assertRecord(i, address(uint160(0xC0DE + i)), UNLOCK_AT);
        }
        // Neighbours of the claimed indices, in the same words, were never set.
        _assertUnclaimed(3);
        _assertUnclaimed(126);
        _assertUnclaimed(129);
        _assertUnclaimed(253);
        _assertUnclaimed(258);
        _assertUnclaimed(510);
        _assertUnclaimed(513);
        _assertUnclaimed((uint256(1) << 128) + 1);
        _assertUnclaimed((uint256(1) << 255) - 1);
        _assertUnclaimed(type(uint256).max - 2);
    }

    function test_failedClaimDoesNotBurnTheIndex() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory wrong = proofAt(1);
        vm.expectRevert(Base.InvalidProof.selector);
        vm.prank(bob);
        drop.claim(indexAt(0), leafAt(0), wrong);
        _assertUnclaimed(indexAt(0));
        _claim(alice, 0);
        _assertRecord(0, alice, UNLOCK_AT);
    }

    /// @dev Indices 0 and 255 share one storage word holding exactly those two bits; 256 is in another.
    function test_bitmapIsPacked() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory first = _slotsWrittenBy(0);
        bytes32[] memory last = _slotsWrittenBy(6);
        assertEq(indexAt(6), 255);
        uint256 expected = (uint256(1) << 255) | 1;
        bytes32 word;
        for (uint256 a; a < first.length; ++a) {
            for (uint256 b; b < last.length; ++b) {
                if (first[a] == last[b] && uint256(vm.load(address(drop), first[a])) == expected) word = first[a];
            }
        }
        assertTrue(word != bytes32(0), "indices 0 and 255 do not share a bitmap word");

        assertEq(indexAt(7), 256);
        bytes32[] memory next = _slotsWrittenBy(7);
        for (uint256 i; i < next.length; ++i) {
            assertTrue(next[i] != word, "index 256 wrote to the first word");
        }
        assertEq(uint256(vm.load(address(drop), word)), expected);
    }

    function _slotsWrittenBy(uint256 i) private returns (bytes32[] memory writes) {
        vm.record();
        _claim(alice, i);
        (, writes) = vm.accesses(address(drop));
        assertGt(writes.length, 0);
    }

    function testFuzz_isClaimedIsFalseForEverythingElse(uint256 index) public {
        vm.warp(UNLOCK_AT);
        bool inTree;
        for (uint256 i; i < LEAVES; ++i) {
            _claim(alice, i);
            if (indexAt(i) == index) inTree = true;
        }
        assertEq(drop.isClaimed(index), inTree);
    }

    // ----- proofs -----

    function test_malformedProofsAreRejected() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory good = proofAt(0);
        _expectInvalid(leafAt(0), new bytes32[](0)); // empty
        _expectInvalid(bytes32(0), new bytes32[](0)); // empty, zero leaf
        _expectInvalid(bytes32(0), good); // zero leaf
        _expectInvalid(leafAt(2), good); // another leaf of the tree

        bytes32[] memory short = new bytes32[](3);
        bytes32[] memory long = new bytes32[](5);
        bytes32[] memory swapped = new bytes32[](4);
        for (uint256 i; i < 4; ++i) {
            if (i < 3) short[i] = good[i];
            long[i] = good[i];
            swapped[i] = good[3 - i];
        }
        _expectInvalid(leafAt(0), short);
        _expectInvalid(leafAt(0), long);
        _expectInvalid(leafAt(0), swapped);
        _assertUnclaimed(indexAt(0));
    }

    function _expectInvalid(bytes32 leaf, bytes32[] memory proof) private {
        assertFalse(drop.verifyLeaf(leaf, proof), "verifyLeaf accepts it");
        vm.expectRevert(Base.InvalidProof.selector);
        drop.claim(0, leaf, proof);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_oneFlippedBitBreaksAProof(uint256 i, uint256 where, uint256 bit) public {
        i = bound(i, 0, LEAVES - 1);
        where = bound(where, 0, 4);
        bytes32 flip = bytes32(uint256(1) << bound(bit, 0, 255));
        bytes32 leaf = leafAt(i);
        bytes32[] memory proof = proofAt(i);
        assertTrue(drop.verifyLeaf(leaf, proof));
        if (where == 4) leaf ^= flip;
        else proof[where] ^= flip;

        vm.warp(UNLOCK_AT);
        assertFalse(drop.verifyLeaf(leaf, proof));
        uint256 index = indexAt(i);
        vm.expectRevert(Base.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        _assertUnclaimed(index);
    }

    /// @dev A proof is about the tree, not the clock: the view answers the same before, during and after.
    function testFuzz_verifyLeafIgnoresTheClock(uint256 ts, uint256 i, uint256 j) public {
        i = bound(i, 0, LEAVES - 1);
        j = bound(j, 0, LEAVES - 1);
        vm.warp(ts);
        assertEq(drop.verifyLeaf(leafAt(i), proofAt(j)), i == j);
    }

    /// @dev Against the root that ships: nothing made up gets in.
    function testFuzz_shippedRootRejectsMadeUpProofs(uint256 index, bytes32 leaf, bytes32[5] memory seed, uint256 len)
        public
    {
        bytes32[] memory proof = new bytes32[](bound(len, 1, 5));
        for (uint256 i; i < proof.length; ++i) {
            proof[i] = seed[i];
        }
        vm.warp(UNLOCK_AT);
        assertFalse(shipped.verifyLeaf(leaf, proof));
        vm.expectRevert(Base.InvalidProof.selector);
        shipped.claim(index, leaf, proof);
        assertFalse(shipped.isClaimed(index));
    }

    // ----- claims over the whole window -----

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_claimSucceedsExactlyInsideTheWindow(uint256 ts, uint256 i, address who) public {
        // Half the runs land within two windows of the drop, the rest anywhere on the clock.
        if (ts & 1 == 0) ts = bound(ts, UNLOCK_AT - 1 days, EXPIRES_AT + 1 days);
        i = bound(i, 0, LEAVES - 1);
        vm.warp(ts);
        if (ts < UNLOCK_AT) {
            _expectClaimRevert(who, i, Base.NotYetUnlocked.selector);
            _assertUnclaimed(indexAt(i));
        } else if (ts >= EXPIRES_AT) {
            _expectClaimRevert(who, i, Base.DropExpired.selector);
            _assertUnclaimed(indexAt(i));
        } else {
            vm.expectEmit(address(drop));
            emit DropClaimed(9, indexAt(i), who, leafAt(i), uint64(ts));
            _claim(who, i);
            _assertRecord(i, who, ts);
        }
    }

    // ----- native ETH -----

    function test_onlyReceiveTakesEther() public {
        vm.deal(address(this), 10 ether);
        vm.warp(UNLOCK_AT);
        bytes memory claimData = abi.encodeCall(drop.claim, (indexAt(0), leafAt(0), proofAt(0)));
        (bool ok,) = address(drop).call{value: 1}(claimData);
        assertFalse(ok, "claim took ETH");
        _assertUnclaimed(indexAt(0));
        (ok,) = address(drop).call{value: 1}(hex"00");
        assertFalse(ok, "unknown data took ETH");

        new StipendPayer().pay{value: 1 ether}(payable(address(drop)));
        assertEq(address(drop).balance, 1 ether);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_onlyTheOwnerSweepsAtAnyTime(address caller, uint256 ts, address payable to) public {
        vm.assume(caller != OWNER);
        vm.deal(address(shipped), 1 ether);
        vm.warp(ts);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, caller));
        vm.prank(caller);
        shipped.sweepAfterExpiry(to);
        assertEq(address(shipped).balance, 1 ether);
    }

    function test_ownerCannotSweepOneSecondEarlyAndCanAtExpiry() public {
        vm.deal(address(shipped), 3 ether);
        uint256[3] memory early = [uint256(0), UNLOCK_AT, EXPIRES_AT - 1];
        for (uint256 i; i < early.length; ++i) {
            vm.warp(early[i]);
            vm.expectRevert(Base.NotExpired.selector);
            vm.prank(OWNER);
            shipped.sweepAfterExpiry(payable(bob));
        }
        vm.warp(EXPIRES_AT);
        vm.expectEmit(address(shipped));
        emit Swept(bob, 3 ether);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 3 ether);
        assertEq(address(shipped).balance, 0);
    }

    function testFuzz_sweepsTakeAllAndRepeat(uint128 first, uint128 second) public {
        BookkeepingReceiver receiver = new BookkeepingReceiver();
        vm.warp(EXPIRES_AT);
        vm.deal(address(this), uint256(first) + second);
        uint128[2] memory amounts = [first, second];
        for (uint256 i; i < 2; ++i) {
            // ETH that arrives after one sweep is not stranded: the next takes it.
            (bool ok,) = address(shipped).call{value: amounts[i]}("");
            assertTrue(ok);
            vm.prank(OWNER);
            shipped.sweepAfterExpiry(payable(address(receiver)));
            assertEq(address(shipped).balance, 0);
            assertEq(receiver.payments(), i + 1);
        }
        assertEq(receiver.received(), uint256(first) + second);
    }

    function test_sweepLeavesClaimsAlone() public {
        vm.warp(UNLOCK_AT);
        _claim(alice, 5);
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        _assertRecord(5, alice, UNLOCK_AT);
        _expectClaimRevert(alice, 6, Base.DropExpired.selector);
    }

    /// @dev A recipient that refuses keeps nothing and blocks nothing: the guard is released both times.
    function test_refusedSweepCanBeRetried() public {
        TogglingReceiver receiver = new TogglingReceiver();
        vm.deal(address(shipped), 1 ether);
        vm.warp(EXPIRES_AT);
        for (uint256 i; i < 2; ++i) {
            vm.expectRevert(Base.SweepFailed.selector);
            vm.prank(OWNER);
            shipped.sweepAfterExpiry(payable(address(receiver)));
            assertEq(address(shipped).balance, 1 ether);
        }
        receiver.setOpen(true);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(payable(address(receiver)));
        assertEq(address(receiver).balance, 1 ether);
    }

    function test_reentrantSweepIsStoppedByTheGuard() public {
        ReentrantOwner owner = _reentrantOwner();
        owner.sweep(abi.encodeCall(drop.sweepAfterExpiry, (payable(address(owner)))));
        assertTrue(owner.entered());
        assertFalse(owner.reentrySucceeded());
        assertEq(owner.reentryError(), abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector));
        assertEq(address(owner).balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_reentrantClaimDuringSweepIsExpired() public {
        ReentrantOwner owner = _reentrantOwner();
        owner.sweep(abi.encodeCall(drop.claim, (indexAt(0), leafAt(0), proofAt(0))));
        assertTrue(owner.entered());
        assertFalse(owner.reentrySucceeded());
        assertEq(owner.reentryError(), abi.encodeWithSelector(Base.DropExpired.selector));
        _assertUnclaimed(indexAt(0));
    }

    function _reentrantOwner() private returns (ReentrantOwner owner) {
        owner = new ReentrantOwner(drop);
        vm.prank(OWNER);
        drop.transferOwnership(address(owner));
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
    }

    function test_strangersCannotTakeOrDropOwnership() public {
        bytes memory denied = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.startPrank(alice);
        vm.expectRevert(denied);
        shipped.transferOwnership(alice);
        vm.expectRevert(denied);
        shipped.renounceOwnership();
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        vm.prank(OWNER);
        shipped.transferOwnership(address(0));
        assertEq(shipped.owner(), OWNER);
    }

    // ----- a wallet's gas: sweepAfterExpiry catches a failed call -----

    function test_walletGas_sweepToAFreshAccount() public {
        vm.deal(address(shipped), 1 ether);
        vm.warp(EXPIRES_AT);
        assertSameAtWalletGas(
            OWNER, address(shipped), abi.encodeCall(shipped.sweepAfterExpiry, (payable(makeAddr("fresh"))))
        );
    }

    function test_walletGas_sweepToAContractThatWorksOnReceipt() public {
        address payable receiver = payable(address(new BookkeepingReceiver()));
        vm.deal(address(shipped), 1 ether);
        vm.warp(EXPIRES_AT);
        assertSameAtWalletGas(OWNER, address(shipped), abi.encodeCall(shipped.sweepAfterExpiry, (receiver)));
    }

    function test_walletGas_emptySweep() public {
        vm.warp(EXPIRES_AT);
        assertSameAtWalletGas(OWNER, address(shipped), abi.encodeCall(shipped.sweepAfterExpiry, (payable(bob))));
    }

    function test_walletGas_claim() public {
        vm.warp(UNLOCK_AT);
        assertSameAtWalletGas(alice, address(drop), abi.encodeCall(drop.claim, (indexAt(15), leafAt(15), proofAt(15))));
    }
}
