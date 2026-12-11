#!/usr/bin/env python3
"""Run the Mode A envelope contracts on a LOCAL starknet-devnet with Falcon-512 accounts.

Standard library only. Re-runnable: it starts its own fresh devnet (seed 0) on port 5050 and
stops it at the end. Local only: no real or testnet funds.

Who signs what:
- Owner and agent are Falcon-512 (Poseidon) accounts deployed with the OpenZeppelin
  pq-accounts CLI `quickstart`; every transaction they send goes through the CLI `execute`
  with PQ_FALCON_KEY set to keys/owner.json or keys/agent.json for that call only.
- An ECDSA-STARK comparison agent (the same OZ account component, ecdsa_stark verifier) is
  deployed with the CLI's declare / constructor-calldata / deploy-account commands. Its
  throwaway private key is generated here in memory, passed only through PQ_PRIVATE_KEY in
  the child's environment, and never written anywhere.
- The contracts are declared, deployed and seeded with `sncast`, paid by devnet predeployed
  account 0. Its key is read from the devnet RPC into memory and handed to sncast as an
  in-memory accounts file (memfd), never written to disk.

The pq-accounts CLI estimates the fee (with validation) before sending and offers no way to
set resource bounds by hand, so an intent that would revert is refused at fee estimation and
never reaches the chain: no transaction, no fee. The script records that refusal and its
reason; if a transaction does land reverted, its receipt and fee are recorded instead.

Never prints private keys, key files or signatures.

Usage (inside WSL, from the repository root):
    python3 scripts/devnet_mode_a.py [--out results/devnet-mode-a.json]
"""

import argparse
import json
import os
import re
import secrets
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CONTRACTS = REPO / "contracts"
KEYS = REPO / "keys"
HOME = Path.home()
PQ_ACCOUNTS = Path(os.environ.get("PQ_ACCOUNTS_DIR", HOME / "pq/cairo-pq-verifiers/pq-accounts"))
FALCON_PY = Path(os.environ.get("PQ_FALCON_PY_DIR", HOME / "pq/falcon.py"))
CLI = PQ_ACCOUNTS / "cli/dist/index.js"
PQ_PYTHON = PQ_ACCOUNTS / ".venv/bin/python3"

HOST, PORT = "127.0.0.1", 5050
RPC = f"http://{HOST}:{PORT}/rpc"
DEVNET_LOG = HOME / "pq/devnet-mode-a.log"

# Envelope, identical to the snforge tests.
USDC_UNIT = 10**6
E18 = 10**18
WINDOW_START = 1797206400  # 14 Dec 2026 00:00:00 UTC
WINDOW_END = 1797897599  # 21 Dec 2026 23:59:59 UTC
DAY = 86400
T_START = 1797249600  # 14 Dec 2026 12:00:00 UTC
T_AFTER_WINDOW = 1797940800  # 22 Dec 2026 12:00:00 UTC
C_TX = 500 * USDC_UNIT
C_CUM = 2_000 * USDC_UNIT
THETA = 400 * USDC_UNIT
MAX_SLIPPAGE_BPS = 50
MAX_DEADLINE = 600
DEADLINE_AHEAD = 300
VAULT_USDC = 10_000 * USDC_UNIT

# STARK curve order, for the throwaway ECDSA key.
STARK_ORDER = 0x0800000000000010FFFFFFFFFFFFFFFFB781126DCAE7B2321E66A241ADC64D2F
PREFUND_FRI = 1000 * E18


class Failure(Exception):
    """An expected outcome differed, or a tool call failed."""


def log(msg):
    print(msg, flush=True)


def short_string(s):
    return int.from_bytes(s.encode("ascii"), "big")


def u256(v):
    return [v & ((1 << 128) - 1), v >> 128]


def hexs(values):
    return [hex(v) if isinstance(v, int) else v for v in values]


# ---- JSON-RPC ---------------------------------------------------------------------------

