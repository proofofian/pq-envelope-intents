//! MockAccount: a stand-in agent account for TESTS ONLY.
//!
//! `is_valid_signature` returns `starknet::VALIDATED` for exactly one (hash, signature) pair,
//! fixed at deployment, and 0 for anything else. It lets the Mode B tests exercise
//! Settlement.register_root without a real Falcon-512 verifier; the real Falcon check runs on
//! the devnet with a Falcon512PoseidonAccount, not here.

#[starknet::contract]
pub mod MockAccount {
    use starknet::storage::{
        MutableVecTrait, StoragePointerReadAccess, StoragePointerWriteAccess, Vec, VecTrait,
    };
    use crate::interfaces::ISRC6Signature;

    #[storage]
    struct Storage {
        hash: felt252,
        signature: Vec<felt252>,
    }

    #[constructor]
    fn constructor(ref self: ContractState, hash: felt252, signature: Array<felt252>) {
        self.hash.write(hash);
        for felt in signature {
            self.signature.push(felt);
        }
    }

    #[abi(embed_v0)]
    impl SignatureImpl of ISRC6Signature<ContractState> {
        fn is_valid_signature(
            self: @ContractState, hash: felt252, signature: Array<felt252>,
        ) -> felt252 {
            if hash != self.hash.read() || signature.len().into() != self.signature.len() {
                return 0;
            }
            let mut i: u64 = 0;
            for felt in signature {
                if felt != self.signature.at(i).read() {
                    return 0;
                }
                i += 1;
            }
            starknet::VALIDATED
        }
    }
}
