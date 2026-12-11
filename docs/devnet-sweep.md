# Modes A, B and C on a local devnet: cost per policed swap

Run on 2026-12-11 (started 20:07:59 UTC) with `python3 scripts/devnet_sweep.py`. Raw results:
[`results/devnet-sweep.json`](../results/devnet-sweep.json); chart data:
[`results/sweep-summary.csv`](../results/sweep-summary.csv). Every expected outcome was checked
on chain (vault balances, ledger, session spend, used leaves, nonces, registered roots) and
matched. The script exited 0.

**These are local starknet-devnet numbers.** Devnet gas prices are not mainnet prices. Here one
L2 gas cost about 1e9 FRI, so every fee below is roughly L2 gas × 1e9 FRI. Gas amounts carry
over to other networks better than fees do, but limits and prices on a public network will
differ. The Falcon keys (`keys/owner.json`, `keys/agent.json`) stayed in the gitignored
`keys/` folder. The two ECDSA keys (session, solver) were throwaway keys made in memory and
never saved.

## Versions

| Tool | Version |
|---|---|
| starknet-devnet | 0.9.0 (`--seed 0`, chain id `SN_SEPOLIA`, RPC spec 0.10.2) |
| scarb / snforge / sncast | 2.18.0 / 0.59.0 / 0.59.0 |
| node / python | v20.19.0 / 3.14.4 |
| starknet.js (Poseidon, via `scripts/poseidon.mjs`) | 10.0.2, from the pq-accounts CLI |
| OpenZeppelin/cairo-pq-verifiers | `bece5c07eeea5784e570c01108ec000d2d04ae40` |
| tprest/falcon.py | `5145a818c9512b4a443507d3375e75dae3076af6` |

## Setup

- **Clock:** devnet clock at 14 Dec 2026 12:00:00 UTC.
- **Envelope:** one agent envelope with the snforge test values: c_tx 500, c_cum 2,000 per
  day, theta 400, 50 bps, 600 s, window 14 to 21 Dec 2026. The allowed pool and tokens are
  ETH/USDC.
- **Pool and vault:** the pool holds 100 ETH and 300,000 USDC, and the vault 10,000 USDC.
- **Swaps:** every sweep swap is a 10 USDC buy of ETH. The 96 swaps in the run total 960 USDC,
  under c_cum, and none is over theta.
- **Signing:** owner and agent are Falcon-512 Poseidon accounts. Mode B roots are signed with
  `pq-accounts sign-hash --scheme falcon-512-poseidon` (agent key). Leaves, tree and root
  message are hashed off chain with starknet.js `computePoseidonHashOnElements`.
- **Hash check:** before the sweep, an off-chain 4-leaf root was registered with a real
  Falcon signature and one leaf executed. That proves the off-chain hashing matches
  `merkle.cairo` / `settlement.cairo`.
- **Exact predictions:** every Mode B leaf's `min_out` is the 50 bps floor of the exact
  quote it would meet, predicted from the pool reserves with the MiniAMM formula. The
  script checked the vault's ETH against those predictions to the wei.
- **Mode B order:** for each N, batch sizes 64, 32, 16, 8, 4 (those ≤ N) were tried largest
  first.

| Account / contract | Address | Class |
|---|---|---|
| Owner (Falcon-512 Poseidon) | `0x6c35098c6150dfcfb1e4be594f4fe09e563d6ece70fb0ba95db35d317395809` | `Falcon512PoseidonAccount` |
| Agent (Falcon-512 Poseidon) | `0x34503636986cc30d98f31d27b2fa252a677f7d771c30fcfdccf6f31dc246072` | `Falcon512PoseidonAccount` |
| Session (ECDSA, throwaway key) | `0x2226262e908986e4208e2d2a188171a422c9b0ce425eef61c1fea15bc884745` | `EcdsaStarkAccount` |
| Solver (ECDSA, throwaway key) | `0x52c875c1be4cd34f5350686d9e64f8b0bb882bd2d890cb7cdbb1958d78c33d5` | `EcdsaStarkAccount` |
| Funder (devnet predeployed 0) | `0x64b48806902a367c8598f4f95c305e8c1a1acba5f082d294a43793113115691` | devnet OZ account |
| USDC (MockToken, 6 decimals) | `0x07fcc6f91b96e68cc7359111bb37ef787be1247d7d5b869806aa8b1b59adbd56` | `0x0093d02c…e77ea` |
| ETH (MockToken, 18 decimals) | `0x077a833a8b6221f9b74adf94a86b77a9df036087024b06f6c616b11cca00b573` | same |
| ETH/USDC MiniAMM | `0x024c319fd73ef9650dd0f4a7e767d9c0ef21dd4a80dd74aa41d80e7003dead97` | `0x002bebf6…e4d41` |
| EnvelopeRegistry | `0x051c27b376e7a0ad01aee5b3ddcb55cf415d60aacffd0e6318bf3edb1dd6d252` | `0x02d405d13bbd339a4109df5bcbe4f1205032393b1cd8b056955bca28939cbb55` |
| Settlement | `0x04ad7d72bad71891a00454f538019384f2aa96d9877ccf958419678ed5c26da7` | `0x00683f07770f4df04d32461175403e3c1cc134213aa8b8771e39d18f3cfcadb7` |

