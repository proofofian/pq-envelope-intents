//! EnvelopeRegistry: one eight-field envelope per agent, plus the on-chain spend ledger.
//!
//! Eight fields: c_tx, c_cum (with period_secs and anchor), M (pools), K (tokens),
//! A (slippage, deadline), W (validity window), S (named backup pools), theta (approval
//! threshold). The scalar fields are an `EnvelopeParams`; M, K and S are maps keyed by agent.
//!
//! Only the envelope's owner writes it. The ledger (spent in the current period and the period
//! index it belongs to) is written only by the Settlement contract the owner linked, once. It
//! lives here on chain, so restarting the agent cannot reset it.
//!
//! Mode C sessions also live here: the owner may name one classical session account per
//! agent, live for at most one hour, with its own spend cap (at most c_cum). Only Settlement
//! adds to a session's spend.

/// The longest a Mode C session may live, in seconds.
pub const MAX_SESSION_SECS: u64 = 3600;

/// Period index of `now`. period_secs = 0 is a lifetime budget: always period 0.
pub fn period_index(period_secs: u64, anchor: u64, now: u64) -> u64 {
    if period_secs == 0 || now < anchor {
        0
    } else {
        (now - anchor) / period_secs
    }
}

#[starknet::contract]
pub mod EnvelopeRegistry {
    use core::num::traits::Zero;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use crate::interfaces::IEnvelopeRegistry;
    use crate::types::{EnvelopeParams, Session};
    use super::{MAX_SESSION_SECS, period_index};

