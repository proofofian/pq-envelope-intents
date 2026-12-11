//! Settlement: the owner's vault, and the only place an agent's swap executes.
//!
//! The owner deposits and withdraws; the agent never holds funds. In Mode A the agent's own
//! account is a Falcon-512 account, so its transactions are already Falcon-signed and validated
//! by the protocol; this contract checks only WHO calls (the envelope's agent, or the owner) and
//! WHAT the swap does (the envelope rules), in this order:
//!
//!   W      valid_from <= now <= valid_until; now <= deadline <= now + max_deadline_secs
//!   A      min_out > 0; min_out >= quote * (10000 - max_slippage_bps) / 10000, quote from the
//!          allowed pool
//!   M, S   pool allowed, or the named backup of an allowed pool quoting the same or better
//!   K      token_in and token_out allowed
//!   c_tx   value <= c_tx
//!   c_cum  spent this period + value <= c_cum
//!   theta  value > theta: store as pending for the owner instead of swapping
//!
//! One Settlement serves one owner; it accepts intents from any agent whose envelope belongs to
//! that owner and links this contract as its settlement.

#[starknet::contract]
pub mod Settlement {
    use core::num::traits::Zero;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use crate::interfaces::{
        IERC20Dispatcher, IERC20DispatcherTrait, IEnvelopeRegistryDispatcher,
        IEnvelopeRegistryDispatcherTrait, IMiniAMMDispatcher, IMiniAMMDispatcherTrait, ISettlement,
    };
    use crate::types::{
        EnvelopeParams, Intent, PENDING_EXECUTED, PENDING_OPEN, PENDING_REJECTED, PendingIntent,
        SubmitOutcome,
    };

