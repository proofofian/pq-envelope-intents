//! Mode C: short-lived classical session keys with their own spend cap.

use pq_envelope_intents::interfaces::{
    IEnvelopeRegistryDispatcherTrait, IEnvelopeRegistrySafeDispatcher,
    IEnvelopeRegistrySafeDispatcherTrait, ISettlementDispatcherTrait, ISettlementSafeDispatcher,
    ISettlementSafeDispatcherTrait,
};
use pq_envelope_intents::types::PENDING_EXECUTED;
use snforge_std::{CheatSpan, cheat_caller_address};
use starknet::ContractAddress;
use crate::setup::{
    C_CUM, Ctx, T0, USDC_UNIT, add_agent, agent, assert_reverted_with, buy_eth, default_params,
    owner, registry, set_time, settlement, setup, submit_as, try_submit_as,
};

fn session() -> ContractAddress {
    'session key'.try_into().unwrap()
}

fn other_session() -> ContractAddress {
    'other session key'.try_into().unwrap()
}

fn usdc(n: u256) -> u256 {
    n * USDC_UNIT
}

fn reg_safe_as(ctx: @Ctx, caller: ContractAddress) -> IEnvelopeRegistrySafeDispatcher {
    cheat_caller_address(*ctx.registry, caller, CheatSpan::TargetCalls(1));
    IEnvelopeRegistrySafeDispatcher { contract_address: *ctx.registry }
}

fn settle_safe_as(ctx: @Ctx, caller: ContractAddress) -> ISettlementSafeDispatcher {
    cheat_caller_address(*ctx.settlement, caller, CheatSpan::TargetCalls(1));
    ISettlementSafeDispatcher { contract_address: *ctx.settlement }
}

/// The owner names `account` as the agent's session.
fn open_session(ctx: @Ctx, account: ContractAddress, expires_at: u64, cap: u256) {
    cheat_caller_address(*ctx.registry, owner(), CheatSpan::TargetCalls(1));
    registry(ctx).set_session(agent(), account, expires_at, cap);
}

#[test]
fn c_01_session_swap_counts_toward_both_ledgers() {
    let ctx = setup();
    open_session(@ctx, session(), T0 + 3600, usdc(1000));

    let intent = buy_eth(@ctx, usdc(200), T0);
    let outcome = submit_as(@ctx, session(), intent);
    assert!(outcome.executed);
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), usdc(200));
    assert_eq!(registry(@ctx).get_session(agent()).spent, usdc(200));
    // The session uses the agent's nonce: the same intent cannot be replayed by either.
    assert_eq!(settlement(@ctx).get_nonce(agent()), 1);
    assert_reverted_with(try_submit_as(@ctx, session(), intent), 'nonce');

    // A Mode A swap by the agent itself counts toward the period, not the session.
    assert!(submit_as(@ctx, agent(), buy_eth(@ctx, usdc(100), T0)).executed);
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), usdc(300));
    assert_eq!(registry(@ctx).get_session(agent()).spent, usdc(200));
}

#[test]
fn c_02_expired_session_fails() {
    let ctx = setup();
    open_session(@ctx, session(), T0 + 3600, usdc(1000));
    // expires_at is the last valid second.
    set_time(@ctx, T0 + 3600);
    assert!(submit_as(@ctx, session(), buy_eth(@ctx, usdc(100), T0 + 3600)).executed);
    set_time(@ctx, T0 + 3601);
    assert_reverted_with(
        try_submit_as(@ctx, session(), buy_eth(@ctx, usdc(100), T0 + 3601)), 'C: expired',
    );
    // The agent itself is unaffected.
    assert!(submit_as(@ctx, agent(), buy_eth(@ctx, usdc(100), T0 + 3601)).executed);
}

#[test]
fn c_03_session_cap() {
    let ctx = setup();
    open_session(@ctx, session(), T0 + 3600, usdc(500));
    assert!(submit_as(@ctx, session(), buy_eth(@ctx, usdc(380), T0)).executed);
    // 380 + 380 = 760: within c_tx and c_cum, over the 500 USDC session cap.
    assert_reverted_with(
        try_submit_as(@ctx, session(), buy_eth(@ctx, usdc(380), T0)), 'C: session cap',
    );
    // Exactly the remainder is fine.
    assert!(submit_as(@ctx, session(), buy_eth(@ctx, usdc(120), T0)).executed);
    assert_eq!(registry(@ctx).get_session(agent()).spent, usdc(500));
    assert_reverted_with(
        try_submit_as(@ctx, session(), buy_eth(@ctx, usdc(1), T0)), 'C: session cap',
    );
}

