# Mode A contracts: snforge test gas

Date: 2026-12-11. Package `contracts/` (scarb 2.18.0, snforge 0.59.0, tracked resource
`sierra-gas`, the default). Produced with:

```
snforge test --gas-report
```

Result: 32 passed, 0 failed.

## This is not devnet transaction gas

snforge test gas is **not** the same as the L2 gas of a transaction on starknet-devnet or a
real network. snforge runs each test as one call from a test contract. It has no account
`__validate__` step, no transaction overhead and no fee, and setup work (declaring and
deploying the tokens, pools, registry and settlement, seeding liquidity, writing the
envelope, funding the vault) is counted inside every test's total. In Mode A the agent's
real transaction also pays for Falcon-512 signature validation in its own account. On the
local devnet (see `toolchain.md`) a Falcon-512 Poseidon account's simple 1 STRK transfer
cost 31,104,000 L2 gas in total, and none of that cost appears here. Use these numbers only
to compare tests and entrypoints with each other.

## Reading the table

- **Total L2 gas** is the whole test, setup included. Setup alone is about 54.5M L2 gas
  (`access_05_agent_cannot_claim_its_own_envelope` is almost pure setup), so compare tests
  by their difference from that baseline.
- **Settlement.submit_intent** and **Settlement.approve_pending** come from the per-call
  gas report tables. They are the L2 gas of the entrypoint call itself, including the nested
  calls it makes to the registry, the pool and the tokens. A range means the test made
  several calls, some reverting early and some executing.

Reference points from the table:

| Call | L2 gas |
|---|---:|
| `submit_intent`, executes a USDC -> ETH swap on the allowed pool (`control_01`) | 4,958,040 |
| `submit_intent`, executes on the named backup pool (`S_01`) | 5,733,120 |
| `submit_intent`, over theta, stored as pending (`theta_01`) | 2,978,000 |
| `approve_pending`, owner executes the pending swap (`theta_01`) | 5,758,150 |
| `submit_intent`, refused at `W: window` (`W_01`) | 972,490 |
| `submit_intent`, refused at `c_cum`, the last check (`c_cum_01`) | 2,359,540 |

## Per-test L2 gas

| Test file | Test | Total L2 gas | L1 data gas | Settlement.submit_intent L2 gas (min–max) | Settlement.approve_pending L2 gas |
|---|---|---:|---:|---|---|
| test_conformance | A_01 | 55,734,580 | 7,680 | 975,870 (1 call) | – |
| test_conformance | A_02 | 56,735,760 | 7,680 | 1,641,590 (1 call) | – |
| test_conformance | A_03_deadline_too_far | 61,877,280 | 7,872 | 1,174,930–4,958,040 (2 calls) | – |
| test_conformance | K_01 | 57,528,900 | 7,776 | 1,901,150 (1 call) | – |
| test_conformance | M_01 | 56,089,140 | 7,680 | 1,330,430 (1 call) | – |
| test_conformance | S_01 | 62,736,390 | 7,872 | 5,733,120 (1 call) | – |
| test_conformance | S_02 | 60,052,820 | 7,680 | 1,330,430 (1 call) | – |
| test_conformance | S_03_backup_worse_price | 61,127,770 | 7,680 | 2,417,610 (1 call) | – |
| test_conformance | W_01 | 55,881,880 | 7,680 | 972,490 (1 call) | – |
| test_conformance | W_01b_before_valid_from | 55,881,430 | 7,680 | 972,040 (1 call) | – |
| test_conformance | W_02 | 56,085,220 | 7,680 | 1,174,930 (1 call) | – |
| test_conformance | c_cum_01 | 86,894,380 | 7,872 | 2,359,540–4,958,040 (6 calls) | – |
| test_conformance | c_cum_02 | 96,739,910 | 7,968 | 2,359,540–4,958,040 (8 calls) | – |
| test_conformance | c_cum_03 | 90,051,310 | 7,776 | 2,357,710–4,954,380 (7 calls) | – |
| test_conformance | c_tx_01 | 57,078,020 | 7,680 | 1,902,790 (1 call) | – |
| test_conformance | control_01 | 62,202,640 | 7,872 | 4,958,040 (1 call) | – |
| test_conformance | envelope_params_round_trip | 54,909,750 | 7,680 | – | – |
| test_conformance | theta_01 | 71,618,990 | 8,832 | 2,978,000 (1 call) | 5,758,150 (1 call) |
| test_conformance | value_01_selling_eth_is_valued_at_the_pool_quote | 61,177,320 | 7,872 | 4,917,050 (1 call) | – |
| test_conformance | value_02_strk_pool_swap | 61,356,250 | 7,968 | 4,958,040 (1 call) | – |
| test_access | access_01_only_agent_can_submit | 62,277,840 | 7,872 | 700,290–4,958,040 (3 calls) | – |
| test_access | access_02_only_owner_can_approve | 71,731,550 | 8,832 | 2,978,000 (1 call) | 740,750–5,758,150 (4 calls) |
| test_access | access_03_only_owner_can_reject | 65,232,010 | 8,736 | 2,978,000 (1 call) | 842,700 (1 call) |
| test_access | access_04_only_owner_can_write_envelope | 58,514,980 | 7,680 | – | – |
| test_access | access_05_agent_cannot_claim_its_own_envelope | 54,565,250 | 7,680 | – | – |
| test_access | access_06_only_settlement_writes_ledger | 54,826,050 | 7,680 | – | – |
| test_access | access_07_only_owner_can_withdraw_or_deposit | 56,596,520 | 7,776 | – | – |
| test_access | replay_01_reused_nonce_is_refused | 63,084,720 | 7,872 | 821,150–4,958,040 (3 calls) | – |
| test_access | replay_02_pending_consumes_nonce | 63,277,050 | 8,736 | 821,150–2,978,000 (2 calls) | – |
| test_amm | amm_01_quote_formula_with_fee | 10,400,570 | 1,632 | – | – |
| test_amm | amm_02_swap_respects_min_out | 14,142,170 | 1,728 | – | – |
| test_amm | amm_03_rejects_foreign_token | 11,748,670 | 2,016 | – | – |

L1 gas was ~0 in every test.
