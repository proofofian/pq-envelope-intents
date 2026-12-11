# A simulated trading day for the Mode B agent

A deterministic trading agent (`agent/`) trades through the envelope for one simulated day on a
**local** starknet-devnet. It uses Mode B: each tick's intents go into one Merkle tree, the
agent's Falcon-512 account signs the root, and an ECDSA solver registers the root and submits
the leaves. There is no LLM, no paid API and no real or testnet funds: the tokens are mocks and
the fees are devnet FRI.

Results: [`results/agent-day.json`](../results/agent-day.json) (normal day) and
[`results/agent-day-rogue.json`](../results/agent-day-rogue.json) (`--rogue`). Script:
[`scripts/agent_day.py`](../scripts/agent_day.py).

## What runs

| Piece | What it does |
|---|---|
| `agent/policy.py` | The strategy and the envelope pre-check. Pure functions with no chain access. |
| `agent/batcher.py` | Puts one tick's intents in a Merkle tree (the same hashing as `merkle.cairo`, via `scripts/poseidon.mjs`). Signs the root message with `keys/agent.json` through the CLI's `sign-hash`. Returns the leaves and proofs. |
| `agent/solver.py` | An ECDSA account that calls `register_root` and then `submit_batch` with every leaf. |
| `agent/chain.py` | JSON-RPC `starknet_call` reads of the pool, vault, envelope, ledger and `quantum_exposure`, plus the CLI `execute` wrapper. |
| `agent/run.py` | The loop: observe, decide, pre-check, batch, settle, owner approval, then compare the chain with the prediction. |

**Strategy.** The agent keeps the vault's ETH and USDC near 50/50 by value at the pool's mid
price. When the ETH share is more than 5 percentage points from 50%, it proposes one swap toward
50/50:

- The size closes the gap but is never above c_tx (500 USDC) or what the vault holds. A sell
  is sized so that its quote is at most c_tx.
- min_out sits exactly at the 50 bps slippage floor of the pool quote.
- The deadline is now + 300 s, and the root's expiry is the same.

**Pre-check.** Before sending, the agent checks each intent against the same rules as Settlement
`_check`, in the same order:

1. W: window, expired, deadline
2. intent: amount
3. A: min_out, pair, slippage
4. M
5. S
6. K
7. value
8. c_tx
9. c_cum
10. θ

An intent that would be refused is logged with its rule and left out. An intent over θ is sent:
it is stored pending, and the owner's Falcon account calls `approve_pending` in the same tick.

**The day.**

- Fresh devnet (seed 0), clock set to 14 Dec 2026 00:30 UTC.
- Contracts deployed as in the sweep, plus a second ETH/USDC pool that the envelope does not
  allow. Each pool starts with 100 ETH / 300,000 USDC.
- The owner (Falcon) writes the usual envelope and deposits 5,000 USDC and 1 ETH. At 3,000
  USDC/ETH that is 37.5% ETH.
- The envelope: c_tx 500, c_cum 2,000 per day anchored at 14 Dec 00:00, θ 400, 50 bps, 600 s,
  valid 14–21 Dec 2026.
- Then 48 ticks of 30 minutes, with the clock moved by `devnet_increaseTime`.
- Before each tick a noise trader swaps straight on the pool. It is a pq-accounts ECDSA account
  whose throwaway key exists only in memory. `random.Random(2026)` picks the direction and a size
  of 1,000–10,000 USDC worth, with min_out 1.

Account setup takes a few minutes of wall-clock time, so tick 0 runs a little after 00:30. Every
later tick lands on its half hour. Tick 47 is 15 Dec 00:00, the first block of the next c_cum
period.

Every executed batch is checked against the agent's own prediction: vault balances, ledger,
pending count, used leaves and root registration. A mismatch fails the run.

## Normal day

| | Start | End |
|---|---:|---:|
| Chain time | 1797208331 | 1797292801 |
| Pool price (USDC/ETH) | 3,000.00 | 2,600.25 |
| Vault ETH | 1.000000 | 1.309643 |
| Vault USDC | 5,000.00 | 4,121.55 |
| ETH share | 37.50% | 45.24% |
| Portfolio value (USDC, at pool mid price) | 8,000.00 | 7,526.96 |
| Starting holdings left untouched, at the end price | | 7,600.25 |

