//! QubytEkuboPegger: keeps new launches on the main (Ekubo) Qubyt launcher starting at a fixed USD
//! market cap (~$4k).
//!
//! The main launcher stores the start as an Ekubo tick (`starting_tick` = log_1.000001 of one
//! token's price in STRK)
//! and every launch floors it to the tick spacing (19802 ticks, a ~2% step). So when STRK moves the
//! dollar start moves with it. This contract becomes the launcher's owner and exposes a
//! permissionless `repeg`:
//!   1. read STRK/USD from Pragma (median, must be fresh and from enough sources);
//!   2. target start = target_usd / price, in STRK; refuse it outside [min_virtual, max_virtual];
//!   3. pick the aligned tick whose market cap is closest to the target (log scale: at most ~1%
//!   off);
//!   4. only re-peg when the current start is off by >= `min_change_bps` (keep it > 100 = half a
//!   step, so it can't
//!      flip between two neighbouring steps), else nothing.
//! Graduation on this launcher is a fixed tick distance (17.25x), so it follows the start by
//! itself.
//! Only NEW launches use the new start. Coins quoted in launched coins (the any-pair launcher) read
//! this start too.
//!
//! The owner (Qubyt treasury) keeps full control of the launcher through `execute`.
//!
//! Non-upgradeable.

use qubyt::ekubo::i129;
use starknet::ContractAddress;
use starknet::account::Call;

/// 1.000001^19802 (one tick-spacing step), scaled by 1e27.
pub const STEP_X27: u256 = 1019999350059090495665504729;
pub const SCALE: u256 = 1_000_000_000_000_000_000_000_000_000;
/// Coins launched have 1B supply with 18 decimals: market cap (quote wei) = TOTAL_SUPPLY * price.
pub const TOTAL_SUPPLY: u256 = 1_000_000_000_000_000_000_000_000_000;
pub const TICK_SPACING: u128 = 19802;
/// Largest step count with |tick| < MAX_ALIGNED_TICK (88_712_960).
pub const MAX_STEPS: u128 = 4479;

#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct EkuboPegParams {
    /// starting market cap in USD, 18 decimals (4000e18 = $4,000)
    pub target_usd: u256,
    pub max_age: u64,
    pub min_sources: u32,
    /// only re-peg when the current start is off by at least this much (basis points); must be >
    /// 100
    pub min_change_bps: u16,
    /// allowed band for the target start, in quote wei (min >= 1 quote, max < 1B quote); outside it
    /// repeg reverts
    pub min_virtual: u256,
    pub max_virtual: u256,
    pub active: bool,
}

#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct EkuboPegPreview {
    pub price: u128,
    pub decimals: u32,
    pub price_age: u64,
    pub sources: u32,
    /// current starting tick as stored, and the market cap a launch gets from it (after flooring)
    pub current_tick: i129,
    pub current_mcap: u256,
    /// what repeg would set
    pub target_mcap: u256,
    pub new_tick: i129,
    pub new_mcap: u256,
    pub would_change: bool,
}

#[starknet::interface]
pub trait IQubytEkuboPegger<T> {
    fn repeg(ref self: T) -> bool;
    fn preview(self: @T) -> EkuboPegPreview;
    fn params(self: @T) -> EkuboPegParams;
    fn launcher(self: @T) -> ContractAddress;
    fn oracle(self: @T) -> ContractAddress;
    fn quote(self: @T) -> ContractAddress;
    fn pair_id(self: @T) -> felt252;
    fn set_params(ref self: T, params: EkuboPegParams);
    fn execute(ref self: T, calls: Array<Call>) -> Array<Span<felt252>>;
}

/// STEP^n scaled by 1e27 (exact up to rounding; n <= MAX_STEPS + 1).
pub fn step_pow(n: u128) -> u256 {
    let mut result = SCALE;
    let mut base = STEP_X27;
    let mut e = n;
    while e > 0 {
        if e % 2 == 1 {
            result = qubyt::math::mul_div(result, base, SCALE);
        }
        e /= 2;
        if e > 0 {
            base = qubyt::math::mul_div(base, base, SCALE);
        }
    }
    result
}

/// Market cap (quote wei) of a launch at aligned tick -(steps * spacing).
pub fn mcap_at_steps(steps: u128) -> u256 {
    qubyt::math::mul_div(TOTAL_SUPPLY, SCALE, step_pow(steps))
}