## Summary

| Mode | Batch size N | L2 gas per swap | One-time L2 gas | Quantum-exposed value |
|---|---:|---:|---:|---:|
| A: one Falcon transaction per swap | 1 | 33,839,120 | 0 | 0 USDC |
| C: ECDSA session account | 1 | 8,540,240 | 32,882,240 (`set_session`) | 500 USDC (450 at the end) |
| B: Falcon-signed root, ECDSA solver | 1 | 39,850,800 | 32,608,480 (`register_root`) | 0 USDC |
| B | 4 | 14,640,120 | 32,648,480 | 0 USDC |
| B | 16 | 8,352,630 | 32,608,480 | 0 USDC |
| B | 64 | 6,810,938 | 32,648,480 | 0 USDC |

- Mode A and Mode C per swap are the mean of 5 swaps. Mode C's one-time cost is not included
  in its per-swap figure.
- Mode B per swap is (register_root + all submit_batch gas) / N, so the root cost *is*
  included. The two parts:

| N | Root share per swap | submit_batch per swap | Total per swap |
|---:|---:|---:|---:|
| 1 | 32,608,480 | 7,242,320 | 39,850,800 |
| 4 | 8,162,120 | 6,478,000 | 14,640,120 |
| 16 | 2,038,030 | 6,314,600 | 8,352,630 |
| 64 | 510,133 | 6,300,805 | 6,810,938 |

- **Break-even with Mode A:** the smallest tested N at which Mode B per swap is below Mode A
  is **N = 4** (14.6M against 33.8M). At N = 1 Mode B costs more than Mode A (39.9M), because
  the Falcon check plus a separate submit transaction cost more than one Falcon swap. From the
  measured parts (root ≈ 32.6M, submit ≈ 6.5–7.2M per swap), N = 2 would already be about 23M
  per swap. That is an estimate; N = 2 was not run.
- **Mode B against Mode C:** Mode B drops below Mode C per swap at N = 16 (8.35M against
  8.54M). At N = 64 it is **6.81M, 1.73M below Mode C, or 0.80× Mode C**, without counting
  Mode C's 32.9M `set_session`.
- **Quantum-exposed value:** A and B are 0, since only the Falcon agent account can authorize
  their swaps. For C, `quantum_exposure` read 0 before the session, 500 USDC right after
  `set_session` and 450 USDC after its 5 swaps. It stayed 450 through the Mode B runs, which
  is less than the period remainder, until the session expires.

### Falcon check inside `register_root`

All five roots (the hash-check root and N = 1, 4, 16, 64) were registered with a real
Falcon-512 signature from the agent key. The agent account's `is_valid_signature` returned
VALID, and `get_root` showed each root with its signed leaf count and expiry.
`register_root` cost 32.6M L2 gas each time whatever N was: one Falcon verification inside
the agent account plus the solver's ECDSA transaction. A root signed with the owner's
Falcon key was refused with `B: signature`, and a tampered leaf with `B: proof`. Both were
refused at fee estimation, so they cost no fee.

### Largest batch in one transaction

**64 items, the largest size tried, went through in one transaction** (403,251,520 L2 gas).
Every first try succeeded (1, 4, 16 and 64 items), so no batch had to be split and no size
failed. There is no error at a next size to report, because the prompt's sizes stop at 64 and
nothing larger was attempted. A 64-swap batch is about 0.4 billion L2 gas in a single
transaction. A public network's per-transaction or per-block limits may cap batch size below
what this devnet allowed.

## What the numbers say

