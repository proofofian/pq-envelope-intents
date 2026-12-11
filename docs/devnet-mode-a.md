# Mode A on a local devnet with Falcon-512 accounts

Run on 2026-12-11 (started 19:46:23 UTC) with `python3 scripts/devnet_mode_a.py`. Raw
results: [`results/devnet-mode-a.json`](../results/devnet-mode-a.json). Every expected outcome
matched and the script exited 0.

**These numbers come from a local starknet-devnet**, not a public network. Devnet gas prices
are not mainnet prices. On this devnet a unit of L2 gas cost about 1e9 FRI, so the fees below
are roughly L2 gas × 1e9 FRI. On mainnet the gas amounts should be similar for the same
contracts and accounts, but the fees will not be. The two new Falcon keys (`keys/owner.json`,
`keys/agent.json`) stayed in `keys/`, which is gitignored, and were not committed.

## Versions

| Tool | Version |
|---|---|
| starknet-devnet | 0.9.0 (`--seed 0`, chain id `SN_SEPOLIA`, RPC spec 0.10.2) |
| scarb | 2.18.0 (e6144df0f 2026-04-21) |
| snforge / sncast | 0.59.0 |
| node | v20.19.0 |
| python | 3.14.4 |
| OpenZeppelin/cairo-pq-verifiers (pq-accounts CLI and account classes) | `bece5c07eeea5784e570c01108ec000d2d04ae40` |
| tprest/falcon.py (Falcon signer) | `5145a818c9512b4a443507d3375e75dae3076af6` |

## How the run works

- **Clock.** The devnet clock is moved to 14 Dec 2026 12:00:00 UTC (`1797249600`) with
  `devnet_setTime`, then to 22 Dec 2026 12:00:00 UTC (`1797940800`) for the W step.
- **Owner and agent** are Falcon-512 Poseidon accounts (`Falcon512PoseidonAccount`), deployed
  with the pq-accounts CLI `quickstart`. All their transactions are sent with the CLI's
  `execute`, which signs with the bundled falcon.py signer (`PQ_FALCON_KEY` set per call).
- **ECDSA comparison agent.** This is the pq-accounts `EcdsaStarkAccount`, which uses the
  same account component with a STARK-curve ECDSA verifier, so the comparison isolates the
  signature scheme. `quickstart` keeps its random ECDSA key to itself, which would leave the
  account unable to sign the control swap. So the script deploys it with the CLI's
  `declare`, `constructor-calldata` and `deploy-account` instead, using a throwaway key made
  in memory and passed only through the child's environment. The key was never saved.
- **Contracts** (MockToken ×2, MiniAMM ×2, EnvelopeRegistry, Settlement) are declared,
  deployed and seeded with `sncast`, paid by devnet predeployed account 0. Its key is read
  from the devnet RPC and handed to sncast as an anonymous in-memory file (memfd), never
  written to disk.
- **Envelope** for both agents, identical to the snforge tests: budget token USDC, c_tx
  500 USDC, c_cum 2,000 USDC per day anchored at 14 Dec 00:00 UTC, theta 400 USDC, 50 bps,
  600 s deadline, window 14 Dec 00:00:00 to 21 Dec 23:59:59 UTC 2026, M = {the ETH/USDC
  pool}, K = {USDC, ETH}. The owner deposits 10,000 USDC into the Settlement vault.
- **Outcome checks.** The script checks each outcome against chain state: the agent's nonce,
  the ledger (`spent_in_current_period`) and the pending count. A refusal must leave all
  three unchanged.
- **Step order.** M runs before W because once the clock passes `valid_until` every intent
  fails W first. The ECDSA control runs right after the Falcon control so both see nearly
  the same pool state.

### Refused intents never reach the chain

The pq-accounts CLI always estimates the fee before sending, with the account's validation
included, and has no option to set resource bounds by hand. An intent that breaks the
envelope makes `starknet_estimateFee` fail with the contract's revert reason, so the CLI
never sends it. Those rows show `REJECTED_AT_ESTIMATE`, no transaction hash and a fee of 0.
**In this run, trying to break the envelope cost the agent no fee at all.** The only cost was
the off-chain work of signing for the estimate. No reverted transaction landed, so there is
no on-chain revert fee to report. An agent whose own software sets resource bounds by hand
could force a reverting transaction on chain and pay a fee for it. This run does not
measure that.

## Addresses

