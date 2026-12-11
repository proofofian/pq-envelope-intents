//! Mode A envelope contracts for a post-quantum agent DEX.
//!
//! The agent's own Starknet account is a Falcon-512 account, so every transaction it sends is
//! already Falcon-signed and validated by the protocol. These contracts never hold a classical
//! key and never verify signatures: they check WHO is calling and WHAT the swap does.
//!
//! - `mock_token`: test-only ERC20 with open minting.
//! - `mini_amm`: one constant-product pool (0.3% fee) per deployed contract.
//! - `envelope_registry`: one eight-field envelope per agent, plus the on-chain spend ledger.
//! - `settlement`: the owner's vault; checks each agent intent against the envelope, then swaps.

pub mod envelope_registry;
pub mod interfaces;
pub mod mini_amm;
pub mod mock_token;
pub mod settlement;
pub mod types;
