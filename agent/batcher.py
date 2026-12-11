"""Mode B batching: one tick's intents become the leaves of a Merkle tree whose root the agent's
Falcon-512 account signs once.

Hashing is exactly contracts/src/merkle.cairo, computed with starknet.js Poseidon through
scripts/poseidon.mjs (the helper the devnet sweep proved against the contract):

  leaf    = Poseidon('PQEI_LEAF_V1', chain_id, settlement, agent, index, pool, token_in,
                     token_out, amount_in.low, amount_in.high, min_out.low, min_out.high, deadline)
  parent  = Poseidon(left, right); leaves padded with zeros to a power of two
  message = Poseidon('PQEI_ROOT_V1', chain_id, settlement, agent, root, leaf_count, expiry)

A proof is the sibling hashes from the leaf up, as many as the tree's depth.
"""

import sys
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from devnet_mode_a import short_string, u256  # noqa: E402
from devnet_sweep import poseidon_many  # noqa: E402

LEAF_TAG = short_string("PQEI_LEAF_V1")
ROOT_TAG = short_string("PQEI_ROOT_V1")


def tree_depth(leaf_count):
    depth, size = 0, 1
    while size < leaf_count:
        size *= 2
        depth += 1
    return depth


def intent_felts(it):
    """An Intent as Settlement's ABI serialises it (u256 as low, high)."""
    return [it.pool, it.token_in, it.token_out, *u256(it.amount_in), *u256(it.min_out), it.deadline, it.nonce]


class Batch:
    """The tree over one tick's intents. `hasher` maps a list of felt lists to their Poseidon
    hashes; the default is the Node helper, a test may pass another."""

    def __init__(self, chain_id, settlement, agent, intents, expiry, hasher=poseidon_many):
        if not intents:
            raise ValueError("a batch needs at least one intent")
        self.chain_id, self.settlement, self.agent = chain_id, settlement, agent
        self.intents = list(intents)
        self.expiry = expiry
        self.n = len(self.intents)
        self.signature = None
        self.leaves = hasher([self.leaf_input(i, it) for i, it in enumerate(self.intents)])
        size = 1 << tree_depth(self.n)
        level = self.leaves + [0] * (size - self.n)
        self.levels = [level]
        while len(level) > 1:
            level = hasher([[level[i], level[i + 1]] for i in range(0, len(level), 2)])
            self.levels.append(level)
        self.root = level[0]
        self.message = hasher([[ROOT_TAG, chain_id, settlement, agent, self.root, self.n, expiry]])[0]

    def leaf_input(self, index, it):
        return [LEAF_TAG, self.chain_id, self.settlement, self.agent, index, it.pool, it.token_in,
                it.token_out, *u256(it.amount_in), *u256(it.min_out), it.deadline]

    def proof(self, index):
        out, idx = [], index
        for level in self.levels[:-1]:
            out.append(level[idx ^ 1])
            idx //= 2
        return out

    def register_calldata(self):
        if self.signature is None:
            raise ValueError("batch not signed")
        return [self.agent, self.root, self.n, self.expiry, len(self.signature), *self.signature]

    def submit_calldata(self, indices=None):
        indices = range(self.n) if indices is None else indices
        cd = [self.agent, self.root, len(indices)]
        for i in indices:
            p = self.proof(i)
            cd += [i, *intent_felts(self.intents[i]), len(p), *p]
        return cd


def root_from_proof(leaf, index, proof, hasher=poseidon_many):
    """merkle.cairo root_from_proof, for checking a proof off chain."""
    node, idx = leaf, index
    for sib in proof:
        node = hasher([[node, sib] if idx % 2 == 0 else [sib, node]])[0]
        idx //= 2
    return node


def build_and_sign(chain_id, settlement, agent, intents, expiry, key_file, sign=None):
    """Build the tick's tree and sign its root message with the agent's Falcon key through the
    CLI's sign-hash (the key file is only named in the child's environment, never read here)."""
    batch = Batch(chain_id, settlement, agent, intents, expiry)
    if sign is None:
        from devnet_sweep import sign_hash as sign
    batch.signature = sign(key_file, batch.message)
    return batch