    #[storage]
    struct Storage {
        owners: Map<ContractAddress, ContractAddress>,
        params: Map<ContractAddress, EnvelopeParams>,
        // M: (agent, pool) -> allowed
        pools: Map<(ContractAddress, ContractAddress), bool>,
        // K: (agent, token) -> allowed
        tokens: Map<(ContractAddress, ContractAddress), bool>,
        // S: (agent, allowed pool) -> named backup, and the reverse (agent, backup) -> pool
        substitutes: Map<(ContractAddress, ContractAddress), ContractAddress>,
        primaries: Map<(ContractAddress, ContractAddress), ContractAddress>,
        settlements: Map<ContractAddress, ContractAddress>,
        // Ledger
        ledger_period: Map<ContractAddress, u64>,
        ledger_spent: Map<ContractAddress, u256>,
        // Mode C: agent -> session, and session account -> agent it acts for.
        sessions: Map<ContractAddress, Session>,
        session_agents: Map<ContractAddress, ContractAddress>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        EnvelopeSet: EnvelopeSet,
        PoolSet: PoolSet,
        TokenSet: TokenSet,
        SubstituteSet: SubstituteSet,
        SettlementSet: SettlementSet,
        SpendRecorded: SpendRecorded,
        SessionSet: SessionSet,
        SessionRevoked: SessionRevoked,
        SessionSpendRecorded: SessionSpendRecorded,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SessionSet {
        #[key]
        pub agent: ContractAddress,
        pub session_account: ContractAddress,
        pub expires_at: u64,
        pub cap: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SessionRevoked {
        #[key]
        pub agent: ContractAddress,
        pub session_account: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SessionSpendRecorded {
        #[key]
        pub agent: ContractAddress,
        pub session_account: ContractAddress,
        pub value: u256,
        pub spent: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct EnvelopeSet {
        #[key]
        pub agent: ContractAddress,
        pub owner: ContractAddress,
        pub params: EnvelopeParams,
    }

    #[derive(Drop, starknet::Event)]
    pub struct PoolSet {
        #[key]
        pub agent: ContractAddress,
        pub pool: ContractAddress,
        pub allowed: bool,
    }

    #[derive(Drop, starknet::Event)]
    pub struct TokenSet {
        #[key]
        pub agent: ContractAddress,
        pub token: ContractAddress,
        pub allowed: bool,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SubstituteSet {
        #[key]
        pub agent: ContractAddress,
        pub pool: ContractAddress,
        pub backup: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SettlementSet {
        #[key]
        pub agent: ContractAddress,
        pub settlement: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct SpendRecorded {
        #[key]
        pub agent: ContractAddress,
        pub period: u64,
        pub value: u256,
        pub spent: u256,
    }

    #[abi(embed_v0)]
    impl EnvelopeRegistryImpl of IEnvelopeRegistry<ContractState> {
        fn set_envelope(ref self: ContractState, agent: ContractAddress, params: EnvelopeParams) {
            let caller = get_caller_address();
            assert(!agent.is_zero(), 'envelope: agent');
            let owner = self.owners.read(agent);
            if owner.is_zero() {
                // First write claims the envelope. The agent may not own its own envelope.
                assert(caller != agent, 'envelope: agent is owner');
                self.owners.write(agent, caller);
            } else {
                assert(owner == caller, 'not owner');
            }
            assert(!params.budget_token.is_zero(), 'envelope: budget token');
            assert(params.max_slippage_bps <= 10000, 'envelope: slippage');
            assert(params.valid_from <= params.valid_until, 'envelope: window');
            assert(params.anchor <= params.valid_from, 'envelope: anchor');
            self.params.write(agent, params);
            self.emit(EnvelopeSet { agent, owner: caller, params });
        }

        fn set_pool(
            ref self: ContractState, agent: ContractAddress, pool: ContractAddress, allowed: bool,
        ) {
            self._assert_owner(agent);
            assert(!pool.is_zero(), 'M: zero pool');
            self.pools.write((agent, pool), allowed);
            self.emit(PoolSet { agent, pool, allowed });
        }

        fn set_token(
            ref self: ContractState, agent: ContractAddress, token: ContractAddress, allowed: bool,
        ) {
            self._assert_owner(agent);
            assert(!token.is_zero(), 'K: zero token');
            self.tokens.write((agent, token), allowed);
            self.emit(TokenSet { agent, token, allowed });
        }

        /// Names `backup` as the substitute for `pool`; a zero backup clears it. Each backup
        /// serves at most one pool per agent.
        fn set_substitute(
            ref self: ContractState,
            agent: ContractAddress,
            pool: ContractAddress,
            backup: ContractAddress,
        ) {
            self._assert_owner(agent);
            assert(!pool.is_zero(), 'S: zero pool');
            assert(pool != backup, 'S: backup is pool');
            let old = self.substitutes.read((agent, pool));
            if !old.is_zero() {
                self.primaries.write((agent, old), Zero::zero());
            }
            if !backup.is_zero() {
                assert(self.primaries.read((agent, backup)).is_zero(), 'S: backup taken');
                self.primaries.write((agent, backup), pool);
            }
            self.substitutes.write((agent, pool), backup);
            self.emit(SubstituteSet { agent, pool, backup });
        }

        /// Links the Settlement contract allowed to write this agent's ledger. Set once.
        fn set_settlement(
            ref self: ContractState, agent: ContractAddress, settlement: ContractAddress,
        ) {
            self._assert_owner(agent);
            assert(!settlement.is_zero(), 'settlement: zero');
            assert(self.settlements.read(agent).is_zero(), 'settlement: already set');
            self.settlements.write(agent, settlement);
            self.emit(SettlementSet { agent, settlement });
        }

        fn record_spend(ref self: ContractState, agent: ContractAddress, value: u256) {
            let settlement = self.settlements.read(agent);
            assert(
                !settlement.is_zero() && get_caller_address() == settlement, 'not settlement',
            );
            let params = self.params.read(agent);
            let period = period_index(params.period_secs, params.anchor, get_block_timestamp());
            let spent = self._spent_in(agent, period);
            let new_spent = spent + value;
            // Defence in depth: Settlement checks this first with the same reason.
            assert(new_spent <= params.c_cum, 'c_cum');
            self.ledger_period.write(agent, period);
            self.ledger_spent.write(agent, new_spent);
            self.emit(SpendRecorded { agent, period, value, spent: new_spent });
        }

        fn get_owner(self: @ContractState, agent: ContractAddress) -> ContractAddress {
            self.owners.read(agent)
        }

        fn get_envelope(self: @ContractState, agent: ContractAddress) -> EnvelopeParams {
            self.params.read(agent)
        }

        fn is_pool_allowed(
            self: @ContractState, agent: ContractAddress, pool: ContractAddress,
        ) -> bool {
            self.pools.read((agent, pool))
        }

        fn is_token_allowed(
            self: @ContractState, agent: ContractAddress, token: ContractAddress,
        ) -> bool {
            self.tokens.read((agent, token))
        }

        fn get_substitute(
            self: @ContractState, agent: ContractAddress, pool: ContractAddress,
        ) -> ContractAddress {
            self.substitutes.read((agent, pool))
        }

        fn get_primary_for(
            self: @ContractState, agent: ContractAddress, backup: ContractAddress,
        ) -> ContractAddress {
            self.primaries.read((agent, backup))
        }

        fn get_settlement(self: @ContractState, agent: ContractAddress) -> ContractAddress {
            self.settlements.read(agent)
        }

        fn current_period(self: @ContractState, agent: ContractAddress) -> u64 {
            let params = self.params.read(agent);
            period_index(params.period_secs, params.anchor, get_block_timestamp())
        }

        fn spent_in_current_period(self: @ContractState, agent: ContractAddress) -> u256 {
            let params = self.params.read(agent);
            let period = period_index(params.period_secs, params.anchor, get_block_timestamp());
            self._spent_in(agent, period)
        }

        fn get_ledger(self: @ContractState, agent: ContractAddress) -> (u64, u256) {
            (self.ledger_period.read(agent), self.ledger_spent.read(agent))
        }

        /// Names `session_account` as the agent's Mode C session, replacing any previous one
        /// and starting its spend at 0.
        fn set_session(
            ref self: ContractState,
            agent: ContractAddress,
            session_account: ContractAddress,
            expires_at: u64,
            session_cap: u256,
        ) {
            self._assert_owner(agent);
            assert(!session_account.is_zero(), 'C: zero session');
            assert(session_account != agent, 'C: session is agent');
            let now = get_block_timestamp();
            assert(expires_at > now, 'C: expires_at past');
            assert(expires_at <= now + MAX_SESSION_SECS, 'C: session too long');
            assert(session_cap <= self.params.read(agent).c_cum, 'C: cap above c_cum');
            // A session account acts for one agent at a time. Another agent's live session
            // blocks it; a stale mapping (expired or replaced) does not.
            let other = self.session_agents.read(session_account);
            if !other.is_zero() && other != agent {
                let s = self.sessions.read(other);
                assert(!(s.account == session_account && now <= s.expires_at), 'C: session in use');
            }
            let old = self.sessions.read(agent);
            if !old.account.is_zero() && self.session_agents.read(old.account) == agent {
                self.session_agents.write(old.account, Zero::zero());
            }
            self
                .sessions
                .write(
                    agent, Session { account: session_account, expires_at, cap: session_cap, spent: 0 },
                );
            self.session_agents.write(session_account, agent);
            self.emit(SessionSet { agent, session_account, expires_at, cap: session_cap });
        }

        fn revoke_session(ref self: ContractState, agent: ContractAddress) {
            self._assert_owner(agent);
            let old = self.sessions.read(agent);
            if !old.account.is_zero() && self.session_agents.read(old.account) == agent {
                self.session_agents.write(old.account, Zero::zero());
            }
            self
                .sessions
                .write(
                    agent,
                    Session { account: Zero::zero(), expires_at: 0, cap: 0, spent: 0 },
                );
            self.emit(SessionRevoked { agent, session_account: old.account });
        }

        fn record_session_spend(
            ref self: ContractState,
            agent: ContractAddress,
            session_account: ContractAddress,
            value: u256,
        ) {
            let settlement = self.settlements.read(agent);
            assert(
                !settlement.is_zero() && get_caller_address() == settlement, 'not settlement',
            );
            let mut s = self.sessions.read(agent);
            assert(!s.account.is_zero() && s.account == session_account, 'C: no session');
            assert(get_block_timestamp() <= s.expires_at, 'C: expired');
            // Defence in depth: Settlement checks this first with the same reason.
            assert(s.spent + value <= s.cap, 'C: session cap');
            s.spent += value;
            self.sessions.write(agent, s);
            self.emit(SessionSpendRecorded { agent, session_account, value, spent: s.spent });
        }

        fn get_session(self: @ContractState, agent: ContractAddress) -> Session {
            self.sessions.read(agent)
        }

        fn get_session_agent(
            self: @ContractState, session_account: ContractAddress,
        ) -> ContractAddress {
            self.session_agents.read(session_account)
        }

        /// What a classical session key could still move for this agent right now: 0 with no
        /// live session, else min(session_cap - session spent, c_cum - spent this period).
        /// Mode A and Mode B expose 0: in them nothing classical can authorize a swap, only the
        /// agent's Falcon-512 account (directly, or by signing a Merkle root).
        fn quantum_exposure(self: @ContractState, agent: ContractAddress) -> u256 {
            let s = self.sessions.read(agent);
            let now = get_block_timestamp();
            if s.account.is_zero() || now > s.expires_at
                || self.session_agents.read(s.account) != agent {
                return 0;
            }
            let session_left = if s.cap > s.spent {
                s.cap - s.spent
            } else {
                0
            };
            let params = self.params.read(agent);
            let spent = self._spent_in(agent, period_index(params.period_secs, params.anchor, now));
            let period_left = if params.c_cum > spent {
                params.c_cum - spent
            } else {
                0
            };
            if session_left < period_left {
                session_left
            } else {
                period_left
            }
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn _assert_owner(self: @ContractState, agent: ContractAddress) {
            let owner = self.owners.read(agent);
            assert(!owner.is_zero() && owner == get_caller_address(), 'not owner');
        }

        /// Spent in `period`: the stored amount if the ledger belongs to that period, else 0.
        fn _spent_in(self: @ContractState, agent: ContractAddress, period: u64) -> u256 {
            if self.ledger_period.read(agent) == period {
                self.ledger_spent.read(agent)
            } else {
                0
            }
        }
    }
}
