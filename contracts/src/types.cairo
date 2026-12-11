//! Shared data types.

use starknet::ContractAddress;

/// The scalar part of the eight-field envelope. The map fields (M: pools, K: tokens,
/// S: substitutes) live in separate registry storage maps keyed by agent.
#[derive(Copy, Drop, Serde, starknet::Store, PartialEq, Debug)]
pub struct EnvelopeParams {
    /// Token every value, cap and threshold is denominated in (e.g. USDC).
    pub budget_token: ContractAddress,
    /// c_tx: max value of one swap.
    pub c_tx: u256,
    /// c_cum: max value per period.
    pub c_cum: u256,
    /// Period length; 0 means a lifetime budget that never renews.
    pub period_secs: u64,
    /// Period boundaries are at anchor + k * period_secs.
    pub anchor: u64,
    /// A: max slippage of min_out below the allowed pool's quote, in basis points.
    pub max_slippage_bps: u16,
    /// A: an intent's deadline may be at most now + max_deadline_secs.
    pub max_deadline_secs: u64,
    /// W: first block timestamp at which intents are accepted.
    pub valid_from: u64,
    /// W: last block timestamp at which intents are accepted.
    pub valid_until: u64,
    /// theta: a swap worth more than this waits for the owner's approval.
    pub theta: u256,
}

/// A swap the agent asks the owner's vault to make.
#[derive(Copy, Drop, Serde, starknet::Store, PartialEq, Debug)]
pub struct Intent {
    pub pool: ContractAddress,
    pub token_in: ContractAddress,
    pub token_out: ContractAddress,
    pub amount_in: u256,
    pub min_out: u256,
    pub deadline: u64,
    pub nonce: u64,
}

pub const PENDING_NONE: u8 = 0;
pub const PENDING_OPEN: u8 = 1;
pub const PENDING_EXECUTED: u8 = 2;
pub const PENDING_REJECTED: u8 = 3;

/// An intent over theta, waiting for the owner.
#[derive(Copy, Drop, Serde, starknet::Store, PartialEq, Debug)]
pub struct PendingIntent {
    pub agent: ContractAddress,
    pub intent: Intent,
    pub value: u256,
    pub status: u8,
}

/// Mode C: a classical session account allowed to submit intents for an agent.
/// Live while account is non-zero and now <= expires_at (the last valid timestamp, like an
/// intent's deadline). `spent` counts executed swaps since the session was set.
#[derive(Copy, Drop, Serde, starknet::Store, PartialEq, Debug)]
pub struct Session {
    pub account: ContractAddress,
    pub expires_at: u64,
    pub cap: u256,
    pub spent: u256,
}

/// Mode B: a registered root. leaf_count = 0 means not registered. Usable while
/// now <= expiry.
#[derive(Copy, Drop, Serde, starknet::Store, PartialEq, Debug)]
pub struct RootInfo {
    pub leaf_count: u64,
    pub expiry: u64,
}

/// Mode B: one intent of a signed root, with its index and Merkle proof.
#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct BatchItem {
    pub index: u64,
    pub intent: Intent,
    pub proof: Span<felt252>,
}

/// What `submit_intent` did: executed now (amount_out set) or stored as pending (pending_id set).
#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct SubmitOutcome {
    pub executed: bool,
    pub amount_out: u256,
    pub value: u256,
    pub pending_id: u64,
}
