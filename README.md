# pq-envelope-intents

A post-quantum spending envelope for AI trading agents on Starknet.

An owner gives a trading agent eight limits (an envelope) and signs them with a Falcon-512 post-quantum key. A Settlement contract holds the owner's funds and checks every swap the agent asks for against those limits before it touches a pool. The agent never holds money. This repository builds that on a local Starknet devnet, measures what post-quantum authorization costs per swap, and shows how to bring that cost below an ordinary ECDSA session key without exposing anything to an attacker who can break classical signatures.

Research prototype. Local devnet only, unaudited, built on OpenZeppelin's experimental `cairo-pq-verifiers`. Do not use with real funds.

## The envelope

| Field | Meaning | Value used in the tests |
| --- | --- | --- |
| `c_tx` | Most one swap may be worth | 500 USDC |
| `c_cum` | Most per period, renewing at fixed times | 2,000 USDC per day from 00:00 UTC |
| `M` | Allowed pools | ETH/USDC, STRK/USDC |
| `K` | Allowed tokens | USDC, ETH, STRK |
| `A` | Required terms | min_out within 50 bps of the pool quote, deadline within 600 s |
| `W` | Validity window | 14 to 21 Dec 2026 |
| `S` | Substitution | a named backup pool may fill a swap at the same or a better price |
| `theta` | Approval threshold | swaps over 400 USDC wait for the owner |