def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(RPC, body, {"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.load(resp)
    if "error" in data:
        raise Failure(f"{method} failed: {data['error']}")
    return data["result"]


def wait_receipt(tx_hash, timeout=120):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            return rpc("starknet_getTransactionReceipt", [tx_hash])
        except Failure as e:
            if "not found" not in str(e).lower() and "29" not in str(e):
                raise
        time.sleep(0.5)
    raise Failure(f"no receipt for {tx_hash}")


def receipt_stats(receipt):
    res = receipt.get("execution_resources", {})
    return {
        "execution_status": receipt.get("execution_status"),
        "revert_reason": receipt.get("revert_reason"),
        "l2_gas": res.get("l2_gas"),
        "l1_gas": res.get("l1_gas"),
        "l1_data_gas": res.get("l1_data_gas"),
        "fee": int(receipt["actual_fee"]["amount"], 16),
        "fee_unit": receipt["actual_fee"]["unit"],
        "block_number": receipt.get("block_number"),
    }


def chain_time():
    return rpc("starknet_getBlockWithTxHashes", ["latest"])["timestamp"]


def set_time(ts):
    rpc("devnet_setTime", {"time": ts, "generate_block": True})


# ---- devnet process ---------------------------------------------------------------------

def port_open():
    with socket.socket() as s:
        s.settimeout(0.5)
        return s.connect_ex((HOST, PORT)) == 0


def start_devnet():
    if port_open():
        raise Failure(f"port {PORT} is already in use; stop the other devnet first")
    logf = open(DEVNET_LOG, "w")
    proc = subprocess.Popen(
        ["starknet-devnet", "--seed", "0", "--host", HOST, "--port", str(PORT)],
        stdout=logf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, start_new_session=True,
    )
    for _ in range(60):
        try:
            with urllib.request.urlopen(f"http://{HOST}:{PORT}/is_alive", timeout=1):
                return proc
        except (urllib.error.URLError, ConnectionError, OSError):
            if proc.poll() is not None:
                raise Failure(f"devnet exited early, see {DEVNET_LOG}")
            time.sleep(1)
    raise Failure("devnet did not answer within 60 s")


def stop_devnet(proc):
    if proc is None:
        return False
    if proc.poll() is None:
        os.killpg(proc.pid, signal.SIGTERM)
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait(timeout=5)
    for _ in range(20):
        if not port_open():
            return True
        time.sleep(0.5)
    return False


# ---- external tools ---------------------------------------------------------------------

def clean_env(extra=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("PQ_")}
    env["PQ_RPC"] = RPC
    env.update(extra or {})
    return env


def extract_json(text):
    """The first JSON object in CLI output (which may have log lines around it)."""
    dec = json.JSONDecoder()
    for m in re.finditer(r"^\{", text, re.M):
        try:
            obj, _ = dec.raw_decode(text[m.start():])
            return obj
        except json.JSONDecodeError:
            continue
    raise Failure("no JSON object in CLI output")


REASON_RE = re.compile(r"\('([^']*)'\)")


def revert_reasons(text):
    """Short-string panic reasons in an error trace, e.g. ('c_tx'), minus wrapper markers."""
    return [r for r in REASON_RE.findall(text) if r not in ("ENTRYPOINT_FAILED", "")]


def run_cli(args, env_extra, check=True):
    proc = subprocess.run(
        ["node", str(CLI), *args], cwd=PQ_ACCOUNTS, env=clean_env(env_extra),
        capture_output=True, text=True, timeout=900,
    )
    if check and proc.returncode != 0:
        # The error text may contain the signed request; print only the reasons.
        raise Failure(f"pq-accounts {args[0]} failed (exit {proc.returncode}); "
                      f"reasons: {revert_reasons(proc.stdout + proc.stderr)}; "
                      f"first line: {(proc.stderr or proc.stdout).strip().splitlines()[:1]}")
    return proc


def falcon_env(key_file):
    return {"PQ_FALCON_PY": str(FALCON_PY), "PQ_PYTHON": str(PQ_PYTHON), "PQ_FALCON_KEY": str(key_file)}


class Sncast:
    """sncast with the funder's accounts file held in an anonymous in-memory file (memfd)."""

    def __init__(self, funder, class_hash):
        doc = {"alpha-sepolia": {"funder": {
            "address": funder["address"], "private_key": funder["private_key"],
            "public_key": funder["public_key"], "class_hash": class_hash,
            "deployed": True, "legacy": False, "salt": "0x0", "type": "open_zeppelin",
        }}}
        self.fd = os.memfd_create("sncast-accounts")
        os.write(self.fd, json.dumps(doc).encode())
        del doc

    def close(self):
        os.close(self.fd)

    def run(self, args, cwd=CONTRACTS, account=True):
        base = ["sncast", "--json"]
        if account:
            base += ["--accounts-file", f"/dev/fd/{self.fd}", "--account", "funder"]
        proc = subprocess.run(base + args, cwd=cwd, capture_output=True, text=True,
                              pass_fds=(self.fd,) if account else (), timeout=900)
        if proc.returncode != 0:
            msg = "\n".join(l for l in (proc.stdout + proc.stderr).splitlines()
                            if "private" not in l.lower())
            raise Failure(f"sncast {args[0]} failed: {msg[-1500:]}")
        objs = [json.loads(l) for l in proc.stdout.splitlines() if l.startswith("{")]
        return objs[-1] if objs else {}

    def declare(self, name):
        out = self.run(["declare", "--url", RPC, "--contract-name", name])
        wait_receipt(out["transaction_hash"])
        return out["class_hash"]

    def deploy(self, class_hash, calldata):
        cc = ["--constructor-calldata", *hexs(calldata)] if calldata else []
        out = self.run(["deploy", "--url", RPC, "--class-hash", class_hash, *cc])
        r = wait_receipt(out["transaction_hash"])
        if r["execution_status"] != "SUCCEEDED":
            raise Failure(f"deploy reverted: {r.get('revert_reason')}")
        return out["contract_address"]

    def invoke(self, contract, function, calldata):
        out = self.run(["invoke", "--url", RPC, "--contract-address", contract,
                        "--function", function, "--calldata", *hexs(calldata)])
        r = wait_receipt(out["transaction_hash"])
        if r["execution_status"] != "SUCCEEDED":
            raise Failure(f"{function} reverted: {r.get('revert_reason')}")
        return out["transaction_hash"]

    def call(self, contract, function, calldata=()):
        cd = ["--calldata", *hexs(calldata)] if calldata else []
        out = self.run(["call", "--url", RPC, "--contract-address", contract,
                        "--function", function, *cd], account=False)
        return [int(x, 16) for x in out["response_raw"]]


def call_u256(sn, contract, function, calldata=()):
    lo, hi = sn.call(contract, function, calldata)[:2]
    return lo + (hi << 128)


def tool_versions():
    def first_line(cmd):
        return subprocess.run(cmd, capture_output=True, text=True).stdout.strip().splitlines()[0]
    return {
        "starknet-devnet": first_line(["starknet-devnet", "--version"]),
        "scarb": first_line(["scarb", "--version"]),
        "snforge": first_line(["snforge", "--version"]),
        "sncast": first_line(["sncast", "--version"]),
        "node": first_line(["node", "--version"]),
        "python": sys.version.split()[0],
        "cairo-pq-verifiers commit": first_line(["git", "-C", str(PQ_ACCOUNTS.parent), "rev-parse", "HEAD"]),
        "falcon.py commit": first_line(["git", "-C", str(FALCON_PY), "rev-parse", "HEAD"]),
    }


# ---- the run ----------------------------------------------------------------------------

class Run:
    def __init__(self):
        self.steps = []
        self.accounts = {}
        self.contracts = {}
        self.problems = []

    # -- accounts --

    def falcon_quickstart(self, role, key_file):
        log(f"* deploying {role} Falcon-512 Poseidon account (quickstart)")
        proc = run_cli(["quickstart", "--scheme", "falcon-512-poseidon"], falcon_env(key_file))
        out = extract_json(proc.stdout)
        if out.get("usedDemoKey"):
            raise Failure(f"{role} quickstart used the demo key instead of {key_file.name}")
        self.accounts[role] = {
            "scheme": "falcon-512-poseidon", "contract": out["contract"], "class_hash": out["classHash"],
            "address": out["address"], "key_file": f"keys/{key_file.name}",
            "deploy": out["deploy"], "quickstart_transfer": out["transfer"],
        }
        return out["address"]

    def ecdsa_account(self, role):
        log(f"* deploying {role} ECDSA-STARK account (throwaway in-memory key)")
        key = hex(secrets.randbelow(STARK_ORDER - 1) + 1)
        env = {"PQ_PRIVATE_KEY": key}
        declared = extract_json(run_cli(["declare", "--scheme", "ecdsa-stark"], {}).stdout)
        salt = hex(secrets.randbelow(1 << 250))
        cc = extract_json(run_cli(["constructor-calldata", "--scheme", "ecdsa-stark",
                                   "--class-hash", declared["classHash"], "--salt", salt], env).stdout)
        address = cc["address"]
        rpc("devnet_mint", {"address": address, "amount": PREFUND_FRI, "unit": "FRI"})
        dep = extract_json(run_cli(["deploy-account", "--scheme", "ecdsa-stark",
                                    "--class-hash", declared["classHash"], "--address-salt", salt], env).stdout)
        stats = receipt_stats(wait_receipt(dep["transactionHash"]))
        if stats["execution_status"] != "SUCCEEDED":
            raise Failure(f"ECDSA deploy-account reverted: {stats['revert_reason']}")
        self.accounts[role] = {
            "scheme": "ecdsa-stark", "contract": declared["contractName"], "class_hash": declared["classHash"],
            "address": address, "key_file": None,
            "deploy": {"transactionHash": dep["transactionHash"], "l2Gas": str(stats["l2_gas"]),
                       "feeFri": str(stats["fee"])},
        }
        return address, env

    # -- transactions --

    def send(self, signer_env, account, to, entrypoint, calldata):
        """Send one invoke through the pq-accounts CLI. Returns a result dict: either a landed
        transaction (receipt stats) or a refusal at fee estimation (reasons, no hash, no fee)."""
        proc = run_cli(["execute", "--scheme", signer_env["scheme"], "--account", account, "--to", to,
                        "--entrypoint", entrypoint, "--calldata", *hexs(calldata)],
                       signer_env["env"], check=False)
        if proc.returncode == 0:
            tx = extract_json(proc.stdout)["transactionHash"]
            return {"landed": True, "tx_hash": tx, **receipt_stats(wait_receipt(tx))}
        text = proc.stdout + proc.stderr
        if "estimateFee" not in text and "estimate" not in text.lower():
            raise Failure(f"execute failed outside fee estimation: {revert_reasons(text)} "
                          f"{text.strip().splitlines()[:1]}")
        return {"landed": False, "tx_hash": None, "execution_status": "REJECTED_AT_ESTIMATE",
                "revert_reasons": revert_reasons(text), "l2_gas": None, "fee": 0, "fee_unit": "FRI"}

    def record(self, step, signer_role, expected, result, extra=None):
        acct = self.accounts[signer_role]
        row = {"step": step, "signer": signer_role, "scheme": acct["scheme"], "expected": expected,
               **result, **(extra or {})}
        self.steps.append(row)
        status = row["execution_status"]
        reason = row.get("revert_reason") or ",".join(row.get("revert_reasons", [])) or "-"
        log(f"  {step:<28} {signer_role:<12} {status:<22} reason={reason:<14} "
            f"l2_gas={row['l2_gas']} fee={row['fee']}")
        return row


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(REPO / "results/devnet-mode-a.json"))
    args = ap.parse_args()

    for p in (CLI, PQ_PYTHON, FALCON_PY, KEYS / "owner.json", KEYS / "agent.json"):
        if not p.exists():
            sys.exit(f"missing {p}")

    run = Run()
    devnet = None
    sn = None
    ok = False
    started = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    try:
        versions = tool_versions()
        # a. devnet and clock
        log("* starting starknet-devnet --seed 0")
        devnet = start_devnet()
        versions["devnet spec version"] = rpc("starknet_specVersion", [])
        chain_id = bytes.fromhex(rpc("starknet_chainId", [])[2:]).decode()
        set_time(T_START)
        log(f"  devnet clock set to {T_START} (14 Dec 2026 12:00:00 UTC), chain time {chain_time()}")

        funder = rpc("devnet_getPredeployedAccounts", {})[0]
        funder_class = rpc("starknet_getClassHashAt", ["latest", funder["address"]])
        sn = Sncast(funder, funder_class)
        funder_addr = funder["address"]
        del funder  # the key now lives only in the memfd
        run.accounts["funder"] = {"scheme": "devnet predeployed (OZ, ECDSA)", "address": funder_addr}

        # b. accounts
        owner = run.falcon_quickstart("owner", KEYS / "owner.json")
        agent = run.falcon_quickstart("agent", KEYS / "agent.json")
        ecdsa_agent, ecdsa_env = run.ecdsa_account("ecdsa_agent")
        owner_s = {"scheme": "falcon-512-poseidon", "env": falcon_env(KEYS / "owner.json")}
        agent_s = {"scheme": "falcon-512-poseidon", "env": falcon_env(KEYS / "agent.json")}
        ecdsa_s = {"scheme": "ecdsa-stark", "env": ecdsa_env}

        # c. contracts, paid by the funder through sncast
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
            sn.invoke(eth, "mint", [int(funder_addr, 16), *u256(100 * E18)])
            sn.invoke(usdc, "mint", [int(funder_addr, 16), *u256(300_000 * USDC_UNIT)])
            sn.invoke(eth, "approve", [int(p, 16), *u256(100 * E18)])
            sn.invoke(usdc, "approve", [int(p, 16), *u256(300_000 * USDC_UNIT)])
            sn.invoke(p, "add_liquidity", [*u256(100 * E18), *u256(300_000 * USDC_UNIT)])
        reserves = sn.call(pool, "get_reserves")
        log(f"  pool reserves ETH={reserves[0] + (reserves[1] << 128)} USDC={reserves[2] + (reserves[3] << 128)}")
        sn.invoke(usdc, "mint", [int(owner, 16), *u256(VAULT_USDC)])

        # d. the owner writes both envelopes, links Settlement and funds the vault
        log("* owner (Falcon) writes the envelopes and funds the vault")
        params = [int(usdc, 16), *u256(C_TX), *u256(C_CUM), DAY, WINDOW_START, MAX_SLIPPAGE_BPS,
                  MAX_DEADLINE, WINDOW_START, WINDOW_END, *u256(THETA)]

        def owner_tx(step, to, entrypoint, calldata):
            r = run.record(step, "owner", "executed", run.send(owner_s, owner, to, entrypoint, calldata))
            if r["execution_status"] != "SUCCEEDED":
                raise Failure(f"owner setup step {step} did not succeed")

        for who, addr in (("agent", agent), ("ecdsa_agent", ecdsa_agent)):
            a = int(addr, 16)
            owner_tx(f"setup: set_envelope({who})", registry, "set_envelope", [a, *params])
            owner_tx(f"setup: set_pool({who})", registry, "set_pool", [a, int(pool, 16), 1])
            owner_tx(f"setup: set_token USDC({who})", registry, "set_token", [a, int(usdc, 16), 1])
            owner_tx(f"setup: set_token ETH({who})", registry, "set_token", [a, int(eth, 16), 1])
            owner_tx(f"setup: set_settlement({who})", registry, "set_settlement", [a, int(settlement, 16)])
        owner_tx("setup: approve USDC", usdc, "approve", [int(settlement, 16), *u256(VAULT_USDC)])
        owner_tx("setup: deposit USDC", settlement, "deposit", [int(usdc, 16), *u256(VAULT_USDC)])
        vault = call_u256(sn, usdc, "balance_of", [int(settlement, 16)])
        if vault != VAULT_USDC:
            raise Failure(f"vault holds {vault}, expected {VAULT_USDC}")

        # helpers for agent intents
        def state(agent_addr):
            a = int(agent_addr, 16)
            return {"nonce": sn.call(settlement, "get_nonce", [a])[0],
                    "spent": call_u256(sn, registry, "spent_in_current_period", [a]),
                    "pending": sn.call(settlement, "pending_count")[0]}

        def intent(agent_addr, via_pool, usdc_in):
            q = call_u256(sn, via_pool, "get_amount_out", [int(usdc, 16), *u256(usdc_in)])
            min_out = q * (10000 - MAX_SLIPPAGE_BPS) // 10000
            nonce = sn.call(settlement, "get_nonce", [int(agent_addr, 16)])[0]
            deadline = chain_time() + DEADLINE_AHEAD
            return [int(via_pool, 16), int(usdc, 16), int(eth, 16), *u256(usdc_in), *u256(min_out),
                    deadline, nonce]

        def check(row, expected, before, after, value):
            """Checks the outcome against chain state; records a problem if it differs."""
            got = row["execution_status"]
            if expected == "executed":
                good = (got == "SUCCEEDED" and after["nonce"] == before["nonce"] + 1
                        and after["spent"] == before["spent"] + value and after["pending"] == before["pending"])
            elif expected == "approved":
                # The nonce was consumed when the intent was stored as pending; approval only
                # executes it and adds its value to the ledger.
                good = (got == "SUCCEEDED" and after["nonce"] == before["nonce"]
                        and after["spent"] == before["spent"] + value and after["pending"] == before["pending"])
            elif expected == "pending":
                good = (got == "SUCCEEDED" and after["nonce"] == before["nonce"] + 1
                        and after["spent"] == before["spent"] and after["pending"] == before["pending"] + 1)
            else:  # "reverted: <reason>"
                reason = expected.split(": ", 1)[1]
                reasons = row.get("revert_reasons") or revert_reasons(row.get("revert_reason") or "")
                landed_revert = got == "REVERTED"
                good = ((got == "REJECTED_AT_ESTIMATE" or landed_revert) and reasons[:1] == [reason]
                        and after["nonce"] == before["nonce"] and after["spent"] == before["spent"]
                        and after["pending"] == before["pending"])
            row["state_before"], row["state_after"] = before, after
            row["outcome_ok"] = good
            if not good:
                run.problems.append(f"{row['step']}: expected {expected}, got {got} "
                                    f"{row.get('revert_reasons') or row.get('revert_reason')} {before} -> {after}")
                log(f"  !! {run.problems[-1]}")

        def agent_buy(step, signer_role, signer, agent_addr, via_pool, usdc_in, expected, value=None):
            before = state(agent_addr)
            res = run.send(signer, agent_addr, settlement, "submit_intent", intent(agent_addr, via_pool, usdc_in))
            row = run.record(step, signer_role, expected, res, {"usdc_in": usdc_in})
            check(row, expected, before, state(agent_addr), usdc_in if value is None else value)
            return row

        # e/f. scenarios
        log("* scenarios")
        agent_buy("control (200 USDC)", "agent", agent_s, agent, pool, 200 * USDC_UNIT, "executed")
        agent_buy("control (200 USDC)", "ecdsa_agent", ecdsa_s, ecdsa_agent, pool, 200 * USDC_UNIT, "executed")
        agent_buy("c_tx (501 USDC)", "agent", agent_s, agent, pool, 501 * USDC_UNIT, "reverted: c_tx")

        row = agent_buy("theta (450 USDC) submit", "agent", agent_s, agent, pool, 450 * USDC_UNIT, "pending")
        pending_id = row["state_after"]["pending"]
        before = state(agent)
        res = run.send(owner_s, owner, settlement, "approve_pending", [pending_id])
        row = run.record(f"theta approve_pending({pending_id})", "owner", "approved", res)
        check(row, "approved", before, state(agent), 450 * USDC_UNIT)
        status = sn.call(settlement, "get_pending", [pending_id])[-1]  # PendingIntent.status
        row["pending_status_after"] = status
        if status != 2:  # PENDING_EXECUTED
            run.problems.append(f"pending {pending_id} status {status} after approval, expected 2 (executed)")

        n = 0
        while True:
            n += 1
            spent = state(agent)["spent"]
            expected = "executed" if spent + 380 * USDC_UNIT <= C_CUM else "reverted: c_cum"
            row = agent_buy(f"c_cum buy #{n} (380 USDC)", "agent", agent_s, agent, pool, 380 * USDC_UNIT,
                            expected)
            if expected != "executed" or not row["outcome_ok"] or n >= 10:
                break
        if n != 4:
            run.problems.append(f"c_cum: expected the 4th 380 USDC buy to be refused, stopped at #{n}")

        # M runs before W: after the clock moves past valid_until, every intent fails W first.
        agent_buy("M (unlisted pool, 200 USDC)", "agent", agent_s, agent, pool2, 200 * USDC_UNIT, "reverted: M: pool")

        set_time(T_AFTER_WINDOW)
        log(f"  devnet clock set to {T_AFTER_WINDOW} (22 Dec 2026 12:00:00 UTC)")
        agent_buy("W (22 Dec, 100 USDC)", "agent", agent_s, agent, pool, 100 * USDC_UNIT, "reverted: W: window")

        ok = not run.problems
    except Failure as e:
        run.problems.append(f"fatal: {e}")
        log(f"FATAL: {e}")
        versions = locals().get("versions", {})
        chain_id = locals().get("chain_id")
    finally:
        if sn is not None:
            sn.close()
        # g. stop the devnet
        port_free = stop_devnet(devnet)
        log(f"* devnet stopped; port {PORT} free: {port_free}")
        if not port_free:
            run.problems.append(f"port {PORT} still in use after stopping devnet")
            ok = False

    falcon = next((s for s in run.steps if s["step"] == "control (200 USDC)" and s["signer"] == "agent"), None)
    ecdsa = next((s for s in run.steps if s["step"] == "control (200 USDC)" and s["signer"] == "ecdsa_agent"), None)
    comparison = None
    if falcon and ecdsa and falcon["l2_gas"] is not None and ecdsa["l2_gas"] is not None:
        comparison = {"falcon_control_l2_gas": falcon["l2_gas"], "ecdsa_control_l2_gas": ecdsa["l2_gas"],
                      "difference_l2_gas": falcon["l2_gas"] - ecdsa["l2_gas"],
                      "falcon_control_fee_fri": falcon["fee"], "ecdsa_control_fee_fri": ecdsa["fee"],
                      "difference_fee_fri": falcon["fee"] - ecdsa["fee"]}

    result = {
        "ok": ok, "started_utc": started, "rpc": RPC, "chain_id": chain_id,
        "devnet_clock": {"start": T_START, "after_window": T_AFTER_WINDOW},
        "versions": versions, "accounts": run.accounts, "contracts": run.contracts,
        "envelope": {"budget_token": "USDC", "c_tx": C_TX, "c_cum": C_CUM, "period_secs": DAY,
                     "anchor": WINDOW_START, "theta": THETA, "max_slippage_bps": MAX_SLIPPAGE_BPS,
                     "max_deadline_secs": MAX_DEADLINE, "valid_from": WINDOW_START, "valid_until": WINDOW_END},
        "steps": run.steps, "control_comparison": comparison, "problems": run.problems,
    }
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(result, indent=2) + "\n")
    log(f"* wrote {out.relative_to(REPO) if out.is_relative_to(REPO) else out}")
    if comparison:
        log(f"* control swap L2 gas: Falcon {comparison['falcon_control_l2_gas']}, "
            f"ECDSA {comparison['ecdsa_control_l2_gas']}, difference {comparison['difference_l2_gas']}")
    if not ok:
        log("FAILED:\n  " + "\n  ".join(run.problems))
        sys.exit(1)
    log("* all expected outcomes matched")


if __name__ == "__main__":
    main()
