//! QubytFactory: creates one QubytPair per token pair, at a deterministic address.
//! Anyone can create a pair. The owner can only set `fee_to` (where the protocol fee goes);
//! it can never touch pool funds.

use starknet::{ClassHash, ContractAddress};

#[starknet::interface]
pub trait IQubytFactory<T> {
    /// The pair for two tokens (either order), or zero.
    fn get_pair(self: @T, token_a: ContractAddress, token_b: ContractAddress) -> ContractAddress;
    fn all_pairs(self: @T, index: u64) -> ContractAddress;
    fn all_pairs_length(self: @T) -> u64;
    fn pair_class_hash(self: @T) -> ClassHash;
    /// Receives the protocol fee (1/6 of the swap fee) as LP tokens; zero = off.
    fn fee_to(self: @T) -> ContractAddress;
    /// Fee (pips) new pools start with.
    fn default_fee(self: @T) -> u32;
    /// Creates the pool with the factory's default fee.
    fn create_pair(
        ref self: T, token_a: ContractAddress, token_b: ContractAddress,
    ) -> ContractAddress;
    /// Creates the pool with the creator's chosen fee (pips, within [MIN_FEE, MAX_FEE]: 0.0001% ..
    /// 1%).
    fn create_pair_with_fee(
        ref self: T, token_a: ContractAddress, token_b: ContractAddress, fee: u32,
    ) -> ContractAddress;
    /// Owner only.
    fn set_fee_to(ref self: T, fee_to: ContractAddress);
    /// Owner only, within [MIN_FEE, MAX_FEE] (0.0001% .. 1%).
    fn set_default_fee(ref self: T, fee: u32);
    /// Owner only, within [MIN_FEE, MAX_FEE]: sets one existing pool's swap fee.
    fn set_pair_fee(ref self: T, token_a: ContractAddress, token_b: ContractAddress, fee: u32);
}

#[starknet::contract]
pub mod QubytFactory {
    use core::num::traits::Zero;
    use core::poseidon::poseidon_hash_span;
    use openzeppelin_access::ownable::OwnableComponent;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::syscalls::deploy_syscall;
    use starknet::{ClassHash, ContractAddress, SyscallResultTrait};
    use crate::math::{check_fee, sort_tokens};
    use crate::pair::{IQubytPairDispatcher, IQubytPairDispatcherTrait};

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableMixinImpl =
        OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        pair_class_hash: ClassHash,
        fee_to: ContractAddress,
        default_fee: u32,
        pairs: Map<(ContractAddress, ContractAddress), ContractAddress>,
        all_pairs: Map<u64, ContractAddress>,
        all_pairs_length: u64,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        PairCreated: PairCreated,
        FeeToSet: FeeToSet,
        DefaultFeeSet: DefaultFeeSet,
        PairFeeSet: PairFeeSet,
    }

    #[derive(Drop, starknet::Event)]
    pub struct DefaultFeeSet {
        pub fee: u32,
    }

    #[derive(Drop, starknet::Event)]
    pub struct PairFeeSet {
        #[key]
        pub pair: ContractAddress,
        pub fee: u32,
    }

    #[derive(Drop, starknet::Event)]
    pub struct PairCreated {
        #[key]
        pub token0: ContractAddress,
        #[key]
        pub token1: ContractAddress,
        pub pair: ContractAddress,
        pub index: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct FeeToSet {
        pub fee_to: ContractAddress,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        pair_class_hash: ClassHash,
        fee_to: ContractAddress,
        default_fee: u32,
    ) {
        self.ownable.initializer(owner);
        assert(!pair_class_hash.is_zero(), 'ZERO_CLASS_HASH');
        check_fee(default_fee);
        self.pair_class_hash.write(pair_class_hash);
        self.fee_to.write(fee_to);
        self.default_fee.write(default_fee);
    }

    #[abi(embed_v0)]
    impl FactoryImpl of super::IQubytFactory<ContractState> {
        fn get_pair(
            self: @ContractState, token_a: ContractAddress, token_b: ContractAddress,
        ) -> ContractAddress {
            self.pairs.read((token_a, token_b))
        }
        fn all_pairs(self: @ContractState, index: u64) -> ContractAddress {
            self.all_pairs.read(index)
        }
        fn all_pairs_length(self: @ContractState) -> u64 {
            self.all_pairs_length.read()
        }
        fn pair_class_hash(self: @ContractState) -> ClassHash {
            self.pair_class_hash.read()
        }
        fn fee_to(self: @ContractState) -> ContractAddress {
            self.fee_to.read()
        }
        fn default_fee(self: @ContractState) -> u32 {
            self.default_fee.read()
        }

        fn create_pair(
            ref self: ContractState, token_a: ContractAddress, token_b: ContractAddress,
        ) -> ContractAddress {
            let fee = self.default_fee.read();
            self.deploy_pair(token_a, token_b, fee)
        }

        fn create_pair_with_fee(
            ref self: ContractState, token_a: ContractAddress, token_b: ContractAddress, fee: u32,
        ) -> ContractAddress {
            check_fee(fee);
            self.deploy_pair(token_a, token_b, fee)
        }


        fn set_fee_to(ref self: ContractState, fee_to: ContractAddress) {
            self.ownable.assert_only_owner();
            self.fee_to.write(fee_to);
            self.emit(FeeToSet { fee_to });
        }

        fn set_default_fee(ref self: ContractState, fee: u32) {
            self.ownable.assert_only_owner();
            check_fee(fee);
            self.default_fee.write(fee);
            self.emit(DefaultFeeSet { fee });
        }

        fn set_pair_fee(
            ref self: ContractState, token_a: ContractAddress, token_b: ContractAddress, fee: u32,
        ) {
            self.ownable.assert_only_owner();
            let pair = self.pairs.read((token_a, token_b));
            assert(!pair.is_zero(), 'PAIR_NOT_FOUND');
            IQubytPairDispatcher { contract_address: pair }.set_fee(fee);
            self.emit(PairFeeSet { pair, fee });
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn deploy_pair(
            ref self: ContractState, token_a: ContractAddress, token_b: ContractAddress, fee: u32,
        ) -> ContractAddress {
            let (token0, token1) = sort_tokens(token_a, token_b);
            assert(self.pairs.read((token0, token1)).is_zero(), 'PAIR_EXISTS');
            let salt = poseidon_hash_span([token0.into(), token1.into()].span());
            let (pair, _) = deploy_syscall(
                self.pair_class_hash.read(),
                salt,
                [token0.into(), token1.into(), fee.into()].span(),
                false,
            )
                .unwrap_syscall();
            self.pairs.write((token0, token1), pair);
            self.pairs.write((token1, token0), pair);
            let index = self.all_pairs_length.read();
            self.all_pairs.write(index, pair);
            self.all_pairs_length.write(index + 1);
            self.emit(PairCreated { token0, token1, pair, index });
            pair
        }
    }
}