/// Market cap a launch gets from a stored starting tick (floored to the spacing, like the launcher
/// does).
/// Only negative ticks (price < 1 quote per token) are supported; others return 0.
pub fn mcap_for_tick(tick: i129) -> u256 {
    if !tick.sign || tick.mag == 0 {
        return 0;
    }
    let steps = (tick.mag + TICK_SPACING - 1) / TICK_SPACING; // floor toward -inf
    if steps > MAX_STEPS {
        return 0;
    }
    mcap_at_steps(steps)
}

/// Step count whose market cap is closest to `target` on a log scale. target must be in (0,
/// TOTAL_SUPPLY).
pub fn steps_for_mcap(target: u256) -> u128 {
    assert(target > 0 && target < TOTAL_SUPPLY, 'TARGET_RANGE');
    // mcap falls as steps grow: find the smallest s with mcap(s) <= target
    let mut lo: u128 = 1;
    let mut hi: u128 = MAX_STEPS;
    if mcap_at_steps(hi) > target {
        return hi;
    }
    while lo < hi {
        let mid = (lo + hi) / 2;
        if mcap_at_steps(mid) <= target {
            hi = mid;
        } else {
            lo = mid + 1;
        }
    }
    if lo == 1 {
        return 1;
    }
    // mcap(lo) <= target < mcap(lo - 1): pick the nearer one in log terms (geometric midpoint)
    let below = mcap_at_steps(lo);
    let above = mcap_at_steps(lo - 1);
    if qubyt::math::mul_div(target, target, 1) >= qubyt::math::mul_div(below, above, 1) {
        lo - 1
    } else {
        lo
    }
}

pub fn off_by_bps(current: u256, target: u256) -> u256 {
    if current == 0 {
        return 10000;
    }
    let diff = if current > target {
        current - target
    } else {
        target - current
    };
    qubyt::math::mul_div(diff, 10000, target)
}

