"""Chain access for the agent: JSON-RPC reads of the pool, vault, envelope and ledger, and the
pq-accounts CLI calls the devnet scripts already use (execute, sign-hash).

Reads go straight to the node with `starknet_call` at the latest block, so they see that
block's timestamp (the ledger's current period follows it). Selectors are
starknet_keccak(name), precomputed with `sncast utils selector <name>` because the standard
library has no Keccak-256.

The process helpers (JSON-RPC, CLI runner, receipt parsing) are reused from
scripts/devnet_mode_a.py and scripts/devnet_sweep.py unchanged.
"""

import sys
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from devnet_mode_a import (  # noqa: E402
    Failure, extract_json, falcon_env, hexs, receipt_stats, revert_reasons, rpc, run_cli, u256,
    wait_receipt, chain_time,
)
from devnet_sweep import error_summary, sign_hash  # noqa: E402

from .policy import Envelope, Observation, Pool  # noqa: E402

SELECTORS = {
    "get_reserves": 0x03cb0e1486e633fbe3e2fafe8aedf12b70ca1860e7467ddb75a17858cde39312,
    "balance_of": 0x035a73cd311a05d46deda634c5ee045db92f811b4e74bca4437fcb5302b7af33,
    "get_envelope": 0x00f1f0d1c739ce5af5ba09abced0e143b5dc9341daee806fe5ab6f9e4d71be82,
    "spent_in_current_period": 0x01c596937be74e4c499b027f14920c1fb805c53f2610021470188e45a7d02216,
    "get_ledger": 0x019ab1fba7620e932167b95716289df138025164d51a549466dc6010ebb6b339,
    "current_period": 0x02e4ca23b8600903853f8a635a84525009adbca4e70bb96688c42a0d06122ef7,
    "quantum_exposure": 0x03f0899561d4be48941a05064c8afb148ef0f60683a45cbf14a1092cab50000b,
    "is_pool_allowed": 0x0371f03b503b9a468988f4f4a00c1a336b46778cdc339dfad37b7de654cfd624,
    "is_token_allowed": 0x006eeeb91a053181a0426db86e08808ac8b79d01d4335bd5ea9236972d9a4457,
    "get_primary_for": 0x015f22648a8af1fb420666bbe3ea86d1a4a295d7393b1c21c1443ef73f966715,
    "get_nonce": 0x01ac47721ee58ba2813c2a816bca188512839a00d3970f67c05eab986b14006d,
    "pending_count": 0x026eabc681ead3837b42d6f86deaeb5f698354f19ce4cd699e9d0f9d4d9f3bfa,
    "get_pending": 0x02596c101ef68468c20cde9021aa544a840fa2f1a2498486c752b5b9b99b8b5d,
    "get_root": 0x0398830bc6fe8846e977af33763b61eeac1ce5000d2da9d0e2d5ad5eaf33ae30,
    "is_leaf_used": 0x037469ef37e522de89920ea14b53491d2d33c3fb5bec68e3fd3f8d4de6038de6,
    "token0": 0x00ad5d3ec16e143a33da68c00099116ef328a882b65607bec5b2431267934a20,
    "token1": 0x03610e8e1835afecdd154863369b91f55612defc17933f83f4425533c435a248,
    "get_amount_out": 0x022db07240efd55449143fc6832df9627bb9e91ae79dd25445baafc8a6106a9a,
}


def as_int(a):
    return a if isinstance(a, int) else int(a, 16)


def call(contract, function, calldata=()):
    """starknet_call at the latest block; returns the felts as ints."""
    req = {"contract_address": hex(as_int(contract)), "entry_point_selector": hex(SELECTORS[function]),
           "calldata": [hex(as_int(x)) for x in calldata]}
    return [int(x, 16) for x in rpc("starknet_call", {"request": req, "block_id": "latest"})]


def u256_of(felts, i=0):
    return felts[i] + (felts[i + 1] << 128)


