#!/usr/bin/env python3
"""Measure one policed swap in Modes A, B and C on a LOCAL starknet-devnet with real
Falcon-512 accounts, and Mode B's cost per swap as the batch grows.

Standard library plus scripts/poseidon.mjs (starknet.js Poseidon from the pq-accounts CLI).
Re-runnable: starts its own fresh devnet (seed 0) and stops it at the end. Local only.
Reuses the helpers of scripts/devnet_mode_a.py (devnet process, JSON-RPC, CLI and sncast
wrappers, receipt stats).

Accounts:
- owner, agent: Falcon-512 Poseidon (keys/owner.json, keys/agent.json), via CLI quickstart.
- session, solver: ECDSA-STARK pq-accounts accounts with throwaway keys made in memory and
  passed only through the child process's environment; never saved or printed.
- funder: devnet predeployed account 0, key held in a memfd for sncast (see devnet_mode_a).

Runs, all with 10 USDC -> ETH buys on the allowed ETH/USDC pool:
- hash check: an off-chain 4-leaf tree is registered (real Falcon signature, checked by the
  agent account's is_valid_signature) and one leaf submitted; then a tampered leaf
  ('B: proof') and a root signed with the owner's key ('B: signature') are refused.
- Mode A: 5 swaps, each its own Falcon transaction from the agent.
- Mode C: the owner sets a one-hour session (cap 500 USDC) for the session account, which
  makes 5 swaps. quantum_exposure is read before the session, after it is set and at the end.
- Mode B: for N in 1, 4, 16, 64 the agent signs one root over N leaves, the solver registers
  it and submits the leaves with submit_batch. Batch sizes 64, 32, 16, 8, 4 (those <= N) are
  tried largest first; the first that goes through in one transaction is used for the rest.

Every expected outcome is checked on chain (vault balances, ledger, session spend, used
leaves, nonces, roots); any mismatch makes the script exit non-zero.

Never prints private keys, key files or signatures.

Usage (inside WSL, from the repository root):
    python3 scripts/devnet_sweep.py [--out results/devnet-sweep.json]
"""

import argparse
import csv
import json
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import devnet_mode_a as base  # noqa: E402
from devnet_mode_a import (  # noqa: E402
    E18, KEYS, REPO, RPC, USDC_UNIT, Failure, call_u256, chain_time, extract_json, falcon_env,
    log, revert_reasons, rpc, run_cli, set_time, short_string, start_devnet, stop_devnet,
    tool_versions, u256, wait_receipt, receipt_stats, hexs,
)

POSEIDON_HELPER = Path(__file__).resolve().parent / "poseidon.mjs"
CLI_DIR = base.PQ_ACCOUNTS / "cli"

LEAF_TAG = short_string("PQEI_LEAF_V1")
ROOT_TAG = short_string("PQEI_ROOT_V1")
SWAP_USDC = 10 * USDC_UNIT
SESSION_CAP = 500 * USDC_UNIT
SESSION_SECS = 3600
BATCH_NS = (1, 4, 16, 64)
TRY_SIZES = (64, 32, 16, 8, 4)
ROOT_TTL = 590  # root expiry and leaf deadlines: within the envelope's 600 s
MODE_SWAPS = 5


def poseidon_many(inputs):
    proc = subprocess.run(["node", str(POSEIDON_HELPER), str(CLI_DIR)], input=json.dumps(
        {"inputs": [[hex(x) for x in row] for row in inputs]}), capture_output=True, text=True,
        timeout=120)
    if proc.returncode != 0:
        raise Failure(f"poseidon helper failed: {proc.stderr.strip()[:500]}")
    return [int(h, 16) for h in json.loads(proc.stdout)]


def amount_out_for(amount_in, reserve_in, reserve_out):
    fee_in = amount_in * 997
    return fee_in * reserve_out // (reserve_in * 1000 + fee_in)


