//! Mode B: Falcon-signed Merkle batches.
//!
//! The agent here is a test-only MockAccount whose SNIP-6 is_valid_signature accepts exactly
//! one (message hash, signature) pair. That stands in for the agent's Falcon-512 account: the
//! real Falcon signature check is exercised on the devnet, not in these tests.
//!
//! The tree helpers below re-implement the leaf, node and root-message hashing with Poseidon
//! directly (not through `merkle.cairo`), so they check the contract's hashing instead of
//! reusing it; `b_00_hashing_matches_contract_library` compares the two.

use core::poseidon::poseidon_hash_span;
use pq_envelope_intents::interfaces::{
    IEnvelopeRegistryDispatcherTrait, ISettlementDispatcherTrait, ISettlementSafeDispatcher,
    ISettlementSafeDispatcherTrait,
};
use pq_envelope_intents::merkle;
use pq_envelope_intents::types::{BatchItem, Intent, PENDING_EXECUTED, PENDING_OPEN};
use snforge_std::{CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare};
use starknet::ContractAddress;
use crate::setup::{
    Ctx, T0, USDC_UNIT, add_agent, assert_reverted_with, balance, buy_eth_with_nonce, owner,
    registry, set_time, settlement, setup, stranger,
};

fn falcon_agent() -> ContractAddress {
    'falcon agent'.try_into().unwrap()
}

fn other_falcon_agent() -> ContractAddress {
    'other falcon agent'.try_into().unwrap()
}

fn solver() -> ContractAddress {
    'solver'.try_into().unwrap()
}

/// Stand-in for a Falcon-512 signature (the real one is 60 felts).
fn fake_signature() -> Array<felt252> {
    array!['falcon', 'signature', 'stand-in']
}

fn chain_id() -> felt252 {
    starknet::get_tx_info().unbox().chain_id
}

// ---- independent hashing ----------------------------------------------------------------

fn t_leaf(ctx: @Ctx, agent: ContractAddress, index: u64, intent: @Intent) -> felt252 {
    poseidon_hash_span(
        array![
            'PQEI_LEAF_V1', chain_id(), (*ctx.settlement).into(), agent.into(), index.into(),
            (*intent.pool).into(), (*intent.token_in).into(), (*intent.token_out).into(),
            (*intent.amount_in).low.into(), (*intent.amount_in).high.into(),
            (*intent.min_out).low.into(), (*intent.min_out).high.into(),
            (*intent.deadline).into(),
        ]
            .span(),
    )
}

fn t_node(left: felt252, right: felt252) -> felt252 {
    poseidon_hash_span(array![left, right].span())
}

fn t_message(
    ctx: @Ctx, agent: ContractAddress, root: felt252, leaf_count: u64, expiry: u64,
) -> felt252 {
    poseidon_hash_span(
        array![
            'PQEI_ROOT_V1', chain_id(), (*ctx.settlement).into(), agent.into(), root,
            leaf_count.into(), expiry.into(),
        ]
            .span(),
    )
}

/// Every level of the tree, leaves first, padded with zero leaves to a power of two.
fn build_levels(leaves: Span<felt252>) -> Array<Array<felt252>> {
    let mut size: u32 = 1;
    while size < leaves.len() {
        size *= 2;
    }
    let mut current: Array<felt252> = array![];
    for leaf in leaves {
        current.append(*leaf);
    }
    while current.len() < size {
        current.append(0);
    }
    let mut levels: Array<Array<felt252>> = array![];
    loop {
        let n = current.len();
        levels.append(current.clone());
        if n == 1 {
            break;
        }
        let mut next: Array<felt252> = array![];
        let mut i: u32 = 0;
        while i < n {
            next.append(t_node(*current.at(i), *current.at(i + 1)));
            i += 2;
        }
        current = next;
    }
    levels
}

fn proof_for(levels: @Array<Array<felt252>>, index: u64) -> Span<felt252> {
    let mut proof: Array<felt252> = array![];
    let mut idx: u32 = index.try_into().unwrap();
    let mut level: u32 = 0;
    while level + 1 < levels.len() {
        let sibling = if idx % 2 == 0 {
            idx + 1
        } else {
            idx - 1
        };
        proof.append(*levels.at(level).at(sibling));
        idx /= 2;
        level += 1;
    }
    proof.span()
}

/// A signed batch: the intents, the tree, and the root the MockAccount agent signed.
#[derive(Drop)]
struct Batch {
    agent: ContractAddress,
    intents: Array<Intent>,
    levels: Array<Array<felt252>>,
    root: felt252,
    leaf_count: u64,
    expiry: u64,
}

