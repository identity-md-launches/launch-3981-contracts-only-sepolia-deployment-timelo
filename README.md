# TimeLockMerkleDropH09 (TLMD09)

Hour 09 of 24 in the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
*"Hour 09 — DIDWord: 120 Bits Hiding Inside xb2urvqt5f4zzccjs46hysbf"*.

This is a time-locked Merkle claim vault that does not issue a token. It records which index claimed which
Merkle leaf, who claimed it and when. It mints nothing and moves no tokens. It cannot be paused or
upgraded, has no proxy and charges no fees.

## Contracts

| File | Role |
|---|---|
| `src/TimeLockMerkleDropH09.sol` | **The one contract the launch deploys.** It takes no constructor arguments and has every parameter built in. |
| `src/TimeLockMerkleDropBase.sol` | Abstract shared logic. It is not deployed on its own. Tests use it with a Merkle root built in the test, so valid proofs exist. |

## Deployment parameters (Sepolia, chain id 11155111)

| Parameter | Value |
|---|---|
| Constructor arguments | none |
| `DROP_HOUR` | `9` |
| `UNLOCK_AT` | `1798682400` (2026-12-31T02:00:00Z), inclusive |
| `EXPIRES_AT` | `1798768800` (2027-01-01T02:00:00Z), exclusive: a window of exactly 86400 s |
| `MERKLE_ROOT` | `0xf8bb0e476f5f3a25a28efc80259018f00f923f9b42171daf3ad5e9d156cbcefd` |
| Owner (`INITIAL_OWNER`) | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` (the launch owner), passed to `Ownable` as a constant, never `msg.sender`/`tx.origin` |
| `symbol()` / `totalSupply()` | `"TLMD09"` / `0` |

The constructor never reads `block.timestamp`, so it cannot revert on the clock. It deploys the same way
before, during and after the window (fuzz-tested).

Compiler: the contract sources use `pragma ^0.8.24`, as the brief asks (Solidity 0.8.24). The build pins
`solc = "0.8.26"` in `foundry.toml` because the launch's protected checks are written against 0.8.26.
`bytecode_hash = "none"`, optimizer at 200 runs, EVM `cancun`.
OpenZeppelin Contracts v5.1.0 and forge-std v1.9.4 are vendored as plain files in `lib/`. Every library
call (`MerkleProof.verify`) is internal, so the bytecode needs no linking.

## Behaviour

- `claim(index, leaf, proof)` checks, in this order:
  1. it reverts with `NotYetUnlocked` if `block.timestamp < UNLOCK_AT`;
  2. it reverts with `DropExpired` if `block.timestamp >= EXPIRES_AT`;
  3. it reverts with `AlreadyClaimed` if the index's bit is set;
  4. it reverts with `InvalidProof` unless `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` passes.

  It then sets the index's bit in a packed bitmap (word `index >> 8`, bit `index & 255`), stores
  `(msg.sender, leaf, uint64(block.timestamp))`, and emits
  `DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.
- The views are `isWindowOpen()`, `isClaimed(index)`, `claimRecord(index) → (claimant, leaf, claimedAt)` and
  `verifyLeaf(leaf, proof)`.
- `receive()` accepts optional native ETH. The only way to take it out is `sweepAfterExpiry`.
- `sweepAfterExpiry(address payable to)` can only be called by the owner, only when
  `block.timestamp >= EXPIRES_AT`, and is guarded by `nonReentrant`. It sends the whole balance to `to`.
  A zero `to` or a failed transfer reverts. It emits `Swept(to, amount)`.

## Assumptions (please read)

- **Leaf format belongs to the off-chain tree.** As the brief specifies, `claim` checks only that `leaf`
  is in the tree. It does **not** tie the leaf to `msg.sender` or to `index`. As a result:
  - anyone who has a valid `(leaf, proof)` can submit it, and the recorded claimant is whoever submits
    first (a public mempool makes front-running possible);
  - the same leaf can be recorded under several different unclaimed indices.

  Because nothing of value is paid out, this only affects who gets recorded. If the drop needs
  claims bound to an account or an index, that has to be enforced off chain when reading the records,
  or by a contract change.
- OpenZeppelin `MerkleProof` uses sorted-pair keccak256 hashing. The tree behind `MERKLE_ROOT` has to be
  built the same way (for example with OpenZeppelin's `StandardMerkleTree`, whose leaves are hashed twice).
- Timestamps can be nudged by block builders by a few seconds. The window edges are only as precise as
  that.

## Operational responsibilities / trust

- The owner's **only** power is `sweepAfterExpiry`, after expiry. Through `Ownable` the owner can also
  `transferOwnership` or `renounceOwnership`. Renouncing locks any ETH balance in the contract forever.
- Nobody can change the root, the window or any claim record.
- Publishing the Merkle tree and proofs to claimants is the drop operator's job, off chain.
- Deploying, verifying on the explorer and any adversarial review are done by the launch pipeline. This
  repository does not broadcast anything.

## After launch

No settings are needed: every value is a constant. The only optional action is for the owner to call
`sweepAfterExpiry(to)` once 2027-01-01T02:00:00Z has passed, if any ETH was sent to the contract.

## Tests

```
forge build
FOUNDRY_FUZZ_SEED=0xa0de048e77af8666ff213e63352cee2472ba157863f86b1e9cafa4af384be8c1 forge test
forge fmt --check
```

`test/TimeLockMerkleDropH09.t.sol` contains unit, fuzz and `vm.warp` tests. They cover:
- a revert at `UNLOCK_AT - 1`;
- valid claims at `UNLOCK_AT` and at `EXPIRES_AT - 1`, including the event and the stored record;
- a duplicate claim reverting;
- a revert at `EXPIRES_AT`;
- an invalid proof reverting;
- fuzzed claims inside and outside the window, and bitmap isolation between indices;
- the constructor never reverting at any timestamp;
- sweep checks: before expiry, non-owner, zero recipient, a recipient that reverts, reentrancy blocked,
  the full balance swept, and ownership transfer.

Valid-claim tests run on a test copy (`DropHarness`) with the same logic and window but a known 4-leaf
root. The proofs for the real root are not available in this repository, so against the deployed
H09 configuration the tests only check that wrong proofs are refused.