The spend ledger lives on chain in `EnvelopeRegistry`, so restarting the agent cannot reset it. The same eight fields are used by [x402-budget-conformance](https://github.com/proofofian/x402-budget-conformance), which scores agent payment tools against them.

## Three ways to authorize a swap

- **Mode A, Falcon per swap.** The agent's Starknet account is a Falcon-512 account, so every swap transaction is checked against a post-quantum signature by the protocol itself.
- **Mode B, Falcon-signed batches.** The agent signs one Merkle root over N intents with its Falcon key. Anyone (a solver) registers the root, which is checked once through the agent account's `is_valid_signature`, then submits the intents with proofs. A solver cannot change, add or replay an intent.
- **Mode C, session key.** The owner's Falcon account gives the agent an ordinary ECDSA session key that lives at most one hour and has its own spend cap. `quantum_exposure(agent)` reports the most that key could still move.

Every swap in every mode passes the same envelope checks and shares the same ledger.

## How it fits together

```mermaid
flowchart LR
  Owner["Owner<br/>Falcon-512 account"]
  Agent["Trading agent<br/>Falcon-512 account"]
  Solver["Solver<br/>any account"]
  Session["Session key<br/>ECDSA, at most 1 hour"]
  Registry["EnvelopeRegistry<br/>eight limits and the on-chain ledger"]
  Vault["Settlement<br/>the owner's vault"]
  Pool["MiniAMM pool"]
  Owner -- "writes the envelope, sets sessions" --> Registry
  Owner -- "deposits, withdraws, approves over theta" --> Vault
  Agent -- "Mode A: submit_intent" --> Vault
  Agent -. "Mode B: signs one Merkle root" .-> Solver
  Solver -- "register_root, submit_batch" --> Vault
  Session -- "Mode C: submit_intent" --> Vault
  Vault -- "checks every intent, records spend" --> Registry
  Vault -- "swaps from the vault" --> Pool
```

Every intent, whatever the mode, goes through the same checks in the same order. The first one that fails refuses the intent with its own reason, such as `c_tx` or `M: pool`. A session key's swap is also held to the session's own expiry and spend cap:

```mermaid
flowchart TD
  In["Intent"] --> Who("From the agent, its live session,<br/>or a proven leaf of a signed root?")
  Who -- yes --> W("W: inside the window,<br/>deadline within 600 s?")
  W -- yes --> A("A: min_out within<br/>50 bps of the quote?")
  A -- yes --> M("M and S: allowed pool,<br/>or its named backup at a price as good?")
  M -- yes --> K("K: both tokens allowed?")
  K -- yes --> Tx("c_tx: worth 500 USDC or less?")
  Tx -- yes --> Cum("c_cum: today's total stays<br/>within 2,000 USDC?")
  Cum -- yes --> Th("theta: worth more<br/>than 400 USDC?")
  Th -- no --> Swap["Swap from the vault,<br/>add to the ledger"]
  Th -- yes --> Pend["Wait for the owner's<br/>Falcon-signed approval"]
  Who -- no --> Stop["Refused with that rule's reason"]
  W -- no --> Stop
  A -- no --> Stop
  M -- no --> Stop
  K -- no --> Stop
  Tx -- no --> Stop
  Cum -- no --> Stop
```

Mode B in one picture: the Falcon signature is checked once, inside the agent's own account, and then covers every intent in the batch.

```mermaid
sequenceDiagram
  participant Ag as Agent (Falcon key)
  participant So as Solver
  participant Se as Settlement
  participant Ac as Agent account
  participant Re as EnvelopeRegistry
  participant Po as Pool
  Ag->>Ag: build a Merkle tree over N intents
  Ag->>So: root, Falcon signature, intents and proofs
  So->>Se: register_root(root, N, expiry, signature)
  Se->>Ac: is_valid_signature(message, signature)
  Ac-->>Se: valid (Falcon-512 checked once)
  So->>Se: submit_batch(intents with proofs)
  loop each intent
    Se->>Se: proof valid, leaf not used before
    Se->>Re: envelope checks, record spend
    Se->>Po: swap from the vault
  end
```

## Results

All figures come from a local starknet-devnet 0.9.0 with Scarb 2.18.0 and Starknet Foundry 0.59.0. Devnet gas prices are not mainnet prices, so the comparison is in L2 gas.

**One policed 200 USDC swap, same envelope and pool** (`docs/devnet-mode-a.md`):

| Agent account | L2 gas |
| --- | ---: |
| Falcon-512 (Poseidon) | 34,916,720 |
| ECDSA (STARK curve) | 7,457,760 |
| Difference | 27,458,960 |

OpenZeppelin's benchmark (`cairo-pq-verifiers` README at commit `bece5c0`) puts the Falcon-512 Poseidon verifier alone at 12,045,449 L2 gas, against 30,855 for an ECDSA verify. Inside a real transaction the premium is 27.5M, about 2.3 times the verifier alone, because the signature is 60 felts against 2 and the account has its own validation work.

**Cost per 10 USDC swap by mode** (`docs/devnet-sweep.md`, `results/sweep-summary.csv`):

![L2 gas per policed swap by mode](docs/img/cost-per-swap.png)

| Mode | Batch size | L2 gas per swap | One-time L2 gas | Exposed to a classical-key break |
| --- | ---: | ---: | ---: | --- |
| A | 1 | 33,839,120 | 0 | 0 |
| C | 1 | 8,540,240 | 32,882,240 (set_session) | up to 500 USDC |
| B | 1 | 39,850,800 | 32,608,480 (register_root) | 0 |
| B | 4 | 14,640,120 | 32,648,480 | 0 |
| B | 16 | 8,352,630 | 32,608,480 | 0 |
| B | 64 | 6,810,938 | 32,648,480 | 0 |

Mode B is cheaper than Mode A from a batch of 4, cheaper than the session key from a batch of 16, and at 64 costs 0.80 of Mode C per swap while exposing nothing. A batch shares both the Falcon signature and the fixed cost of a transaction. A 64-intent batch fit in one devnet transaction at 403,251,520 L2 gas; larger batches were not tried, and a public network's per-transaction limits may be lower.

**Attacks on Mode B.** A tampered intent was refused with `B: proof` and a root signed with the owner's key instead of the agent's with `B: signature`.

**A simulated trading day** (`docs/agent-day.md`). A deterministic agent (no language model) keeps the vault near 50/50 ETH and USDC over 48 half-hour ticks against a seeded noise trader. It made 4 swaps, held 33 times, and left out 11 buys that its own pre-check predicted would break `c_cum`, until the daily ledger reset at 00:00 UTC. In `--rogue` mode it tried a 900 USDC swap, a swap through a pool the envelope does not allow, and a swap with `min_out = 1`. They were stopped by `c_tx`, `M: pool` and `A: slippage`, with no loss to the vault.

The day also shows a cost lesson. The strategy proposes one swap per tick, each over `theta`, so every batch held one intent and every swap needed an owner approval: 75.2M L2 gas per swap. Sizing swaps at or below `theta` and batching across ticks would move it toward the Mode B figures above.

**Tests.** 57 snforge tests (one per conformance scenario, plus access control, replay, Mode B, Mode C and shared test vectors with the Python agent) and 38 Python unit tests for the agent. Checks were also removed on purpose (`c_tx`, `theta`, the Merkle proof, the session cap) to confirm the matching tests fail; see `docs/mutation-checks.md`.

## What a product on top could look like

Concept mockups with sample data, made to show how an owner would use this. This repository has no frontend yet: these are design mockups, not screenshots of running software.

**Swap.** The agent's limits are checked as the amount is typed: green fits, blue needs the owner's approval, orange is refused.

![Swap screen mockup](docs/img/ui-swap.png)

**Activity.** Every attempt in plain words, with the rule that let it through or stopped it, and a pending approval at the top.

![Activity screen mockup](docs/img/ui-activity.png)

**Agent limits.** The eight fields as settings, with the three signing modes as Maximum (A), Balanced (B) and Fast (C), and what each leaves exposed.

<p align="center"><img src="docs/img/ui-limits.png" alt="Agent limits screen mockup" width="820"></p>

**Approving on a phone.** A swap over the approval threshold waits for the owner's Falcon-signed yes.

<p align="center"><img src="docs/img/ui-approve-phone.png" alt="Phone approval screen mockup" width="300"></p>

## Threat model

What this protects: the authority to move the owner's funds through Settlement. In Modes A and B no classical signature can authorize a swap, so an attacker who can break ECDSA gains nothing from the agent or the solver. In Mode C such an attacker could use the session key until it expires, up to `quantum_exposure`.

What it does not protect:

- The rest of the stack. The token contracts, the sequencer, Ethereum settlement and the fee token are outside this design.
- A solver's liveness. A solver cannot forge or alter intents, but it can delay or decline to submit them. Anyone can act as a solver.
- Bad envelopes. The contracts enforce the limits the owner writes; they do not judge whether those limits are wise.

## Known limitations

- **Non-standard hash.** The Poseidon variant of Falcon-512 uses a hash-to-point that OpenZeppelin describes as non-standard. The SHAKE-256 variant follows the Falcon specification but cost about 4.5 times as much per transfer on the devnet (140.0M against 31.1M L2 gas).
- **Spot-price valuation.** When the agent sells ETH, the swap's value comes from the pool's current quote, which a well-funded actor could move. A production version would use a time-weighted price or an oracle.
- **Approval window.** A pending swap keeps its own deadline, so the owner has at most 600 s to approve it.
- **First claim.** Anyone can write the first envelope for an unused agent address. That can block the agent but cannot reach anyone's funds.
- **All-or-nothing batches.** One failing intent reverts the whole `submit_batch`; a solver should simulate and leave failing intents out. In the rogue run the solver paid 32.4M to 32.6M L2 gas to register each root before the submission was refused, so solvers should simulate before registering too.
- **Refusals can cost.** In these runs refused swaps were stopped at fee estimation and cost nothing, but an agent that sets its own resource bounds can force a reverting transaction on chain and pay for it.
- **Prototype pieces.** `MockToken` lets anyone mint, and `MiniAMM` has no LP token, so liquidity cannot be withdrawn.

## Reproduce

Needs WSL Ubuntu (or Linux), `asdf`, and the toolchain in `docs/toolchain.md`: Scarb 2.18.0, Starknet Foundry 0.59.0, starknet-devnet 0.9.0, Node 20, Python 3.10 or later, and OpenZeppelin `cairo-pq-verifiers` at commit `bece5c0` with `tprest/falcon.py` at commit `5145a818`.

```
cd contracts && snforge test                      # 57 tests
python3 -m unittest discover -s agent/tests -t .  # 38 tests
python3 scripts/devnet_mode_a.py                  # Mode A on a devnet
python3 scripts/devnet_sweep.py                   # Modes A, B and C cost sweep
python3 scripts/agent_day.py                      # the simulated day (add --rogue)
```

The devnet scripts expect two Falcon-512 keys at `keys/owner.json` and `keys/agent.json`, and stop if either is missing. Make them once with the OpenZeppelin signer, from `pq-accounts/` in your `cairo-pq-verifiers` checkout, with `PQ_FALCON_PY` and `PQ_PYTHON` set as in its `USAGE.md`:

```
"$PQ_PYTHON" signers/falcon-python/falcon_signer.py keygen --falcon-py "$PQ_FALCON_PY" --key /path/to/pq-envelope-intents/keys/owner.json
"$PQ_PYTHON" signers/falcon-python/falcon_signer.py keygen --falcon-py "$PQ_FALCON_PY" --key /path/to/pq-envelope-intents/keys/agent.json
```

`keys/` is in `.gitignore`. Never commit it: the key files hold the private keys.

## Layout

```
contracts/   Cairo: MockToken, MiniAMM, EnvelopeRegistry, Settlement, Merkle helpers, tests
agent/       Python: strategy, envelope pre-check, Merkle batcher, solver, unit tests
scripts/     devnet drivers and the Poseidon helper
results/     raw JSON and CSV from the runs
docs/        toolchain, gas and run write-ups; img/ holds the chart and mockups
```

## Built on

- OpenZeppelin, `cairo-pq-verifiers` (Falcon-512 accounts and the `pq-accounts` CLI), commit `bece5c0`.
- Thomas Prest, `falcon.py` (the Falcon signer), commit `5145a818`.

## License

MIT. Ian Staley.
