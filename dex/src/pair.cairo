//! QubytPair: one constant-product pool, and the ERC-20 LP token for it.
//!
//! Low-level by design (the router is what users call): callers send tokens to the pair first,
//! then call `mint`, `swap` or `burn` in the same transaction. Each of these checks the pair's
//! real balances against its stored reserves, so tokens sent in are never lost to a third party
//! as long as the call happens in the same transaction.

use starknet::ContractAddress;

#[starknet::interface]
pub trait IQubytPair<T> {
    fn factory(self: @T) -> ContractAddress;
    fn token0(self: @T) -> ContractAddress;
    fn token1(self: @T) -> ContractAddress;
    /// (reserve0, reserve1, timestamp of the last update)
    fn get_reserves(self: @T) -> (u256, u256, u64);
    /// reserve0 * reserve1 after the last liquidity event (0 while the protocol fee is off).
    fn k_last(self: @T) -> u256;
    /// Swap fee in pips (millionths): 500 = 0.05%.
    fn fee(self: @T) -> u32;
    /// Factory only (its owner's set_pair_fee), always within [MIN_FEE, MAX_FEE].
    fn set_fee(ref self: T, fee: u32);
    /// Mints LP tokens to `to` for the tokens sent in since the last update.
    fn mint(ref self: T, to: ContractAddress) -> u256;
    /// Burns the LP tokens sent to the pair and pays both tokens out to `to`.
    fn burn(ref self: T, to: ContractAddress) -> (u256, u256);
    /// Pays out the requested amounts to `to`; the tokens sent in must keep x * y >= k after fees.
    fn swap(ref self: T, amount0_out: u256, amount1_out: u256, to: ContractAddress);
    /// Sends any balance above the reserves to `to`.
    fn skim(ref self: T, to: ContractAddress);
    /// Sets the reserves to the current balances.
    fn sync(ref self: T);
}

