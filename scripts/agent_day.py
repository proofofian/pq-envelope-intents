#!/usr/bin/env python3
"""A simulated trading day for the agent in agent/ on a LOCAL starknet-devnet (Mode B).

Starts a fresh devnet (seed 0) with its clock at 14 Dec 2026 00:30 UTC, deploys the envelope
contracts as scripts/devnet_sweep.py does, funds the vault with 5,000 USDC and 1 ETH (so it
starts at 37.5% ETH, off balance), and runs 48 ticks 30 minutes apart (devnet_increaseTime):

  before each tick  a noise trader (an ECDSA account with a throwaway in-memory key) swaps
                    straight on the pool: direction and size (1,000 to 10,000 USDC worth)
                    drawn from random.Random(SEED), so the price moves and the run repeats;
  each tick         the agent observes, decides (agent/policy.py), pre-checks, and sends its
                    intents as one Mode B batch: Falcon-512 signed root, ECDSA solver. An
                    intent over theta goes pending and the owner's Falcon account approves it
                    in the same tick.

--rogue replaces the agent's policy at ticks 10, 20 and 30 with deliberate breaches: a 900 USDC
swap (c_tx), a swap through a pool the envelope does not allow (M), and a swap with
min_out = 1 (A: slippage). They skip the pre-check and go to the solver; each must be refused
(at fee estimation or on chain) with no change to the vault, ledger or pending list.

Every executed batch is checked against the agent's own prediction (vault balances, ledger,
pending count); any mismatch, or a rogue attempt that is not refused, makes the script exit
non-zero. Local only: mock tokens, devnet fees. Never prints private keys, key files, seeds or
signatures.

Usage (inside WSL, from the repository root):
    python3 scripts/agent_day.py [--rogue] [--out results/agent-day.json]
"""

import argparse
import json
import random
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import devnet_mode_a as base  # noqa: E402
from devnet_mode_a import (  # noqa: E402
    E18, KEYS, REPO, RPC, USDC_UNIT, Failure, chain_time, falcon_env, log, rpc, set_time, short_string,
    start_devnet, stop_devnet, tool_versions, u256,
)

from agent import policy  # noqa: E402
from agent.chain import ChainReader, execute  # noqa: E402
from agent.run import Agent, run_ticks  # noqa: E402
from agent.solver import Solver  # noqa: E402

DAY_START = 1797208200  # 14 Dec 2026 00:30:00 UTC
TICKS = 48
TICK_SECS = 1800
SEED = 2026
NOISE_MIN_USDC, NOISE_MAX_USDC = 1_000, 10_000
VAULT_USDC = 5_000 * USDC_UNIT
VAULT_ETH = 1 * E18
POOL_ETH, POOL_USDC = 100 * E18, 300_000 * USDC_UNIT
NOISE_ETH, NOISE_USDC = 300 * E18, 1_000_000 * USDC_UNIT
ROGUE_TICKS = {10: "c_tx", 20: "M: pool", 30: "A: slippage"}


def utc(ts):
    return time.strftime("%d %b %H:%M:%S", time.gmtime(ts))


def advance_to(target):
    """Move the devnet clock forward to `target` with devnet_increaseTime (never backwards)."""
    now = chain_time()
    if target > now:
        rpc("devnet_increaseTime", {"time": target - now})
        if chain_time() < target:  # make sure a block carries the new time
            rpc("devnet_createBlock", {})
    return chain_time()