#[test]
fn c_04_revoked_session_fails() {
    let ctx = setup();
    open_session(@ctx, session(), T0 + 3600, usdc(1000));
    assert!(submit_as(@ctx, session(), buy_eth(@ctx, usdc(100), T0)).executed);
    cheat_caller_address(ctx.registry, owner(), CheatSpan::TargetCalls(1));
    registry(@ctx).revoke_session(agent());
    assert_reverted_with(
        try_submit_as(@ctx, session(), buy_eth(@ctx, usdc(100), T0)), 'not agent',
    );
    assert_eq!(registry(@ctx).quantum_exposure(agent()), 0);
}

#[test]
#[feature("safe_dispatcher")]
fn c_05_session_lifetime_limits() {
    let ctx = setup();
    assert_reverted_with(
        reg_safe_as(@ctx, owner()).set_session(agent(), session(), T0 + 3601, usdc(100)),
        'C: session too long',
    );
    assert_reverted_with(
        reg_safe_as(@ctx, owner()).set_session(agent(), session(), T0, usdc(100)),
        'C: expires_at past',
    );
    reg_safe_as(@ctx, owner()).set_session(agent(), session(), T0 + 3600, usdc(100)).unwrap();
}

#[test]
#[feature("safe_dispatcher")]
fn c_06_session_cap_at_most_c_cum() {
    let ctx = setup();
    assert_reverted_with(
        reg_safe_as(@ctx, owner()).set_session(agent(), session(), T0 + 3600, C_CUM + 1),
        'C: cap above c_cum',
    );
    reg_safe_as(@ctx, owner()).set_session(agent(), session(), T0 + 3600, C_CUM).unwrap();
}

#[test]
#[feature("safe_dispatcher")]
fn c_07_session_cannot_act_as_owner() {
    let ctx = setup();
    open_session(@ctx, session(), T0 + 3600, usdc(1000));
    // A pending intent to try to approve.
    assert!(!submit_as(@ctx, agent(), buy_eth(@ctx, usdc(450), T0)).executed);

    let s = session();
    assert_reverted_with(settle_safe_as(@ctx, s).approve_pending(1), 'not owner');
    assert_reverted_with(settle_safe_as(@ctx, s).reject_pending(1), 'not owner');
    assert_reverted_with(settle_safe_as(@ctx, s).withdraw(ctx.usdc, 1), 'not owner');
    assert_reverted_with(settle_safe_as(@ctx, s).deposit(ctx.usdc, 1), 'not owner');

    let mut loose = default_params(ctx.usdc);
    loose.c_tx = usdc(1_000_000);
    assert_reverted_with(reg_safe_as(@ctx, s).set_envelope(agent(), loose), 'not owner');
    assert_reverted_with(reg_safe_as(@ctx, s).set_pool(agent(), ctx.unlisted_pool, true), 'not owner');
    assert_reverted_with(reg_safe_as(@ctx, s).set_token(agent(), ctx.wbtc, true), 'not owner');
    assert_reverted_with(
        reg_safe_as(@ctx, s).set_session(agent(), s, T0 + 3600, C_CUM), 'not owner',
    );
    assert_reverted_with(reg_safe_as(@ctx, s).revoke_session(agent()), 'not owner');
    assert_reverted_with(
        reg_safe_as(@ctx, s).record_session_spend(agent(), s, 0), 'not settlement',
    );
    assert_reverted_with(reg_safe_as(@ctx, s).record_spend(agent(), 0), 'not settlement');
    // Nor can the agent write its own session.
    assert_reverted_with(
        reg_safe_as(@ctx, agent()).set_session(agent(), s, T0 + 3600, C_CUM), 'not owner',
    );
}

