//! Settlement: the owner's vault, and the only place an agent's swap executes.
//!
//! The owner deposits and withdraws; the agent never holds funds. An intent reaches this
//! contract in one of three ways:
//!
//! - Mode A: the agent's own account (a Falcon-512 account) calls `submit_intent`. The protocol
//!   has already verified its Falcon signature; this contract checks WHO calls and WHAT the swap
//!   does.
//! - Mode B: the agent's Falcon-512 account signs one Merkle root over N intents. Anyone may
//!   `register_root` (the signature is checked once, through the agent account's SNIP-6
//!   `is_valid_signature`) and then `submit_from_root` / `submit_batch` intents with proofs.
//!   Each leaf can be used once.
//! - Mode C: the agent's current session account (a classical account named by the owner, for
//!   at most one hour, with its own spend cap) calls `submit_intent` on the agent's behalf.
//!
//! Every intent, in every mode, passes the same envelope checks in this order, against the same
//! per-agent ledger:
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
//! One Settlement serves one owner; it accepts intents for any agent whose envelope belongs to
//! that owner and links this contract as its settlement.

#[starknet::contract]
pub mod Settlement {
    use core::num::traits::Zero;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{
        ContractAddress, get_block_timestamp, get_caller_address, get_contract_address,
        get_tx_info,
    };
    use crate::interfaces::{
        IERC20Dispatcher, IERC20DispatcherTrait, IEnvelopeRegistryDispatcher,
        IEnvelopeRegistryDispatcherTrait, IMiniAMMDispatcher, IMiniAMMDispatcherTrait,
        ISRC6SignatureDispatcher, ISRC6SignatureDispatcherTrait, ISettlement,
    };
    use crate::merkle::{leaf_hash, root_from_proof, root_message_hash, tree_depth};
    use crate::types::{
        BatchItem, EnvelopeParams, Intent, PENDING_EXECUTED, PENDING_OPEN, PENDING_REJECTED,
        PendingIntent, RootInfo, SubmitOutcome,
    };

    #[storage]
    struct Storage {
        owner: ContractAddress,
        registry: ContractAddress,
        nonces: Map<ContractAddress, u64>,
        pending: Map<u64, PendingIntent>,
        pending_count: u64,
        // Mode B: (agent, root) -> registration, and leaf hash -> used.
        roots: Map<(ContractAddress, felt252), RootInfo>,
        used_leaves: Map<felt252, bool>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        Deposited: Deposited,
        Withdrawn: Withdrawn,
        IntentExecuted: IntentExecuted,
        IntentPending: IntentPending,
        PendingRejected: PendingRejected,
        RootRegistered: RootRegistered,
        LeafUsed: LeafUsed,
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

    #[derive(Drop, starknet::Event)]
    pub struct RootRegistered {
        #[key]
        pub agent: ContractAddress,
        pub root: felt252,
        pub leaf_count: u64,
        pub expiry: u64,
        pub message_hash: felt252,
    }

    #[derive(Drop, starknet::Event)]
    pub struct LeafUsed {
        #[key]
        pub agent: ContractAddress,
        pub root: felt252,
        pub index: u64,
        pub leaf: felt252,
        /// 0 if the intent executed; else the pending id it was stored under.
        pub pending_id: u64,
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

