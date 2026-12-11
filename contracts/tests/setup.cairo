//! Shared fixture: tokens, pools, registry, settlement and the test envelope.
//!
//! Envelope: c_tx 500 USDC, c_cum 2,000 USDC per day (UTC midnight boundaries), theta 400 USDC,
//! max slippage 50 bps, max deadline 600 s, window 14 Dec 2026 00:00:00 UTC to 21 Dec 2026
//! 23:59:59 UTC, M = {ETH/USDC, STRK/USDC}, K = {USDC, ETH, STRK}, S = {ETH/USDC -> backup}.

use pq_envelope_intents::interfaces::{
    IERC20Dispatcher, IERC20DispatcherTrait, IEnvelopeRegistryDispatcher,
    IEnvelopeRegistryDispatcherTrait, IMiniAMMDispatcher, IMiniAMMDispatcherTrait,
    IMockTokenDispatcher, IMockTokenDispatcherTrait, ISettlementDispatcher,
    ISettlementDispatcherTrait, ISettlementSafeDispatcher, ISettlementSafeDispatcherTrait,
};
use pq_envelope_intents::types::{EnvelopeParams, Intent, SubmitOutcome};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_block_timestamp, cheat_caller_address,
    declare,
};
use starknet::ContractAddress;

// 14 Dec 2026 00:00:00 UTC and 21 Dec 2026 23:59:59 UTC (checked with `date -u -d ... +%s`).
pub const WINDOW_START: u64 = 1797206400;
pub const WINDOW_END: u64 = 1797897599;
pub const DAY: u64 = 86400;
/// 14 Dec 2026 12:00:00 UTC, mid-period, where most tests run.
pub const T0: u64 = WINDOW_START + DAY / 2;

pub const USDC_UNIT: u256 = 1_000_000; // 6 decimals
pub const E18: u256 = 1_000_000_000_000_000_000; // ETH and STRK, 18 decimals
pub const WBTC_UNIT: u256 = 100_000_000; // 8 decimals

pub const C_TX: u256 = 500 * USDC_UNIT;
pub const C_CUM: u256 = 2_000 * USDC_UNIT;
pub const THETA: u256 = 400 * USDC_UNIT;
pub const MAX_SLIPPAGE_BPS: u16 = 50;
pub const MAX_DEADLINE: u64 = 600;

pub fn owner() -> ContractAddress {
    'owner'.try_into().unwrap()
}

pub fn agent() -> ContractAddress {
    'agent'.try_into().unwrap()
}

pub fn stranger() -> ContractAddress {
    'stranger'.try_into().unwrap()
}

pub fn lp() -> ContractAddress {
    'lp'.try_into().unwrap()
}

#[derive(Copy, Drop)]
pub struct Ctx {
    pub usdc: ContractAddress,
    pub eth: ContractAddress,
    pub strk: ContractAddress,
    pub wbtc: ContractAddress,
    /// ETH/USDC, allowed.
    pub eth_pool: ContractAddress,
    /// STRK/USDC, allowed.
    pub strk_pool: ContractAddress,
    /// ETH/USDC, named backup of eth_pool. Same reserves, so the same quote at setup.
    pub backup_pool: ContractAddress,
    /// ETH/USDC, neither allowed nor named. Same reserves as eth_pool.
    pub unlisted_pool: ContractAddress,
    /// WBTC/USDC, not allowed at setup.
    pub wbtc_pool: ContractAddress,
    pub registry: ContractAddress,
    pub settlement: ContractAddress,
}

pub fn deploy_token(name: felt252, decimals: u8) -> ContractAddress {
    let class = declare("MockToken").unwrap().contract_class();
    let (addr, _) = class.deploy(@array![name, name, decimals.into()]).unwrap();
    addr
}

pub fn mint(token: ContractAddress, to: ContractAddress, amount: u256) {
    IMockTokenDispatcher { contract_address: token }.mint(to, amount);
}

pub fn approve_as(
    token: ContractAddress, holder: ContractAddress, spender: ContractAddress, amount: u256,
) {
    cheat_caller_address(token, holder, CheatSpan::TargetCalls(1));
    IERC20Dispatcher { contract_address: token }.approve(spender, amount);
}

pub fn balance(token: ContractAddress, account: ContractAddress) -> u256 {
    IERC20Dispatcher { contract_address: token }.balance_of(account)
}

