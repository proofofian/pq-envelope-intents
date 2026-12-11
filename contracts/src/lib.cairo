//! Envelope contracts for a post-quantum agent DEX.
//!
//! Three ways for an agent to authorize a swap, all checked against the same eight-field
//! envelope and the same on-chain ledger:
//! - Mode A: the agent's own Falcon-512 account sends each intent; the protocol has already
//!   verified its Falcon signature, so these contracts only check WHO calls and WHAT the swap does.
//! - Mode B: the agent's Falcon-512 account signs one Merkle root over N intents; anyone can
//!   register it (checked once through the account's SNIP-6 is_valid_signature) and submit the
//!   intents with proofs. These contracts never verify Falcon themselves.
//! - Mode C: the owner names a short-lived classical session account with its own spend cap.
//!
//! - `mock_token`: test-only ERC20 with open minting.
//! - `mock_account`: test-only agent account that accepts one fixed (hash, signature).
//! - `mini_amm`: one constant-product pool (0.3% fee) per deployed contract.
//! - `merkle`: Mode B leaf, tree and root-message hashing.
//! - `envelope_registry`: one eight-field envelope per agent, the spend ledger, and sessions.
//! - `settlement`: the owner's vault; checks each intent against the envelope, then swaps.

pub mod envelope_registry;
pub mod interfaces;
pub mod merkle;
pub mod mini_amm;
pub mod mock_account;
pub mod mock_token;
pub mod settlement;
pub mod types;