#[starknet::contract]
pub mod QubytPair {
    use core::cmp::min;
    use core::num::traits::{Sqrt, Zero};
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use openzeppelin_token::erc20::{ERC20Component, ERC20HooksEmptyImpl};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use crate::factory::{IQubytFactoryDispatcher, IQubytFactoryDispatcherTrait};
    use crate::math::{DEAD, FEE_DENOMINATOR, MAX_RESERVE, MINIMUM_LIQUIDITY, check_fee};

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
        factory: ContractAddress,
        token0: ContractAddress,
        token1: ContractAddress,
        reserve0: u256,
        reserve1: u256,
        last_update: u64,
        k_last: u256,
        fee: u32,
        locked: bool,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        ERC20Event: ERC20Component::Event,
        Mint: Mint,
        Burn: Burn,
        Swap: Swap,
        Sync: Sync,
        FeeSet: FeeSet,
    }

    #[derive(Drop, starknet::Event)]
    pub struct FeeSet {
        pub fee: u32,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Mint {
        #[key]
        pub sender: ContractAddress,
        pub amount0: u256,
        pub amount1: u256,
        pub liquidity: u256,
        #[key]
        pub to: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Burn {
        #[key]
        pub sender: ContractAddress,
        pub amount0: u256,
        pub amount1: u256,
        pub liquidity: u256,
        #[key]
        pub to: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Swap {
        #[key]
        pub sender: ContractAddress,
        pub amount0_in: u256,
        pub amount1_in: u256,
        pub amount0_out: u256,
        pub amount1_out: u256,
        #[key]
        pub to: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Sync {
        pub reserve0: u256,
        pub reserve1: u256,
    }

    /// Deployed by the factory, which passes the tokens already sorted and its default fee.
    #[constructor]
    fn constructor(
        ref self: ContractState, token0: ContractAddress, token1: ContractAddress, fee: u32,
    ) {
        check_fee(fee);
        self.erc20.initializer("Qubyt DEX LP", "QDLP");
        self.factory.write(get_caller_address());
        self.token0.write(token0);
        self.token1.write(token1);
        self.fee.write(fee);
    }

    #[abi(embed_v0)]
    impl PairImpl of super::IQubytPair<ContractState> {
        fn factory(self: @ContractState) -> ContractAddress {
            self.factory.read()
        }
        fn token0(self: @ContractState) -> ContractAddress {
            self.token0.read()
        }
        fn token1(self: @ContractState) -> ContractAddress {
            self.token1.read()
        }
        fn get_reserves(self: @ContractState) -> (u256, u256, u64) {
            (self.reserve0.read(), self.reserve1.read(), self.last_update.read())
        }
        fn k_last(self: @ContractState) -> u256 {
            self.k_last.read()
        }
        fn fee(self: @ContractState) -> u32 {
            self.fee.read()
        }

        fn set_fee(ref self: ContractState, fee: u32) {
            assert(get_caller_address() == self.factory.read(), 'ONLY_FACTORY');
            check_fee(fee);
            self.fee.write(fee);
            self.emit(FeeSet { fee });
        }

        fn mint(ref self: ContractState, to: ContractAddress) -> u256 {
            self.lock();
            let (r0, r1) = (self.reserve0.read(), self.reserve1.read());
            let (b0, b1) = self.balances();
            self.check_max(b0, b1);
            let amount0 = b0 - r0;
            let amount1 = b1 - r1;
            let fee_on = self.mint_fee(r0, r1);
            let supply = self.erc20.total_supply();
            let liquidity = if supply == 0 {
                let root: u256 = (amount0 * amount1).sqrt().into();
                assert(root > MINIMUM_LIQUIDITY, 'INSUFFICIENT_LIQUIDITY_MINTED');
                self.erc20.mint(DEAD.try_into().unwrap(), MINIMUM_LIQUIDITY);
                root - MINIMUM_LIQUIDITY
            } else {
                min(amount0 * supply / r0, amount1 * supply / r1)
            };
            assert(liquidity > 0, 'INSUFFICIENT_LIQUIDITY_MINTED');
            self.erc20.mint(to, liquidity);
            self.update(b0, b1);
            if fee_on {
                self.k_last.write(b0 * b1);
            }
            self.emit(Mint { sender: get_caller_address(), amount0, amount1, liquidity, to });
            self.unlock();
            liquidity
        }

        fn burn(ref self: ContractState, to: ContractAddress) -> (u256, u256) {
            self.lock();
            let (r0, r1) = (self.reserve0.read(), self.reserve1.read());
            let (b0, b1) = self.balances();
            let this = get_contract_address();
            let liquidity = self.erc20.balance_of(this);
            let fee_on = self.mint_fee(r0, r1);
            let supply = self.erc20.total_supply();
            let amount0 = liquidity * b0 / supply;
            let amount1 = liquidity * b1 / supply;
            assert(amount0 > 0 && amount1 > 0, 'INSUFFICIENT_LIQUIDITY_BURNED');
            self.erc20.burn(this, liquidity);
            self.pay(self.token0.read(), to, amount0);
            self.pay(self.token1.read(), to, amount1);
            let (b0, b1) = self.balances();
            self.update(b0, b1);
            if fee_on {
                self.k_last.write(b0 * b1);
            }
            self.emit(Burn { sender: get_caller_address(), amount0, amount1, liquidity, to });
            self.unlock();
            (amount0, amount1)
        }

        fn swap(
            ref self: ContractState, amount0_out: u256, amount1_out: u256, to: ContractAddress,
        ) {
            self.lock();
            assert(amount0_out > 0 || amount1_out > 0, 'INSUFFICIENT_OUTPUT_AMOUNT');
            let (r0, r1) = (self.reserve0.read(), self.reserve1.read());
            assert(amount0_out < r0 && amount1_out < r1, 'INSUFFICIENT_LIQUIDITY');
            let (token0, token1) = (self.token0.read(), self.token1.read());
            assert(to != token0 && to != token1, 'INVALID_TO');
            if amount0_out > 0 {
                self.pay(token0, to, amount0_out);
            }
            if amount1_out > 0 {
                self.pay(token1, to, amount1_out);
            }
            let (b0, b1) = self.balances();
            self.check_max(b0, b1);
            let amount0_in = if b0 > r0 - amount0_out {
                b0 - (r0 - amount0_out)
            } else {
                0
            };
            let amount1_in = if b1 > r1 - amount1_out {
                b1 - (r1 - amount1_out)
            } else {
                0
            };
            assert(amount0_in > 0 || amount1_in > 0, 'INSUFFICIENT_INPUT_AMOUNT');
            let fee: u256 = self.fee.read().into();
            let adj0 = b0 * FEE_DENOMINATOR - amount0_in * fee;
            let adj1 = b1 * FEE_DENOMINATOR - amount1_in * fee;
            assert(adj0 * adj1 >= r0 * r1 * FEE_DENOMINATOR * FEE_DENOMINATOR, 'K');
            self.update(b0, b1);
            self
                .emit(
                    Swap {
                        sender: get_caller_address(),
                        amount0_in,
                        amount1_in,
                        amount0_out,
                        amount1_out,
                        to,
                    },
                );
            self.unlock();
        }

        fn skim(ref self: ContractState, to: ContractAddress) {
            self.lock();
            let (b0, b1) = self.balances();
            let (r0, r1) = (self.reserve0.read(), self.reserve1.read());
            if b0 > r0 {
                self.pay(self.token0.read(), to, b0 - r0);
            }
            if b1 > r1 {
                self.pay(self.token1.read(), to, b1 - r1);
            }
            self.unlock();
        }

        fn sync(ref self: ContractState) {
            self.lock();
            let (b0, b1) = self.balances();
            self.update(b0, b1);
            self.unlock();
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn lock(ref self: ContractState) {
            assert(!self.locked.read(), 'LOCKED');
            self.locked.write(true);
        }
        fn unlock(ref self: ContractState) {
            self.locked.write(false);
        }

        fn balances(self: @ContractState) -> (u256, u256) {
            let this = get_contract_address();
            (
                IERC20Dispatcher { contract_address: self.token0.read() }.balance_of(this),
                IERC20Dispatcher { contract_address: self.token1.read() }.balance_of(this),
            )
        }

        fn check_max(self: @ContractState, b0: u256, b1: u256) {
            assert(b0 <= MAX_RESERVE && b1 <= MAX_RESERVE, 'OVERFLOW');
        }

        fn pay(ref self: ContractState, token: ContractAddress, to: ContractAddress, amount: u256) {
            assert(
                IERC20Dispatcher { contract_address: token }.transfer(to, amount),
                'TRANSFER_FAILED',
            );
        }

        fn update(ref self: ContractState, b0: u256, b1: u256) {
            self.check_max(b0, b1);
            self.reserve0.write(b0);
            self.reserve1.write(b1);
            self.last_update.write(get_block_timestamp());
            self.emit(Sync { reserve0: b0, reserve1: b1 });
        }

        /// Protocol fee: 1/6 of the growth in sqrt(k) since the last liquidity event, minted to
        /// the factory's `fee_to` as LP tokens. Off while `fee_to` is zero.
        fn mint_fee(ref self: ContractState, r0: u256, r1: u256) -> bool {
            let fee_to = IQubytFactoryDispatcher { contract_address: self.factory.read() }.fee_to();
            let fee_on = !fee_to.is_zero();
            let k_last = self.k_last.read();
            if fee_on {
                if k_last != 0 {
                    let root_k: u256 = (r0 * r1).sqrt().into();
                    let root_k_last: u256 = k_last.sqrt().into();
                    if root_k > root_k_last {
                        let num = self.erc20.total_supply() * (root_k - root_k_last);
                        let den = root_k * 5 + root_k_last;
                        let liquidity = num / den;
                        if liquidity > 0 {
                            self.erc20.mint(fee_to, liquidity);
                        }
                    }
                }
            } else if k_last != 0 {
                self.k_last.write(0);
            }
            fee_on
        }
    }
}