#[generate_trait]
impl BatchImpl of BatchTrait {
    fn intent(self: @Batch, index: u64) -> Intent {
        *self.intents.at(index.try_into().unwrap())
    }

    fn proof(self: @Batch, index: u64) -> Span<felt252> {
        proof_for(self.levels, index)
    }

    fn item(self: @Batch, index: u64) -> BatchItem {
        BatchItem { index, intent: self.intent(index), proof: self.proof(index) }
    }

    fn items(self: @Batch, indices: Span<u64>) -> Array<BatchItem> {
        let mut items = array![];
        for i in indices {
            items.append(self.item(*i));
        }
        items
    }
}

/// Builds USDC -> ETH buys for `amounts` (quoted now), the tree over them for `agent`, and
/// the root message; deploys a MockAccount at `agent` that accepts exactly that message with
/// `fake_signature()`. The agent's envelope must already exist.
fn sign_batch(ctx: @Ctx, agent: ContractAddress, amounts: Span<u256>, now: u64) -> Batch {
    let mut intents: Array<Intent> = array![];
    let mut leaves: Array<felt252> = array![];
    let mut index: u64 = 0;
    for amount in amounts {
        let intent = buy_eth_with_nonce(ctx, *amount, now, 0);
        leaves.append(t_leaf(ctx, agent, index, @intent));
        intents.append(intent);
        index += 1;
    }
    let levels = build_levels(leaves.span());
    let root = *levels.at(levels.len() - 1).at(0);
    let leaf_count: u64 = amounts.len().into();
    let expiry = now + 600;
    let message = t_message(ctx, agent, root, leaf_count, expiry);

    let mut calldata = array![message];
    fake_signature().serialize(ref calldata);
    let class = declare("MockAccount").unwrap().contract_class();
    class.deploy_at(@calldata, agent).unwrap();

    Batch { agent, intents, levels, root, leaf_count, expiry }
}

fn safe(ctx: @Ctx) -> ISettlementSafeDispatcher {
    ISettlementSafeDispatcher { contract_address: *ctx.settlement }
}

/// Registers the batch root from the solver.
fn register(ctx: @Ctx, b: @Batch) {
    cheat_caller_address(*ctx.settlement, solver(), CheatSpan::TargetCalls(1));
    settlement(ctx).register_root(*b.agent, *b.root, *b.leaf_count, *b.expiry, fake_signature());
}

/// Setup, a Mode B agent with the standard envelope, a signed and registered batch.
fn setup_batch(amounts: Span<u256>) -> (Ctx, Batch) {
    let ctx = setup();
    add_agent(@ctx, falcon_agent());
    let b = sign_batch(@ctx, falcon_agent(), amounts, T0);
    register(@ctx, @b);
    (ctx, b)
}

fn usdc(n: u256) -> u256 {
    n * USDC_UNIT
}

// ---- tests ------------------------------------------------------------------------------

#[test]
fn b_00_hashing_matches_contract_library() {
    let ctx = setup();
    let intent = buy_eth_with_nonce(@ctx, usdc(100), T0, 0);
    assert_eq!(
        merkle::leaf_hash(chain_id(), ctx.settlement, falcon_agent(), 3, @intent),
        t_leaf(@ctx, falcon_agent(), 3, @intent),
    );
    // The nonce field is not part of the leaf.
    let mut renonced = intent;
    renonced.nonce = 99;
    assert_eq!(
        merkle::leaf_hash(chain_id(), ctx.settlement, falcon_agent(), 3, @renonced),
        t_leaf(@ctx, falcon_agent(), 3, @intent),
    );
    assert_eq!(merkle::node_hash(1, 2), t_node(1, 2));
    assert_eq!(
        merkle::root_message_hash(chain_id(), ctx.settlement, falcon_agent(), 7, 4, T0 + 600),
        t_message(@ctx, falcon_agent(), 7, 4, T0 + 600),
    );
    assert_eq!(merkle::tree_depth(1), 0);
    assert_eq!(merkle::tree_depth(3), 2);
    assert_eq!(merkle::tree_depth(4), 2);
    assert_eq!(merkle::tree_depth(5), 3);
}

