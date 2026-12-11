"""A deterministic Mode B trading agent for the envelope contracts (local devnet only).

Modules: policy (strategy and envelope pre-check, pure), batcher (Merkle tree and Falcon-signed
root), solver (ECDSA solver that registers and submits), chain (JSON-RPC reads and CLI calls),
run (the loop).
"""
