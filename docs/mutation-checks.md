# Mutation checks

A test suite that passes proves little unless its tests can fail. Each check below was removed or disabled on purpose, the matching tests were run, and the file was then restored and the full suite run again. Nothing in this file is part of the committed contracts: every change was undone.

| Run | Change made | Tests run | Result | After restoring |
| --- | --- | --- | --- | --- |
| Mode A contracts (commit 983b711) | Deleted the `c_tx` check in `Settlement` | `c_tx_01` | Failed: "expected revert 'c_tx', call succeeded" | 32 of 32 passed |
| Mode A contracts (commit 983b711) | Disabled the `theta` branch in `Settlement` | `theta_01` | Failed | 32 of 32 passed |
| Modes B and C (commit 6b0c142) | Disabled the Merkle proof check | `b_04` (tampered intent), `b_08` (root bound to its agent) | Both failed | 56 of 56 passed |
| Modes B and C (commit 6b0c142) | Removed the session-cap check from `Settlement` only | `c_03`, `c_11` | `c_03` still passed, because `EnvelopeRegistry` repeats the same check when it records session spend; `c_11` failed, because a pending intent never reaches the registry | 56 of 56 passed |
| Modes B and C (commit 6b0c142) | Removed the session-cap check from `Settlement` and `EnvelopeRegistry` | `c_03`, `c_11` | Both failed | 56 of 56 passed |

The fourth and fifth rows show the session cap is enforced in two places: removing it from one contract alone does not open it.