#[test]
fn c_08_quantum_exposure() {
    let ctx = setup();
    // No session: nothing classical can move funds.
    assert_eq!(registry(@ctx).quantum_exposure(agent()), 0);

    // A 1,000 USDC session: the full cap at the start.
    open_session(@ctx, session(), T0 + 3600, usdc(1000));
    assert_eq!(registry(@ctx).quantum_exposure(agent()), usdc(1000));
    // The remainder after a 200 USDC session swap.
    submit_as(@ctx, session(), buy_eth(@ctx, usdc(200), T0));
    assert_eq!(registry(@ctx).quantum_exposure(agent()), usdc(800));

    // Mode A spending by the agent shrinks the c_cum remainder below the session remainder:
    // 200 + 4 * 380 = 1,720 spent, 280 left in the period.
    let mut i: u32 = 0;
    while i != 4 {
        submit_as(@ctx, agent(), buy_eth(@ctx, usdc(380), T0));
        i += 1;
    }
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), usdc(1720));
    let exposure = registry(@ctx).quantum_exposure(agent());
    assert_eq!(exposure, usdc(280));
    assert!(exposure <= C_CUM - registry(@ctx).spent_in_current_period(agent()));

    // Expired: 0 again.
    set_time(@ctx, T0 + 3601);
    assert_eq!(registry(@ctx).quantum_exposure(agent()), 0);
}

#[test]
fn c_09_quantum_exposure_never_exceeds_c_cum_remainder() {
    let ctx = setup();
    // The agent spends 1,900 first; then a session with the largest allowed cap.
    let mut i: u32 = 0;
    while i != 5 {
        submit_as(@ctx, agent(), buy_eth(@ctx, usdc(380), T0));
        i += 1;
    }
    open_session(@ctx, session(), T0 + 3600, C_CUM);
    assert_eq!(registry(@ctx).quantum_exposure(agent()), usdc(100));
    // And the session really cannot move more than that.
    assert_reverted_with(
        try_submit_as(@ctx, session(), buy_eth(@ctx, usdc(101), T0)), 'c_cum',
    );
    assert!(submit_as(@ctx, session(), buy_eth(@ctx, usdc(100), T0)).executed);
    assert_eq!(registry(@ctx).quantum_exposure(agent()), 0);
}

#[test]
fn c_10_session_pending_is_not_charged_to_session() {
    let ctx = setup();
    open_session(@ctx, session(), T0 + 3600, usdc(1000));
    let outcome = submit_as(@ctx, session(), buy_eth(@ctx, usdc(450), T0));
    assert!(!outcome.executed);
    assert_eq!(registry(@ctx).get_session(agent()).spent, 0);
    assert_eq!(registry(@ctx).quantum_exposure(agent()), usdc(1000));

    cheat_caller_address(ctx.settlement, owner(), CheatSpan::TargetCalls(1));
    settlement(@ctx).approve_pending(outcome.pending_id);
    assert_eq!(settlement(@ctx).get_pending(outcome.pending_id).status, PENDING_EXECUTED);
    // The owner's approval executes it: the period ledger counts it, the session does not.
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), usdc(450));
    assert_eq!(registry(@ctx).get_session(agent()).spent, 0);
}

#[test]
fn c_11_session_cap_applies_before_theta() {
    let ctx = setup();
    // A 400 USDC session cannot even propose a 450 USDC intent for approval.
    open_session(@ctx, session(), T0 + 3600, usdc(400));
    assert_reverted_with(
        try_submit_as(@ctx, session(), buy_eth(@ctx, usdc(450), T0)), 'C: session cap',
    );
    assert_eq!(settlement(@ctx).pending_count(), 0);
}

#[test]
#[feature("safe_dispatcher")]
fn c_12_new_session_replaces_old_and_resets_spend() {
    let ctx = setup();
    open_session(@ctx, session(), T0 + 3600, usdc(1000));
    submit_as(@ctx, session(), buy_eth(@ctx, usdc(300), T0));
    open_session(@ctx, other_session(), T0 + 1800, usdc(500));

    let s = registry(@ctx).get_session(agent());
    assert_eq!(s.account, other_session());
    assert_eq!(s.spent, 0);
    assert_eq!(s.cap, usdc(500));
    // The old session account no longer acts for the agent.
    assert_reverted_with(
        try_submit_as(@ctx, session(), buy_eth(@ctx, usdc(100), T0)), 'not agent',
    );
    assert!(submit_as(@ctx, other_session(), buy_eth(@ctx, usdc(100), T0)).executed);

    // A live session account cannot serve a second agent at the same time.
    let agent2: ContractAddress = 'agent two'.try_into().unwrap();
    add_agent(@ctx, agent2);
    assert_reverted_with(
        reg_safe_as(@ctx, owner()).set_session(agent2, other_session(), T0 + 600, usdc(100)),
        'C: session in use',
    );
    // A session account cannot be the agent itself.
    assert_reverted_with(
        reg_safe_as(@ctx, owner()).set_session(agent2, agent2, T0 + 600, usdc(100)),
        'C: session is agent',
    );
}
