//! Fixed Mode B hashing vectors, shared with the agent's Python tests
//! (agent/tests/test_batcher.py). The constants were computed off chain by agent/batcher.py
//! (starknet.js Poseidon); this test checks merkle.cairo produces the same leaves, tree, root
//! message and proofs, so the two can never drift apart unnoticed.

use pq_envelope_intents::merkle;
use pq_envelope_intents::types::Intent;
use starknet::ContractAddress;

const CHAIN: felt252 = 'SN_SEPOLIA';
const DEADLINE: u64 = 1797208500;

fn addr(v: felt252) -> ContractAddress {
    v.try_into().unwrap()
}

fn intents() -> Array<Intent> {
    let pool = addr(0x9001);
    let usdc = addr(0x5dc);
    let eth = addr(0xe7);
    array![
        Intent {
            pool, token_in: usdc, token_out: eth, amount_in: 500_000_000,
            min_out: 165_000_000_000_000_000, deadline: DEADLINE, nonce: 0,
        },
        Intent {
            pool, token_in: eth, token_out: usdc, amount_in: 100_000_000_000_000_000,
            min_out: 290_000_000, deadline: DEADLINE, nonce: 0,
        },
        Intent {
            pool, token_in: usdc, token_out: eth,
            amount_in: u256 { low: 7, high: 1 }, min_out: 3, deadline: DEADLINE, nonce: 0,
        },
    ]
}

const LEAF0: felt252 = 0x71f99fc3b4c8ee9c85aa17c2bc139df527366fcc800f448ee933f9b67144ab2;
const LEAF1: felt252 = 0x6f47d8b2e5154406b26e9aa264c70c783ad832732d8682565203d78d7ac7712;
const LEAF2: felt252 = 0xd339892160f9ef17290c1fffe68aab03a82f6bdb7eeb0e9620075cd52e4f6f;
const NODE01: felt252 = 0x76dc2793a372aaa5c229657e18b72226c052b74a2d8d10399b08a4d4ef0fd2a;
const NODE23: felt252 = 0x6eafe00a87fdb44c74a06cdffb30caef833f9fa72ecd58a41956d57e1fe53c3;
const ROOT: felt252 = 0x5a4ade3fe5d0146a62f8d95f4a838a3f33578fd91192ad2311f8535e863b217;
const MESSAGE: felt252 = 0x7c33e5ca9a492368c7636a92740b01ad118cc16b963e0680ec04cb06c6e951c;

#[test]
fn vectors_match_agent_batcher() {
    let settlement = addr(0x5e771e);
    let agent = addr(0xa6e47);
    let its = intents();
    assert_eq!(merkle::leaf_hash(CHAIN, settlement, agent, 0, its.at(0)), LEAF0);
    assert_eq!(merkle::leaf_hash(CHAIN, settlement, agent, 1, its.at(1)), LEAF1);
    assert_eq!(merkle::leaf_hash(CHAIN, settlement, agent, 2, its.at(2)), LEAF2);
    assert_eq!(merkle::node_hash(LEAF0, LEAF1), NODE01);
    assert_eq!(merkle::node_hash(LEAF2, 0), NODE23);
    assert_eq!(merkle::node_hash(NODE01, NODE23), ROOT);
    assert_eq!(merkle::tree_depth(3), 2);
    assert_eq!(merkle::root_message_hash(CHAIN, settlement, agent, ROOT, 3, DEADLINE), MESSAGE);
    assert_eq!(merkle::root_from_proof(LEAF0, 0, array![LEAF1, NODE23].span()), ROOT);
    assert_eq!(merkle::root_from_proof(LEAF1, 1, array![LEAF0, NODE23].span()), ROOT);
    assert_eq!(merkle::root_from_proof(LEAF2, 2, array![0, NODE01].span()), ROOT);
}