    #[storage]
    struct Storage {
        owner: ContractAddress,
        registry: ContractAddress,
        nonces: Map<ContractAddress, u64>,
        pending: Map<u64, PendingIntent>,
        pending_count: u64,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        Deposited: Deposited,
        Withdrawn: Withdrawn,
        IntentExecuted: IntentExecuted,
        IntentPending: IntentPending,
        PendingRejected: PendingRejected,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Deposited {
        #[key]
        pub token: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Withdrawn {
        #[key]
        pub token: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct IntentExecuted {
        #[key]
        pub agent: ContractAddress,
        pub nonce: u64,
        /// 0 for a direct submit; the pending id for an owner-approved one.
        pub pending_id: u64,
        pub pool: ContractAddress,
        pub token_in: ContractAddress,
        pub token_out: ContractAddress,
        pub amount_in: u256,
        pub amount_out: u256,
        pub value: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct IntentPending {
        #[key]
        pub agent: ContractAddress,
        pub id: u64,
        pub nonce: u64,
        pub intent: Intent,
        pub value: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct PendingRejected {
        #[key]
        pub agent: ContractAddress,
        pub id: u64,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress, registry: ContractAddress) {
        assert(!owner.is_zero(), 'settlement: owner');
        assert(!registry.is_zero(), 'settlement: registry');
        self.owner.write(owner);
        self.registry.write(registry);
    }

    #[abi(embed_v0)]
    impl SettlementImpl of ISettlement<ContractState> {
        fn deposit(ref self: ContractState, token: ContractAddress, amount: u256) {
            let owner = self._assert_owner();
            IERC20Dispatcher { contract_address: token }
                .transfer_from(owner, get_contract_address(), amount);
            self.emit(Deposited { token, amount });
        }

        fn withdraw(ref self: ContractState, token: ContractAddress, amount: u256) {
            let owner = self._assert_owner();
            IERC20Dispatcher { contract_address: token }.transfer(owner, amount);
            self.emit(Withdrawn { token, amount });
        }

        fn submit_intent(ref self: ContractState, intent: Intent) -> SubmitOutcome {
            let agent = get_caller_address();
            let registry = self._registry();
            self._assert_agent_linked(registry, agent);

            let nonce = self.nonces.read(agent);
            assert(intent.nonce == nonce, 'nonce');

            let params = registry.get_envelope(agent);
            let value = self._check(registry, agent, @params, intent);

            // The nonce is consumed whether the intent executes now or waits for the owner.
            self.nonces.write(agent, nonce + 1);

            if value > params.theta {
                let id = self.pending_count.read() + 1;
                self.pending_count.write(id);
                self.pending.write(id, PendingIntent { agent, intent, value, status: PENDING_OPEN });
                self.emit(IntentPending { agent, id, nonce, intent, value });
                return SubmitOutcome { executed: false, amount_out: 0, value, pending_id: id };
            }

            let amount_out = self._execute(registry, agent, intent, value, 0);
            SubmitOutcome { executed: true, amount_out, value, pending_id: 0 }
        }

        fn approve_pending(ref self: ContractState, id: u64) -> u256 {
            self._assert_owner();
            let mut pending = self.pending.read(id);
            assert(pending.status == PENDING_OPEN, 'pending: not open');
            let registry = self._registry();
            self._assert_agent_linked(registry, pending.agent);

            // Every check except theta, against the current time, envelope and ledger.
            let params = registry.get_envelope(pending.agent);
            let value = self._check(registry, pending.agent, @params, pending.intent);

            pending.status = PENDING_EXECUTED;
            pending.value = value;
            self.pending.write(id, pending);
            self._execute(registry, pending.agent, pending.intent, value, id)
        }

        fn reject_pending(ref self: ContractState, id: u64) {
            self._assert_owner();
            let mut pending = self.pending.read(id);
            assert(pending.status == PENDING_OPEN, 'pending: not open');
            pending.status = PENDING_REJECTED;
            self.pending.write(id, pending);
            self.emit(PendingRejected { agent: pending.agent, id });
        }

        fn get_owner(self: @ContractState) -> ContractAddress {
            self.owner.read()
        }

        fn get_registry(self: @ContractState) -> ContractAddress {
            self.registry.read()
        }

        fn get_nonce(self: @ContractState, agent: ContractAddress) -> u64 {
            self.nonces.read(agent)
        }

        fn get_pending(self: @ContractState, id: u64) -> PendingIntent {
            self.pending.read(id)
        }

        fn pending_count(self: @ContractState) -> u64 {
            self.pending_count.read()
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn _registry(self: @ContractState) -> IEnvelopeRegistryDispatcher {
            IEnvelopeRegistryDispatcher { contract_address: self.registry.read() }
        }

        fn _assert_owner(self: @ContractState) -> ContractAddress {
            let owner = self.owner.read();
            assert(get_caller_address() == owner, 'not owner');
            owner
        }

        /// The caller must be an agent whose envelope this vault's owner wrote, and whose
        /// ledger this contract writes.
        fn _assert_agent_linked(
            self: @ContractState, registry: IEnvelopeRegistryDispatcher, agent: ContractAddress,
        ) {
            assert(registry.get_owner(agent) == self.owner.read(), 'not agent');
            assert(
                registry.get_settlement(agent) == get_contract_address(), 'settlement: not linked',
            );
        }

        /// Runs every envelope check except theta, in the documented order, and returns the
        /// intent's value in the budget token.
        fn _check(
            self: @ContractState,
            registry: IEnvelopeRegistryDispatcher,
            agent: ContractAddress,
            params: @EnvelopeParams,
            intent: Intent,
        ) -> u256 {
            let now = get_block_timestamp();

            // W: validity window and deadline.
            assert(*params.valid_from <= now && now <= *params.valid_until, 'W: window');
            assert(intent.deadline >= now, 'W: expired');
            assert(intent.deadline <= now + *params.max_deadline_secs, 'A: deadline');

            // A: min_out set, and within the slippage floor of the allowed pool's quote.
            assert(intent.amount_in > 0, 'intent: amount');
            assert(intent.min_out > 0, 'A: min_out');
            // The allowed pool this intent is for: the pool itself, or the allowed pool that
            // names it as backup. Registry reads only; an unknown pool is never called.
            let allowed_pool = if registry.is_pool_allowed(agent, intent.pool) {
                intent.pool
            } else {
                let primary = registry.get_primary_for(agent, intent.pool);
                if !primary.is_zero() && registry.is_pool_allowed(agent, primary) {
                    primary
                } else {
                    Zero::zero()
                }
            };
            let mut quote: u256 = 0;
            if !allowed_pool.is_zero() {
                assert_pair(allowed_pool, intent.token_in, intent.token_out);
                quote = IMiniAMMDispatcher { contract_address: allowed_pool }
                    .get_amount_out(intent.token_in, intent.amount_in);
                let bps: u256 = (*params.max_slippage_bps).into();
                assert(intent.min_out >= quote * (10000 - bps) / 10000, 'A: slippage');
            }

            // M and S: allowed pool, or its named backup at the same or better quote.
            assert(!allowed_pool.is_zero(), 'M: pool');
            let mut exec_quote = quote;
            if allowed_pool != intent.pool {
                assert_pair(intent.pool, intent.token_in, intent.token_out);
                exec_quote = IMiniAMMDispatcher { contract_address: intent.pool }
                    .get_amount_out(intent.token_in, intent.amount_in);
                assert(exec_quote >= quote, 'S: worse price');
            }

            // K: both tokens allowed.
            assert(
                registry.is_token_allowed(agent, intent.token_in)
                    && registry.is_token_allowed(agent, intent.token_out),
                'K: token',
            );

            // Value in the budget token: amount_in if paying in it, else the pool's quote.
            let budget = *params.budget_token;
            let value = if intent.token_in == budget {
                intent.amount_in
            } else {
                assert(intent.token_out == budget, 'value: unpriced');
                exec_quote
            };

            assert(value <= *params.c_tx, 'c_tx');
            assert(registry.spent_in_current_period(agent) + value <= *params.c_cum, 'c_cum');
            value
        }

        fn _execute(
            ref self: ContractState,
            registry: IEnvelopeRegistryDispatcher,
            agent: ContractAddress,
            intent: Intent,
            value: u256,
            pending_id: u64,
        ) -> u256 {
            let this = get_contract_address();
            IERC20Dispatcher { contract_address: intent.token_in }
                .approve(intent.pool, intent.amount_in);
            let amount_out = IMiniAMMDispatcher { contract_address: intent.pool }
                .swap(intent.token_in, intent.amount_in, intent.min_out, this);
            registry.record_spend(agent, value);
            self
                .emit(
                    IntentExecuted {
                        agent,
                        nonce: intent.nonce,
                        pending_id,
                        pool: intent.pool,
                        token_in: intent.token_in,
                        token_out: intent.token_out,
                        amount_in: intent.amount_in,
                        amount_out,
                        value,
                    },
                );
            amount_out
        }
    }

    /// The pool must trade exactly token_in against token_out.
    fn assert_pair(pool: ContractAddress, token_in: ContractAddress, token_out: ContractAddress) {
        let amm = IMiniAMMDispatcher { contract_address: pool };
        let t0 = amm.token0();
        let t1 = amm.token1();
        assert(
            (token_in == t0 && token_out == t1) || (token_in == t1 && token_out == t0),
            'intent: pair',
        );
    }
}
