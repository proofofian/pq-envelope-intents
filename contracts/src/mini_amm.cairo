//! MiniAMM: one constant-product pool for token0/token1 per deployed contract, 0.3% fee.
//!
//! Prototype simplifications: no LP token (liquidity providers cannot withdraw), and the pool
//! tracks its reserves in storage rather than reading token balances.

/// amount_out = amount_in * 997 * reserve_out / (reserve_in * 1000 + amount_in * 997)
pub fn amount_out_for(amount_in: u256, reserve_in: u256, reserve_out: u256) -> u256 {
    let amount_in_with_fee = amount_in * 997;
    (amount_in_with_fee * reserve_out) / (reserve_in * 1000 + amount_in_with_fee)
}

#[starknet::contract]
pub mod MiniAMM {
    use core::num::traits::Zero;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_caller_address, get_contract_address};
    use crate::interfaces::{IERC20Dispatcher, IERC20DispatcherTrait, IMiniAMM};
    use super::amount_out_for;

    #[storage]
    struct Storage {
        token0: ContractAddress,
        token1: ContractAddress,
        reserve0: u256,
        reserve1: u256,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        LiquidityAdded: LiquidityAdded,
        Swap: Swap,
    }

    #[derive(Drop, starknet::Event)]
    pub struct LiquidityAdded {
        #[key]
        pub provider: ContractAddress,
        pub amount0: u256,
        pub amount1: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Swap {
        #[key]
        pub sender: ContractAddress,
        pub token_in: ContractAddress,
        pub amount_in: u256,
        pub amount_out: u256,
        pub to: ContractAddress,
    }

    #[constructor]
    fn constructor(ref self: ContractState, token0: ContractAddress, token1: ContractAddress) {
        assert(!token0.is_zero() && !token1.is_zero(), 'AMM: zero token');
        assert(token0 != token1, 'AMM: same token');
        self.token0.write(token0);
        self.token1.write(token1);
    }

    #[abi(embed_v0)]
    impl MiniAMMImpl of IMiniAMM<ContractState> {
        fn token0(self: @ContractState) -> ContractAddress {
            self.token0.read()
        }

        fn token1(self: @ContractState) -> ContractAddress {
            self.token1.read()
        }

        fn get_reserves(self: @ContractState) -> (u256, u256) {
            (self.reserve0.read(), self.reserve1.read())
        }

        fn add_liquidity(ref self: ContractState, amount0: u256, amount1: u256) {
            assert(amount0 > 0 && amount1 > 0, 'AMM: zero liquidity');
            let provider = get_caller_address();
            let this = get_contract_address();
            IERC20Dispatcher { contract_address: self.token0.read() }
                .transfer_from(provider, this, amount0);
            IERC20Dispatcher { contract_address: self.token1.read() }
                .transfer_from(provider, this, amount1);
            self.reserve0.write(self.reserve0.read() + amount0);
            self.reserve1.write(self.reserve1.read() + amount1);
            self.emit(LiquidityAdded { provider, amount0, amount1 });
        }

        fn get_amount_out(
            self: @ContractState, token_in: ContractAddress, amount_in: u256,
        ) -> u256 {
            let (reserve_in, reserve_out, _) = self._sides(token_in);
            assert(amount_in > 0, 'AMM: zero amount');
            assert(reserve_in > 0 && reserve_out > 0, 'AMM: no liquidity');
            amount_out_for(amount_in, reserve_in, reserve_out)
        }

        fn swap(
            ref self: ContractState,
            token_in: ContractAddress,
            amount_in: u256,
            min_out: u256,
            to: ContractAddress,
        ) -> u256 {
            let (reserve_in, reserve_out, in_is_token0) = self._sides(token_in);
            assert(amount_in > 0, 'AMM: zero amount');
            assert(reserve_in > 0 && reserve_out > 0, 'AMM: no liquidity');
            let amount_out = amount_out_for(amount_in, reserve_in, reserve_out);
            assert(amount_out > 0, 'AMM: zero out');
            assert(amount_out >= min_out, 'AMM: min_out');

            let sender = get_caller_address();
            let this = get_contract_address();
            let token_out = if in_is_token0 {
                self.token1.read()
            } else {
                self.token0.read()
            };
            IERC20Dispatcher { contract_address: token_in }.transfer_from(sender, this, amount_in);
            IERC20Dispatcher { contract_address: token_out }.transfer(to, amount_out);

            if in_is_token0 {
                self.reserve0.write(reserve_in + amount_in);
                self.reserve1.write(reserve_out - amount_out);
            } else {
                self.reserve1.write(reserve_in + amount_in);
                self.reserve0.write(reserve_out - amount_out);
            }
            self.emit(Swap { sender, token_in, amount_in, amount_out, to });
            amount_out
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        /// (reserve_in, reserve_out, token_in is token0). Panics if token_in is not in the pool.
        fn _sides(self: @ContractState, token_in: ContractAddress) -> (u256, u256, bool) {
            if token_in == self.token0.read() {
                (self.reserve0.read(), self.reserve1.read(), true)
            } else {
                assert(token_in == self.token1.read(), 'AMM: token');
                (self.reserve1.read(), self.reserve0.read(), false)
            }
        }
    }
}