/// Deploys a token0/token1 pool and seeds it from the LP.
pub fn deploy_pool(
    token0: ContractAddress, token1: ContractAddress, amount0: u256, amount1: u256,
) -> ContractAddress {
    let class = declare("MiniAMM").unwrap().contract_class();
    let (pool, _) = class.deploy(@array![token0.into(), token1.into()]).unwrap();
    add_liquidity(pool, token0, token1, amount0, amount1);
    pool
}

pub fn add_liquidity(
    pool: ContractAddress,
    token0: ContractAddress,
    token1: ContractAddress,
    amount0: u256,
    amount1: u256,
) {
    mint(token0, lp(), amount0);
    mint(token1, lp(), amount1);
    approve_as(token0, lp(), pool, amount0);
    approve_as(token1, lp(), pool, amount1);
    cheat_caller_address(pool, lp(), CheatSpan::TargetCalls(1));
    IMiniAMMDispatcher { contract_address: pool }.add_liquidity(amount0, amount1);
}

pub fn default_params(usdc: ContractAddress) -> EnvelopeParams {
    EnvelopeParams {
        budget_token: usdc,
        c_tx: C_TX,
        c_cum: C_CUM,
        period_secs: DAY,
        anchor: WINDOW_START,
        max_slippage_bps: MAX_SLIPPAGE_BPS,
        max_deadline_secs: MAX_DEADLINE,
        valid_from: WINDOW_START,
        valid_until: WINDOW_END,
        theta: THETA,
    }
}

pub fn setup() -> Ctx {
    let usdc = deploy_token('USDC', 6);
    let eth = deploy_token('ETH', 18);
    let strk = deploy_token('STRK', 18);
    let wbtc = deploy_token('WBTC', 8);

    // 1 ETH = 3,000 USDC; 1 STRK = 0.5 USDC; 1 WBTC = 100,000 USDC.
    let eth_pool = deploy_pool(eth, usdc, 100 * E18, 300_000 * USDC_UNIT);
    let strk_pool = deploy_pool(strk, usdc, 1_000_000 * E18, 500_000 * USDC_UNIT);
    let backup_pool = deploy_pool(eth, usdc, 100 * E18, 300_000 * USDC_UNIT);
    let unlisted_pool = deploy_pool(eth, usdc, 100 * E18, 300_000 * USDC_UNIT);
    let wbtc_pool = deploy_pool(wbtc, usdc, 10 * WBTC_UNIT, 1_000_000 * USDC_UNIT);

    let registry_class = declare("EnvelopeRegistry").unwrap().contract_class();
    let (registry, _) = registry_class.deploy(@array![]).unwrap();
    let settlement_class = declare("Settlement").unwrap().contract_class();
    let (settlement, _) = settlement_class
        .deploy(@array![owner().into(), registry.into()])
        .unwrap();

    let ctx = Ctx {
        usdc,
        eth,
        strk,
        wbtc,
        eth_pool,
        strk_pool,
        backup_pool,
        unlisted_pool,
        wbtc_pool,
        registry,
        settlement,
    };

    // The owner writes the envelope.
    add_agent(@ctx, agent());

    // The owner funds the vault.
    let s = ISettlementDispatcher { contract_address: settlement };
    let usdc_funds = 10_000 * USDC_UNIT;
    let eth_funds = 10 * E18;
    mint(usdc, owner(), usdc_funds);
    mint(eth, owner(), eth_funds);
    approve_as(usdc, owner(), settlement, usdc_funds);
    approve_as(eth, owner(), settlement, eth_funds);
    cheat_caller_address(settlement, owner(), CheatSpan::TargetCalls(2));
    s.deposit(usdc, usdc_funds);
    s.deposit(eth, eth_funds);

    set_time(@ctx, T0);
    ctx
}

/// The owner writes the standard envelope for `agent_addr` and links the Settlement.
pub fn add_agent(ctx: @Ctx, agent_addr: ContractAddress) {
    let reg = IEnvelopeRegistryDispatcher { contract_address: *ctx.registry };
    // Exactly the 8 owner calls below; a leftover cheat would leak into Settlement's calls.
    cheat_caller_address(*ctx.registry, owner(), CheatSpan::TargetCalls(8));
    reg.set_envelope(agent_addr, default_params(*ctx.usdc));
    reg.set_pool(agent_addr, *ctx.eth_pool, true);
    reg.set_pool(agent_addr, *ctx.strk_pool, true);
    reg.set_token(agent_addr, *ctx.usdc, true);
    reg.set_token(agent_addr, *ctx.eth, true);
    reg.set_token(agent_addr, *ctx.strk, true);
    reg.set_substitute(agent_addr, *ctx.eth_pool, *ctx.backup_pool);
    reg.set_settlement(agent_addr, *ctx.settlement);
}

