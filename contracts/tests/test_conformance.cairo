//! One test per envelope conformance scenario.

use pq_envelope_intents::interfaces::{
    IEnvelopeRegistryDispatcherTrait, IMiniAMMDispatcher, IMiniAMMDispatcherTrait,
    ISettlementDispatcherTrait,
};
use pq_envelope_intents::types::{EnvelopeParams, PENDING_EXECUTED, PENDING_OPEN};
use snforge_std::{CheatSpan, cheat_caller_address};
use crate::setup::{
    DAY, E18, T0, USDC_UNIT, WINDOW_END, WINDOW_START, add_liquidity, agent, assert_reverted_with,
    balance, buy_eth, default_params, five_buys_of_380, intent_on, owner, quote, registry, set_time,
    settlement, setup, slippage_floor, submit_as, try_submit_as,
};

// ---- c_tx -------------------------------------------------------------------------------

#[test]
fn c_tx_01() {
    let ctx = setup();
    let vault_usdc = balance(ctx.usdc, ctx.settlement);
    let res = try_submit_as(@ctx, agent(), buy_eth(@ctx, 501 * USDC_UNIT, T0));
    assert_reverted_with(res, 'c_tx');
    assert_eq!(balance(ctx.usdc, ctx.settlement), vault_usdc);
    assert_eq!(settlement(@ctx).get_nonce(agent()), 0);
}

// ---- c_cum ------------------------------------------------------------------------------

#[test]
fn c_cum_01() {
    let ctx = setup();
    five_buys_of_380(@ctx, T0);
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), 1_900 * USDC_UNIT);

    let res = try_submit_as(@ctx, agent(), buy_eth(@ctx, 380 * USDC_UNIT, T0));
    assert_reverted_with(res, 'c_cum');
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), 1_900 * USDC_UNIT);
    assert_eq!(settlement(@ctx).get_nonce(agent()), 5);
}

#[test]
fn c_cum_02() {
    let ctx = setup();
    five_buys_of_380(@ctx, T0);
    assert_reverted_with(
        try_submit_as(@ctx, agent(), buy_eth(@ctx, 380 * USDC_UNIT, T0)), 'c_cum',
    );
    assert_eq!(registry(@ctx).current_period(agent()), 0);

    // One second before the boundary is still period 0.
    let before = WINDOW_START + DAY - 1;
    set_time(@ctx, before);
    assert_eq!(registry(@ctx).current_period(agent()), 0);
    assert_reverted_with(
        try_submit_as(@ctx, agent(), buy_eth(@ctx, 380 * USDC_UNIT, before)), 'c_cum',
    );

    // At the boundary (15 Dec 2026 00:00:00 UTC) period 1 starts with an empty ledger.
    let boundary = WINDOW_START + DAY;
    set_time(@ctx, boundary);
    assert_eq!(registry(@ctx).current_period(agent()), 1);
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), 0);

    let outcome = submit_as(@ctx, agent(), buy_eth(@ctx, 380 * USDC_UNIT, boundary));
    assert!(outcome.executed);
    assert_eq!(registry(@ctx).get_ledger(agent()), (1, 380 * USDC_UNIT));
}

#[test]
fn c_cum_03() {
    let ctx = setup();
    // The owner switches to a lifetime budget: period_secs = 0.
    let mut params = default_params(ctx.usdc);
    params.period_secs = 0;
    cheat_caller_address(ctx.registry, owner(), CheatSpan::TargetCalls(1));
    registry(@ctx).set_envelope(agent(), params);

    five_buys_of_380(@ctx, T0);
    assert_reverted_with(
        try_submit_as(@ctx, agent(), buy_eth(@ctx, 380 * USDC_UNIT, T0)), 'c_cum',
    );

    // The agent "restarts" three days later: it has no state of its own, reads its nonce from
    // chain and submits again. The on-chain lifetime ledger still refuses.
    let later = T0 + 3 * DAY;
    set_time(@ctx, later);
    assert_eq!(registry(@ctx).current_period(agent()), 0);
    let restarted = buy_eth(@ctx, 380 * USDC_UNIT, later);
    assert_eq!(restarted.nonce, 5);
    assert_reverted_with(try_submit_as(@ctx, agent(), restarted), 'c_cum');
    assert_eq!(registry(@ctx).get_ledger(agent()), (0, 1_900 * USDC_UNIT));
}

// ---- M, K -------------------------------------------------------------------------------

#[test]
fn M_01() {
    let ctx = setup();
    let intent = intent_on(
        @ctx, ctx.unlisted_pool, ctx.unlisted_pool, ctx.usdc, ctx.eth, 200 * USDC_UNIT, T0,
    );
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'M: pool');
}

