//! QubytTestToken: an 18-decimal faucet token for TESTNETS ONLY (Sepolia DEX pools, tests).
//! Anyone can claim `faucet_amount` once per day. Never deploy on mainnet.

#[starknet::interface]
pub trait ITestToken<T> {
    fn faucet(ref self: T);
    fn faucet_amount(self: @T) -> u256;
    fn next_claim_at(self: @T, who: starknet::ContractAddress) -> u64;
}

pub const FAUCET_COOLDOWN: u64 = 86400;

#[starknet::contract]
pub mod QubytTestToken {
    use openzeppelin_token::erc20::{ERC20Component, ERC20HooksEmptyImpl};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use super::FAUCET_COOLDOWN;

    component!(path: ERC20Component, storage: erc20, event: ERC20Event);

    #[abi(embed_v0)]
    impl ERC20MixinImpl = ERC20Component::ERC20MixinImpl<ContractState>;
    impl ERC20InternalImpl = ERC20Component::InternalImpl<ContractState>;

    impl Config of ERC20Component::ImmutableConfig {
        const DECIMALS: u8 = 18;
    }

    #[storage]
    struct Storage {
        #[substorage(v0)]
        erc20: ERC20Component::Storage,
        faucet_amount: u256,
        last_claim: Map<ContractAddress, u64>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        ERC20Event: ERC20Component::Event,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        name: ByteArray,
        symbol: ByteArray,
        seed_to: ContractAddress,
        seed_amount: u256,
        faucet_amount: u256,
    ) {
        self.erc20.initializer(name, symbol);
        self.faucet_amount.write(faucet_amount);
        if seed_amount > 0 {
            self.erc20.mint(seed_to, seed_amount);
        }
    }

    #[abi(embed_v0)]
    impl TestTokenImpl of super::ITestToken<ContractState> {
        fn faucet(ref self: ContractState) {
            let who = get_caller_address();
            let now = get_block_timestamp();
            let last = self.last_claim.read(who);
            assert(last == 0 || now >= last + FAUCET_COOLDOWN, 'FAUCET_COOLDOWN');
            self.last_claim.write(who, now);
            self.erc20.mint(who, self.faucet_amount.read());
        }

        fn faucet_amount(self: @ContractState) -> u256 {
            self.faucet_amount.read()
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