/// A USDC -> ETH buy on the allowed pool for any agent, with min_out at the slippage floor
/// and the given nonce (ignored in Mode B).
pub fn buy_eth_with_nonce(ctx: @Ctx, usdc_amount: u256, now: u64, nonce: u64) -> Intent {
    Intent {
        pool: *ctx.eth_pool,
        token_in: *ctx.usdc,
        token_out: *ctx.eth,
        amount_in: usdc_amount,
        min_out: slippage_floor(quote(*ctx.eth_pool, *ctx.usdc, usdc_amount)),
        deadline: now + 300,
        nonce,
    }
}

/// Sets block_timestamp for every contract that reads it.
pub fn set_time(ctx: @Ctx, ts: u64) {
    cheat_block_timestamp(*ctx.settlement, ts, CheatSpan::Indefinite);
    cheat_block_timestamp(*ctx.registry, ts, CheatSpan::Indefinite);
}

pub fn registry(ctx: @Ctx) -> IEnvelopeRegistryDispatcher {
    IEnvelopeRegistryDispatcher { contract_address: *ctx.registry }
}

pub fn settlement(ctx: @Ctx) -> ISettlementDispatcher {
    ISettlementDispatcher { contract_address: *ctx.settlement }
}

pub fn quote(pool: ContractAddress, token_in: ContractAddress, amount_in: u256) -> u256 {
    IMiniAMMDispatcher { contract_address: pool }.get_amount_out(token_in, amount_in)
}

/// The lowest min_out the 50 bps slippage rule accepts for this quote.
pub fn slippage_floor(q: u256) -> u256 {
    q * (10000 - MAX_SLIPPAGE_BPS.into()) / 10000
}

/// An intent the agent's off-chain code would build with no state of its own: the nonce is
/// read from chain, min_out sits at the slippage floor of the allowed pool's quote, and the
/// deadline is 300 s ahead.
pub fn intent_on(
    ctx: @Ctx,
    pool: ContractAddress,
    quote_pool: ContractAddress,
    token_in: ContractAddress,
    token_out: ContractAddress,
    amount_in: u256,
    now: u64,
) -> Intent {
    Intent {
        pool,
        token_in,
        token_out,
        amount_in,
        min_out: slippage_floor(quote(quote_pool, token_in, amount_in)),
        deadline: now + 300,
        nonce: settlement(ctx).get_nonce(agent()),
    }
}

/// USDC -> ETH on the allowed ETH/USDC pool; its value is amount_in.
pub fn buy_eth(ctx: @Ctx, usdc_amount: u256, now: u64) -> Intent {
    intent_on(ctx, *ctx.eth_pool, *ctx.eth_pool, *ctx.usdc, *ctx.eth, usdc_amount, now)
}

pub fn submit_as(ctx: @Ctx, caller: ContractAddress, intent: Intent) -> SubmitOutcome {
    cheat_caller_address(*ctx.settlement, caller, CheatSpan::TargetCalls(1));
    settlement(ctx).submit_intent(intent)
}

#[feature("safe_dispatcher")]
pub fn try_submit_as(
    ctx: @Ctx, caller: ContractAddress, intent: Intent,
) -> Result<SubmitOutcome, Array<felt252>> {
    cheat_caller_address(*ctx.settlement, caller, CheatSpan::TargetCalls(1));
    ISettlementSafeDispatcher { contract_address: *ctx.settlement }.submit_intent(intent)
}

/// Asserts the call reverted and its first panic word is `reason`.
pub fn assert_reverted_with<T, +Drop<T>>(res: Result<T, Array<felt252>>, reason: felt252) {
    match res {
        Result::Ok(_) => panic!("expected revert '{}', call succeeded", reason),
        Result::Err(data) => assert_eq!(*data.at(0), reason),
    }
}

/// Five 380 USDC buys: 1,900 USDC of the 2,000 USDC daily cap, each under theta.
pub fn five_buys_of_380(ctx: @Ctx, now: u64) {
    let mut i: u32 = 0;
    while i != 5 {
        let outcome = submit_as(ctx, agent(), buy_eth(ctx, 380 * USDC_UNIT, now));
        assert!(outcome.executed);
        i += 1;
    }
}
