//! Test-only mocks. NOT deployed.

use starknet::ContractAddress;

#[starknet::interface]
pub trait IMockERC20<T> {
    fn mint(ref self: T, to: ContractAddress, amount: u256);
}

/// 6-decimal stablecoin, like USDC.
#[starknet::contract]
pub mod MockUSDC {
    use openzeppelin_token::erc20::{ERC20Component, ERC20HooksEmptyImpl};
    use starknet::ContractAddress;

    component!(path: ERC20Component, storage: erc20, event: ERC20Event);

    #[abi(embed_v0)]
    impl ERC20MixinImpl = ERC20Component::ERC20MixinImpl<ContractState>;
    impl ERC20InternalImpl = ERC20Component::InternalImpl<ContractState>;

    impl Config of ERC20Component::ImmutableConfig {
        const DECIMALS: u8 = 6;
    }

    #[storage]
    struct Storage {
        #[substorage(v0)]
        erc20: ERC20Component::Storage,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        ERC20Event: ERC20Component::Event,
    }

    #[constructor]
    fn constructor(ref self: ContractState) {
        self.erc20.initializer("USD Coin", "USDC");
    }

    #[abi(embed_v0)]
    impl MintImpl of super::IMockERC20<ContractState> {
        fn mint(ref self: ContractState, to: ContractAddress, amount: u256) {
            self.erc20.mint(to, amount);
        }
    }
}

/// Stand-in for a post-quantum account class: only its class hash matters to the perps gate.
#[starknet::contract]
pub mod MockPqAccount {
    #[storage]
    struct Storage {}
}

/// Stand-in for an ordinary (ECDSA) account class.
#[starknet::contract]
pub mod MockEcdsaAccount {
    #[storage]
    struct Storage {
        dummy: felt252,
    }
}
