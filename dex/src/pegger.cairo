//! QubytDexPegger: keeps new Qubyt DEX launches starting at a fixed USD market cap (~$4k).
//!
//! The DEX launcher stores the start (virtual quote) and graduation market cap in STRK, so when
//! STRK moves the dollar start moves with it. This contract becomes the launcher's owner and
//! exposes `repeg`, which anyone (in practice the keeper) can call:
//!   1. read STRK/USD from Pragma (median, must be fresh and from enough sources);
//!   2. start  = target_usd / price, in STRK;   graduation = start * grad_x100 / 100 (17.25x);
//!   3. refuse a start outside the owner's [min_virtual, max_virtual] band (a broken oracle
//!      reverts instead of being applied);
//!   4. skip if the start moved less than `min_change_bps` (no churn), else `set_quote`.
//! Only NEW launches use the new numbers: every coin keeps the start/graduation it launched with.
//!
//! The owner (Qubyt treasury) keeps full control of the launcher through `execute`, which forwards
//! any call (fees, pause, reward exclusions, handing ownership back with `transfer_ownership`).
//!
//! Non-upgradeable.

use starknet::ContractAddress;
use starknet::account::Call;

#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct PegParams {
    /// starting market cap in USD, 18 decimals (4000e18 = $4,000)
    pub target_usd: u256,
    /// graduation market cap = start * grad_x100 / 100 (1725 = 17.25x)
    pub grad_x100: u32,
    /// Pragma price must be at most this old (seconds)
    pub max_age: u64,
    /// Pragma median must come from at least this many sources
    pub min_sources: u32,
    /// only re-peg when the start moves at least this much (basis points)
    pub min_change_bps: u16,
    /// allowed band for the start, in quote wei; outside it `repeg` reverts
    pub min_virtual: u256,
    pub max_virtual: u256,
    /// false = `repeg` does nothing (owner can still set the quote by hand through `execute`)
    pub active: bool,
}

/// What `repeg` would do right now.
#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct PegPreview {
    /// Pragma price and its decimals
    pub price: u128,
    pub decimals: u32,
    pub price_age: u64,
    pub sources: u32,
    pub current_virtual: u256,
    pub current_grad: u256,
    pub target_virtual: u256,
    pub target_grad: u256,
    /// true when a `repeg` call now would change the launcher
    pub would_change: bool,
}

#[starknet::interface]
pub trait IQubytDexPegger<T> {
    /// Anyone. Re-pegs the launcher's start/graduation to `target_usd`. Returns true if it changed
    /// them, false if the move was below `min_change_bps` or the pegger is inactive. Reverts on a
    /// stale/thin/zero oracle price or a start outside the allowed band.
    fn repeg(ref self: T) -> bool;
    fn preview(self: @T) -> PegPreview;
    fn params(self: @T) -> PegParams;
    fn launcher(self: @T) -> ContractAddress;
    fn oracle(self: @T) -> ContractAddress;
    fn quote(self: @T) -> ContractAddress;
    fn pair_id(self: @T) -> felt252;
    /// Owner only.
    fn set_params(ref self: T, params: PegParams);
    /// Owner only: forwards calls from this contract (it is the launcher's owner).
    fn execute(ref self: T, calls: Array<Call>) -> Array<Span<felt252>>;
}

/// Pragma `DataType`. Variant order must match Pragma's ABI.
#[derive(Drop, Copy, Serde, PartialEq)]
pub enum DataType {
    SpotEntry: felt252,
    FutureEntry: (felt252, u64),
    GenericEntry: felt252,
}

/// Pragma `PragmaPricesResponse`. Field order must match Pragma's ABI.
#[derive(Drop, Copy, Serde)]
pub struct PragmaPricesResponse {
    pub price: u128,
    pub decimals: u32,
    pub last_updated_timestamp: u64,
    pub num_sources_aggregated: u32,
    pub expiration_timestamp: Option<u64>,
}

#[starknet::interface]
pub trait IPragmaOracle<T> {
    fn get_data_median(self: @T, data_type: DataType) -> PragmaPricesResponse;
}

pub const BPS: u256 = 10000;
/// grad_x100 must be > 1x and <= 100x
pub const MAX_GRAD_X100: u32 = 10000;
pub const MAX_PRICE_DECIMALS: u32 = 36;

