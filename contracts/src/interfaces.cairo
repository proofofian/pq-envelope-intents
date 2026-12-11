//! Contract interfaces.

use starknet::ContractAddress;
use crate::types::{EnvelopeParams, Intent, PendingIntent, SubmitOutcome};

#[starknet::interface]
pub trait IERC20<TState> {
    fn name(self: @TState) -> felt252;
    fn symbol(self: @TState) -> felt252;
    fn decimals(self: @TState) -> u8;
    fn total_supply(self: @TState) -> u256;
    fn balance_of(self: @TState, account: ContractAddress) -> u256;
    fn allowance(self: @TState, owner: ContractAddress, spender: ContractAddress) -> u256;
    fn transfer(ref self: TState, recipient: ContractAddress, amount: u256) -> bool;
    fn transfer_from(
        ref self: TState, sender: ContractAddress, recipient: ContractAddress, amount: u256,
    ) -> bool;
    fn approve(ref self: TState, spender: ContractAddress, amount: u256) -> bool;
}

/// Test-only minting.
#[starknet::interface]
pub trait IMockToken<TState> {
    fn mint(ref self: TState, to: ContractAddress, amount: u256);
}

#[starknet::interface]
pub trait IMiniAMM<TState> {
    fn token0(self: @TState) -> ContractAddress;
    fn token1(self: @TState) -> ContractAddress;
    fn get_reserves(self: @TState) -> (u256, u256);
    fn add_liquidity(ref self: TState, amount0: u256, amount1: u256);
    fn get_amount_out(self: @TState, token_in: ContractAddress, amount_in: u256) -> u256;
    fn swap(
        ref self: TState,
        token_in: ContractAddress,
        amount_in: u256,
        min_out: u256,
        to: ContractAddress,
    ) -> u256;
}

#[starknet::interface]
pub trait IEnvelopeRegistry<TState> {
    // Owner-only writers. The first call to set_envelope for an agent makes the caller its owner.
    fn set_envelope(ref self: TState, agent: ContractAddress, params: EnvelopeParams);
    fn set_pool(ref self: TState, agent: ContractAddress, pool: ContractAddress, allowed: bool);
    fn set_token(ref self: TState, agent: ContractAddress, token: ContractAddress, allowed: bool);
    fn set_substitute(
        ref self: TState, agent: ContractAddress, pool: ContractAddress, backup: ContractAddress,
    );
    fn set_settlement(ref self: TState, agent: ContractAddress, settlement: ContractAddress);
    // Settlement-only ledger writer.
    fn record_spend(ref self: TState, agent: ContractAddress, value: u256);
    // Views.
    fn get_owner(self: @TState, agent: ContractAddress) -> ContractAddress;
    fn get_envelope(self: @TState, agent: ContractAddress) -> EnvelopeParams;
    fn is_pool_allowed(self: @TState, agent: ContractAddress, pool: ContractAddress) -> bool;
    fn is_token_allowed(self: @TState, agent: ContractAddress, token: ContractAddress) -> bool;
    fn get_substitute(
        self: @TState, agent: ContractAddress, pool: ContractAddress,
    ) -> ContractAddress;
    fn get_primary_for(
        self: @TState, agent: ContractAddress, backup: ContractAddress,
    ) -> ContractAddress;
    fn get_settlement(self: @TState, agent: ContractAddress) -> ContractAddress;
    fn current_period(self: @TState, agent: ContractAddress) -> u64;
    fn spent_in_current_period(self: @TState, agent: ContractAddress) -> u256;
    /// The raw stored ledger: (period index, spent in that period).
    fn get_ledger(self: @TState, agent: ContractAddress) -> (u64, u256);
}

#[starknet::interface]
pub trait ISettlement<TState> {
    fn deposit(ref self: TState, token: ContractAddress, amount: u256);
    fn withdraw(ref self: TState, token: ContractAddress, amount: u256);
    fn submit_intent(ref self: TState, intent: Intent) -> SubmitOutcome;
    fn approve_pending(ref self: TState, id: u64) -> u256;
    fn reject_pending(ref self: TState, id: u64);
    fn get_owner(self: @TState) -> ContractAddress;
    fn get_registry(self: @TState) -> ContractAddress;
    fn get_nonce(self: @TState, agent: ContractAddress) -> u64;
    fn get_pending(self: @TState, id: u64) -> PendingIntent;
    fn pending_count(self: @TState) -> u64;
}