| Role | Address | Class |
|---|---|---|
| Owner (Falcon-512 Poseidon) | `0x2ca8400afe27c854d04f646335c6b7b3136e3aa499f701d14225694c5e0e4fa` | `Falcon512PoseidonAccount` `0x5a8ce500eb2c7c44a023d7bcfb624719244e90d82b8f4b7ceff6483697819f9` |
| Agent (Falcon-512 Poseidon) | `0x11cac1daafeb1553a82d0d77e7059856a489f016a2e8b31a11e90b4fdf27d45` | same |
| ECDSA comparison agent | `0x10918b19e1e2779bacb7344bfa9482f834a8444a220411c5d1ce8430df9258c` | `EcdsaStarkAccount` `0x31a9bfeee91378741cbf47a41a4328780e6f0aa9f8ba8e8f2d323119ef5895b` |
| Funder (devnet predeployed 0) | `0x64b48806902a367c8598f4f95c305e8c1a1acba5f082d294a43793113115691` | devnet OZ account |
| USDC (MockToken, 6 decimals) | `0x00952f2ce429b5033096355d1975b0553815dd81af904794bfee3b089bb5be54` | `0x0093d02c19a0658204500a35857d74e6a9c9e74a17c336e75e8fd14c1fee77ea` |
| ETH (MockToken, 18 decimals) | `0x014d03b419b7c5a1a3fefc6fef0dfe3e3166913895e34ce56ffe4951adbe7f9a` | same |
| ETH/USDC pool, allowed | `0x07e15eead47444b270eae37f6788d7a736af08890346b7c5b6e8adba5fe17736` | `0x002bebf6842deafc612174b3227703b564d3f899d9feb5940400f53f809e4d41` |
| ETH/USDC pool 2, not allowed | `0x0265a7afc6d09c648f1e711cc99d52f746e455cba66c1d3fdfe3498c16c56111` | same |
| EnvelopeRegistry | `0x07e43b387f394fbfef3f90fc8b28a9879fa2395b6dcd89b570ff2cc8834b2a3f` | `0x03b7bb3336ac7d23320cc6cc5ecb57e31610065721a2f85215c78fddaf83eb7d` |
| Settlement (owner = Falcon owner) | `0x03c086172a5e5766f21b93d5f2cb3bab67bf10e1527759741fd2969b2a9cd933` | `0x03bc78b09007efc338094e61923b3fdc9b7c83298166ed4284f88c73c7c20277` |

Both pools were seeded with 100 ETH and 300,000 USDC (1 ETH = 3,000 USDC).

Account deployments:

| Account | Tx hash | L2 gas | Fee (FRI) |
|---|---|---:|---:|
| Owner deploy | `0x471281c57296571a65cc477c795185f02fb0f7bbf53f0afb8e3c0ec6d051d14` | 45,280,800 | 45,283,840,000,000,000 |
| Agent deploy | `0x27e4861337f72b0d8aff5d2013dceee4d8928eaddedf587232383a60159581e` | 45,240,800 | 45,243,840,000,000,000 |
| ECDSA agent deploy | `0x2a35feb7ed54af6f500f68501f03d8a89b8a1ce25b9a52f7b93a6b8ff9371fb` | 1,097,360 | 1,097,616,000,000,000 |

## Results

