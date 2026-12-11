//! MiniAMM on its own.

use pq_envelope_intents::interfaces::{
    IMiniAMMDispatcher, IMiniAMMDispatcherTrait, IMiniAMMSafeDispatcher,
    IMiniAMMSafeDispatcherTrait,
};
use pq_envelope_intents::mini_amm::amount_out_for;
use snforge_std::{CheatSpan, cheat_caller_address};
use crate::setup::{
    E18, USDC_UNIT, approve_as, assert_reverted_with, balance, deploy_pool, deploy_token, mint,
    stranger,
};

#[test]
fn amm_01_quote_formula_with_fee() {
    // 1,000 in against 100,000 / 100,000: 997,000 * 100,000 / (100,000,000 + 997,000) = 987.
    assert_eq!(amount_out_for(1_000, 100_000, 100_000), 987);
    let usdc = deploy_token('USDC', 6);
    let eth = deploy_token('ETH', 18);
    let pool = deploy_pool(eth, usdc, 100 * E18, 300_000 * USDC_UNIT);
    let q = IMiniAMMDispatcher { contract_address: pool }.get_amount_out(usdc, 3_000 * USDC_UNIT);
    assert_eq!(q, amount_out_for(3_000 * USDC_UNIT, 300_000 * USDC_UNIT, 100 * E18));
    // Under 1 ETH for 3,000 USDC: fee plus price impact.
    assert!(q < E18);
}

#[test]
#[feature("safe_dispatcher")]
fn amm_02_swap_respects_min_out() {
    let usdc = deploy_token('USDC', 6);
    let eth = deploy_token('ETH', 18);
    let pool = deploy_pool(eth, usdc, 100 * E18, 300_000 * USDC_UNIT);
    let trader = stranger();
    let amount = 1_000 * USDC_UNIT;
    mint(usdc, trader, amount);
    approve_as(usdc, trader, pool, amount);

    let q = IMiniAMMDispatcher { contract_address: pool }.get_amount_out(usdc, amount);
    let safe = IMiniAMMSafeDispatcher { contract_address: pool };

    // One wei more than the pool can give: refused, nothing moves.
    cheat_caller_address(pool, trader, CheatSpan::TargetCalls(1));
    assert_reverted_with(safe.swap(usdc, amount, q + 1, trader), 'AMM: min_out');
    assert_eq!(balance(usdc, trader), amount);
    assert_eq!(balance(eth, trader), 0);

    // Exactly the quote: filled at the quote.
    cheat_caller_address(pool, trader, CheatSpan::TargetCalls(1));
    let out = safe.swap(usdc, amount, q, trader).unwrap();
    assert_eq!(out, q);
    assert_eq!(balance(usdc, trader), 0);
    assert_eq!(balance(eth, trader), q);
}

#[test]
#[feature("safe_dispatcher")]
fn amm_03_rejects_foreign_token() {
    let usdc = deploy_token('USDC', 6);
    let eth = deploy_token('ETH', 18);
    let wbtc = deploy_token('WBTC', 8);
    let pool = deploy_pool(eth, usdc, 100 * E18, 300_000 * USDC_UNIT);
    let safe = IMiniAMMSafeDispatcher { contract_address: pool };
    assert_reverted_with(safe.get_amount_out(wbtc, 1), 'AMM: token');
}