def error_summary(text, limit=1200):
    """The readable lines of a CLI error, without the signed request it dumps."""
    keep = []
    skip_block = False
    for line in text.splitlines():
        s = line.strip()
        low = s.lower()
        if '"signature"' in low:
            skip_block = True
            continue
        if skip_block:
            if s.startswith("]"):
                skip_block = False
            continue
        if not s or "private" in low or (s.startswith('"0x') and len(s) < 80):
            continue
        keep.append(s)
    return "\n".join(keep)[-limit:]


class Tree:
    """A Mode B batch: intents, leaves, levels, root and the signed root message."""

    def __init__(self, ctx, n, reserves, now):
        eth_res, usdc_res = reserves
        self.n = n
        self.deadline = now + ROOT_TTL
        self.expiry = now + ROOT_TTL
        self.intents = []
        self.predicted_out = []
        for _ in range(n):
            out = amount_out_for(SWAP_USDC, usdc_res, eth_res)
            usdc_res += SWAP_USDC
            eth_res -= out
            self.predicted_out.append(out)
            # min_out at the 50 bps floor of the quote this leaf will see when it executes.
            self.intents.append({"pool": ctx["pool"], "token_in": ctx["usdc"], "token_out": ctx["eth"],
                                 "amount_in": SWAP_USDC, "min_out": out * 9950 // 10000,
                                 "deadline": self.deadline, "nonce": 0})
        self.ctx = ctx
        self.leaves = poseidon_many([self.leaf_input(i, it) for i, it in enumerate(self.intents)])
        size = 1
        while size < n:
            size *= 2
        level = self.leaves + [0] * (size - n)
        self.levels = [level]
        while len(level) > 1:
            level = poseidon_many([[level[i], level[i + 1]] for i in range(0, len(level), 2)])
            self.levels.append(level)
        self.root = level[0]
        self.message = poseidon_many([[ROOT_TAG, ctx["chain_id"], ctx["settlement_i"], ctx["agent_i"],
                                       self.root, n, self.expiry]])[0]

    def leaf_input(self, index, it):
        return [LEAF_TAG, self.ctx["chain_id"], self.ctx["settlement_i"], self.ctx["agent_i"], index,
                int(it["pool"], 16), int(it["token_in"], 16), int(it["token_out"], 16),
                *u256(it["amount_in"]), *u256(it["min_out"]), it["deadline"]]

    def proof(self, index):
        out = []
        idx = index
        for level in self.levels[:-1]:
            out.append(level[idx ^ 1])
            idx //= 2
        return out

    @staticmethod
    def intent_felts(it):
        return [int(it["pool"], 16), int(it["token_in"], 16), int(it["token_out"], 16),
                *u256(it["amount_in"]), *u256(it["min_out"]), it["deadline"], it["nonce"]]

    def batch_calldata(self, indices):
        cd = [self.ctx["agent_i"], self.root, len(indices)]
        for i in indices:
            p = self.proof(i)
            cd += [i, *self.intent_felts(self.intents[i]), len(p), *p]
        return cd

    def single_calldata(self, index, intent=None):
        p = self.proof(index)
        return [self.ctx["agent_i"], self.root, index,
                *self.intent_felts(intent or self.intents[index]), len(p), *p]