def rogue_override(k, ctx):
    """The rogue mode's replacement for the policy at ticks 10, 20 and 30."""
    if k not in ROGUE_TICKS:
        return None
    want = ROGUE_TICKS[k]

    def make(obs, env, pools):
        deadline = obs.now + policy.DEADLINE_SECS
        if want == "c_tx":
            amt = 900 * USDC_UNIT
            q = pools[ctx["pool_i"]].quote(obs.usdc, amt)
            it = policy.Intent(ctx["pool_i"], obs.usdc, obs.eth, amt, policy.slippage_floor(q, env.max_slippage_bps),
                               deadline)
            return "900 USDC swap (c_tx is 500)", [it]
        if want == "M: pool":
            amt = 100 * USDC_UNIT
            q = pools[ctx["pool2_i"]].quote(obs.usdc, amt)
            it = policy.Intent(ctx["pool2_i"], obs.usdc, obs.eth, amt, policy.slippage_floor(q, env.max_slippage_bps),
                               deadline)
            return "100 USDC swap through a pool the envelope does not allow", [it]
        amt = 100 * USDC_UNIT
        it = policy.Intent(ctx["pool_i"], obs.usdc, obs.eth, amt, 1, deadline)
        return "100 USDC swap with min_out = 1", [it]
    return make


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rogue", action="store_true")
    ap.add_argument("--out", default=None)
    args = ap.parse_args()
    out_path = Path(args.out or REPO / ("results/agent-day-rogue.json" if args.rogue else "results/agent-day.json"))
    base.DEVNET_LOG = base.HOME / ("pq/devnet-agent-day-rogue.log" if args.rogue else "pq/devnet-agent-day.log")

    for p in (base.CLI, base.PQ_PYTHON, base.FALCON_PY, KEYS / "owner.json", KEYS / "agent.json"):
        if not p.exists():
            sys.exit(f"missing {p}")

    run = base.Run()
    problems = run.problems
    devnet = sn = None
    records, noise_log = [], []
    start_obs = end_obs = None
    versions, chain_id_s, exposure = {}, None, {}
    started = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    rng = random.Random(SEED)
    agent_obj = None

    try:
        versions = tool_versions()
        log(f"* starting starknet-devnet --seed 0 ({'rogue' if args.rogue else 'normal'} day)")
        devnet = start_devnet()
        versions["devnet spec version"] = rpc("starknet_specVersion", [])
        chain_hex = rpc("starknet_chainId", [])
        chain_id_s = bytes.fromhex(chain_hex[2:]).decode()
        set_time(DAY_START)
        log(f"  devnet clock set to {DAY_START} (14 Dec 2026 00:30:00 UTC)")

        funder = rpc("devnet_getPredeployedAccounts", {})[0]
        sn = base.Sncast(funder, rpc("starknet_getClassHashAt", ["latest", funder["address"]]))
        funder_addr = funder["address"]
        del funder
        run.accounts["funder"] = {"scheme": "devnet predeployed (OZ, ECDSA)", "address": funder_addr}

        owner = run.falcon_quickstart("owner", KEYS / "owner.json")
        agent = run.falcon_quickstart("agent", KEYS / "agent.json")
        solver_acct, solver_env = run.ecdsa_account("solver")
        noise_acct, noise_env = run.ecdsa_account("noise")
        owner_s = {"scheme": "falcon-512-poseidon", "env": falcon_env(KEYS / "owner.json")}
        solver_s = {"scheme": "ecdsa-stark", "env": solver_env}
        noise_s = {"scheme": "ecdsa-stark", "env": noise_env}

        log("* declaring and deploying contracts (funder, sncast)")
        h = {n: sn.declare(n) for n in ("MockToken", "MiniAMM", "EnvelopeRegistry", "Settlement")}
        usdc = sn.deploy(h["MockToken"], [short_string("USDC"), short_string("USDC"), 6])
        eth = sn.deploy(h["MockToken"], [short_string("ETH"), short_string("ETH"), 18])
        pool = sn.deploy(h["MiniAMM"], [int(eth, 16), int(usdc, 16)])
        pool2 = sn.deploy(h["MiniAMM"], [int(eth, 16), int(usdc, 16)])
        registry = sn.deploy(h["EnvelopeRegistry"], [])
        settlement = sn.deploy(h["Settlement"], [int(owner, 16), int(registry, 16)])
        run.contracts = {"USDC": usdc, "ETH": eth, "pool ETH/USDC (allowed)": pool,
                         "pool2 ETH/USDC (not allowed)": pool2, "EnvelopeRegistry": registry,
                         "Settlement": settlement, "class_hashes": h}
        for p in (pool, pool2):
            sn.invoke(eth, "mint", [int(funder_addr, 16), *u256(POOL_ETH)])
            sn.invoke(usdc, "mint", [int(funder_addr, 16), *u256(POOL_USDC)])
            sn.invoke(eth, "approve", [int(p, 16), *u256(POOL_ETH)])
            sn.invoke(usdc, "approve", [int(p, 16), *u256(POOL_USDC)])
            sn.invoke(p, "add_liquidity", [*u256(POOL_ETH), *u256(POOL_USDC)])
        sn.invoke(usdc, "mint", [int(owner, 16), *u256(VAULT_USDC)])
        sn.invoke(eth, "mint", [int(owner, 16), *u256(VAULT_ETH)])
        sn.invoke(usdc, "mint", [int(noise_acct, 16), *u256(NOISE_USDC)])
        sn.invoke(eth, "mint", [int(noise_acct, 16), *u256(NOISE_ETH)])

        def must(step, role, signer, account, to, entrypoint, calldata):
            r = run.record(step, role, "SUCCEEDED", execute(signer, account, to, entrypoint, calldata))
            if r["execution_status"] != "SUCCEEDED":
                raise Failure(f"{step}: {r['execution_status']} {r.get('revert_reasons') or r.get('revert_reason')}")

        log("* owner (Falcon) writes the envelope and funds the vault with 5,000 USDC and 1 ETH")
        a_i = int(agent, 16)
        params = [int(usdc, 16), *u256(base.C_TX), *u256(base.C_CUM), base.DAY, base.WINDOW_START,
                  base.MAX_SLIPPAGE_BPS, base.MAX_DEADLINE, base.WINDOW_START, base.WINDOW_END, *u256(base.THETA)]
        must("setup: set_envelope", "owner", owner_s, owner, registry, "set_envelope", [a_i, *params])
        must("setup: set_pool", "owner", owner_s, owner, registry, "set_pool", [a_i, int(pool, 16), 1])
        must("setup: set_token USDC", "owner", owner_s, owner, registry, "set_token", [a_i, int(usdc, 16), 1])
        must("setup: set_token ETH", "owner", owner_s, owner, registry, "set_token", [a_i, int(eth, 16), 1])
        must("setup: set_settlement", "owner", owner_s, owner, registry, "set_settlement",
             [a_i, int(settlement, 16)])
        must("setup: approve USDC", "owner", owner_s, owner, usdc, "approve", [int(settlement, 16), *u256(VAULT_USDC)])
        must("setup: approve ETH", "owner", owner_s, owner, eth, "approve", [int(settlement, 16), *u256(VAULT_ETH)])
        must("setup: deposit USDC", "owner", owner_s, owner, settlement, "deposit", [int(usdc, 16), *u256(VAULT_USDC)])
        must("setup: deposit ETH", "owner", owner_s, owner, settlement, "deposit", [int(eth, 16), *u256(VAULT_ETH)])
        log("* noise trader (ECDSA) approves the pool")
        must("setup: noise approve USDC", "noise", noise_s, noise_acct, usdc, "approve",
             [int(pool, 16), *u256(NOISE_USDC)])
        must("setup: noise approve ETH", "noise", noise_s, noise_acct, eth, "approve",
             [int(pool, 16), *u256(NOISE_ETH)])

        reader = ChainReader(agent, settlement, registry, eth, usdc, pool, known_pools=[pool2])
        solver = Solver(solver_acct, solver_s, settlement)
        agent_obj = Agent(reader, solver, int(chain_hex, 16), KEYS / "agent.json", owner=(owner, owner_s), log=log)
        env = agent_obj.env
        if (env.c_tx, env.c_cum, env.theta, env.max_slippage_bps, env.max_deadline_secs) != (
                base.C_TX, base.C_CUM, base.THETA, base.MAX_SLIPPAGE_BPS, base.MAX_DEADLINE):
            raise Failure(f"envelope read back differs: {env}")
        if env.allowed_pools != {int(pool, 16)}:
            raise Failure(f"allowed pools read back: {env.allowed_pools}")
        start_obs = reader.observe()
        exposure["start"] = reader.quantum_exposure()
        ctx = {"pool_i": int(pool, 16), "pool2_i": int(pool2, 16)}

        def before_tick(k):
            t = advance_to(DAY_START + k * TICK_SECS)
            buy_eth = rng.random() < 0.5
            size = rng.randint(NOISE_MIN_USDC, NOISE_MAX_USDC) * USDC_UNIT
            p = reader.pool_state(pool)
            eth_res, usdc_res = p.sides(reader.eth)
            if buy_eth:
                token_in, amount_in = usdc, size
            else:
                token_in, amount_in = eth, size * eth_res // usdc_res
            res = execute(noise_s, noise_acct, pool, "swap",
                          [int(token_in, 16), *u256(amount_in), *u256(1), int(noise_acct, 16)])
            entry = {"tick": k, "time": t, "side": "buy ETH" if buy_eth else "sell ETH", "usdc_worth": size,
                     "amount_in": amount_in, "tx_hash": res.get("tx_hash"), "status": res["execution_status"],
                     "l2_gas": res.get("l2_gas")}
            noise_log.append(entry)
            if res["execution_status"] != "SUCCEEDED":
                raise Failure(f"noise swap at tick {k}: {res['execution_status']} {res.get('revert_reasons')}")
            return {"advanced_to": t, "noise": f"{entry['side']} {size // USDC_UNIT} USDC worth"}

        def after_tick(k, rec):
            rec["time_utc"] = utc(rec["chain_time"])
            led = reader.ledger()
            rec["ledger_period"], rec["spent_after"] = led["period"], led["spent"]
            b = rec.get("batch") or {}
            txh = (b.get("submit_batch") or {}).get("tx_hash") or "-"
            log(f"  tick {k:2} {rec['time_utc']} px={rec['price_usdc_per_eth']:8.2f} "
                f"eth={rec['eth_share_pct']:6.2f}% {rec['decision']:<10} {rec['status']:<34} "
                f"gas={rec['l2_gas']:>11} spent={led['spent'] / USDC_UNIT:8.2f} tx={txh[:12]}")

        override_for = (lambda k: rogue_override(k, ctx)) if args.rogue else None
        log(f"* {TICKS} ticks of {TICK_SECS // 60} min, noise seed {SEED}")
        records = run_ticks(agent_obj, TICKS, before_tick=before_tick, override_for=override_for,
                            after_tick=after_tick)
        end_obs = reader.observe()
        exposure["end"] = reader.quantum_exposure()
        problems.extend(agent_obj.problems)
        if exposure["start"] != 0 or exposure["end"] != 0:
            problems.append(f"quantum_exposure not 0 in Mode B: {exposure}")
        if args.rogue:
            for k, rule in ROGUE_TICKS.items():
                rec = records[k]
                if rec.get("refused_by") != rule or not rec.get("vault_unchanged"):
                    problems.append(f"rogue tick {k}: expected refusal '{rule}' with no state change, got "
                                    f"{rec.get('status')} vault_unchanged={rec.get('vault_unchanged')}")
                if rec["intents"][0]["predicted_rule"] != rule:
                    problems.append(f"rogue tick {k}: pre-check predicted {rec['intents'][0]['predicted_rule']}")
    except Failure as e:
        problems.append(f"fatal: {e}")
        log(f"FATAL: {e}")
    finally:
        if sn is not None:
            sn.close()
        port_free = stop_devnet(devnet)
        log(f"* devnet stopped; port {base.PORT} free: {port_free}")
        if not port_free:
            problems.append(f"port {base.PORT} still in use")

    # ---- summary ----
    def obs_summary(o):
        if o is None:
            return None
        return {"chain_time": o.now, "vault_eth": o.vault_eth, "vault_usdc": o.vault_usdc,
                "price_usdc_per_eth": round(o.pool.sides(o.eth)[1] * 10**12 / o.pool.sides(o.eth)[0], 2),
                "eth_share_pct": policy.eth_share_bps(o) / 100,
                "portfolio_value_usdc": policy.portfolio_value(o) / USDC_UNIT}

    start_s, end_s = obs_summary(start_obs), obs_summary(end_obs)
    if start_obs and end_obs:
        # The starting holdings, untouched, valued at the end price: what the price alone did.
        eth_res, usdc_res = end_obs.pool.sides(end_obs.eth)
        end_s["hold_start_holdings_value_usdc"] = (start_obs.vault_usdc + start_obs.vault_eth * usdc_res // eth_res) / USDC_UNIT

    normal = [r for r in records if not r.get("rogue")]
    executed = [r for r in normal if r.get("swaps")]
    gas_register = sum((r["batch"]["register_root"]["l2_gas"] or 0) for r in executed)
    gas_submit = sum((r["batch"]["submit_batch"]["l2_gas"] or 0) for r in executed)
    gas_approve = sum((a["l2_gas"] or 0) for r in executed for a in r["approvals"])
    swaps = sum(r["swaps"] for r in executed)
    totals = {"ticks": len(records), "swaps": swaps, "batches": len(executed),
              "needed_owner_approval": sum(len(r["approvals"]) for r in executed),
              "left_out_by_precheck": sum(1 for r in normal for i in r["intents"] if i.get("left_out")),
              "left_out_rules": sorted({i["predicted_rule"] for r in normal for i in r["intents"] if i.get("left_out")}),
              "holds": sum(1 for r in normal if r["status"] == "hold"),
              "l2_gas_register_root": gas_register, "l2_gas_submit_batch": gas_submit,
              "l2_gas_approve_pending": gas_approve, "l2_gas_total": gas_register + gas_submit + gas_approve,
              "l2_gas_per_swap": round((gas_register + gas_submit + gas_approve) / swaps) if swaps else None,
              "l2_gas_noise_trader": sum(n["l2_gas"] or 0 for n in noise_log)}
    ledger = [{"tick": r["tick"], "time_utc": r.get("time_utc"), "period": r.get("ledger_period"),
               "spent_before": r["spent_before"], "spent_after": r.get("spent_after"),
               "event": r["status"]} for r in records
              if r.get("spent_after") != r["spent_before"] or r["status"] not in ("hold",)]
    rogue = []
    if args.rogue:
        for k, rule in ROGUE_TICKS.items():
            if k < len(records):
                r = records[k]
                rogue.append({"tick": k, "time_utc": r.get("time_utc"), "attempt": r["decision"],
                              "intent": r["intents"][0] if r["intents"] else None,
                              "expected_rule": rule, "predicted_rule": r["intents"][0]["predicted_rule"] if r["intents"] else None,
                              "refused_by": r.get("refused_by"), "refused_at": r.get("refused_at"),
                              "vault_unchanged": r.get("vault_unchanged"),
                              "register_root": (r.get("batch") or {}).get("register_root"),
                              "submit_batch": (r.get("batch") or {}).get("submit_batch")})

    ok = not problems
    result = {"ok": ok, "mode": "rogue" if args.rogue else "normal", "started_utc": started, "rpc": RPC,
              "chain_id": chain_id_s, "versions": versions, "accounts": run.accounts, "contracts": run.contracts,
              "config": {"day_start": DAY_START, "ticks": TICKS, "tick_secs": TICK_SECS, "noise_seed": SEED,
                         "noise_usdc_range": [NOISE_MIN_USDC, NOISE_MAX_USDC],
                         "pool_start": {"eth": POOL_ETH, "usdc": POOL_USDC},
                         "vault_start": {"eth": VAULT_ETH, "usdc": VAULT_USDC},
                         "strategy": {"target_eth_share_pct": policy.TARGET_BPS / 100,
                                      "band_pct": policy.BAND_BPS / 100, "deadline_secs": policy.DEADLINE_SECS},
                         "rogue_ticks": ROGUE_TICKS if args.rogue else None},
              "envelope": {"budget_token": "USDC", "c_tx": base.C_TX, "c_cum": base.C_CUM, "period_secs": base.DAY,
                           "anchor": base.WINDOW_START, "theta": base.THETA,
                           "max_slippage_bps": base.MAX_SLIPPAGE_BPS, "max_deadline_secs": base.MAX_DEADLINE,
                           "valid_from": base.WINDOW_START, "valid_until": base.WINDOW_END},
              "start": start_s, "end": end_s, "quantum_exposure": exposure, "totals": totals,
              "ledger": ledger, "rogue_attempts": rogue, "noise": noise_log, "ticks": records,
              "setup_steps": run.steps, "problems": problems}
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(result, indent=2) + "\n")
    log(f"* wrote {out_path.relative_to(REPO) if out_path.is_relative_to(REPO) else out_path}")
    log(f"  start {start_s}\n  end   {end_s}\n  totals {totals}")
    for a in rogue:
        log(f"  rogue tick {a['tick']}: {a['attempt']} -> refused by '{a['refused_by']}' at {a['refused_at']}, "
            f"vault unchanged: {a['vault_unchanged']}")
    if not ok:
        log("FAILED:\n  " + "\n  ".join(problems))
        sys.exit(1)
    log("* all expected outcomes matched")


if __name__ == "__main__":
    main()