#[starknet::contract]
pub mod QubytEkuboPegger {
    use core::num::traits::Zero;
    use openzeppelin_access::ownable::OwnableComponent;
    use qubyt::ekubo::{I129Trait, i129};
    use qubyt::interfaces::{IQubytLauncherDispatcher, IQubytLauncherDispatcherTrait};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::syscalls::call_contract_syscall;
    use starknet::{ContractAddress, SyscallResultTrait, get_block_timestamp};
    use crate::pegger::{
        DataType, IPragmaOracleDispatcher, IPragmaOracleDispatcherTrait, virtual_for,
    };
    use super::{
        Call, EkuboPegParams, EkuboPegPreview, TICK_SPACING, TOTAL_SUPPLY, mcap_at_steps,
        mcap_for_tick, off_by_bps, steps_for_mcap,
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
        params: EkuboPegParams,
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
        pub old_tick: i129,
        pub new_tick: i129,
        pub new_mcap: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ParamsSet {
        pub params: EkuboPegParams,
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
        params: EkuboPegParams,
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
    impl PeggerImpl of super::IQubytEkuboPegger<ContractState> {
        fn repeg(ref self: ContractState) -> bool {
            let p = self.params.read();
            if !p.active {
                return false;
            }
            let v = self.preview();
            assert(v.price > 0, 'ZERO_PRICE');
            assert(v.price_age <= p.max_age, 'STALE_PRICE');
            assert(v.sources >= p.min_sources, 'FEW_SOURCES');
            assert(v.target_mcap >= p.min_virtual, 'BELOW_BAND');
            assert(v.target_mcap <= p.max_virtual, 'ABOVE_BAND');
            if !v.would_change {
                return false;
            }
            let launcher = IQubytLauncherDispatcher { contract_address: self.launcher.read() };
            let quote = self.quote.read();
            let cfg = launcher.quote_config(quote);
            launcher.set_quote(quote, cfg.enabled, cfg.decimals, v.new_tick);
            self
                .emit(
                    Repegged {
                        price: v.price,
                        decimals: v.decimals,
                        old_tick: v.current_tick,
                        new_tick: v.new_tick,
                        new_mcap: v.new_mcap,
                    },
                );
            true
        }

        fn preview(self: @ContractState) -> EkuboPegPreview {
            let p = self.params.read();
            let r = IPragmaOracleDispatcher { contract_address: self.oracle.read() }
                .get_data_median(DataType::SpotEntry(self.pair_id.read()));
            let now = get_block_timestamp();
            let price_age = if now > r.last_updated_timestamp {
                now - r.last_updated_timestamp
            } else {
                0
            };
            let cfg = IQubytLauncherDispatcher { contract_address: self.launcher.read() }
                .quote_config(self.quote.read());
            let current_mcap = mcap_for_tick(cfg.starting_tick);
            let target_mcap = if r.price == 0 {
                0
            } else {
                virtual_for(p.target_usd, r.price, r.decimals)
            };
            let usable = r.price > 0
                && price_age <= p.max_age
                && r.num_sources_aggregated >= p.min_sources
                && target_mcap >= p.min_virtual
                && target_mcap <= p.max_virtual;
            let (new_tick, new_mcap) = if usable {
                let steps = steps_for_mcap(target_mcap);
                (I129Trait::new(steps * TICK_SPACING, true), mcap_at_steps(steps))
            } else {
                (cfg.starting_tick, current_mcap)
            };
            let would_change = p.active
                && usable
                && new_tick != cfg.starting_tick
                && off_by_bps(current_mcap, target_mcap) >= p.min_change_bps.into();
            EkuboPegPreview {
                price: r.price,
                decimals: r.decimals,
                price_age,
                sources: r.num_sources_aggregated,
                current_tick: cfg.starting_tick,
                current_mcap,
                target_mcap,
                new_tick,
                new_mcap,
                would_change,
            }
        }

        fn params(self: @ContractState) -> EkuboPegParams {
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

        fn set_params(ref self: ContractState, params: EkuboPegParams) {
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
        fn _set_params(ref self: ContractState, params: EkuboPegParams) {
            assert(params.target_usd > 0, 'TARGET_USD');
            assert(params.max_age > 0, 'MAX_AGE');
            assert(params.min_sources > 0, 'MIN_SOURCES');
            // > half a step (~1%) so a re-peg can never be undone by the next one at the same price
            assert(params.min_change_bps > 100 && params.min_change_bps < 10000, 'MIN_CHANGE_BPS');
            assert(
                params.min_virtual >= 1_000_000_000_000_000_000
                    && params.max_virtual >= params.min_virtual
                    && params.max_virtual < TOTAL_SUPPLY,
                'VIRTUAL_BAND',
            );
            self.params.write(params);
            self.emit(ParamsSet { params });
        }
    }
}

/// Test-only stand-in for the main QubytLauncher's quote config (two-step Ownable, set_quote with
/// the same checks).
#[cfg(feature: 'testing')]
#[starknet::contract]
pub mod MockEkuboLauncher {
    use openzeppelin_access::ownable::OwnableComponent;
    use qubyt::ekubo::{I129Trait, i129};
    use qubyt::interfaces::QuoteConfig;
    use qubyt::math;
    use starknet::ContractAddress;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableMixinImpl =
        OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        cfg: Map<ContractAddress, QuoteConfig>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState, owner: ContractAddress, quote: ContractAddress, tick: i129,
    ) {
        self.ownable.initializer(owner);
        self.cfg.write(quote, QuoteConfig { enabled: true, decimals: 18, starting_tick: tick });
    }

    #[starknet::interface]
    trait IMockEkuboLauncher<T> {
        fn quote_config(self: @T, quote: ContractAddress) -> QuoteConfig;
        fn set_quote(
            ref self: T, quote: ContractAddress, enabled: bool, decimals: u8, starting_tick: i129,
        );
    }

    #[abi(embed_v0)]
    impl Impl of IMockEkuboLauncher<ContractState> {
        fn quote_config(self: @ContractState, quote: ContractAddress) -> QuoteConfig {
            self.cfg.read(quote)
        }
        fn set_quote(
            ref self: ContractState,
            quote: ContractAddress,
            enabled: bool,
            decimals: u8,
            starting_tick: i129,
        ) {
            self.ownable.assert_only_owner();
            let tick = I129Trait::new(starting_tick.mag, starting_tick.sign);
            assert(
                math::is_valid_aligned_start(math::floor_to_spacing(tick, math::TICK_SPACING)),
                'START_TICK_RANGE',
            );
            self.cfg.write(quote, QuoteConfig { enabled, decimals, starting_tick: tick });
        }
    }
}
