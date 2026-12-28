// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimeLockMerkleDropBase as Base} from "../src/TimeLockMerkleDropBase.sol";
import {TimeLockMerkleDropH09} from "../src/TimeLockMerkleDropH09.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Drives the drop with several actors on a clock that only moves forward, and keeps its own account
///      of what should have happened. A call whose outcome differs from the brief's is kept in `violation`
///      rather than asserted here, so it cannot be swallowed as an ordinary handler revert.
contract DropHandler is DropFixture {
    struct Claim {
        address claimant;
        uint64 claimedAt;
    }

    TimeLockMerkleDropH09 public immutable drop;
    address public immutable owner;

    uint256 public clock = UNLOCK_AT - 2 hours;
    string public violation;

    mapping(uint256 => Claim) public claims; // by position in the tree
    uint256 public claimed;
    uint256 public deposited;
    uint256 public swept;
    uint256 public sweepsRefused;

    address[4] public actors = [address(0xA1), address(0xA2), address(0xA3), address(0xA4)];
    address[3] public recipients = [address(0xB0B1), address(0xB0B2), address(0xB0B3)];

    constructor(TimeLockMerkleDropH09 drop_) {
        drop = drop_;
        owner = drop_.owner();
    }

    modifier onClock() {
        vm.warp(clock);
        _;
    }

    // ----- time -----

    function pass(uint256 seconds_) external {
        clock += bound(seconds_, 1, 3 hours);
    }

    /// @dev Lands exactly on an edge of the window, if it is still ahead.
    function jumpToEdge(uint256 seed) external {
        uint256[4] memory edges = [uint256(UNLOCK_AT) - 1, UNLOCK_AT, uint256(EXPIRES_AT) - 1, EXPIRES_AT];
        // The next edge only, so that a run seldom skips the window.
        for (uint256 i; i < 4; ++i) {
            if (edges[i] > clock) {
                if (seed % 4 == 0) clock = edges[i];
                return;
            }
        }
    }

    // ----- claims -----

    function claim(uint256 actorSeed, uint256 i) external {
        _claim(actorSeed, bound(i, 0, LEAVES - 1), 0);
    }

    function claimWithABrokenProof(uint256 actorSeed, uint256 i, uint256 flip) external {
        _claim(actorSeed, bound(i, 0, LEAVES - 1), bound(flip, 1, type(uint256).max));
    }

    function _claim(uint256 actorSeed, uint256 i, uint256 flip) private onClock {
        address who = actors[actorSeed % actors.length];
        bytes32[] memory proof = proofAt(i);
        proof[flip % 4] ^= bytes32(flip);

        bytes4 expected;
        if (clock < UNLOCK_AT) expected = Base.NotYetUnlocked.selector;
        else if (clock >= EXPIRES_AT) expected = Base.DropExpired.selector;
        else if (claims[i].claimant != address(0)) expected = Base.AlreadyClaimed.selector;
        else if (flip != 0) expected = Base.InvalidProof.selector;

        vm.prank(who);
        try drop.claim(indexAt(i), leafAt(i), proof) {
            if (expected != 0) violation = "a claim went through that should have been refused";
            claims[i] = Claim(who, uint64(clock));
            ++claimed;
        } catch (bytes memory reason) {
            if (expected == 0) violation = "a valid claim was refused";
            else if (bytes4(reason) != expected) violation = "a claim was refused with the wrong error";
        }
    }

    // ----- ETH -----

    function donate(uint256 actorSeed, uint256 amount) external onClock {
        amount = bound(amount, 0, 100 ether);
        address who = actors[actorSeed % actors.length];
        vm.deal(who, amount);
        vm.prank(who);
        (bool ok,) = address(drop).call{value: amount}("");
        if (!ok) violation = "a donation was refused";
        deposited += amount;
    }

    /// @dev ETH that arrives without `receive` running, as a block reward or a selfdestruct delivers it.
    function forceFeed(uint256 amount) external onClock {
        amount = bound(amount, 1, 1 ether);
        vm.deal(address(drop), address(drop).balance + amount);
        deposited += amount;
    }

    function sweep(uint256 toSeed) external onClock {
        address to = recipients[toSeed % recipients.length];
        uint256 due = address(drop).balance;
        vm.prank(owner);
        try drop.sweepAfterExpiry(payable(to)) {
            if (clock < EXPIRES_AT) violation = "swept before expiry";
            swept += due;
        } catch (bytes memory reason) {
            if (clock >= EXPIRES_AT) violation = "the owner could not sweep after expiry";
            else if (bytes4(reason) != Base.NotExpired.selector) violation = "early sweep: wrong error";
            ++sweepsRefused;
        }
    }

    function sweepAsStranger(uint256 actorSeed) external onClock {
        address who = actors[actorSeed % actors.length];
        vm.prank(who);
        try drop.sweepAfterExpiry(payable(who)) {
            violation = "a stranger swept";
        } catch (bytes memory reason) {
            if (bytes4(reason) != Ownable.OwnableUnauthorizedAccount.selector) {
                violation = "stranger's sweep: wrong error";
            }
        }
    }

    function recipientsHold() external view returns (uint256 total) {
        for (uint256 i; i < recipients.length; ++i) {
            total += recipients[i].balance;
        }
    }
}