def sign_hash(key_file, message):
    out = extract_json(run_cli(["sign-hash", "--scheme", "falcon-512-poseidon", "--hash", hex(message)],
                               falcon_env(key_file)).stdout)
    return [int(str(x), 0) for x in out["signature"]]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(REPO / "results/devnet-sweep.json"))
    ap.add_argument("--csv", default=str(REPO / "results/sweep-summary.csv"))
    args = ap.parse_args()

    run = base.Run()
    devnet = sn = None
    problems = run.problems
    probes = {}
    exposure = {}
    falcon_root_checks = []
    versions, chain_id_s = {}, None
    started = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

    def expect(cond, msg):
        if not cond:
            problems.append(msg)
            log(f"  !! {msg}")

    try:
        versions = tool_versions()
        log("* starting starknet-devnet --seed 0")
        devnet = start_devnet()
        versions["devnet spec version"] = rpc("starknet_specVersion", [])
        chain_hex = rpc("starknet_chainId", [])
        chain_id_s = bytes.fromhex(chain_hex[2:]).decode()
        set_time(base.T_START)
        log(f"  devnet clock set to {base.T_START} (14 Dec 2026 12:00:00 UTC)")

        funder = rpc("devnet_getPredeployedAccounts", {})[0]
        sn = base.Sncast(funder, rpc("starknet_getClassHashAt", ["latest", funder["address"]]))
        funder_addr = funder["address"]
        del funder
        run.accounts["funder"] = {"scheme": "devnet predeployed (OZ, ECDSA)", "address": funder_addr}

        owner = run.falcon_quickstart("owner", KEYS / "owner.json")
        agent = run.falcon_quickstart("agent", KEYS / "agent.json")
        session_acct, session_env = run.ecdsa_account("session")
        solver, solver_env = run.ecdsa_account("solver")
        owner_s = {"scheme": "falcon-512-poseidon", "env": falcon_env(KEYS / "owner.json")}
        agent_s = {"scheme": "falcon-512-poseidon", "env": falcon_env(KEYS / "agent.json")}
        session_s = {"scheme": "ecdsa-stark", "env": session_env}
        solver_s = {"scheme": "ecdsa-stark", "env": solver_env}

        log("* declaring and deploying contracts (funder, sncast)")
        h = {n: sn.declare(n) for n in ("MockToken", "MiniAMM", "EnvelopeRegistry", "Settlement")}
        usdc = sn.deploy(h["MockToken"], [short_string("USDC"), short_string("USDC"), 6])
        eth = sn.deploy(h["MockToken"], [short_string("ETH"), short_string("ETH"), 18])
        pool = sn.deploy(h["MiniAMM"], [int(eth, 16), int(usdc, 16)])
        registry = sn.deploy(h["EnvelopeRegistry"], [])
        settlement = sn.deploy(h["Settlement"], [int(owner, 16), int(registry, 16)])
        run.contracts = {"USDC": usdc, "ETH": eth, "pool ETH/USDC": pool, "EnvelopeRegistry": registry,
                         "Settlement": settlement, "class_hashes": h}
        sn.invoke(eth, "mint", [int(funder_addr, 16), *u256(100 * E18)])
        sn.invoke(usdc, "mint", [int(funder_addr, 16), *u256(300_000 * USDC_UNIT)])
        sn.invoke(eth, "approve", [int(pool, 16), *u256(100 * E18)])
        sn.invoke(usdc, "approve", [int(pool, 16), *u256(300_000 * USDC_UNIT)])
        sn.invoke(pool, "add_liquidity", [*u256(100 * E18), *u256(300_000 * USDC_UNIT)])
        sn.invoke(usdc, "mint", [int(owner, 16), *u256(base.VAULT_USDC)])

        def tx(what, role, signer, account, to, entrypoint, calldata, expected="SUCCEEDED"):
            res = run.send(signer, account, to, entrypoint, calldata)
            row = run.record(what, role, expected, res)
            if expected == "SUCCEEDED":
                expect(row["execution_status"] == "SUCCEEDED", f"{what}: {row['execution_status']}")
            else:  # 'rejected: <reason>'
                reason = expected.split(": ", 1)[1]
                got = row.get("revert_reasons") or revert_reasons(row.get("revert_reason") or "")
                expect(row["execution_status"] in ("REJECTED_AT_ESTIMATE", "REVERTED") and got[:1] == [reason],
                       f"{what}: expected refusal '{reason}', got {row['execution_status']} {got}")
            return row

        log("* owner (Falcon) writes the envelope and funds the vault")
        a_i = int(agent, 16)
        params = [int(usdc, 16), *u256(base.C_TX), *u256(base.C_CUM), base.DAY, base.WINDOW_START,
                  base.MAX_SLIPPAGE_BPS, base.MAX_DEADLINE, base.WINDOW_START, base.WINDOW_END, *u256(base.THETA)]
        tx("setup: set_envelope", "owner", owner_s, owner, registry, "set_envelope", [a_i, *params])
        tx("setup: set_pool", "owner", owner_s, owner, registry, "set_pool", [a_i, int(pool, 16), 1])
        tx("setup: set_token USDC", "owner", owner_s, owner, registry, "set_token", [a_i, int(usdc, 16), 1])
        tx("setup: set_token ETH", "owner", owner_s, owner, registry, "set_token", [a_i, int(eth, 16), 1])
        tx("setup: set_settlement", "owner", owner_s, owner, registry, "set_settlement", [a_i, int(settlement, 16)])
        tx("setup: approve USDC", "owner", owner_s, owner, usdc, "approve", [int(settlement, 16), *u256(base.VAULT_USDC)])
        tx("setup: deposit USDC", "owner", owner_s, owner, settlement, "deposit", [int(usdc, 16), *u256(base.VAULT_USDC)])

        ctx = {"pool": pool, "usdc": usdc, "eth": eth, "chain_id": int(chain_hex, 16),
               "settlement_i": int(settlement, 16), "agent_i": a_i}
        st_i = int(settlement, 16)

        def reserves():
            r = sn.call(pool, "get_reserves")
            return r[0] + (r[1] << 128), r[2] + (r[3] << 128)

        def snapshot():
            return {"vault_usdc": call_u256(sn, usdc, "balance_of", [st_i]),
                    "vault_eth": call_u256(sn, eth, "balance_of", [st_i]),
                    "spent": call_u256(sn, registry, "spent_in_current_period", [a_i]),
                    "nonce": sn.call(settlement, "get_nonce", [a_i])[0],
                    "pending": sn.call(settlement, "pending_count")[0]}

        def expect_swaps(label, before, after, n_swaps, eth_out, nonce_delta):
            usdc_in = n_swaps * SWAP_USDC
            expect(after["vault_usdc"] == before["vault_usdc"] - usdc_in,
                   f"{label}: vault USDC {before['vault_usdc']} -> {after['vault_usdc']}, expected -{usdc_in}")
            expect(after["vault_eth"] == before["vault_eth"] + eth_out,
                   f"{label}: vault ETH +{after['vault_eth'] - before['vault_eth']}, expected +{eth_out}")
            expect(after["spent"] == before["spent"] + usdc_in,
                   f"{label}: ledger {before['spent']} -> {after['spent']}, expected +{usdc_in}")
            expect(after["nonce"] == before["nonce"] + nonce_delta,
                   f"{label}: agent nonce {before['nonce']} -> {after['nonce']}, expected +{nonce_delta}")
            expect(after["pending"] == before["pending"], f"{label}: pending count changed")

        def single_intent():
            """A Mode A / C intent: 10 USDC at the floor of the current quote, agent's nonce."""
            eth_res, usdc_res = reserves()
            out = amount_out_for(SWAP_USDC, usdc_res, eth_res)
            nonce = sn.call(settlement, "get_nonce", [a_i])[0]
            it = {"pool": pool, "token_in": usdc, "token_out": eth, "amount_in": SWAP_USDC,
                  "min_out": out * 9950 // 10000, "deadline": chain_time() + 300, "nonce": nonce}
            return Tree.intent_felts(it), out

        def leaves_used(tree, indices):
            return all(sn.call(settlement, "is_leaf_used", [tree.leaves[i]])[0] == 1 for i in indices)

        # ---- 1b. hash check: off-chain tree, real Falcon signature, on-chain verification ----
        log("* hash check: 4-leaf tree built off chain")
        check = Tree(ctx, 4, reserves(), chain_time())
        owner_sig = sign_hash(KEYS / "owner.json", check.message)
        tx("check: register_root signed by OWNER key", "solver", solver_s, solver, settlement, "register_root",
           [a_i, check.root, 4, check.expiry, len(owner_sig), *owner_sig], expected="rejected: B: signature")
        expect(sn.call(settlement, "get_root", [a_i, check.root])[0] == 0, "check: root registered after a bad signature")
        agent_sig = sign_hash(KEYS / "agent.json", check.message)
        row = tx("check: register_root (4 leaves)", "solver", solver_s, solver, settlement, "register_root",
                 [a_i, check.root, 4, check.expiry, len(agent_sig), *agent_sig])
        info = sn.call(settlement, "get_root", [a_i, check.root])
        falcon_root_checks.append({"n": 4, "tx": row["tx_hash"], "status": row["execution_status"],
                                   "registered": info == [4, check.expiry]})
        expect(info == [4, check.expiry], f"check: get_root {info}, expected [4, {check.expiry}]")
        tampered = dict(check.intents[1], amount_in=check.intents[1]["amount_in"] + 1)
        tx("check: submit_from_root tampered leaf 1", "solver", solver_s, solver, settlement, "submit_from_root",
           check.single_calldata(1, tampered), expected="rejected: B: proof")
        before = snapshot()
        tx("check: submit_from_root leaf 0", "solver", solver_s, solver, settlement, "submit_from_root",
           check.single_calldata(0))
        expect_swaps("check leaf 0", before, snapshot(), 1, check.predicted_out[0], 0)
        expect(leaves_used(check, [0]) and not leaves_used(check, [1]), "check: used-leaf map wrong")
        log("  off-chain leaves, tree and root message match the contract")

        # ---- a. Mode A ----
        log("* Mode A: 5 swaps from the Falcon agent")
        for k in range(MODE_SWAPS):
            before = snapshot()
            cd, out = single_intent()
            tx(f"A: submit_intent #{k + 1}", "agent", agent_s, agent, settlement, "submit_intent", cd)
            expect_swaps(f"A #{k + 1}", before, snapshot(), 1, out, 1)

        # ---- b. Mode C ----
        log("* Mode C: one-hour session, 500 USDC cap, 5 swaps from the ECDSA session account")
        exposure["before_session"] = call_u256(sn, registry, "quantum_exposure", [a_i])
        expires = chain_time() + SESSION_SECS
        tx("C: set_session (1 h, 500 USDC)", "owner", owner_s, owner, registry, "set_session",
           [a_i, int(session_acct, 16), expires, *u256(SESSION_CAP)])
        exposure["after_set_session"] = call_u256(sn, registry, "quantum_exposure", [a_i])
        expect(exposure["before_session"] == 0, f"exposure before session {exposure['before_session']}")
        expect(exposure["after_set_session"] == SESSION_CAP, f"exposure after set {exposure['after_set_session']}")
        for k in range(MODE_SWAPS):
            before = snapshot()
            cd, out = single_intent()
            tx(f"C: submit_intent #{k + 1} (session)", "session", session_s, session_acct, settlement,
               "submit_intent", cd)
            expect_swaps(f"C #{k + 1}", before, snapshot(), 1, out, 1)
        sess = sn.call(registry, "get_session", [a_i])  # account, expires_at, cap lo/hi, spent lo/hi
        expect(sess[4] + (sess[5] << 128) == MODE_SWAPS * SWAP_USDC, f"session spent {sess[4]}")
        exposure["after_session_swaps"] = call_u256(sn, registry, "quantum_exposure", [a_i])
        expect(exposure["after_session_swaps"] == SESSION_CAP - MODE_SWAPS * SWAP_USDC,
               f"exposure after swaps {exposure['after_session_swaps']}")

        # ---- c. Mode B sweep ----
        for n in BATCH_NS:
            log(f"* Mode B: N = {n}")
            tree = Tree(ctx, n, reserves(), chain_time())
            sig = sign_hash(KEYS / "agent.json", tree.message)
            row = tx(f"B N={n}: register_root", "solver", solver_s, solver, settlement, "register_root",
                     [a_i, tree.root, n, tree.expiry, len(sig), *sig])
            info = sn.call(settlement, "get_root", [a_i, tree.root])
            falcon_root_checks.append({"n": n, "tx": row["tx_hash"], "status": row["execution_status"],
                                       "registered": info == [n, tree.expiry]})
            expect(info == [n, tree.expiry], f"B N={n}: get_root {info}")

            remaining = list(range(n))
            sizes = [s for s in TRY_SIZES if s <= n] or [n]
            chosen = None
            probes[n] = []
            for size in sizes:
                chunk = remaining[:size]
                before = snapshot()
                proc = run_cli(["execute", "--scheme", "ecdsa-stark", "--account", solver, "--to", settlement,
                                "--entrypoint", "submit_batch", "--calldata", *hexs(tree.batch_calldata(chunk))],
                               solver_s["env"], check=False)
                if proc.returncode != 0:
                    err = error_summary(proc.stdout + proc.stderr)
                    probes[n].append({"size": size, "fits": False, "error": err})
                    log(f"  batch of {size} did not go through in one transaction:\n    "
                        + err.replace("\n", "\n    ")[:1500])
                    expect(snapshot() == before, f"B N={n}: state changed after a failed batch of {size}")
                    continue
                txh = extract_json(proc.stdout)["transactionHash"]
                res = {"landed": True, "tx_hash": txh, **receipt_stats(wait_receipt(txh))}
                r = run.record(f"B N={n}: submit_batch {size} items (leaves {chunk[0]}-{chunk[-1]})", "solver",
                               "SUCCEEDED", res, {"batch_items": size, "batch_n": n})
                probes[n].append({"size": size, "fits": r["execution_status"] == "SUCCEEDED",
                                  "tx": txh, "l2_gas": r["l2_gas"]})
                if r["execution_status"] != "SUCCEEDED":
                    expect(False, f"B N={n}: batch of {size} landed {r['execution_status']} {r.get('revert_reason')}")
                    continue
                expect_swaps(f"B N={n} batch {size}", before, snapshot(), size,
                             sum(tree.predicted_out[i] for i in chunk), 0)
                expect(leaves_used(tree, chunk), f"B N={n}: leaves {chunk[0]}-{chunk[-1]} not all used")
                chosen = size
                remaining = remaining[size:]
                break
            if chosen is None:
                raise Failure(f"Mode B N={n}: no batch size in {sizes} went through")
            while remaining:
                chunk = remaining[:chosen]
                before = snapshot()
                row = tx(f"B N={n}: submit_batch {len(chunk)} items (leaves {chunk[0]}-{chunk[-1]})", "solver",
                         solver_s, solver, settlement, "submit_batch", tree.batch_calldata(chunk))
                row.update({"batch_items": len(chunk), "batch_n": n})
                expect_swaps(f"B N={n} batch {chunk[0]}-{chunk[-1]}", before, snapshot(), len(chunk),
                             sum(tree.predicted_out[i] for i in chunk), 0)
                expect(leaves_used(tree, chunk), f"B N={n}: leaves {chunk[0]}-{chunk[-1]} not all used")
                remaining = remaining[len(chunk):]
            exposure[f"after_mode_b_{n}"] = call_u256(sn, registry, "quantum_exposure", [a_i])

        final = snapshot()
        expected_spent = (1 + 2 * MODE_SWAPS + sum(BATCH_NS)) * SWAP_USDC
        expect(final["spent"] == expected_spent, f"final ledger {final['spent']}, expected {expected_spent}")
        expect(final["nonce"] == 2 * MODE_SWAPS, f"final agent nonce {final['nonce']}, expected {2 * MODE_SWAPS}")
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

    # ---- 3. analysis ----
    steps = run.steps

    def gas(prefix):
        return [s["l2_gas"] for s in steps if s["step"].startswith(prefix) and s["l2_gas"] is not None]

    summary = []
    analysis = {}
    a = gas("A: submit_intent")
    c = gas("C: submit_intent")
    if len(a) == MODE_SWAPS and len(c) == MODE_SWAPS:
        a_mean = sum(a) / len(a)
        c_mean = sum(c) / len(c)
        set_session = gas("C: set_session")[0]
        summary.append({"mode": "A", "batch_size": 1, "l2_gas_per_swap": round(a_mean), "one_time_l2_gas": 0,
                        "exposed_usdc": 0})
        summary.append({"mode": "C", "batch_size": 1, "l2_gas_per_swap": round(c_mean),
                        "one_time_l2_gas": set_session,
                        "exposed_usdc": exposure.get("after_set_session", 0) / USDC_UNIT})
        b_rows = {}
        for n in BATCH_NS:
            reg = gas(f"B N={n}: register_root")
            sub = gas(f"B N={n}: submit_batch")
            if not reg or not sub:
                continue
            b_rows[n] = {"register_root": reg[0], "submit_batch_total": sum(sub), "batches": len(sub),
                         "per_swap_total": (reg[0] + sum(sub)) / n, "root_share_per_swap": reg[0] / n,
                         "submit_per_swap": sum(sub) / n}
            summary.append({"mode": "B", "batch_size": n, "l2_gas_per_swap": round(b_rows[n]["per_swap_total"]),
                            "one_time_l2_gas": reg[0], "exposed_usdc": 0})
        break_even = next((n for n in BATCH_NS if n in b_rows and b_rows[n]["per_swap_total"] < a_mean), None)
        analysis = {"mode_a_mean": a_mean, "mode_c_mean": c_mean, "mode_c_set_session": set_session,
                    "mode_b": b_rows, "break_even_n": break_even,
                    "mode_b_64_vs_c": (b_rows[64]["per_swap_total"] / c_mean) if 64 in b_rows else None,
                    "mode_b_64_minus_c": (b_rows[64]["per_swap_total"] - c_mean) if 64 in b_rows else None}
    largest_fit = {n: max((p["size"] for p in probes[n] if p.get("fits")), default=None) for n in probes}

    ok = not problems
    result = {"ok": ok, "started_utc": started, "rpc": RPC, "chain_id": chain_id_s, "versions": versions,
              "accounts": run.accounts, "contracts": run.contracts, "swap_usdc": SWAP_USDC / USDC_UNIT,
              "session": {"cap_usdc": SESSION_CAP / USDC_UNIT, "secs": SESSION_SECS},
              "falcon_register_root_checks": falcon_root_checks, "batch_probes": probes,
              "largest_batch_in_one_tx": largest_fit, "quantum_exposure_usdc_units": exposure,
              "summary": summary, "analysis": analysis, "steps": steps, "problems": problems}
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(result, indent=2) + "\n")
    with open(args.csv, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["mode", "batch_size", "l2_gas_per_swap", "one_time_l2_gas", "exposed_usdc"])
        w.writeheader()
        w.writerows(summary)
    log(f"* wrote {out.relative_to(REPO)} and {Path(args.csv).relative_to(REPO)}")
    for row in summary:
        log(f"  {row}")
    if analysis:
        log(f"  break-even N: {analysis['break_even_n']}; B(64)/C per swap: {analysis['mode_b_64_vs_c']}")
    log(f"  largest batch in one tx: {largest_fit}")
    if not ok:
        log("FAILED:\n  " + "\n  ".join(problems))
        sys.exit(1)
    log("* all expected outcomes matched")


if __name__ == "__main__":
    main()
