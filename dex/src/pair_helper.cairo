//! `QubytDexPairHelper`: "Any Qubyt coin" as a pair on Qubyt DEX launches.
//!
//! The Qubyt DEX launcher only launches against quotes its owner switched on (`set_quote`, fixed
//! start and graduation in quote units). This helper owns the DEX pegger (which owns the launcher),
//! so it can switch a Qubyt coin on as a quote, priced right now, inside the creator's own launch
//! transaction:
//!
//!   [helper.prepare(coin), approve STRK (creation fee), approve coin (dev buy), launcher.launch(coin, ..)]
//!
//! Eligibility and the live price come from the any-pair launcher (`pair_quote`): the coin must be
//! launched by one of its source launchers (main / QBYT pair / ...), at least 10 minutes old, not
//! blocked, with a live pool. `pair_quote.starting_tick` prices a new token in the coin at the same
//! ~$4k a STRK launch gets on Ekubo; the start here is that times `start_x100 / 100` (125 = $5k),
//! graduation `grad_x100 / 100` times the same reference (1725 = ~$69k).
//!
//! `prepare` never touches a quote the owner set by hand (STRK, ETH, USDC, ...): those revert with
//! OWNER_PAIR. The treasury (owner) keeps every pegger / launcher setting through `execute`, and can
//! take the pegger back with `execute([pegger.transfer_ownership(..)])`.
use qubyt::ekubo::i129;
use starknet::ContractAddress;
use starknet::account::Call;

#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct PairPreview {
    pub eligible: bool,
    /// set by the owner (STRK, ETH, ...): `prepare` refuses it, launch against it directly
    pub owner_pair: bool,
    pub virtual_quote: u256,
    pub grad_mcap: u256,
}

#[starknet::interface]
pub trait IQubytDexPairHelper<T> {
    /// Anyone. Switches `quote` (a Qubyt coin) on for Qubyt DEX launches at its live price. Returns
    /// (virtual_quote, grad_mcap).
    fn prepare(ref self: T, quote: ContractAddress) -> (u256, u256);
    fn preview(self: @T, quote: ContractAddress) -> PairPreview;
    fn is_managed(self: @T, quote: ContractAddress) -> bool;
    fn params(self: @T) -> (u32, u32, bool);
    fn pegger(self: @T) -> ContractAddress;
    fn launcher(self: @T) -> ContractAddress;
    fn pair_source(self: @T) -> ContractAddress;
    // owner
    fn set_params(ref self: T, start_x100: u32, grad_x100: u32);
    fn set_paused(ref self: T, paused: bool);
    fn execute(ref self: T, calls: Array<Call>) -> Array<Span<felt252>>;
}

/// 1 / 1.000001 in 1e38 fixed point (floor)
pub const INV_BASE_X38: u256 = 99999900000099999900000099999900000099;
pub const ONE_X38: u256 = 100000000000000000000000000000000000000;
/// 1B supply, 18 decimals
pub const TOTAL_SUPPLY: u256 = 1_000_000_000_000_000_000_000_000_000;
/// 1e27 * x / 1e38 = x / 1e11
pub const X38_TO_SUPPLY: u256 = 100_000_000_000;
/// Ekubo's tick limit
pub const MAX_TICK_MAG: u128 = 88722883;

/// (1 / 1.000001)^n in 1e38 fixed point.
pub fn inv_pow_x38(n: u128) -> u256 {
    let mut result = ONE_X38;
    let mut base = INV_BASE_X38;
    let mut e = n;
    while e > 0 {
        if e % 2 == 1 {
            result = result * base / ONE_X38;
        }
        e /= 2;
        if e > 0 {
            base = base * base / ONE_X38;
        }
    }
    result
}

/// below this (1e18 in 1e38 fixed point = 1e-20) the price is too extreme to use
pub const MIN_INV_X38: u256 = 1_000_000_000_000_000_000;

/// Market cap (quote wei) of a 1B token starting at `tick` (= log_1.000001 of quote wei per token
/// wei) = 1e27 * 1.000001^tick. Either sign: a coin worth less than ~$4k gives a positive tick.
/// 0 when the tick is out of range.
pub fn mcap_for_tick(tick: i129) -> u256 {
    if tick.mag > MAX_TICK_MAG {
        return 0;
    }
    let inv = inv_pow_x38(tick.mag);
    if inv < MIN_INV_X38 {
        return 0;
    }
    if tick.sign {
        inv / X38_TO_SUPPLY
    } else {
        TOTAL_SUPPLY * ONE_X38 / inv
    }
}

#[starknet::contract]
pub mod QubytDexPairHelper {
    use core::num::traits::Zero;
    use openzeppelin_access::ownable::OwnableComponent;
    use qubyt::interfaces::{IQubytPairLauncherDispatcher, IQubytPairLauncherDispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::syscalls::call_contract_syscall;
    use starknet::{ContractAddress, SyscallResultTrait};
    use crate::launcher::{IQubytDexLauncherDispatcher, IQubytDexLauncherDispatcherTrait};
    use crate::pegger::{IQubytDexPeggerDispatcher, IQubytDexPeggerDispatcherTrait};
    use super::{Call, PairPreview, mcap_for_tick};

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);