/// start (quote wei) = target_usd (18 dec) * 10^decimals / price
pub fn virtual_for(target_usd: u256, price: u128, decimals: u32) -> u256 {
    assert(price > 0, 'ZERO_PRICE');
    assert(decimals <= MAX_PRICE_DECIMALS, 'DECIMALS');
    let mut scale: u256 = 1;
    let mut i = 0;
    while i < decimals {
        scale *= 10;
        i += 1;
    }
    target_usd * scale / price.into()
}

pub fn grad_for(virtual_quote: u256, grad_x100: u32) -> u256 {
    virtual_quote * grad_x100.into() / 100
}

/// |a - b| >= b * bps / 10000 (b = current value; b == 0 always counts as a change)
pub fn moved_enough(new_value: u256, current: u256, bps: u16) -> bool {
    if current == 0 {
        return true;
    }
    let diff = if new_value > current {
        new_value - current
    } else {
        current - new_value
    };
    diff * BPS >= current * bps.into()
}

#[starknet::contract]
pub mod QubytDexPegger {
    use core::num::traits::Zero;
    use openzeppelin_access::ownable::OwnableComponent;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::syscalls::call_contract_syscall;
    use starknet::{ContractAddress, SyscallResultTrait, get_block_timestamp};
    use crate::launcher::{IQubytDexLauncherDispatcher, IQubytDexLauncherDispatcherTrait};
    use super::{
        BPS, Call, DataType, IPragmaOracleDispatcher, IPragmaOracleDispatcherTrait, MAX_GRAD_X100,
        PegParams, PegPreview, grad_for, moved_enough, virtual_for,
    };

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);

    #[abi(embed_v0)]
    impl OwnableMixinImpl =
        OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        launcher: ContractAddress,
        oracle: ContractAddress,
        quote: ContractAddress,
        pair_id: felt252,
        params: PegParams,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        Repegged: Repegged,
        ParamsSet: ParamsSet,
        Executed: Executed,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Repegged {
        pub price: u128,
        pub decimals: u32,
        pub old_virtual: u256,
        pub new_virtual: u256,
        pub new_grad: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ParamsSet {
        pub params: PegParams,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Executed {
        #[key]
        pub to: ContractAddress,
        pub selector: felt252,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        launcher: ContractAddress,
        oracle: ContractAddress,
        quote: ContractAddress,
        pair_id: felt252,
        params: PegParams,
    ) {
        assert(
            launcher.is_non_zero() && oracle.is_non_zero() && quote.is_non_zero(), 'ZERO_ADDRESS',
        );
        assert(pair_id != 0, 'PAIR_ID');
        self.ownable.initializer(owner);
        self.launcher.write(launcher);
        self.oracle.write(oracle);
        self.quote.write(quote);
        self.pair_id.write(pair_id);
        self._set_params(params);
    }

    #[abi(embed_v0)]
    impl PeggerImpl of super::IQubytDexPegger<ContractState> {
        fn repeg(ref self: ContractState) -> bool {
            let p = self.params.read();
            if !p.active {
                return false;
            }
            let v = self.preview();
            self._check_price(@p, @v);
            if !v.would_change {
                return false;
            }
            let launcher = IQubytDexLauncherDispatcher { contract_address: self.launcher.read() };
            let quote = self.quote.read();
            let enabled = launcher.quote_config(quote).enabled;
            launcher.set_quote(quote, enabled, v.target_virtual, v.target_grad);
            self
                .emit(
                    Repegged {
                        price: v.price,
                        decimals: v.decimals,
                        old_virtual: v.current_virtual,
                        new_virtual: v.target_virtual,
                        new_grad: v.target_grad,
                    },
                );
            true
        }

        fn preview(self: @ContractState) -> PegPreview {
            let p = self.params.read();
            let r = IPragmaOracleDispatcher { contract_address: self.oracle.read() }
                .get_data_median(DataType::SpotEntry(self.pair_id.read()));
            let now = get_block_timestamp();
            let price_age = if now > r.last_updated_timestamp {
                now - r.last_updated_timestamp
            } else {
                0
            };
            let cfg = IQubytDexLauncherDispatcher { contract_address: self.launcher.read() }
                .quote_config(self.quote.read());
            let (target_virtual, target_grad) = if r.price == 0 {
                (0, 0)
            } else {
                let tv = virtual_for(p.target_usd, r.price, r.decimals);
                (tv, grad_for(tv, p.grad_x100))
            };
            let usable = r.price > 0
                && price_age <= p.max_age
                && r.num_sources_aggregated >= p.min_sources
                && target_virtual >= p.min_virtual
                && target_virtual <= p.max_virtual;
            let would_change = p.active
                && usable
                && (moved_enough(target_virtual, cfg.virtual_quote, p.min_change_bps)
                    // graduation multiple changed by the owner: apply even if the price did not
                    // move
                    || cfg.grad_mcap != grad_for(cfg.virtual_quote, p.grad_x100));
            PegPreview {
                price: r.price,
                decimals: r.decimals,
                price_age,
                sources: r.num_sources_aggregated,
                current_virtual: cfg.virtual_quote,
                current_grad: cfg.grad_mcap,
                target_virtual,
                target_grad,
                would_change,
            }
        }

        fn params(self: @ContractState) -> PegParams {
            self.params.read()
        }
        fn launcher(self: @ContractState) -> ContractAddress {
            self.launcher.read()
        }
        fn oracle(self: @ContractState) -> ContractAddress {
            self.oracle.read()
        }
        fn quote(self: @ContractState) -> ContractAddress {
            self.quote.read()
        }
        fn pair_id(self: @ContractState) -> felt252 {
            self.pair_id.read()
        }

        fn set_params(ref self: ContractState, params: PegParams) {
            self.ownable.assert_only_owner();
            self._set_params(params);
        }

        fn execute(ref self: ContractState, calls: Array<Call>) -> Array<Span<felt252>> {
            self.ownable.assert_only_owner();
            let mut out = array![];
            for call in calls {
                let Call { to, selector, calldata } = call;
                out.append(call_contract_syscall(to, selector, calldata).unwrap_syscall());
                self.emit(Executed { to, selector });
            }
            out
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn _set_params(ref self: ContractState, params: PegParams) {
            assert(params.target_usd > 0, 'TARGET_USD');
            assert(params.grad_x100 > 100 && params.grad_x100 <= MAX_GRAD_X100, 'GRAD_X100');
            assert(params.max_age > 0, 'MAX_AGE');
            assert(params.min_sources > 0, 'MIN_SOURCES');
            assert(params.min_change_bps.into() < BPS, 'MIN_CHANGE_BPS');
            assert(
                params.min_virtual > 0 && params.max_virtual >= params.min_virtual, 'VIRTUAL_BAND',
            );
            self.params.write(params);
            self.emit(ParamsSet { params });
        }

        /// Reverts (with the reason) when the oracle answer can't be used.
        fn _check_price(self: @ContractState, p: @PegParams, v: @PegPreview) {
            assert(*v.price > 0, 'ZERO_PRICE');
            assert(*v.price_age <= *p.max_age, 'STALE_PRICE');
            assert(*v.sources >= *p.min_sources, 'FEW_SOURCES');
            assert(*v.target_virtual >= *p.min_virtual, 'BELOW_BAND');
            assert(*v.target_virtual <= *p.max_virtual, 'ABOVE_BAND');
        }
    }
}

/// Test-only Pragma stand-in.
#[cfg(feature: 'testing')]
#[starknet::interface]
pub trait IMockPragma<T> {
    fn set(ref self: T, price: u128, decimals: u32, updated: u64, sources: u32);
}

#[cfg(feature: 'testing')]
#[starknet::contract]
pub mod MockPragma {
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use super::{DataType, PragmaPricesResponse};

    #[storage]
    struct Storage {
        price: u128,
        decimals: u32,
        updated: u64,
        sources: u32,
        last_pair: felt252,
    }

    #[abi(embed_v0)]
    impl OracleImpl of super::IPragmaOracle<ContractState> {
        fn get_data_median(self: @ContractState, data_type: DataType) -> PragmaPricesResponse {
            match data_type {
                DataType::SpotEntry(id) => assert(id == 'STRK/USD', 'WRONG_PAIR'),
                _ => panic!("not spot"),
            }
            PragmaPricesResponse {
                price: self.price.read(),
                decimals: self.decimals.read(),
                last_updated_timestamp: self.updated.read(),
                num_sources_aggregated: self.sources.read(),
                expiration_timestamp: Option::None,
            }
        }
    }

    #[abi(embed_v0)]
    impl MockImpl of super::IMockPragma<ContractState> {
        fn set(ref self: ContractState, price: u128, decimals: u32, updated: u64, sources: u32) {
            self.price.write(price);
            self.decimals.write(decimals);
            self.updated.write(updated);
            self.sources.write(sources);
        }
    }
}