#[test]
fn b_01_batch_of_four_executes() {
    let (ctx, b) = setup_batch(array![usdc(100), usdc(150), usdc(200), usdc(250)].span());
    assert_eq!(settlement(@ctx).get_root(b.agent, b.root).leaf_count, 4);
    let usdc_before = balance(ctx.usdc, ctx.settlement);
    let eth_before = balance(ctx.eth, ctx.settlement);

    cheat_caller_address(ctx.settlement, solver(), CheatSpan::TargetCalls(1));
    let outcomes = settlement(@ctx)
        .submit_batch(b.agent, b.root, b.items(array![0, 1, 2, 3].span()));

    assert_eq!(outcomes.len(), 4);
    let mut eth_out: u256 = 0;
    for o in outcomes.span() {
        assert!(*o.executed);
        eth_out += *o.amount_out;
    }
    assert_eq!(balance(ctx.usdc, ctx.settlement), usdc_before - usdc(700));
    assert_eq!(balance(ctx.eth, ctx.settlement), eth_before + eth_out);
    assert_eq!(registry(@ctx).spent_in_current_period(b.agent), usdc(700));
    let mut i: u64 = 0;
    while i != 4 {
        let leaf = t_leaf(@ctx, b.agent, i, @b.intent(i));
        assert!(settlement(@ctx).is_leaf_used(leaf));
        i += 1;
    }
    // The solver held nothing at any point.
    assert_eq!(balance(ctx.eth, solver()), 0);
}

#[test]
fn b_02_each_item_alone() {
    let (ctx, b) = setup_batch(array![usdc(100), usdc(150), usdc(200), usdc(250)].span());
    // Any order, any caller.
    let callers = array![solver(), stranger(), owner(), solver()];
    let order = array![3_u64, 1, 0, 2];
    let mut k: u32 = 0;
    while k != 4 {
        let i = *order.at(k);
        cheat_caller_address(ctx.settlement, *callers.at(k), CheatSpan::TargetCalls(1));
        let outcome = settlement(@ctx).submit_from_root(b.agent, b.root, i, b.intent(i), b.proof(i));
        assert!(outcome.executed);
        assert_eq!(outcome.value, b.intent(i).amount_in);
        k += 1;
    }
    assert_eq!(registry(@ctx).spent_in_current_period(b.agent), usdc(700));
}

#[test]
fn b_03_single_leaf_root() {
    let (ctx, b) = setup_batch(array![usdc(120)].span());
    assert_eq!(b.proof(0).len(), 0);
    let outcome = settlement(@ctx).submit_from_root(b.agent, b.root, 0, b.intent(0), b.proof(0));
    assert!(outcome.executed);
}

#[test]
#[feature("safe_dispatcher")]
fn b_04_tampered_intent_fails_proof() {
    let (ctx, b) = setup_batch(array![usdc(100), usdc(150), usdc(200), usdc(250)].span());

    // Changed amount.
    let mut tampered = b.intent(0);
    tampered.amount_in = usdc(101);
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 0, tampered, b.proof(0)), 'B: proof',
    );
    // Changed recipient pool (the backup, which would otherwise pass M and S).
    let mut repooled = b.intent(0);
    repooled.pool = ctx.backup_pool;
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 0, repooled, b.proof(0)), 'B: proof',
    );
    // Lowered min_out.
    let mut loosened = b.intent(0);
    loosened.min_out = 1;
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 0, loosened, b.proof(0)), 'B: proof',
    );
    // The right intent under another index.
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 1, b.intent(0), b.proof(0)), 'B: proof',
    );
    // A truncated proof.
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 0, b.intent(0), b.proof(0).slice(0, 1)),
        'B: proof',
    );
    // An intent the agent never signed, at an index past the tree.
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 4, b.intent(0), b.proof(0)), 'B: index',
    );
    assert_eq!(registry(@ctx).spent_in_current_period(b.agent), 0);
}

#[test]
#[feature("safe_dispatcher")]
fn b_05_reused_leaf_fails() {
    let (ctx, b) = setup_batch(array![usdc(100), usdc(150), usdc(200), usdc(250)].span());
    settlement(@ctx).submit_from_root(b.agent, b.root, 0, b.intent(0), b.proof(0));
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 0, b.intent(0), b.proof(0)), 'B: used',
    );
    // Inside a batch too, and the whole batch reverts: item 1 stays unused.
    assert_reverted_with(
        safe(@ctx).submit_batch(b.agent, b.root, b.items(array![1, 0].span())), 'B: used',
    );
    assert!(!settlement(@ctx).is_leaf_used(t_leaf(@ctx, b.agent, 1, @b.intent(1))));
    // The same leaf twice in one batch.
    assert_reverted_with(
        safe(@ctx).submit_batch(b.agent, b.root, b.items(array![2, 2].span())), 'B: used',
    );
    assert_eq!(registry(@ctx).spent_in_current_period(b.agent), usdc(100));
}