    #[abi(embed_v0)]
    impl OwnableMixinImpl =
        OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;

    /// start / graduation multiples (x100) of the ~$4k reference: limits
    const MIN_START_X100: u32 = 10;
    const MAX_START_X100: u32 = 1000;
    const MAX_GRAD_X100: u32 = 10000;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        pegger: ContractAddress,
        launcher: ContractAddress,
        pair_source: ContractAddress,
        start_x100: u32,
        grad_x100: u32,
        paused: bool,
        managed: Map<ContractAddress, bool>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        Prepared: Prepared,
        ParamsSet: ParamsSet,
        PausedSet: PausedSet,
        Executed: Executed,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Prepared {
        #[key]
        pub quote: ContractAddress,
        pub virtual_quote: u256,
        pub grad_mcap: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ParamsSet {
        pub start_x100: u32,
        pub grad_x100: u32,
    }

    #[derive(Drop, starknet::Event)]
    pub struct PausedSet {
        pub paused: bool,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Executed {
        pub to: ContractAddress,
        pub selector: felt252,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        pegger: ContractAddress,
        pair_source: ContractAddress,
        start_x100: u32,
        grad_x100: u32,
    ) {
        assert(pegger.is_non_zero() && pair_source.is_non_zero(), 'ZERO_ADDRESS');
        self.ownable.initializer(owner);
        self.pegger.write(pegger);
        self
            .launcher
            .write(IQubytDexPeggerDispatcher { contract_address: pegger }.launcher());
        self.pair_source.write(pair_source);
        self._set_params(start_x100, grad_x100);
    }

    #[abi(embed_v0)]
    impl HelperImpl of super::IQubytDexPairHelper<ContractState> {
        fn prepare(ref self: ContractState, quote: ContractAddress) -> (u256, u256) {
            assert(!self.paused.read(), 'PAUSED');
            let p = self._preview(quote);
            assert(!p.owner_pair, 'OWNER_PAIR');
            assert(p.eligible, 'NOT_ELIGIBLE');
            let mut calldata: Array<felt252> = array![quote.into(), 1];
            calldata.append(p.virtual_quote.low.into());
            calldata.append(p.virtual_quote.high.into());
            calldata.append(p.grad_mcap.low.into());
            calldata.append(p.grad_mcap.high.into());
            IQubytDexPeggerDispatcher { contract_address: self.pegger.read() }
                .execute(
                    array![
                        Call {
                            to: self.launcher.read(),
                            selector: selector!("set_quote"),
                            calldata: calldata.span(),
                        },
                    ],
                );
            self.managed.write(quote, true);
            self
                .emit(
                    Prepared { quote, virtual_quote: p.virtual_quote, grad_mcap: p.grad_mcap },
                );
            (p.virtual_quote, p.grad_mcap)
        }

        fn preview(self: @ContractState, quote: ContractAddress) -> PairPreview {
            self._preview(quote)
        }

        fn is_managed(self: @ContractState, quote: ContractAddress) -> bool {
            self.managed.read(quote)
        }

        fn params(self: @ContractState) -> (u32, u32, bool) {
            (self.start_x100.read(), self.grad_x100.read(), self.paused.read())
        }

        fn pegger(self: @ContractState) -> ContractAddress {
            self.pegger.read()
        }

        fn launcher(self: @ContractState) -> ContractAddress {
            self.launcher.read()
        }

        fn pair_source(self: @ContractState) -> ContractAddress {
            self.pair_source.read()
        }

        fn set_params(ref self: ContractState, start_x100: u32, grad_x100: u32) {
            self.ownable.assert_only_owner();
            self._set_params(start_x100, grad_x100);
        }

        fn set_paused(ref self: ContractState, paused: bool) {
            self.ownable.assert_only_owner();
            self.paused.write(paused);
            self.emit(PausedSet { paused });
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
        fn _set_params(ref self: ContractState, start_x100: u32, grad_x100: u32) {
            assert(start_x100 >= MIN_START_X100 && start_x100 <= MAX_START_X100, 'START_X100');
            assert(grad_x100 > start_x100 && grad_x100 <= MAX_GRAD_X100, 'GRAD_X100');
            self.start_x100.write(start_x100);
            self.grad_x100.write(grad_x100);
            self.emit(ParamsSet { start_x100, grad_x100 });
        }

        fn _preview(self: @ContractState, quote: ContractAddress) -> PairPreview {
            let cfg = IQubytDexLauncherDispatcher { contract_address: self.launcher.read() }
                .quote_config(quote);
            let owner_pair = cfg.enabled && !self.managed.read(quote);
            let pq = IQubytPairLauncherDispatcher { contract_address: self.pair_source.read() }
                .pair_quote(quote);
            let reference = if pq.enabled {
                mcap_for_tick(pq.starting_tick)
            } else {
                0
            };
            let virtual_quote = reference * self.start_x100.read().into() / 100;
            let grad_mcap = reference * self.grad_x100.read().into() / 100;
            PairPreview {
                // the launcher caps graduation at u128::MAX
                eligible: pq.enabled
                    && virtual_quote > 0
                    && grad_mcap > virtual_quote
                    && grad_mcap.high == 0,
                owner_pair,
                virtual_quote,
                grad_mcap,
            }
        }
    }
}