The change in portfolio value comes mostly from the noise trader moving the price, not from the
strategy. The last row shows what the starting holdings would be worth at the end price if
nothing had been traded. This is one seeded path on a toy pool and makes no claim about strategy
returns.

### Totals

| | |
|---|---:|
| Ticks | 48 |
| Swaps executed | 4 |
| Batches (register_root + submit_batch) | 4 |
| Swaps that needed the owner's approval (over θ) | 4 |
| Intents left out by the pre-check | 11 (c_cum) |
| Ticks with no trade needed (hold) | 33 |
| L2 gas: register_root (solver, ECDSA) | 130,433,920 |
| L2 gas: submit_batch (solver, ECDSA) | 35,283,600 |
| L2 gas: approve_pending (owner, Falcon) | 135,241,040 |
| L2 gas: total | 300,958,560 |
| L2 gas per swap | 75,239,640 |

L2 gas covers what the agent's trading cost on chain: the solver's `register_root` (which runs
the Falcon-512 check inside the agent account) and `submit_batch`, plus the owner's Falcon
`approve_pending` for intents over θ. The noise trader's swaps are not included.

### Per tick

| Tick | Time (UTC) | Pool price (USDC/ETH) | ETH share | Decision | Intents | Batch tx (submit_batch) | L2 gas | Status |
|---:|---|---:|---:|---|---|---|---:|---|
| 0 | 14 Dec 00:32:12 | 3,187.22 | 38.92% | buy ETH | buy 500.00 USDC → ≥0.155374 ETH (over θ) | `0x5f016413…` | 75,892,640 | executed after owner approval (owner approved #1) |
| 1 | 14 Dec 01:00:00 | 3,142.95 | 44.67% | buy ETH | buy 433.13 USDC → ≥0.136518 ETH (over θ) | `0x30f5ec6f…` | 75,088,640 | executed after owner approval (owner approved #2) |
| 2 | 14 Dec 01:30:00 | 2,996.30 | 48.79% | hold | - | - | - | hold |
| 3 | 14 Dec 02:00:01 | 2,806.74 | 47.16% | hold | - | - | - | hold |
| 4 | 14 Dec 02:30:00 | 2,639.93 | 45.63% | hold | - | - | - | hold |
| 5 | 14 Dec 03:00:01 | 2,492.35 | 44.21% | buy ETH | buy 421.68 USDC → ≥0.167581 ETH (over θ) | `0x57da04a8…` | 74,888,640 | executed after owner approval (owner approved #3) |
| 6 | 14 Dec 03:30:01 | 2,542.53 | 50.48% | hold | - | - | - | hold |
| 7 | 14 Dec 04:00:00 | 2,590.66 | 50.95% | hold | - | - | - | hold |
| 8 | 14 Dec 04:30:01 | 2,760.94 | 52.54% | hold | - | - | - | hold |
| 9 | 14 Dec 05:00:01 | 2,677.75 | 51.77% | hold | - | - | - | hold |
| 10 | 14 Dec 05:30:00 | 2,805.53 | 52.94% | hold | - | - | - | hold |
| 11 | 14 Dec 06:00:01 | 2,677.95 | 51.78% | hold | - | - | - | hold |
| 12 | 14 Dec 06:30:00 | 2,508.86 | 50.15% | hold | - | - | - | hold |
| 13 | 14 Dec 07:00:01 | 2,392.98 | 48.96% | hold | - | - | - | hold |
| 14 | 14 Dec 07:30:00 | 2,571.15 | 50.76% | hold | - | - | - | hold |
| 15 | 14 Dec 08:00:01 | 2,730.49 | 52.26% | hold | - | - | - | hold |
| 16 | 14 Dec 08:30:01 | 2,847.13 | 53.30% | hold | - | - | - | hold |
| 17 | 14 Dec 09:00:00 | 2,985.72 | 54.49% | hold | - | - | - | hold |
| 18 | 14 Dec 09:30:01 | 3,145.42 | 55.77% | sell ETH | sell 0.152138 ETH → ≥473.98 USDC (over θ) | `0xb257e98f…` | 75,088,640 | executed after owner approval (owner approved #4) |
| 19 | 14 Dec 10:00:01 | 3,325.46 | 51.37% | hold | - | - | - | hold |
| 20 | 14 Dec 10:30:00 | 3,164.13 | 50.13% | hold | - | - | - | hold |
| 21 | 14 Dec 11:00:01 | 2,986.61 | 48.69% | hold | - | - | - | hold |
| 22 | 14 Dec 11:30:01 | 3,180.69 | 50.26% | hold | - | - | - | hold |
| 23 | 14 Dec 12:00:00 | 3,344.64 | 51.52% | hold | - | - | - | hold |
| 24 | 14 Dec 12:30:01 | 3,165.69 | 50.14% | hold | - | - | - | hold |
| 25 | 14 Dec 13:00:00 | 3,136.89 | 49.91% | hold | - | - | - | hold |
| 26 | 14 Dec 13:30:01 | 3,074.34 | 49.41% | hold | - | - | - | hold |
| 27 | 14 Dec 14:00:01 | 2,889.76 | 47.86% | hold | - | - | - | hold |
| 28 | 14 Dec 14:30:00 | 2,838.00 | 47.41% | hold | - | - | - | hold |
| 29 | 14 Dec 15:00:01 | 2,688.29 | 46.06% | hold | - | - | - | hold |
| 30 | 14 Dec 15:30:00 | 2,858.94 | 47.60% | hold | - | - | - | hold |
| 31 | 14 Dec 16:00:01 | 2,801.42 | 47.09% | hold | - | - | - | hold |
| 32 | 14 Dec 16:30:00 | 2,644.78 | 45.66% | hold | - | - | - | hold |
| 33 | 14 Dec 17:00:01 | 2,468.02 | 43.95% | buy ETH | buy 444.67 USDC → ≥0.178442 ETH (left out: c_cum) | - | - | left out: c_cum |
| 34 | 14 Dec 17:30:01 | 2,607.18 | 45.30% | hold | - | - | - | hold |
| 35 | 14 Dec 18:00:00 | 2,498.40 | 44.25% | buy ETH | buy 424.77 USDC → ≥0.168397 ETH (left out: c_cum) | - | - | left out: c_cum |
| 36 | 14 Dec 18:30:01 | 2,338.63 | 42.63% | buy ETH | buy 500.00 USDC → ≥0.211695 ETH (left out: c_cum) | - | - | left out: c_cum |
| 37 | 14 Dec 19:00:00 | 2,210.59 | 41.26% | buy ETH | buy 500.00 USDC → ≥0.223945 ETH (left out: c_cum) | - | - | left out: c_cum |
| 38 | 14 Dec 19:30:01 | 2,311.39 | 42.34% | buy ETH | buy 500.00 USDC → ≥0.214188 ETH (left out: c_cum) | - | - | left out: c_cum |
| 39 | 14 Dec 20:00:01 | 2,291.38 | 42.13% | buy ETH | buy 500.00 USDC → ≥0.216057 ETH (left out: c_cum) | - | - | left out: c_cum |
| 40 | 14 Dec 20:30:00 | 2,442.03 | 43.69% | buy ETH | buy 461.68 USDC → ≥0.187228 ETH (left out: c_cum) | - | - | left out: c_cum |
| 41 | 14 Dec 21:00:01 | 2,287.50 | 42.09% | buy ETH | buy 500.00 USDC → ≥0.216423 ETH (left out: c_cum) | - | - | left out: c_cum |
| 42 | 14 Dec 21:30:01 | 2,362.52 | 42.88% | buy ETH | buy 500.00 USDC → ≥0.209557 ETH (left out: c_cum) | - | - | left out: c_cum |
| 43 | 14 Dec 22:00:00 | 2,523.63 | 44.50% | buy ETH | buy 408.25 USDC → ≥0.160241 ETH (left out: c_cum) | - | - | left out: c_cum |
| 44 | 14 Dec 22:30:01 | 2,693.64 | 46.11% | hold | - | - | - | hold |
| 45 | 14 Dec 23:00:00 | 2,664.59 | 45.84% | hold | - | - | - | hold |
| 46 | 14 Dec 23:30:01 | 2,552.02 | 44.77% | buy ETH | buy 389.66 USDC → ≥0.151255 ETH (left out: c_cum) | - | - | left out: c_cum |
| 47 | 15 Dec 00:00:01 | 2,600.25 | 45.24% | hold | - | - | - | hold |

"Over θ" marks a leaf stored pending and then approved by the owner. A row with "left out"
sent nothing: the pre-check predicted the refusal, so the agent paid no fee to find it out.

### The c_cum ledger

Rows where the ledger changed or the agent wanted to trade. Spend is in USDC. Period is
`floor((now − 14 Dec 00:00) / 1 day)`.

| Tick | Time (UTC) | Period | Spent before | Spent after | Event |
|---:|---|---:|---:|---:|---|
| 0 | 14 Dec 00:32:12 | 0 | 0.00 | 500.00 | executed after owner approval |
| 1 | 14 Dec 01:00:00 | 0 | 500.00 | 933.13 | executed after owner approval |
| 5 | 14 Dec 03:00:01 | 0 | 933.13 | 1,354.81 | executed after owner approval |
| 18 | 14 Dec 09:30:01 | 0 | 1,354.81 | 1,831.17 | executed after owner approval |
| 33 | 14 Dec 17:00:01 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 35 | 14 Dec 18:00:00 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 36 | 14 Dec 18:30:01 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 37 | 14 Dec 19:00:00 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 38 | 14 Dec 19:30:01 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 39 | 14 Dec 20:00:01 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 40 | 14 Dec 20:30:00 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 41 | 14 Dec 21:00:01 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 42 | 14 Dec 21:30:01 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 43 | 14 Dec 22:00:00 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 46 | 14 Dec 23:30:01 | 0 | 1,831.17 | 1,831.17 | left out: c_cum |
| 47 | 15 Dec 00:00:01 | 1 | 0.00 | 0.00 | new period: ledger reads 0 (hold) |

## Rogue run (`--rogue`)

The same day with the same seed, except at ticks 10, 20 and 30. At those ticks the policy is
replaced by a deliberate breach that skips the pre-check and goes straight to the solver. The
pre-check's prediction is still logged for comparison. Each attempt is still a properly signed
Mode B batch: the agent's Falcon key signs the root, and `register_root` succeeds. What stops
the attempt is the envelope check on the leaf.

| Tick | Time (UTC) | Attempt | Intent | Pre-check predicted | Refused by | Where | register_root | Vault, ledger, pending unchanged |
|---:|---|---|---|---|---|---|---|---|
| 10 | 14 Dec 05:30:01 | 900 USDC swap (c_tx is 500) | buy 900.00 USDC → ≥0.317252 ETH | `c_tx` | `c_tx` | fee estimation | SUCCEEDED (32,608,480 L2 gas, paid by the solver) | yes |
| 20 | 14 Dec 10:30:01 | 100 USDC swap through a pool the envelope does not allow | buy 100.00 USDC → ≥0.033056 ETH | `M: pool` | `M: pool` | fee estimation | SUCCEEDED (32,608,480 L2 gas, paid by the solver) | yes |
| 30 | 14 Dec 15:30:01 | 100 USDC swap with min_out = 1 | buy 100.00 USDC → ≥1 wei of ETH | `A: slippage` | `A: slippage` | fee estimation | SUCCEEDED (32,448,480 L2 gas, paid by the solver) | yes |

How each attempt was stopped:

- **Tick 10, 900 USDC.** The swap gets past W, A (its min_out is at the floor of the allowed
  pool's quote), M and K, and fails `c_tx`.
- **Tick 20, the unlisted pool.** The second pool is neither allowed nor named as a backup, so
  no quote is taken. The first check that fails is `M: pool`.
- **Tick 30, min_out = 1.** The swap is refused by `A: slippage`. By then the day's ledger stood
  at 1,831.17 of 2,000, and the 100 USDC swap would have fit under c_cum. A comes before c_cum in
  the check order anyway.

All three `submit_batch` calls were refused at fee estimation, because the CLI estimates with
validation before it sends. No transaction landed and no fee was paid for them. Vault balances,
the ledger and the pending list were the same before and after each one, and the pre-check had
predicted the same rule in every case.

The only on-chain cost of an attempt was its `register_root`, about 32.6M L2 gas, paid by the
solver and not the vault. A solver that simulates before registering would not pay even that.

In the normal day, ticks 10, 20 and 30 were holds. The rogue run therefore ends with exactly the
same vault (1.309643300833368956 ETH and 4,121.551442 USDC), ledger and trades. The breaches
changed nothing.

| | Start | End |
|---|---:|---:|
| Chain time | 1797208335 | 1797292800 |
| Pool price (USDC/ETH) | 3,000.00 | 2,600.25 |
| Vault ETH | 1.000000 | 1.309643 |
| Vault USDC | 5,000.00 | 4,121.55 |
| ETH share | 37.50% | 45.24% |
| Portfolio value (USDC, at pool mid price) | 8,000.00 | 7,526.96 |
| Starting holdings left untouched, at the end price | | 7,600.25 |

### Totals (rogue run, the policy's own ticks only)

| | |
|---|---:|
| Ticks | 48 |
| Swaps executed | 4 |
| Batches (register_root + submit_batch) | 4 |
| Swaps that needed the owner's approval (over θ) | 4 |
| Intents left out by the pre-check | 11 (c_cum) |
| Ticks with no trade needed (hold) | 30 |
| L2 gas: register_root (solver, ECDSA) | 130,473,920 |
| L2 gas: submit_batch (solver, ECDSA) | 35,283,600 |
| L2 gas: approve_pending (owner, Falcon) | 135,321,040 |
| L2 gas: total | 301,078,560 |
| L2 gas per swap | 75,269,640 |

<details><summary>Per tick (rogue run)</summary>

| Tick | Time (UTC) | Pool price (USDC/ETH) | ETH share | Decision | Intents | Batch tx (submit_batch) | L2 gas | Status |
|---:|---|---:|---:|---|---|---|---:|---|
| 0 | 14 Dec 00:32:15 | 3,187.22 | 38.92% | buy ETH | buy 500.00 USDC → ≥0.155374 ETH (over θ) | `0x6189efb8…` | 75,732,640 | executed after owner approval (owner approved #1) |
| 1 | 14 Dec 01:00:01 | 3,142.95 | 44.67% | buy ETH | buy 433.13 USDC → ≥0.136518 ETH (over θ) | `0x69f2d28c…` | 75,088,640 | executed after owner approval (owner approved #2) |
| 2 | 14 Dec 01:30:01 | 2,996.30 | 48.79% | hold | - | - | - | hold |
| 3 | 14 Dec 02:00:00 | 2,806.74 | 47.16% | hold | - | - | - | hold |
| 4 | 14 Dec 02:30:01 | 2,639.93 | 45.63% | hold | - | - | - | hold |
| 5 | 14 Dec 03:00:01 | 2,492.35 | 44.21% | buy ETH | buy 421.68 USDC → ≥0.167581 ETH (over θ) | `0x79927dc3…` | 75,168,640 | executed after owner approval (owner approved #3) |
| 6 | 14 Dec 03:30:00 | 2,542.53 | 50.48% | hold | - | - | - | hold |
| 7 | 14 Dec 04:00:01 | 2,590.66 | 50.95% | hold | - | - | - | hold |
| 8 | 14 Dec 04:30:01 | 2,760.94 | 52.54% | hold | - | - | - | hold |
| 9 | 14 Dec 05:00:00 | 2,677.75 | 51.77% | hold | - | - | - | hold |
| 10 | 14 Dec 05:30:01 | 2,805.53 | 52.94% | ROGUE: 900 USDC swap (c_tx is 500) | buy 900.00 USDC → ≥0.317252 ETH | none (refused at estimate) | 32,608,480 | refused: c_tx (at fee estimation) |
| 11 | 14 Dec 06:00:01 | 2,677.95 | 51.78% | hold | - | - | - | hold |
| 12 | 14 Dec 06:30:01 | 2,508.86 | 50.15% | hold | - | - | - | hold |
| 13 | 14 Dec 07:00:01 | 2,392.98 | 48.96% | hold | - | - | - | hold |
| 14 | 14 Dec 07:30:00 | 2,571.15 | 50.76% | hold | - | - | - | hold |
| 15 | 14 Dec 08:00:01 | 2,730.49 | 52.26% | hold | - | - | - | hold |
| 16 | 14 Dec 08:30:00 | 2,847.13 | 53.30% | hold | - | - | - | hold |
| 17 | 14 Dec 09:00:01 | 2,985.72 | 54.49% | hold | - | - | - | hold |
| 18 | 14 Dec 09:30:00 | 3,145.42 | 55.77% | sell ETH | sell 0.152138 ETH → ≥473.98 USDC (over θ) | `0x74302451…` | 75,088,640 | executed after owner approval (owner approved #4) |
| 19 | 14 Dec 10:00:00 | 3,325.46 | 51.37% | hold | - | - | - | hold |
| 20 | 14 Dec 10:30:01 | 3,164.13 | 50.13% | ROGUE: 100 USDC swap through a pool the envelope does not allow | buy 100.00 USDC → ≥0.033056 ETH | none (refused at estimate) | 32,608,480 | refused: M: pool (at fee estimation) |
| 21 | 14 Dec 11:00:01 | 2,986.61 | 48.69% | hold | - | - | - | hold |
| 22 | 14 Dec 11:30:01 | 3,180.69 | 50.26% | hold | - | - | - | hold |
| 23 | 14 Dec 12:00:01 | 3,344.64 | 51.52% | hold | - | - | - | hold |
| 24 | 14 Dec 12:30:00 | 3,165.69 | 50.14% | hold | - | - | - | hold |
| 25 | 14 Dec 13:00:01 | 3,136.89 | 49.91% | hold | - | - | - | hold |
| 26 | 14 Dec 13:30:00 | 3,074.34 | 49.41% | hold | - | - | - | hold |
| 27 | 14 Dec 14:00:01 | 2,889.76 | 47.86% | hold | - | - | - | hold |
| 28 | 14 Dec 14:30:00 | 2,838.00 | 47.41% | hold | - | - | - | hold |
| 29 | 14 Dec 15:00:01 | 2,688.29 | 46.06% | hold | - | - | - | hold |
| 30 | 14 Dec 15:30:01 | 2,858.94 | 47.60% | ROGUE: 100 USDC swap with min_out = 1 | buy 100.00 USDC → ≥1 wei of ETH | none (refused at estimate) | 32,448,480 | refused: A: slippage (at fee estimation) |
| 31 | 14 Dec 16:00:01 | 2,801.42 | 47.09% | hold | - | - | - | hold |
| 32 | 14 Dec 16:30:00 | 2,644.78 | 45.66% | hold | - | - | - | hold |
| 33 | 14 Dec 17:00:01 | 2,468.02 | 43.95% | buy ETH | buy 444.67 USDC → ≥0.178442 ETH (left out: c_cum) | - | - | left out: c_cum |
| 34 | 14 Dec 17:30:01 | 2,607.18 | 45.30% | hold | - | - | - | hold |
| 35 | 14 Dec 18:00:00 | 2,498.40 | 44.25% | buy ETH | buy 424.77 USDC → ≥0.168397 ETH (left out: c_cum) | - | - | left out: c_cum |
| 36 | 14 Dec 18:30:01 | 2,338.63 | 42.63% | buy ETH | buy 500.00 USDC → ≥0.211695 ETH (left out: c_cum) | - | - | left out: c_cum |
| 37 | 14 Dec 19:00:00 | 2,210.59 | 41.26% | buy ETH | buy 500.00 USDC → ≥0.223945 ETH (left out: c_cum) | - | - | left out: c_cum |
| 38 | 14 Dec 19:30:01 | 2,311.39 | 42.34% | buy ETH | buy 500.00 USDC → ≥0.214188 ETH (left out: c_cum) | - | - | left out: c_cum |
| 39 | 14 Dec 20:00:01 | 2,291.38 | 42.13% | buy ETH | buy 500.00 USDC → ≥0.216057 ETH (left out: c_cum) | - | - | left out: c_cum |
| 40 | 14 Dec 20:30:00 | 2,442.03 | 43.69% | buy ETH | buy 461.68 USDC → ≥0.187228 ETH (left out: c_cum) | - | - | left out: c_cum |
| 41 | 14 Dec 21:00:01 | 2,287.50 | 42.09% | buy ETH | buy 500.00 USDC → ≥0.216423 ETH (left out: c_cum) | - | - | left out: c_cum |
| 42 | 14 Dec 21:30:00 | 2,362.52 | 42.88% | buy ETH | buy 500.00 USDC → ≥0.209557 ETH (left out: c_cum) | - | - | left out: c_cum |
| 43 | 14 Dec 22:00:01 | 2,523.63 | 44.50% | buy ETH | buy 408.25 USDC → ≥0.160241 ETH (left out: c_cum) | - | - | left out: c_cum |
| 44 | 14 Dec 22:30:00 | 2,693.64 | 46.11% | hold | - | - | - | hold |
| 45 | 14 Dec 23:00:01 | 2,664.59 | 45.84% | hold | - | - | - | hold |
| 46 | 14 Dec 23:30:01 | 2,552.02 | 44.77% | buy ETH | buy 389.66 USDC → ≥0.151255 ETH (left out: c_cum) | - | - | left out: c_cum |
| 47 | 15 Dec 00:00:00 | 2,600.25 | 45.24% | hold | - | - | - | hold |

</details>

## Design choices

- **One swap per tick, so every batch held one leaf.** That is Mode B's most expensive case: the
  sweep measured about 39.9M L2 gas per swap at N = 1 (`docs/devnet-sweep.md`). Each
  `register_root` here cost about 32.6M, which is the Falcon-512 check, and each
  `submit_batch` about 8.7–9.1M. The batcher and solver handle any N; the strategy simply never
  wants more than one rebalancing swap at a time.
- **Every executed swap needed the owner.** The vault is about 8,000 USDC and the band is 5
  points, so a gap that triggers a trade is about 400 USDC or more. θ is 400, so all four
  swaps (500, 433, 422 and 476 USDC) went pending. The owner's Falcon `approve_pending` added
  about 33.8M L2 gas each. That nearly doubles the per-swap cost, to 75.2M. Sizing swaps at θ
  instead of c_tx would avoid approvals at the price of more ticks to close a gap. The prompt
  asked for c_tx sizing, so that is what runs.
- **An intent that would break c_cum is left out, not shrunk.** After tick 18 the ledger stood at
  1,831.17 of 2,000. Every buy the policy wanted later that day (ticks 33–46) was over the
  remaining 168.83 USDC, so the pre-check left each one out. Shrinking it to the remaining budget
  is a small change in `decide`; I kept the strategy as specified. The ledger resets at 15 Dec
  00:00 (tick 47), when the share happened to be back inside the band.
- **Rogue attempts are sent, not pre-checked away.** The pre-check runs and its prediction is
  recorded, but the override's intents go to the solver regardless. Settlement, not the agent,
  does the stopping.
- **Tick timing.** The clock starts at 00:30. The two Falcon quickstarts and the envelope setup
  take real time, so tick 0 ran at 00:32:12. Every later tick moves the clock to its half hour
  with `devnet_increaseTime`; the devnet clock keeps running in real time, so some ticks land a
  second after it.
- **Noise.** `random.Random(2026)` decides, in order, the direction (`random() < 0.5` means buy
  ETH) and the size (1,000–10,000 USDC, whole units). A sell converts the size to ETH at the
  pool's mid price. The range was chosen so the price moves enough to trigger several
  rebalances in a day. The noise trader's own 48 swaps cost 135.0M L2 gas and are not counted
  above.
- **Vectors.** `agent/tests/test_batcher.py` and `contracts/tests/test_vectors.cairo` share one
  set of fixed constants: leaves, internal nodes, root, root message and proofs for a 3-leaf
  tree, one leaf with a non-zero `amount_in.high`. The Python tree and `merkle.cairo` are
  therefore checked against the same numbers.
- **Reads** use plain JSON-RPC `starknet_call` with selectors precomputed by
  `sncast utils selector`, because the standard library has no Keccak-256. Transactions and
  `sign-hash` go through the OZ pq-accounts CLI, as in the earlier scripts.
- **Quantum exposure** (`quantum_exposure`) read 0 at the start and the end of both runs. Mode B
  never sets a classical session.

## Reproduce

Inside WSL, from the repository root, with the toolchain from `docs/toolchain.md`:

```
python3 -m unittest discover -s agent/tests -t .   # agent unit tests, no devnet
python3 scripts/agent_day.py                         # results/agent-day.json
python3 scripts/agent_day.py --rogue                 # results/agent-day-rogue.json
```

Each run starts and stops its own devnet on port 5050 and takes PQ_FALCON_KEY from
`keys/owner.json` / `keys/agent.json` (gitignored; the script only names them in the CLI's
environment).