#[test]
#[feature("safe_dispatcher")]
fn b_06_expired_root_fails() {
    let (ctx, b) = setup_batch(array![usdc(100), usdc(150)].span());
    // One second past the signed expiry. (The root check runs before the envelope checks,
    // so the reason is the root's, not the intent deadline's.)
    set_time(@ctx, b.expiry + 1);
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 0, b.intent(0), b.proof(0)), 'B: expired',
    );
}

#[test]
#[feature("safe_dispatcher")]
fn b_07_registration_rules() {
    let ctx = setup();
    add_agent(@ctx, falcon_agent());
    let b = sign_batch(@ctx, falcon_agent(), array![usdc(100), usdc(150)].span(), T0);

    // Wrong signature.
    assert_reverted_with(
        safe(@ctx).register_root(b.agent, b.root, b.leaf_count, b.expiry, array!['forged']),
        'B: signature',
    );
    // The right signature over different terms (leaf count, expiry, root) does not verify.
    assert_reverted_with(
        safe(@ctx).register_root(b.agent, b.root, 3, b.expiry, fake_signature()), 'B: signature',
    );
    assert_reverted_with(
        safe(@ctx).register_root(b.agent, b.root, b.leaf_count, b.expiry - 1, fake_signature()),
        'B: signature',
    );
    assert_reverted_with(
        safe(@ctx).register_root(b.agent, b.root + 1, b.leaf_count, b.expiry, fake_signature()),
        'B: signature',
    );
    // Expiry in the past, or beyond now + max_deadline_secs (600 s).
    assert_reverted_with(
        safe(@ctx).register_root(b.agent, b.root, b.leaf_count, T0, fake_signature()),
        'B: expired',
    );
    assert_reverted_with(
        safe(@ctx).register_root(b.agent, b.root, b.leaf_count, T0 + 601, fake_signature()),
        'B: expiry too far',
    );
    // An agent this Settlement does not serve.
    assert_reverted_with(
        safe(@ctx).register_root(stranger(), b.root, b.leaf_count, b.expiry, fake_signature()),
        'not agent',
    );
    assert_eq!(settlement(@ctx).get_root(b.agent, b.root).leaf_count, 0);
    // Nothing registered: submitting fails.
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 0, b.intent(0), b.proof(0)),
        'B: not registered',
    );
    // The genuine registration succeeds.
    safe(@ctx).register_root(b.agent, b.root, b.leaf_count, b.expiry, fake_signature()).unwrap();
    assert_eq!(settlement(@ctx).get_root(b.agent, b.root).expiry, b.expiry);
}

#[test]
#[feature("safe_dispatcher")]
fn b_08_root_is_bound_to_its_agent() {
    let (ctx, b) = setup_batch(array![usdc(100), usdc(150)].span());

    // Not registered for the Mode A agent.
    assert_reverted_with(
        safe(@ctx)
            .submit_from_root(crate::setup::agent(), b.root, 0, b.intent(0), b.proof(0)),
        'B: not registered',
    );

    // A second agent registers the very same root value with its own valid signature. The
    // first agent's leaves still do not verify for it: each leaf commits to its agent.
    add_agent(@ctx, other_falcon_agent());
    let message = t_message(@ctx, other_falcon_agent(), b.root, b.leaf_count, b.expiry);
    let mut calldata = array![message];
    fake_signature().serialize(ref calldata);
    declare("MockAccount").unwrap().contract_class().deploy_at(@calldata, other_falcon_agent())
        .unwrap();
    settlement(@ctx)
        .register_root(other_falcon_agent(), b.root, b.leaf_count, b.expiry, fake_signature());
    assert_reverted_with(
        safe(@ctx).submit_from_root(other_falcon_agent(), b.root, 0, b.intent(0), b.proof(0)),
        'B: proof',
    );
    assert_eq!(registry(@ctx).spent_in_current_period(other_falcon_agent()), 0);
}