contract TimeLockMerkleDropH09InvariantTest is DropFixture {
    TimeLockMerkleDropH09 internal drop;
    DropHandler internal handler;
    address internal owner;
    bytes32 internal root;

    function setUp() public {
        drop = deployWithTestRoot();
        owner = drop.owner();
        root = treeRoot();
        handler = new DropHandler(drop);

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = handler.pass.selector;
        selectors[1] = handler.jumpToEdge.selector;
        selectors[2] = handler.claim.selector;
        selectors[3] = handler.claimWithABrokenProof.selector;
        selectors[4] = handler.donate.selector;
        selectors[5] = handler.forceFeed.selector;
        selectors[6] = handler.sweep.selector;
        selectors[7] = handler.sweepAsStranger.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @dev Every call did what the brief says it does at that time, or was refused with the named error.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_everyCallEndsAsTheBriefSays() public view {
        assertEq(handler.violation(), "");
    }

    /// @dev What the vault holds is all that came in less all that was swept, and what was swept arrived.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_etherIsConserved() public view {
        assertEq(address(drop).balance, handler.deposited() - handler.swept(), "vault balance");
        assertEq(handler.recipientsHold(), handler.swept(), "recipients' balance");
        if (handler.clock() < EXPIRES_AT) assertEq(handler.swept(), 0, "ETH left before expiry");
    }

    /// @dev Bitmap and record agree; the first claim of an index is final; nothing is recorded outside the window.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_claimsAreFinal() public view {
        uint256 set;
        for (uint256 i; i < LEAVES; ++i) {
            (address who, uint64 at) = handler.claims(i);
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(indexAt(i));
            bool bit = drop.isClaimed(indexAt(i));
            assertEq(bit, who != address(0), "bit");
            assertEq(claimant, who, "claimant");
            assertEq(claimedAt, at, "time");
            assertEq(leaf, who == address(0) ? bytes32(0) : leafAt(i), "leaf");
            if (bit) {
                ++set;
                assertGe(claimedAt, UNLOCK_AT, "claimed before the window");
                assertLt(claimedAt, EXPIRES_AT, "claimed after the window");
            }
        }
        assertEq(set, handler.claimed(), "count");
    }

    /// @dev No sequence of calls moves a parameter, the owner or the supply, and the window follows the clock alone.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 100
    function invariant_parametersNeverMove() public {
        assertEq(drop.DROP_HOUR(), 9);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
        assertEq(drop.MERKLE_ROOT(), root);
        assertEq(drop.symbol(), "TLMD09");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.owner(), owner);
        vm.warp(handler.clock());
        assertEq(drop.isWindowOpen(), handler.clock() >= UNLOCK_AT && handler.clock() < EXPIRES_AT);
    }

    /// @dev The handler reaches every phase, so the invariants above are not holding over nothing.
    function test_handlerReachesEveryPhase() public {
        handler.donate(0, 5 ether);
        handler.claim(0, 0);
        handler.sweep(0);
        assertEq(handler.claimed(), 0);
        handler.jumpToEdge(0);
        assertEq(handler.clock(), UNLOCK_AT - 1);
        handler.claim(0, 0);
        assertEq(handler.claimed(), 0);
        handler.jumpToEdge(0);
        handler.claim(0, 0);
        handler.claim(1, 0);
        handler.claimWithABrokenProof(1, 1, 1);
        assertEq(handler.claimed(), 1);
        handler.jumpToEdge(0);
        assertEq(handler.clock(), EXPIRES_AT - 1);
        handler.claim(2, 15);
        handler.sweep(0);
        assertEq(handler.claimed(), 2);
        assertEq(handler.sweepsRefused(), 2);
        handler.jumpToEdge(0);
        handler.claim(3, 2);
        handler.sweepAsStranger(0);
        handler.forceFeed(1 ether);
        handler.sweep(1);
        assertEq(handler.claimed(), 2);
        assertEq(handler.swept(), 6 ether);
        invariant_everyCallEndsAsTheBriefSays();
        invariant_etherIsConserved();
        invariant_claimsAreFinal();
        invariant_parametersNeverMove();
    }
}
