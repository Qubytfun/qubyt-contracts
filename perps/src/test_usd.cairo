//! Qubyt Test USD (tUSD): a 6-decimal faucet stablecoin for TESTNETS ONLY (Sepolia, the
//! post-quantum testnet). Anyone can claim `FAUCET_AMOUNT` once per `FAUCET_COOLDOWN`.
//! Never deploy on mainnet: it has no value and unlimited supply.

#[starknet::interface]
pub trait ITestUsd<T> {
    fn faucet(ref self: T);
    fn next_claim_at(self: @T, who: starknet::ContractAddress) -> u64;
}

pub const FAUCET_AMOUNT: u256 = 10_000_000_000; // 10,000 tUSD
pub const FAUCET_COOLDOWN: u64 = 86400;

#[starknet::contract]
pub mod TestUsd {
    use openzeppelin_token::erc20::{ERC20Component, ERC20HooksEmptyImpl};
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use super::{FAUCET_AMOUNT, FAUCET_COOLDOWN};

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
        last_claim: Map<ContractAddress, u64>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        ERC20Event: ERC20Component::Event,
    }

    /// `seed_to` receives `seed_amount` once, to seed the perps liquidity pool.
    #[constructor]
    fn constructor(ref self: ContractState, seed_to: ContractAddress, seed_amount: u256) {
        self.erc20.initializer("Qubyt Test USD", "tUSD");
        if seed_amount > 0 {
            self.erc20.mint(seed_to, seed_amount);
        }
    }

    #[abi(embed_v0)]
    impl TestUsdImpl of super::ITestUsd<ContractState> {
        fn faucet(ref self: ContractState) {
            let who = get_caller_address();
            let now = get_block_timestamp();
            let last = self.last_claim.read(who);
            assert(last == 0 || now >= last + FAUCET_COOLDOWN, 'FAUCET_COOLDOWN');
            self.last_claim.write(who, now);
            self.erc20.mint(who, FAUCET_AMOUNT);
        }

        fn next_claim_at(self: @ContractState, who: ContractAddress) -> u64 {
            let last = self.last_claim.read(who);
            if last == 0 {
                0
            } else {
                last + FAUCET_COOLDOWN
            }
        }
    }
}
