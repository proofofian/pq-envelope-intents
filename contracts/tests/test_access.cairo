//! Access control and replay.

use pq_envelope_intents::interfaces::{
    IEnvelopeRegistrySafeDispatcher, IEnvelopeRegistrySafeDispatcherTrait,
    ISettlementDispatcherTrait, ISettlementSafeDispatcher, ISettlementSafeDispatcherTrait,
};
use pq_envelope_intents::types::{PENDING_OPEN, PENDING_REJECTED};
use snforge_std::{CheatSpan, cheat_caller_address};
use starknet::ContractAddress;
use crate::setup::{
    Ctx, T0, USDC_UNIT, agent, assert_reverted_with, balance, buy_eth, default_params, owner,
    settlement, setup, stranger, submit_as, try_submit_as,
};

fn reg_safe_as(ctx: @Ctx, caller: ContractAddress) -> IEnvelopeRegistrySafeDispatcher {
    cheat_caller_address(*ctx.registry, caller, CheatSpan::TargetCalls(1));
    IEnvelopeRegistrySafeDispatcher { contract_address: *ctx.registry }
}

fn settle_safe_as(ctx: @Ctx, caller: ContractAddress) -> ISettlementSafeDispatcher {
    cheat_caller_address(*ctx.settlement, caller, CheatSpan::TargetCalls(1));
    ISettlementSafeDispatcher { contract_address: *ctx.settlement }
}

/// Stores one 450 USDC intent as pending (id 1).
fn make_pending(ctx: @Ctx) {
    let outcome = submit_as(ctx, agent(), buy_eth(ctx, 450 * USDC_UNIT, T0));
    assert!(!outcome.executed);
    assert_eq!(outcome.pending_id, 1);
}

#[test]
fn access_01_only_agent_can_submit() {
    let ctx = setup();
    let intent = buy_eth(@ctx, 200 * USDC_UNIT, T0);
    assert_reverted_with(try_submit_as(@ctx, stranger(), intent), 'not agent');
    // Not even the owner submits on the agent's behalf.
    assert_reverted_with(try_submit_as(@ctx, owner(), intent), 'not agent');
    // The real agent can, with the same intent.
    assert!(submit_as(@ctx, agent(), intent).executed);
}

#[test]
#[feature("safe_dispatcher")]
fn access_02_only_owner_can_approve() {
    let ctx = setup();
    make_pending(@ctx);
    assert_reverted_with(settle_safe_as(@ctx, agent()).approve_pending(1), 'not owner');
    assert_reverted_with(settle_safe_as(@ctx, stranger()).approve_pending(1), 'not owner');
    assert_eq!(settlement(@ctx).get_pending(1).status, PENDING_OPEN);

    // The owner can, once.
    settle_safe_as(@ctx, owner()).approve_pending(1).unwrap();
    assert_reverted_with(settle_safe_as(@ctx, owner()).approve_pending(1), 'pending: not open');
}

#[test]
#[feature("safe_dispatcher")]
fn access_03_only_owner_can_reject() {
    let ctx = setup();
    make_pending(@ctx);
    assert_reverted_with(settle_safe_as(@ctx, agent()).reject_pending(1), 'not owner');
    settle_safe_as(@ctx, owner()).reject_pending(1).unwrap();
    assert_eq!(settlement(@ctx).get_pending(1).status, PENDING_REJECTED);
    // A rejected intent can never execute.
    assert_reverted_with(settle_safe_as(@ctx, owner()).approve_pending(1), 'pending: not open');
}

#[test]
#[feature("safe_dispatcher")]
fn access_04_only_owner_can_write_envelope() {
    let ctx = setup();
    let mut loose = default_params(ctx.usdc);
    loose.c_tx = 1_000_000 * USDC_UNIT;

    // Neither the agent nor a stranger can rewrite any field.
    let callers = array![agent(), stranger()];
    for caller in callers {
        assert_reverted_with(reg_safe_as(@ctx, caller).set_envelope(agent(), loose), 'not owner');
        assert_reverted_with(
            reg_safe_as(@ctx, caller).set_pool(agent(), ctx.unlisted_pool, true), 'not owner',
        );
        assert_reverted_with(
            reg_safe_as(@ctx, caller).set_token(agent(), ctx.wbtc, true), 'not owner',
        );
        assert_reverted_with(
            reg_safe_as(@ctx, caller).set_substitute(agent(), ctx.eth_pool, ctx.unlisted_pool),
            'not owner',
        );
        assert_reverted_with(
            reg_safe_as(@ctx, caller).set_settlement(agent(), caller), 'not owner',
        );
    }

    // The owner can, except re-linking the settlement, which is set once.
    reg_safe_as(@ctx, owner()).set_envelope(agent(), loose).unwrap();
    assert_reverted_with(
        reg_safe_as(@ctx, owner()).set_settlement(agent(), stranger()), 'settlement: already set',
    );
}

#[test]
#[feature("safe_dispatcher")]
fn access_05_agent_cannot_claim_its_own_envelope() {
    let ctx = setup();
    let fresh: ContractAddress = 'fresh agent'.try_into().unwrap();
    assert_reverted_with(
        reg_safe_as(@ctx, fresh).set_envelope(fresh, default_params(ctx.usdc)),
        'envelope: agent is owner',
    );
}

#[test]
#[feature("safe_dispatcher")]
fn access_06_only_settlement_writes_ledger() {
    let ctx = setup();
    let callers = array![agent(), owner(), stranger()];
    for caller in callers {
        assert_reverted_with(
            reg_safe_as(@ctx, caller).record_spend(agent(), 0), 'not settlement',
        );
    }
}

#[test]
#[feature("safe_dispatcher")]
fn access_07_only_owner_can_withdraw_or_deposit() {
    let ctx = setup();
    let amount = 100 * USDC_UNIT;
    assert_reverted_with(settle_safe_as(@ctx, agent()).withdraw(ctx.usdc, amount), 'not owner');
    assert_reverted_with(
        settle_safe_as(@ctx, stranger()).withdraw(ctx.usdc, amount), 'not owner',
    );
    assert_reverted_with(settle_safe_as(@ctx, agent()).deposit(ctx.usdc, amount), 'not owner');

    let vault_before = balance(ctx.usdc, ctx.settlement);
    settle_safe_as(@ctx, owner()).withdraw(ctx.usdc, amount).unwrap();
    assert_eq!(balance(ctx.usdc, ctx.settlement), vault_before - amount);
    assert_eq!(balance(ctx.usdc, owner()), amount);
    assert_eq!(balance(ctx.usdc, agent()), 0);
}

#[test]
fn replay_01_reused_nonce_is_refused() {
    let ctx = setup();
    let intent = buy_eth(@ctx, 200 * USDC_UNIT, T0);
    assert_eq!(intent.nonce, 0);
    assert!(submit_as(@ctx, agent(), intent).executed);

    // The identical intent, replayed.
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'nonce');
    // A skipped-ahead nonce is refused too.
    let mut ahead = buy_eth(@ctx, 200 * USDC_UNIT, T0);
    ahead.nonce = 2;
    assert_reverted_with(try_submit_as(@ctx, agent(), ahead), 'nonce');
    assert_eq!(settlement(@ctx).get_nonce(agent()), 1);
}

#[test]
fn replay_02_pending_consumes_nonce() {
    let ctx = setup();
    let intent = buy_eth(@ctx, 450 * USDC_UNIT, T0);
    assert!(!submit_as(@ctx, agent(), intent).executed);
    // Resubmitting the pending intent cannot create a second pending copy.
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'nonce');
    assert_eq!(settlement(@ctx).pending_count(), 1);
}