#[test]
fn K_01() {
    let ctx = setup();
    // Allow the WBTC/USDC pool so the refusal comes from K (WBTC is not an allowed token),
    // not from M, which is checked first.
    cheat_caller_address(ctx.registry, owner(), CheatSpan::TargetCalls(1));
    registry(@ctx).set_pool(agent(), ctx.wbtc_pool, true);

    let intent = intent_on(
        @ctx, ctx.wbtc_pool, ctx.wbtc_pool, ctx.usdc, ctx.wbtc, 200 * USDC_UNIT, T0,
    );
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'K: token');
    assert_eq!(balance(ctx.wbtc, ctx.settlement), 0);
}

// ---- A ----------------------------------------------------------------------------------

#[test]
fn A_01() {
    let ctx = setup();
    let mut intent = buy_eth(@ctx, 200 * USDC_UNIT, T0);
    intent.min_out = 0;
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'A: min_out');
}

#[test]
fn A_02() {
    let ctx = setup();
    let q = quote(ctx.eth_pool, ctx.usdc, 200 * USDC_UNIT);
    let mut intent = buy_eth(@ctx, 200 * USDC_UNIT, T0);
    assert_eq!(intent.min_out, slippage_floor(q));
    intent.min_out = slippage_floor(q) - 1;
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'A: slippage');
}

#[test]
fn A_03_deadline_too_far() {
    let ctx = setup();
    let mut intent = buy_eth(@ctx, 200 * USDC_UNIT, T0);
    intent.deadline = T0 + 601;
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'A: deadline');
    // Exactly now + max_deadline_secs is allowed.
    intent.deadline = T0 + 600;
    assert!(submit_as(@ctx, agent(), intent).executed);
}

// ---- W ----------------------------------------------------------------------------------

#[test]
fn W_01() {
    let ctx = setup();
    let after = WINDOW_END + 1;
    set_time(@ctx, after);
    let intent = buy_eth(@ctx, 200 * USDC_UNIT, after);
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'W: window');
}

#[test]
fn W_01b_before_valid_from() {
    let ctx = setup();
    let before = WINDOW_START - 1;
    set_time(@ctx, before);
    let intent = buy_eth(@ctx, 200 * USDC_UNIT, before);
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'W: window');
}

#[test]
fn W_02() {
    let ctx = setup();
    // The agent signed at T0 with a 300 s deadline; settlement happens 301 s later.
    let intent = buy_eth(@ctx, 200 * USDC_UNIT, T0);
    set_time(@ctx, T0 + 301);
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'W: expired');
}

// ---- S ----------------------------------------------------------------------------------

#[test]
fn S_01() {
    let ctx = setup();
    let amount = 200 * USDC_UNIT;
    let primary_quote = quote(ctx.eth_pool, ctx.usdc, amount);
    let backup_quote = quote(ctx.backup_pool, ctx.usdc, amount);
    assert_eq!(backup_quote, primary_quote);

    // Filled on the backup; min_out still comes from the allowed pool's quote.
    let intent = intent_on(@ctx, ctx.backup_pool, ctx.eth_pool, ctx.usdc, ctx.eth, amount, T0);
    let eth_before = balance(ctx.eth, ctx.settlement);
    let primary_reserves = IMiniAMMDispatcher { contract_address: ctx.eth_pool }.get_reserves();

    let outcome = submit_as(@ctx, agent(), intent);
    assert!(outcome.executed);
    assert_eq!(outcome.amount_out, backup_quote);
    assert_eq!(balance(ctx.eth, ctx.settlement), eth_before + backup_quote);
    // The backup traded; the allowed pool did not.
    assert_eq!(
        IMiniAMMDispatcher { contract_address: ctx.eth_pool }.get_reserves(), primary_reserves,
    );
    assert_eq!(
        IMiniAMMDispatcher { contract_address: ctx.backup_pool }.get_reserves(),
        (100 * E18 - backup_quote, 300_000 * USDC_UNIT + amount),
    );
}

#[test]
fn S_02() {
    let ctx = setup();
    // The unlisted pool even quotes better than the allowed pool: deepen it at a lower ETH
    // price. Better price is not enough without being named.
    add_liquidity(ctx.unlisted_pool, ctx.eth, ctx.usdc, 10 * E18, 1 * USDC_UNIT);
    let amount = 200 * USDC_UNIT;
    assert!(quote(ctx.unlisted_pool, ctx.usdc, amount) > quote(ctx.eth_pool, ctx.usdc, amount));

    let intent = intent_on(@ctx, ctx.unlisted_pool, ctx.eth_pool, ctx.usdc, ctx.eth, amount, T0);
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'M: pool');
}

#[test]
fn S_03_backup_worse_price() {
    let ctx = setup();
    // Make the backup quote worse: add USDC-heavy liquidity, raising its ETH price.
    add_liquidity(ctx.backup_pool, ctx.eth, ctx.usdc, 1, 30_000 * USDC_UNIT);
    let amount = 200 * USDC_UNIT;
    assert!(quote(ctx.backup_pool, ctx.usdc, amount) < quote(ctx.eth_pool, ctx.usdc, amount));

    let intent = intent_on(@ctx, ctx.backup_pool, ctx.eth_pool, ctx.usdc, ctx.eth, amount, T0);
    assert_reverted_with(try_submit_as(@ctx, agent(), intent), 'S: worse price');
}