def execute(signer, account, to, entrypoint, calldata):
    """One invoke through the pq-accounts CLI `execute`. signer = {"scheme", "env"}.

    The CLI estimates the fee with validation before sending, so a call that would revert is
    refused there: nothing lands and no fee is paid. Returns the landed receipt's stats, or
    REJECTED_AT_ESTIMATE with the panic reasons (the signed request it dumps is not kept)."""
    proc = run_cli(["execute", "--scheme", signer["scheme"], "--account", hex(as_int(account)),
                    "--to", hex(as_int(to)), "--entrypoint", entrypoint, "--calldata", *hexs(calldata)],
                   signer["env"], check=False)
    if proc.returncode == 0:
        tx = extract_json(proc.stdout)["transactionHash"]
        return {"landed": True, "tx_hash": tx, **receipt_stats(wait_receipt(tx))}
    text = proc.stdout + proc.stderr
    if "estimate" not in text.lower():
        raise Failure(f"execute {entrypoint} failed outside fee estimation: {revert_reasons(text)} "
                      f"{error_summary(text, 400)}")
    return {"landed": False, "tx_hash": None, "execution_status": "REJECTED_AT_ESTIMATE",
            "revert_reasons": revert_reasons(text), "l2_gas": None, "fee": 0, "fee_unit": "FRI"}


def falcon_signer(key_file):
    return {"scheme": "falcon-512-poseidon", "env": falcon_env(key_file)}


class ChainReader:
    """The agent's read-only view of its vault, envelope, ledger and pools."""

    def __init__(self, agent, settlement, registry, eth, usdc, pool, known_pools=()):
        self.agent = as_int(agent)
        self.settlement = as_int(settlement)
        self.registry = as_int(registry)
        self.eth = as_int(eth)
        self.usdc = as_int(usdc)
        self.pool = as_int(pool)
        self.known_pools = [self.pool] + [as_int(p) for p in known_pools if as_int(p) != self.pool]
        self._pairs = {}

    # -- pools --
    def pool_state(self, pool):
        pool = as_int(pool)
        if pool not in self._pairs:
            self._pairs[pool] = (call(pool, "token0")[0], call(pool, "token1")[0])
        t0, t1 = self._pairs[pool]
        r = call(pool, "get_reserves")
        return Pool(pool, t0, t1, u256_of(r, 0), u256_of(r, 2))

    def pools(self):
        return {p: self.pool_state(p) for p in self.known_pools}

    # -- vault --
    def balance(self, token, holder=None):
        return u256_of(call(token, "balance_of", [holder or self.settlement]))

    def vault(self):
        return {"eth": self.balance(self.eth), "usdc": self.balance(self.usdc)}

    # -- envelope and ledger --
    def envelope(self):
        f = call(self.registry, "get_envelope", [self.agent])
        tokens = [self.eth, self.usdc]
        return Envelope(
            budget_token=f[0], c_tx=u256_of(f, 1), c_cum=u256_of(f, 3), period_secs=f[5], anchor=f[6],
            max_slippage_bps=f[7], max_deadline_secs=f[8], valid_from=f[9], valid_until=f[10],
            theta=u256_of(f, 11),
            allowed_pools=frozenset(p for p in self.known_pools
                                    if call(self.registry, "is_pool_allowed", [self.agent, p])[0]),
            allowed_tokens=frozenset(t for t in tokens
                                     if call(self.registry, "is_token_allowed", [self.agent, t])[0]),
            primary_for={p: q for p in self.known_pools
                         if (q := call(self.registry, "get_primary_for", [self.agent, p])[0])},
        )

    def spent(self):
        return u256_of(call(self.registry, "spent_in_current_period", [self.agent]))

    def ledger(self):
        period = call(self.registry, "current_period", [self.agent])[0]
        return {"period": period, "spent": self.spent()}

    def quantum_exposure(self):
        return u256_of(call(self.registry, "quantum_exposure", [self.agent]))

    # -- settlement --
    def pending_count(self):
        return call(self.settlement, "pending_count")[0]

    def pending_status(self, pending_id):
        return call(self.settlement, "get_pending", [pending_id])[-1]

    def get_root(self, root):
        return call(self.settlement, "get_root", [self.agent, root])

    def is_leaf_used(self, leaf):
        return call(self.settlement, "is_leaf_used", [leaf])[0] == 1

    def snapshot(self):
        """Everything an intent can change: vault balances, ledger, pending count."""
        v = self.vault()
        return {"vault_eth": v["eth"], "vault_usdc": v["usdc"], "spent": self.spent(),
                "pending": self.pending_count()}

    def observe(self, now=None):
        v = self.vault()
        return Observation(now=chain_time() if now is None else now, eth=self.eth, usdc=self.usdc,
                           pool=self.pool_state(self.pool), vault_eth=v["eth"], vault_usdc=v["usdc"],
                           spent=self.spent())


__all__ = ["Failure", "ChainReader", "call", "chain_time", "execute", "falcon_signer", "sign_hash",
           "u256", "u256_of", "revert_reasons", "as_int"]
