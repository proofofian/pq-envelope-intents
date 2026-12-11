//! Mode B hashing: intent leaves, the binary Merkle tree over them, and the root message the
//! agent's Falcon-512 account signs.
//!
//! - Leaf = Poseidon('PQEI_LEAF_V1', chain_id, settlement, agent, index, pool, token_in,
//!   token_out, amount_in.low, amount_in.high, min_out.low, min_out.high, deadline).
//!   The Intent's nonce field is not part of the leaf; Mode B replay protection is the
//!   used-leaf map in Settlement.
//! - Tree: binary, leaves in index order, parent = Poseidon(left, right), padded with zero
//!   leaves to a power of two. A proof is the sibling hashes from the leaf up; bit k of the
//!   index says whether the node at level k is a right (1) or left (0) child.
//! - Root message = Poseidon('PQEI_ROOT_V1', chain_id, settlement, agent, root, leaf_count,
//!   expiry).

use core::poseidon::poseidon_hash_span;
use starknet::ContractAddress;
use crate::types::Intent;

pub const LEAF_TAG: felt252 = 'PQEI_LEAF_V1';
pub const ROOT_TAG: felt252 = 'PQEI_ROOT_V1';

pub fn leaf_hash(
    chain_id: felt252,
    settlement: ContractAddress,
    agent: ContractAddress,
    index: u64,
    intent: @Intent,
) -> felt252 {
    poseidon_hash_span(
        array![
            LEAF_TAG, chain_id, settlement.into(), agent.into(), index.into(),
            (*intent.pool).into(), (*intent.token_in).into(), (*intent.token_out).into(),
            (*intent.amount_in).low.into(), (*intent.amount_in).high.into(),
            (*intent.min_out).low.into(), (*intent.min_out).high.into(),
            (*intent.deadline).into(),
        ]
            .span(),
    )
}

pub fn node_hash(left: felt252, right: felt252) -> felt252 {
    poseidon_hash_span(array![left, right].span())
}

pub fn root_message_hash(
    chain_id: felt252,
    settlement: ContractAddress,
    agent: ContractAddress,
    root: felt252,
    leaf_count: u64,
    expiry: u64,
) -> felt252 {
    poseidon_hash_span(
        array![
            ROOT_TAG, chain_id, settlement.into(), agent.into(), root, leaf_count.into(),
            expiry.into(),
        ]
            .span(),
    )
}

/// Levels above the leaves once `leaf_count` is padded to a power of two (0 for one leaf).
pub fn tree_depth(leaf_count: u64) -> u32 {
    let mut depth: u32 = 0;
    let mut size: u64 = 1;
    while size < leaf_count {
        size *= 2;
        depth += 1;
    }
    depth
}

/// Folds a proof from the leaf up and returns the root it implies.
pub fn root_from_proof(leaf: felt252, index: u64, proof: Span<felt252>) -> felt252 {
    let mut node = leaf;
    let mut idx = index;
    for sibling in proof {
        node = if idx % 2 == 0 {
            node_hash(node, *sibling)
        } else {
            node_hash(*sibling, node)
        };
        idx /= 2;
    }
    node
}