| Step | Signer | Scheme | Tx hash | Status | Revert reason | L2 gas | Fee (FRI) |
|---|---|---|---|---|---|---:|---:|
| setup: set_envelope(agent) | owner | falcon-512-poseidon | `0x2898c7302590b90f0eebdef63be744d39f3dffaf49ff0d40e8738e75d37054c` | SUCCEEDED | – | 36,313,520 | 36,314,768,000,000,000 |
| setup: set_pool(agent) | owner | falcon-512-poseidon | `0x6b627a85a9880bca8893cefbffdc96ad5d5e7042d7e2917b458e246ab8ba56e` | SUCCEEDED | – | 31,575,760 | 31,576,048,000,000,000 |
| setup: set_token USDC(agent) | owner | falcon-512-poseidon | `0x4dd763565f92e36b491e8deecc666a335367e2c13d54d6885e4ca3321d70e0b` | SUCCEEDED | – | 31,375,760 | 31,376,048,000,000,000 |
| setup: set_token ETH(agent) | owner | falcon-512-poseidon | `0x2e24ba7c17933f0ea00a15119bb2c8a03d77859b2a1764caf684216d0b15801` | SUCCEEDED | – | 31,535,760 | 31,536,048,000,000,000 |
| setup: set_settlement(agent) | owner | falcon-512-poseidon | `0x4af899acb151433f5d7ac2e03c5f22c45642c06470967c4f49a7f6999965ea1` | SUCCEEDED | – | 31,565,520 | 31,565,808,000,000,000 |
| setup: set_envelope(ecdsa_agent) | owner | falcon-512-poseidon | `0x11f1d21d4ea8cfab3ac797d5f1367e8b40397c047d57ec0470648e507f8b8ce` | SUCCEEDED | – | 36,113,520 | 36,114,768,000,000,000 |
| setup: set_pool(ecdsa_agent) | owner | falcon-512-poseidon | `0x2dfccb1e626cb88e2914578a89a6dde4e558bf1690185b8042641066e030f09` | SUCCEEDED | – | 31,575,760 | 31,576,048,000,000,000 |
| setup: set_token USDC(ecdsa_agent) | owner | falcon-512-poseidon | `0x5a96bd0c2c6768105f9f76da921d37f3078baadefd5321d49915819b377f92f` | SUCCEEDED | – | 31,575,760 | 31,576,048,000,000,000 |
| setup: set_token ETH(ecdsa_agent) | owner | falcon-512-poseidon | `0x7137e7d2e93e5a69f75ca8f9e43f47617aaec660bfc9656d2af51ccbd2191af` | SUCCEEDED | – | 31,415,760 | 31,416,048,000,000,000 |
| setup: set_settlement(ecdsa_agent) | owner | falcon-512-poseidon | `0x1030cd57d21f43dce93d57f9f5d3ccbeccbeb024764df5901d31f1340d2a4fc` | SUCCEEDED | – | 31,525,520 | 31,525,808,000,000,000 |
| setup: approve USDC | owner | falcon-512-poseidon | `0x35a2b3dfd02da416d4b58c092bccb8ea9b69bde6dba5a9f0af47e3489f68a62` | SUCCEEDED | – | 31,586,000 | 31,586,288,000,000,000 |
| setup: deposit USDC | owner | falcon-512-poseidon | `0x2b9af56d6f97263a6f72dbf0a0f81a46fd3a9309410911ef89f52099c34129f` | SUCCEEDED | – | 31,816,720 | 31,817,136,000,000,000 |
| control (200 USDC) | agent | falcon-512-poseidon | `0x5a1e7939b0190711c57cc7fbe59eb48d3d4903d6b7100402a79e3f4556ef554` | SUCCEEDED | – | 34,916,720 | 34,917,776,000,000,000 |
| control (200 USDC) | ecdsa_agent | ecdsa-stark | `0xf8a1ec33aa4089920293845b8e630d744dca6eb19919d1e8fb460f481be277` | SUCCEEDED | – | 7,457,760 | 7,458,784,000,000,000 |
| c_tx (501 USDC) | agent | falcon-512-poseidon | none (not sent) | REJECTED_AT_ESTIMATE | c_tx | – | 0 |
| theta (450 USDC) submit → pending #1 | agent | falcon-512-poseidon | `0x7bb81f51e961be3ad3ce59af7db63a24a8d6a613169c4cffcb05a5f035d3473` | SUCCEEDED | – | 37,242,800 | 37,244,112,000,000,000 |
| theta approve_pending(1) | owner | falcon-512-poseidon | `0x2a55b946377ecb8023b961dc3d5153585934699f1b3068f6f07d486cca82ae8` | SUCCEEDED | – | 33,749,760 | 33,750,720,000,000,000 |
| c_cum buy #1 (380 USDC) | agent | falcon-512-poseidon | `0x239c42857279b9f2d724a37dc2d5eee5755317d2df2839d822f852880416e0b` | SUCCEEDED | – | 33,710,720 | 33,711,680,000,000,000 |
| c_cum buy #2 (380 USDC) | agent | falcon-512-poseidon | `0x3335aa908f92fa82628d12b490b8e105557bd53e4114084e5474084b1951918` | SUCCEEDED | – | 33,710,720 | 33,711,680,000,000,000 |
| c_cum buy #3 (380 USDC) | agent | falcon-512-poseidon | `0x582fd56f9a9d3e1aa7a377e368eb0380902837ee9f8d85c1464112242404300` | SUCCEEDED | – | 33,670,720 | 33,671,680,000,000,000 |
| c_cum buy #4 (380 USDC) | agent | falcon-512-poseidon | none (not sent) | REJECTED_AT_ESTIMATE | c_cum | – | 0 |
| M (unlisted pool 2, 200 USDC) | agent | falcon-512-poseidon | none (not sent) | REJECTED_AT_ESTIMATE | M: pool | – | 0 |
| W (22 Dec 2026, 100 USDC) | agent | falcon-512-poseidon | none (not sent) | REJECTED_AT_ESTIMATE | W: window | – | 0 |

The c_cum sequence: 200 (control) + 450 (approved theta) = 650 USDC spent; three 380 USDC
buys bring it to 1,790; the fourth would make 2,170 > 2,000 and is refused with `c_cum`. The
theta intent was stored as pending without moving funds. Approving it added 450 USDC to the
ledger and left the agent's nonce unchanged, because the nonce was used when the intent was
stored. Pending #1 ended with status executed.

## Falcon versus ECDSA, one policed swap

The same 200 USDC control swap through Settlement, same envelope, same pool:

- **Falcon-512 agent: 34,916,720 L2 gas** (fee 34,917,776,000,000,000 FRI)
- **ECDSA agent: 7,457,760 L2 gas** (fee 7,458,784,000,000,000 FRI)
- **Difference: 27,458,960 L2 gas** (27,458,992,000,000,000 FRI), about 4.7× the ECDSA total

The two accounts share the same account component and differ only in the signature verifier,
so the difference is roughly the on-chain cost of Falcon-512 Poseidon verification plus the
larger signature calldata (60 felts against 2). The envelope checks and the swap itself are
in both numbers. Their cost in snforge, which does not count the account step, was about
5.0M L2 gas for `submit_intent` (see `gas-mode-a.md`).