Most of a Mode A swap is the Falcon signature check: 33.8M L2 gas per swap, against about
6.3M for the same policed swap inside a Mode B batch. Mode B pays one Falcon check per root
(about 32.6M) and then about 6.3–7.2M per swap. So batching pays off from about two intents
per root, and with 16 or more it is cheaper per swap than a classical session key. At 64 it
is about 20% cheaper, while exposing nothing to a quantum attacker. Mode C is cheap per swap
(8.5M) and needs no batching. Its price is a classical key that, while live, could move up to
its cap (500 USDC here), and a 32.9M Falcon transaction from the owner each time a session is
opened. Mode B's costs are elsewhere: latency (intents must be signed together, ahead of time,
and roots last at most the envelope's 600 s), and one large solver transaction per batch.

## All transactions

| # | What | Signer | Scheme | Tx hash | Status | Reason | L2 gas | Fee (FRI) |
|---:|---|---|---|---|---|---|---:|---:|
| 1 | setup: set_envelope | owner | falcon-512-poseidon | `0x35bb1468664f123659909afbd8439da10d5839e87bdd4a802f0a769c1c43b4c` | SUCCEEDED | – | 36,233,520 | 36,234,768,000,000,000 |
| 2 | setup: set_pool | owner | falcon-512-poseidon | `0x2ef109e7fe8ee407d3606de6b55f4786948b7842b7118050601b5186fe8b220` | SUCCEEDED | – | 31,535,760 | 31,536,048,000,000,000 |
| 3 | setup: set_token USDC | owner | falcon-512-poseidon | `0x2cfcff0808663a5137ca396df807b51387d035664b8361e3dca3e63d16a980` | SUCCEEDED | – | 31,535,760 | 31,536,048,000,000,000 |
| 4 | setup: set_token ETH | owner | falcon-512-poseidon | `0x1cea3cd02994dac2cbeee6cde5932851816681c4025ae6f1d66344b23fc18e1` | SUCCEEDED | – | 31,535,760 | 31,536,048,000,000,000 |
| 5 | setup: set_settlement | owner | falcon-512-poseidon | `0x3f7e281f6a718d1c1ce8d3da1706c8f6a6a3767ba526e3405462a832395fcae` | SUCCEEDED | – | 31,525,520 | 31,525,808,000,000,000 |
| 6 | setup: approve USDC | owner | falcon-512-poseidon | `0x518b79efb2dfb94b5b6dbdd319397c00e61d5345cfc94b9fd224da9ddab40ac` | SUCCEEDED | – | 31,386,000 | 31,386,288,000,000,000 |
| 7 | setup: deposit USDC | owner | falcon-512-poseidon | `0x6aafede12bed1e06f8b6a9b2b1e126baeda307f26f8c37ea5690ba7c65ddf45` | SUCCEEDED | – | 31,816,720 | 31,817,136,000,000,000 |
| 8 | check: register_root signed by OWNER key | solver | ecdsa-stark | none (not sent) | REJECTED_AT_ESTIMATE | B: signature | – | 0 |
| 9 | check: register_root (4 leaves) | solver | ecdsa-stark | `0x79eec879bee41d6876cd295bffba091a4d78b2977aec5cf4f4093af22e52adc` | SUCCEEDED | – | 32,648,480 | 32,648,864,000,000,000 |
| 10 | check: submit_from_root tampered leaf 1 | solver | ecdsa-stark | none (not sent) | REJECTED_AT_ESTIMATE | B: proof | – | 0 |
| 11 | check: submit_from_root leaf 0 | solver | ecdsa-stark | `0x138c69e93d2a009375df63fb206098cc733e26816fd48e9ed13539500e78cad` | SUCCEEDED | – | 8,091,440 | 8,092,496,000,000,000 |
| 12 | A: submit_intent #1 | agent | falcon-512-poseidon | `0xf7207dd725e93df795c19c85569c9373856521000773461248402cab41ff0c` | SUCCEEDED | – | 34,192,720 | 34,193,712,000,000,000 |
| 13 | A: submit_intent #2 | agent | falcon-512-poseidon | `0x449e8be0be5b8e8eb98a6fe5457d5de4d019d828b3f061f9f026124b35c39d9` | SUCCEEDED | – | 33,790,720 | 33,791,680,000,000,000 |
| 14 | A: submit_intent #3 | agent | falcon-512-poseidon | `0x52eb39e26db4e6245b88b0a905eef698792e1e1a6e6a7cfdf22169030b2b0ff` | SUCCEEDED | – | 33,790,720 | 33,791,680,000,000,000 |
| 15 | A: submit_intent #4 | agent | falcon-512-poseidon | `0x7e4aa7445edd7d80f56e67641700c6822cfd00fd40454b2ee908817be95ab48` | SUCCEEDED | – | 33,630,720 | 33,631,680,000,000,000 |
| 16 | A: submit_intent #5 | agent | falcon-512-poseidon | `0xfde3c77a02d4fd2f1d960b7ed508749dda48d3d7f91e21c274a5ba52fcd595` | SUCCEEDED | – | 33,790,720 | 33,791,680,000,000,000 |
| 17 | C: set_session (1 h, 500 USDC) | owner | falcon-512-poseidon | `0x7c78cdaa078ce5ed82145be1a8a63e6e8adb7ee9023b6080555d32ea223ed81` | SUCCEEDED | – | 32,882,240 | 32,882,816,000,000,000 |
| 18 | C: submit_intent #1 (session) | session | ecdsa-stark | `0x52b065dfb5b828fb3d61ffbd6957d7cf4a4d80e264d291378f004d086323bf1` | SUCCEEDED | – | 8,861,840 | 8,862,896,000,000,000 |
| 19 | C: submit_intent #2 (session) | session | ecdsa-stark | `0x77dbaf22364d5272a0638970c02b393460ce0809dc408431d61190a3681f0f2` | SUCCEEDED | – | 8,459,840 | 8,460,864,000,000,000 |
| 20 | C: submit_intent #3 (session) | session | ecdsa-stark | `0x72a86afd44d73b85b8cdefdf29e650bd0ebdb1d51d4299dd70841cbcabcf4fa` | SUCCEEDED | – | 8,459,840 | 8,460,864,000,000,000 |
| 21 | C: submit_intent #4 (session) | session | ecdsa-stark | `0x55571a46b8bda47af7b7859e71eca47f25dc02689d04977c7d5629b64867afc` | SUCCEEDED | – | 8,459,840 | 8,460,864,000,000,000 |
| 22 | C: submit_intent #5 (session) | session | ecdsa-stark | `0x5ad0e5d8970f89bae1695bad4af64962258d0784622c13a7e572254b50c2170` | SUCCEEDED | – | 8,459,840 | 8,460,864,000,000,000 |
| 23 | B N=1: register_root | solver | ecdsa-stark | `0x2dc494df13e6054054cdda8041fd45467d4095925d2eb8feef541b0af80063f` | SUCCEEDED | – | 32,608,480 | 32,608,864,000,000,000 |
| 24 | B N=1: submit_batch 1 item (leaf 0) | solver | ecdsa-stark | `0x48f776e013250ca03720f6882b0433276cced300a572408a949647b7c2cd39a` | SUCCEEDED | – | 7,242,320 | 7,243,312,000,000,000 |
| 25 | B N=4: register_root | solver | ecdsa-stark | `0x72e8be513a67067b858662e1680236f963464d6103bc348775d266a1e29f2c2` | SUCCEEDED | – | 32,648,480 | 32,648,864,000,000,000 |
| 26 | B N=4: submit_batch 4 items (leaves 0-3) | solver | ecdsa-stark | `0x480ba0dad5980ad5405e1f0c30b182d4ef7578f1a7295afb246492dcf0df6f2` | SUCCEEDED | – | 25,912,000 | 25,913,280,000,000,000 |
| 27 | B N=16: register_root | solver | ecdsa-stark | `0x42413a1edb68fde85060c66b62dde0627a421bc58be177b597862735e41f88d` | SUCCEEDED | – | 32,608,480 | 32,608,864,000,000,000 |
| 28 | B N=16: submit_batch 16 items (leaves 0-15) | solver | ecdsa-stark | `0x5386e7f30830c580badf3623cd51f7ab32d9290806bf32b8a31081e26d86355` | SUCCEEDED | – | 101,033,600 | 101,036,032,000,000,000 |
| 29 | B N=64: register_root | solver | ecdsa-stark | `0x3207eb44c628326213cf87c76275309c46cc5a23d704aeafda5175368e83870` | SUCCEEDED | – | 32,648,480 | 32,648,864,000,000,000 |
| 30 | B N=64: submit_batch 64 items (leaves 0-63) | solver | ecdsa-stark | `0x47b9ab1091307dfe14dbb76a2f7965d4b8718459acc7a8398bd29875545fd0b` | SUCCEEDED | – | 403,251,520 | 403,258,560,000,000,000 |

Account deployments: owner `0x5ccdc50b…40aad` (45,240,800 L2 gas), agent `0x6a6091ee…4059f`
(45,280,800), session `0x7c187784…13172` (1,097,360), solver `0x47c896d9…bc436` (1,097,360).
Full hashes are in the JSON.