        /// Mode A (the caller is the agent) or Mode C (the caller is the agent's session).
        fn submit_intent(ref self: ContractState, intent: Intent) -> SubmitOutcome {
            let caller = get_caller_address();
            let registry = self._registry();

            // Who is this for? The caller itself if it is one of this owner's agents (Mode A),
            // otherwise the agent whose current session account it is (Mode C).
            let mut agent = caller;
            let mut session_account: ContractAddress = Zero::zero();
            if registry.get_owner(caller) != self.owner.read() {
                let for_agent = registry.get_session_agent(caller);
                assert(!for_agent.is_zero(), 'not agent');
                assert(registry.get_session(for_agent).account == caller, 'not agent');
                agent = for_agent;
                session_account = caller;
            }
            let is_session = !session_account.is_zero();
            self._assert_agent_linked(registry, agent);
            if is_session {
                let session = registry.get_session(agent);
                assert(get_block_timestamp() <= session.expires_at, 'C: expired');
            }

            let nonce = self.nonces.read(agent);
            assert(intent.nonce == nonce, 'nonce');

            let params = registry.get_envelope(agent);
            let value = self._check(registry, agent, @params, intent);
            if is_session {
                let session = registry.get_session(agent);
                assert(session.spent + value <= session.cap, 'C: session cap');
            }

            // The nonce is consumed whether the intent executes now or waits for the owner.
            self.nonces.write(agent, nonce + 1);

            if value > params.theta {
                // A session's pending intent does not count toward its spend: only the
                // owner's approval can execute it.
                let id = self._store_pending(agent, intent, value);
                return SubmitOutcome { executed: false, amount_out: 0, value, pending_id: id };
            }

            let amount_out = self._execute(registry, agent, intent, value, 0);
            if is_session {
                registry.record_session_spend(agent, session_account, value);
            }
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

        /// Mode B. Callable by anyone (typically a solver). The Falcon-512 check happens once,
        /// here, inside the agent's own account: this contract never verifies Falcon itself.
        fn register_root(
            ref self: ContractState,
            agent: ContractAddress,
            root: felt252,
            leaf_count: u64,
            expiry: u64,
            signature: Array<felt252>,
        ) {
            let registry = self._registry();
            self._assert_agent_linked(registry, agent);
            assert(leaf_count > 0, 'B: index');
            let now = get_block_timestamp();
            assert(expiry > now, 'B: expired');
            let params = registry.get_envelope(agent);
            assert(expiry <= now + params.max_deadline_secs, 'B: expiry too far');

            let message_hash = root_message_hash(
                get_tx_info().unbox().chain_id, get_contract_address(), agent, root, leaf_count,
                expiry,
            );
            let result = ISRC6SignatureDispatcher { contract_address: agent }
                .is_valid_signature(message_hash, signature);
            assert(result == starknet::VALIDATED, 'B: signature');

            self.roots.write((agent, root), RootInfo { leaf_count, expiry });
            self.emit(RootRegistered { agent, root, leaf_count, expiry, message_hash });
        }

        /// Mode B. Callable by anyone. The intent must prove it is leaf `index` of a registered,
        /// unexpired root for `agent`, unused so far; then it passes the Mode A envelope checks.
        fn submit_from_root(
            ref self: ContractState,
            agent: ContractAddress,
            root: felt252,
            index: u64,
            intent: Intent,
            proof: Span<felt252>,
        ) -> SubmitOutcome {
            let registry = self._registry();
            self._submit_leaf(registry, agent, root, index, intent, proof)
        }

        /// Mode B, many leaves in one transaction. If any item fails a check the whole
        /// transaction reverts. A solver should simulate first and leave out failing items:
        /// it can, because each item proves itself against the signed root independently.
        fn submit_batch(
            ref self: ContractState, agent: ContractAddress, root: felt252, items: Array<BatchItem>,
        ) -> Array<SubmitOutcome> {
            let registry = self._registry();
            let mut outcomes = array![];
            for item in items {
                outcomes
                    .append(
                        self._submit_leaf(registry, agent, root, item.index, item.intent, item.proof),
                    );
            }
            outcomes
        }

        fn get_root(self: @ContractState, agent: ContractAddress, root: felt252) -> RootInfo {
            self.roots.read((agent, root))
        }

        fn is_leaf_used(self: @ContractState, leaf: felt252) -> bool {
            self.used_leaves.read(leaf)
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

        /// The agent's envelope must be written by this vault's owner, and must name this
        /// contract as the writer of its ledger.
        fn _assert_agent_linked(
            self: @ContractState, registry: IEnvelopeRegistryDispatcher, agent: ContractAddress,
        ) {
            assert(registry.get_owner(agent) == self.owner.read(), 'not agent');
            assert(
                registry.get_settlement(agent) == get_contract_address(), 'settlement: not linked',
            );
        }

        /// Mode B leaf checks, then the shared envelope checks, then execute or store pending.
        /// The leaf is marked used either way.
        fn _submit_leaf(
            ref self: ContractState,
            registry: IEnvelopeRegistryDispatcher,
            agent: ContractAddress,
            root: felt252,
            index: u64,
            intent: Intent,
            proof: Span<felt252>,
        ) -> SubmitOutcome {
            self._assert_agent_linked(registry, agent);
            let info = self.roots.read((agent, root));
            assert(info.leaf_count > 0, 'B: not registered');
            assert(get_block_timestamp() <= info.expiry, 'B: expired');
            assert(index < info.leaf_count, 'B: index');
            let leaf = leaf_hash(
                get_tx_info().unbox().chain_id, get_contract_address(), agent, index, @intent,
            );
            assert(!self.used_leaves.read(leaf), 'B: used');
            assert(
                proof.len() == tree_depth(info.leaf_count)
                    && root_from_proof(leaf, index, proof) == root,
                'B: proof',
            );

            let params = registry.get_envelope(agent);
            let value = self._check(registry, agent, @params, intent);
            self.used_leaves.write(leaf, true);

            if value > params.theta {
                let id = self._store_pending(agent, intent, value);
                self.emit(LeafUsed { agent, root, index, leaf, pending_id: id });
                return SubmitOutcome { executed: false, amount_out: 0, value, pending_id: id };
            }
            let amount_out = self._execute(registry, agent, intent, value, 0);
            self.emit(LeafUsed { agent, root, index, leaf, pending_id: 0 });
            SubmitOutcome { executed: true, amount_out, value, pending_id: 0 }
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

        fn _store_pending(
            ref self: ContractState, agent: ContractAddress, intent: Intent, value: u256,
        ) -> u64 {
            let id = self.pending_count.read() + 1;
            self.pending_count.write(id);
            self.pending.write(id, PendingIntent { agent, intent, value, status: PENDING_OPEN });
            self.emit(IntentPending { agent, id, nonce: intent.nonce, intent, value });
            id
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
