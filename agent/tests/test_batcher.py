"""Unit tests for agent/batcher.py: the tree builder against fixed vectors. No devnet.

The vectors are the ones contracts/tests/test_vectors.cairo checks against merkle.cairo, so
passing here and there means the off-chain and on-chain hashing agree. The vector tests call
the Node Poseidon helper (scripts/poseidon.mjs with starknet.js from the pq-accounts CLI);
the structure tests use a stand-in hash and need nothing.

Run from the repository root:  python3 -m unittest discover -s agent/tests -t .
"""

import shutil
import unittest

from agent.batcher import LEAF_TAG, ROOT_TAG, Batch, intent_felts, root_from_proof, tree_depth
from agent.chain import SELECTORS
from agent.policy import Intent

import devnet_sweep  # on sys.path via agent.batcher

CHAIN = int.from_bytes(b"SN_SEPOLIA", "big")
SETTLEMENT, AGENT, POOL, USDC, ETH = 0x5E771E, 0xA6E47, 0x9001, 0x5DC, 0xE7
DEADLINE = 1797208500
INTENTS = [
    Intent(POOL, USDC, ETH, 500_000_000, 165_000_000_000_000_000, DEADLINE),
    Intent(POOL, ETH, USDC, 100_000_000_000_000_000, 290_000_000, DEADLINE),
    Intent(POOL, USDC, ETH, (1 << 128) + 7, 3, DEADLINE),
]
LEAVES = [0x71F99FC3B4C8EE9C85AA17C2BC139DF527366FCC800F448EE933F9B67144AB2,
          0x6F47D8B2E5154406B26E9AA264C70C783AD832732D8682565203D78D7AC7712,
          0xD339892160F9EF17290C1FFFE68AAB03A82F6BDB7EEB0E9620075CD52E4F6F]
NODE01 = 0x76DC2793A372AAA5C229657E18B72226C052B74A2D8D10399B08A4D4EF0FD2A
NODE23 = 0x6EAFE00A87FDB44C74A06CDFFB30CAEF833F9FA72ECD58A41956D57E1FE53C3
ROOT = 0x5A4ADE3FE5D0146A62F8D95F4A838A3F33578FD91192AD2311F8535E863B217
MESSAGE = 0x7C33E5CA9A492368C7636A92740B01AD118CC16B963E0680EC04CB06C6E951C

HELPER_READY = shutil.which("node") is not None and (devnet_sweep.CLI_DIR / "node_modules").exists()


def fake_hash(rows):
    """A stand-in for Poseidon that keeps the inputs visible: tuples, not numbers."""
    return [tuple(r) for r in rows]


class Structure(unittest.TestCase):
    def test_depth(self):
        self.assertEqual([tree_depth(n) for n in (1, 2, 3, 4, 5, 16, 17, 64)], [0, 1, 2, 2, 3, 4, 5, 6])

    def test_leaf_layout_matches_merkle_cairo(self):
        b = Batch(CHAIN, SETTLEMENT, AGENT, INTENTS, DEADLINE, hasher=fake_hash)
        self.assertEqual(b.leaves[2], (LEAF_TAG, CHAIN, SETTLEMENT, AGENT, 2, POOL, USDC, ETH,
                                       7, 1, 3, 0, DEADLINE))
        self.assertEqual(LEAF_TAG, int.from_bytes(b"PQEI_LEAF_V1", "big"))
        self.assertEqual(ROOT_TAG, int.from_bytes(b"PQEI_ROOT_V1", "big"))

    def test_padding_proofs_and_message(self):
        b = Batch(CHAIN, SETTLEMENT, AGENT, INTENTS, DEADLINE, hasher=fake_hash)
        self.assertEqual(len(b.levels[0]), 4)
        self.assertEqual(b.levels[0][3], 0)
        self.assertEqual(b.levels[1], [(b.leaves[0], b.leaves[1]), (b.leaves[2], 0)])
        self.assertEqual(b.proof(2), [0, b.levels[1][0]])
        self.assertEqual(b.proof(1), [b.leaves[0], b.levels[1][1]])
        self.assertEqual(b.message, (ROOT_TAG, CHAIN, SETTLEMENT, AGENT, b.root, 3, DEADLINE))
        for i in range(3):
            self.assertEqual(len(b.proof(i)), tree_depth(3))

    def test_single_leaf_tree(self):
        b = Batch(CHAIN, SETTLEMENT, AGENT, INTENTS[:1], DEADLINE, hasher=fake_hash)
        self.assertEqual(b.root, b.leaves[0])
        self.assertEqual(b.proof(0), [])

    def test_calldata_layout(self):
        b = Batch(CHAIN, SETTLEMENT, AGENT, INTENTS, DEADLINE, hasher=fake_hash)
        with self.assertRaises(ValueError):
            b.register_calldata()
        b.signature = [11, 22]
        self.assertEqual(b.register_calldata(), [AGENT, b.root, 3, DEADLINE, 2, 11, 22])
        cd = b.submit_calldata([1])
        self.assertEqual(cd[:4], [AGENT, b.root, 1, 1])
        self.assertEqual(cd[4:13], intent_felts(INTENTS[1]))
        self.assertEqual(cd[13:], [2, *b.proof(1)])
        self.assertEqual(intent_felts(INTENTS[2])[3:5], [7, 1])

    def test_empty_batch_refused(self):
        with self.assertRaises(ValueError):
            Batch(CHAIN, SETTLEMENT, AGENT, [], DEADLINE, hasher=fake_hash)

    def test_selectors_are_distinct(self):
        self.assertEqual(len(set(SELECTORS.values())), len(SELECTORS))


@unittest.skipUnless(HELPER_READY, "node or the pq-accounts CLI (starknet.js) not found")
class Vectors(unittest.TestCase):
    """Same constants as contracts/tests/test_vectors.cairo."""

    @classmethod
    def setUpClass(cls):
        cls.b = Batch(CHAIN, SETTLEMENT, AGENT, INTENTS, DEADLINE)

    def test_leaves(self):
        self.assertEqual(self.b.leaves, LEAVES)

    def test_tree_and_root(self):
        self.assertEqual(self.b.levels[1], [NODE01, NODE23])
        self.assertEqual(self.b.root, ROOT)

    def test_message(self):
        self.assertEqual(self.b.message, MESSAGE)

    def test_proofs_fold_to_root(self):
        self.assertEqual(self.b.proof(0), [LEAVES[1], NODE23])
        self.assertEqual(self.b.proof(2), [0, NODE01])
        for i in range(3):
            self.assertEqual(root_from_proof(LEAVES[i], i, self.b.proof(i)), ROOT)

    def test_tampered_leaf_breaks_proof(self):
        tampered = Batch(CHAIN, SETTLEMENT, AGENT,
                         [INTENTS[0], Intent(POOL, ETH, USDC, 100_000_000_000_000_001, 290_000_000, DEADLINE),
                          INTENTS[2]], DEADLINE)
        self.assertNotEqual(tampered.leaves[1], LEAVES[1])
        self.assertNotEqual(root_from_proof(tampered.leaves[1], 1, self.b.proof(1)), ROOT)

    def test_nonce_not_in_leaf(self):
        renonced = Batch(CHAIN, SETTLEMENT, AGENT, [Intent(**{**INTENTS[0].__dict__, "nonce": 9})], DEADLINE)
        self.assertEqual(renonced.leaves[0], LEAVES[0])


if __name__ == "__main__":
    unittest.main()
