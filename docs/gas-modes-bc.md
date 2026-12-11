# Modes B and C: snforge per-call gas

Date: 2026-12-11. Package `contracts/` (scarb 2.18.0, snforge 0.59.0, `sierra-gas`), produced
with `snforge test --gas-report`. Result: 56 passed, 0 failed.

## This is not devnet transaction gas

As in `gas-mode-a.md`: snforge gas is **not** the L2 gas of a transaction on starknet-devnet
or a real network. It has no account `__validate__` step and no transaction overhead. It
also **leaves out the Falcon-512 signature check**, which is the cost Modes B and C exist to
avoid or share:

- In Mode A every swap carries a Falcon-512 signature, verified by the agent's account. On
  the devnet that was about 27.5M of the 34.9M L2 gas of a policed swap
  (`devnet-mode-a.md`). None of it appears below.
- In Mode B, `register_root` calls the agent account's `is_valid_signature`. Here the agent
  is a test-only `MockAccount` whose check costs 207,490 L2 gas. A real Falcon-512 account
  verifies a Falcon signature at that point, at a cost this table does not show. The real
  check runs on the devnet in the next step, not here.
- In Mode C the session account is classical, so on chain its transaction pays an ECDSA
  validation (on the devnet the whole ECDSA control swap was 7.5M L2 gas), also not shown.

Use these numbers to compare the contract-side cost of the modes with each other.

## Per-call L2 gas

Each figure is the L2 gas of the Settlement entrypoint call, including its nested calls to
the registry, pool, tokens and agent account.

| Call | Mode | L2 gas | From test |
|---|---|---:|---|
| `submit_intent`, swap executes (before this change) | A | 4,958,040 | `control_01`, `gas-mode-a.md` |
| `submit_intent`, swap executes (now) | A | 5,106,040 | `control_01` |
| `register_root`, 4-leaf root (incl. MockAccount `is_valid_signature`, 207,490) | B | 1,222,454 | `b_01`, `b_02` |
| `submit_from_root`, one leaf of a 4-leaf tree, executes | B | 5,160,451–5,160,651 | `b_02` (4 calls) |
| `submit_from_root`, single-leaf root (empty proof), executes | B | 5,132,217 | `b_03` |
| `submit_batch`, 4 items, all execute | B | 20,622,094 (5,155,524 per item) | `b_01` |
| `submit_batch`, 2 items: one executes, one goes pending | B | 8,321,058 | `b_10` |
| `submit_intent` from a session account, swap executes | C | 6,564,690 | `c_01`, `c_04` |
| `submit_intent` from a revoked session, refused (`not agent`) | C | 332,780 | `c_04` |

Supporting calls:

| Call | L2 gas |
|---|---:|
| `EnvelopeRegistry.set_session` | 875,370 |
| `EnvelopeRegistry.revoke_session` | 573,810 |
| `EnvelopeRegistry.record_session_spend` (inside a session swap) | 537,360 |
| `EnvelopeRegistry.quantum_exposure` | 147,670 |

## Reading it

- **Mode A got slightly dearer:** +148,000 L2 gas (about 3%) per swap, because the caller is
  now resolved as agent or session (one more registry read). No check was removed or
  weakened.
- **A Mode B leaf costs about the same on the contract side as a Mode A swap** (about 5.16M
  against 5.11M). The Merkle proof (two Poseidon hashes for a 4-leaf tree) and the used-leaf
  write roughly offset the nonce read and write Mode A does. Batching 4 items in one call
  costs 4 × the single-leaf price: in snforge a batch saves nothing per item. Mode B's
  saving is outside this table. One Falcon signature (checked once in `register_root`)
  covers N swaps, and on chain one transaction (one account validation) carries the whole
  batch.
- **A Mode C session swap costs about 1.46M more than Mode A on the contract side** (session
  lookup, expiry and cap checks, and the session spend write). Its saving is also outside
  this table: the transaction is validated by a classical account instead of a Falcon-512
  one.