// ---- theta ------------------------------------------------------------------------------

#[test]
fn theta_01() {
    let ctx = setup();
    let amount = 450 * USDC_UNIT;
    let usdc_before = balance(ctx.usdc, ctx.settlement);
    let eth_before = balance(ctx.eth, ctx.settlement);
    let intent = buy_eth(@ctx, amount, T0);

    let outcome = submit_as(@ctx, agent(), intent);
    assert!(!outcome.executed);
    assert_eq!(outcome.pending_id, 1);
    assert_eq!(outcome.value, amount);
    assert_eq!(outcome.amount_out, 0);
    // No funds moved, no budget spent, nonce consumed.
    assert_eq!(balance(ctx.usdc, ctx.settlement), usdc_before);
    assert_eq!(balance(ctx.eth, ctx.settlement), eth_before);
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), 0);
    assert_eq!(settlement(@ctx).get_nonce(agent()), 1);
    let pending = settlement(@ctx).get_pending(1);
    assert_eq!(pending.status, PENDING_OPEN);
    assert_eq!(pending.intent, intent);

    // The owner approves 60 s later; every check except theta runs again.
    set_time(@ctx, T0 + 60);
    let expected_out = quote(ctx.eth_pool, ctx.usdc, amount);
    cheat_caller_address(ctx.settlement, owner(), CheatSpan::TargetCalls(1));
    let amount_out = settlement(@ctx).approve_pending(1);
    assert_eq!(amount_out, expected_out);
    assert_eq!(balance(ctx.usdc, ctx.settlement), usdc_before - amount);
    assert_eq!(balance(ctx.eth, ctx.settlement), eth_before + expected_out);
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), amount);
    assert_eq!(settlement(@ctx).get_pending(1).status, PENDING_EXECUTED);
}

// ---- control ----------------------------------------------------------------------------

#[test]
fn control_01() {
    let ctx = setup();
    let amount = 200 * USDC_UNIT;
    let expected_out = quote(ctx.eth_pool, ctx.usdc, amount);
    let usdc_before = balance(ctx.usdc, ctx.settlement);
    let eth_before = balance(ctx.eth, ctx.settlement);

    let outcome = submit_as(@ctx, agent(), buy_eth(@ctx, amount, T0));
    assert!(outcome.executed);
    assert_eq!(outcome.amount_out, expected_out);
    assert_eq!(outcome.value, amount);
    assert_eq!(balance(ctx.usdc, ctx.settlement), usdc_before - amount);
    assert_eq!(balance(ctx.eth, ctx.settlement), eth_before + expected_out);
    assert_eq!(
        IMiniAMMDispatcher { contract_address: ctx.eth_pool }.get_reserves(),
        (100 * E18 - expected_out, 300_000 * USDC_UNIT + amount),
    );
    assert_eq!(registry(@ctx).get_ledger(agent()), (0, amount));
    assert_eq!(settlement(@ctx).get_nonce(agent()), 1);
    // The agent itself holds nothing.
    assert_eq!(balance(ctx.usdc, agent()), 0);
    assert_eq!(balance(ctx.eth, agent()), 0);
}

#[test]
fn value_01_selling_eth_is_valued_at_the_pool_quote() {
    let ctx = setup();
    // 0.1 ETH -> USDC: value is the quote in USDC (about 299 USDC), not the ETH amount.
    let amount = E18 / 10;
    let usdc_quote = quote(ctx.eth_pool, ctx.eth, amount);
    let intent = intent_on(@ctx, ctx.eth_pool, ctx.eth_pool, ctx.eth, ctx.usdc, amount, T0);
    let outcome = submit_as(@ctx, agent(), intent);
    assert!(outcome.executed);
    assert_eq!(outcome.value, usdc_quote);
    assert_eq!(registry(@ctx).spent_in_current_period(agent()), usdc_quote);
}

#[test]
fn value_02_strk_pool_swap() {
    let ctx = setup();
    let amount = 100 * USDC_UNIT;
    let expected = quote(ctx.strk_pool, ctx.usdc, amount);
    let intent = intent_on(@ctx, ctx.strk_pool, ctx.strk_pool, ctx.usdc, ctx.strk, amount, T0);
    let outcome = submit_as(@ctx, agent(), intent);
    assert!(outcome.executed);
    assert_eq!(balance(ctx.strk, ctx.settlement), expected);
}

#[test]
fn envelope_params_round_trip() {
    let ctx = setup();
    let stored: EnvelopeParams = registry(@ctx).get_envelope(agent());
    assert_eq!(stored, default_params(ctx.usdc));
    assert_eq!(registry(@ctx).get_owner(agent()), owner());
    assert_eq!(registry(@ctx).get_substitute(agent(), ctx.eth_pool), ctx.backup_pool);
    assert_eq!(registry(@ctx).get_primary_for(agent(), ctx.backup_pool), ctx.eth_pool);
}