#[test]
#[feature("safe_dispatcher")]
fn b_09_envelope_violation_reverts_whole_batch() {
    let (ctx, b) = setup_batch(array![usdc(100), usdc(501), usdc(100)].span());
    let usdc_before = balance(ctx.usdc, ctx.settlement);
    assert_reverted_with(
        safe(@ctx).submit_batch(b.agent, b.root, b.items(array![0, 1, 2].span())), 'c_tx',
    );
    // Nothing happened: no swap, no ledger, no leaf used.
    assert_eq!(balance(ctx.usdc, ctx.settlement), usdc_before);
    assert_eq!(registry(@ctx).spent_in_current_period(b.agent), 0);
    assert!(!settlement(@ctx).is_leaf_used(t_leaf(@ctx, b.agent, 0, @b.intent(0))));
    // A solver that simulated first leaves item 1 out, and the rest go through.
    let outcomes = settlement(@ctx).submit_batch(b.agent, b.root, b.items(array![0, 2].span()));
    assert!(*outcomes.at(0).executed && *outcomes.at(1).executed);
    assert_eq!(registry(@ctx).spent_in_current_period(b.agent), usdc(200));
    // Item 1 alone still fails on the envelope, not on the leaf.
    assert_reverted_with(
        safe(@ctx).submit_from_root(b.agent, b.root, 1, b.intent(1), b.proof(1)), 'c_tx',
    );
}

#[test]
fn b_10_item_over_theta_becomes_pending() {
    let (ctx, b) = setup_batch(array![usdc(100), usdc(450)].span());
    let outcomes = settlement(@ctx).submit_batch(b.agent, b.root, b.items(array![0, 1].span()));
    assert!(*outcomes.at(0).executed);
    let pending = *outcomes.at(1);
    assert!(!pending.executed);
    assert_eq!(pending.pending_id, 1);
    assert_eq!(registry(@ctx).spent_in_current_period(b.agent), usdc(100));
    // The leaf is used even though nothing moved.
    assert!(settlement(@ctx).is_leaf_used(t_leaf(@ctx, b.agent, 1, @b.intent(1))));
    let stored = settlement(@ctx).get_pending(1);
    assert_eq!(stored.status, PENDING_OPEN);
    assert_eq!(stored.agent, b.agent);

    cheat_caller_address(ctx.settlement, owner(), CheatSpan::TargetCalls(1));
    settlement(@ctx).approve_pending(1);
    assert_eq!(settlement(@ctx).get_pending(1).status, PENDING_EXECUTED);
    assert_eq!(registry(@ctx).spent_in_current_period(b.agent), usdc(550));
}

#[test]
#[feature("safe_dispatcher")]
fn b_11_c_cum_counts_batch_and_mode_a_together() {
    let ctx = setup();
    let a = falcon_agent();
    add_agent(@ctx, a);

    // Mode A from the same agent account: three 380 USDC buys, 1,140 USDC.
    let mut n: u64 = 0;
    while n != 3 {
        cheat_caller_address(ctx.settlement, a, CheatSpan::TargetCalls(1));
        let o = settlement(@ctx).submit_intent(buy_eth_with_nonce(@ctx, usdc(380), T0, n));
        assert!(o.executed);
        n += 1;
    }
    assert_eq!(registry(@ctx).spent_in_current_period(a), usdc(1140));

    // Then a signed batch of three 300 USDC buys: 1,140 + 900 = 2,040 > 2,000.
    let b = sign_batch(@ctx, a, array![usdc(300), usdc(300), usdc(300)].span(), T0);
    register(@ctx, @b);
    assert_reverted_with(
        safe(@ctx).submit_batch(a, b.root, b.items(array![0, 1, 2].span())), 'c_cum',
    );
    // Two of them fit: 1,740.
    settlement(@ctx).submit_batch(a, b.root, b.items(array![0, 1].span()));
    assert_eq!(registry(@ctx).spent_in_current_period(a), usdc(1740));

    // Now Mode A sees the batch spend: 380 more is refused, 260 exactly fills the cap.
    cheat_caller_address(ctx.settlement, a, CheatSpan::TargetCalls(1));
    assert_reverted_with(
        safe(@ctx).submit_intent(buy_eth_with_nonce(@ctx, usdc(380), T0, 3)), 'c_cum',
    );
    cheat_caller_address(ctx.settlement, a, CheatSpan::TargetCalls(1));
    assert!(settlement(@ctx).submit_intent(buy_eth_with_nonce(@ctx, usdc(260), T0, 3)).executed);
    assert_eq!(registry(@ctx).spent_in_current_period(a), usdc(2000));
    // And the last batch item is refused on c_cum too.
    assert_reverted_with(
        safe(@ctx).submit_from_root(a, b.root, 2, b.intent(2), b.proof(2)), 'c_cum',
    );
}
