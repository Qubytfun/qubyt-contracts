//! Test-only mocks. NOT deployed. They model the parts of Ekubo that Qubyt relies on:
//! - lock / flash accounting (every token's delta must net to zero at the end of `lock`)
//! - pay (takes the full allowance) / withdraw
//! - extension call points: before_initialize_pool, before_swap, after_swap, skipped when the
//!   caller/locker is the extension itself (as upstream `get_call_points_for_caller`)
//! - swaps at a fixed, test-configurable rate (no curve math, exact-input only)
//! - Positions: single-sided deposit check against the pool tick, dust left for `clear`,
//!   fee collection paid from preset amounts.

use starknet::ContractAddress;
use crate::ekubo::{Bounds, PoolKey, i129};

#[starknet::interface]
pub trait IMockERC20<T> {
    fn mint(ref self: T, to: ContractAddress, amount: u256);
}

#[starknet::interface]
pub trait IMockCore<T> {
    /// rate = token1 per token0 = num / den
    fn set_rate(ref self: T, pool_key: PoolKey, num: u128, den: u128);
    /// test helper: move the pool's reported tick (does not change the swap rate)
    fn set_tick(ref self: T, pool_key: PoolKey, tick: i129);
    fn donate(ref self: T, token: ContractAddress, to: ContractAddress, amount: u256);
    fn is_initialized(self: @T, pool_key: PoolKey) -> bool;
}

#[starknet::interface]
pub trait IMockPositions<T> {
    fn set_fees(ref self: T, id: u64, fees0: u128, fees1: u128);
    fn owner_of(self: @T, id: u64) -> ContractAddress;
    fn deposited(self: @T, id: u64) -> (u128, u128);
    fn bounds_of(self: @T, id: u64) -> Bounds;
}

#[starknet::interface]
pub trait IMockSwapper<T> {
    /// Exact-input swap through core.lock, like the Ekubo Router. Pulls `amount` of token_in
    /// from the caller (needs approval) and sends the output to the caller.
    fn swap(ref self: T, pool_key: PoolKey, token_in: ContractAddress, amount: u128) -> u128;
}

#[starknet::contract]
pub mod MockERC20 {
    use openzeppelin_token::erc20::{DefaultConfig, ERC20Component, ERC20HooksEmptyImpl};
    use starknet::ContractAddress;

    component!(path: ERC20Component, storage: erc20, event: ERC20Event);

    #[abi(embed_v0)]
    impl ERC20MixinImpl = ERC20Component::ERC20MixinImpl<ContractState>;
    impl ERC20InternalImpl = ERC20Component::InternalImpl<ContractState>;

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
    fn constructor(ref self: ContractState, name: ByteArray, symbol: ByteArray) {
        self.erc20.initializer(name, symbol);
    }

    #[abi(embed_v0)]
    impl MintImpl of super::IMockERC20<ContractState> {
        fn mint(ref self: ContractState, to: ContractAddress, amount: u256) {
            self.erc20.mint(to, amount);
        }
    }
}

#[starknet::contract]
pub mod MockCore {
    use core::num::traits::Zero;
    use core::poseidon::poseidon_hash_span;
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_caller_address, get_contract_address};
    use crate::ekubo::{
        CallPoints, Delta, I129Trait, ICore, IExtensionDispatcher, IExtensionDispatcherTrait,
        ILockerDispatcher, ILockerDispatcherTrait, PoolKey, PoolPrice, SwapParameters, i129,
    };

    #[storage]
    struct Storage {
        cp_before_init: Map<ContractAddress, bool>,
        cp_before_swap: Map<ContractAddress, bool>,
        cp_after_swap: Map<ContractAddress, bool>,
        cp_registered: Map<ContractAddress, bool>,
        initialized: Map<felt252, bool>,
        tick: Map<felt252, i129>,
        rate_num: Map<felt252, u128>,
        rate_den: Map<felt252, u128>,
        locker: ContractAddress,
        plus: Map<ContractAddress, u256>,
        minus: Map<ContractAddress, u256>,
        touched: Map<u32, ContractAddress>,
        touched_count: u32,
    }

    fn key_hash(k: PoolKey) -> felt252 {
        let mut a: Array<felt252> = array![];
        k.serialize(ref a);
        poseidon_hash_span(a.span())
    }

    #[generate_trait]
    impl Internal of InternalTrait {
        fn touch(ref self: ContractState, token: ContractAddress) {
            let n = self.touched_count.read();
            let mut i = 0;
            let mut found = false;
            while i < n {
                if self.touched.read(i) == token {
                    found = true;
                }
                i += 1;
            }
            if !found {
                self.touched.write(n, token);
                self.touched_count.write(n + 1);
            }
        }
        fn require_locker(self: @ContractState) -> ContractAddress {
            let l = self.locker.read();
            assert(l.is_non_zero() && l == get_caller_address(), 'NOT_LOCKER');
            l
        }
        fn hooks_for(self: @ContractState, k: PoolKey, caller: ContractAddress) -> bool {
            k.extension.is_non_zero() && k.extension != caller
        }
    }

    #[abi(embed_v0)]
    impl CoreImpl of ICore<ContractState> {
        fn get_pool_price(self: @ContractState, pool_key: PoolKey) -> PoolPrice {
            let h = key_hash(pool_key);
            if !self.initialized.read(h) {
                return PoolPrice { sqrt_ratio: 0, tick: I129Trait::new(0, false) };
            }
            PoolPrice { sqrt_ratio: 0x100000000000000000000000000000000, tick: self.tick.read(h) }
        }

        fn lock(ref self: ContractState, data: Span<felt252>) -> Span<felt252> {
            assert(self.locker.read().is_zero(), 'ALREADY_LOCKED');
            let caller = get_caller_address();
            self.locker.write(caller);
            let res = ILockerDispatcher { contract_address: caller }.locked(0, data);
            let n = self.touched_count.read();
            let mut i = 0;
            while i < n {
                let t = self.touched.read(i);
                assert(self.plus.read(t) == self.minus.read(t), 'NOT_ZEROED');
                self.plus.write(t, 0);
                self.minus.write(t, 0);
                i += 1;
            }
            self.touched_count.write(0);
            self.locker.write(Zero::zero());
            res
        }

        fn withdraw(
            ref self: ContractState,
            token_address: ContractAddress,
            recipient: ContractAddress,
            amount: u128,
        ) {
            self.require_locker();
            self.touch(token_address);
            self.plus.write(token_address, self.plus.read(token_address) + amount.into());
            assert(
                IERC20Dispatcher { contract_address: token_address }
                    .transfer(recipient, amount.into()),
                'TOKEN_TRANSFER_FAILED',
            );
        }

        fn pay(ref self: ContractState, token_address: ContractAddress) {
            let payer = self.require_locker();
            let t = IERC20Dispatcher { contract_address: token_address };
            let this = get_contract_address();
            let allowance = t.allowance(payer, this);
            assert(t.transfer_from(payer, this, allowance), 'TRANSFERFROM_FAILED');
            self.touch(token_address);
            self.minus.write(token_address, self.minus.read(token_address) + allowance);
        }

        fn initialize_pool(ref self: ContractState, pool_key: PoolKey, initial_tick: i129) -> u256 {
            let a: felt252 = pool_key.token0.into();
            let b: felt252 = pool_key.token1.into();
            let a_u: u256 = a.into();
            let b_u: u256 = b.into();
            assert(a_u < b_u, 'TOKEN_ORDER');
            assert(
                pool_key.extension.is_zero() || self.cp_registered.read(pool_key.extension),
                'EXTENSION_NOT_REGISTERED',
            );
            let caller = get_caller_address();
            if self.hooks_for(pool_key, caller) && self.cp_before_init.read(pool_key.extension) {
                IExtensionDispatcher { contract_address: pool_key.extension }
                    .before_initialize_pool(caller, pool_key, initial_tick);
            }
            let h = key_hash(pool_key);
            assert(!self.initialized.read(h), 'ALREADY_INITIALIZED');
            self.initialized.write(h, true);
            self.tick.write(h, initial_tick);
            0x100000000000000000000000000000000
        }

        fn maybe_initialize_pool(
            ref self: ContractState, pool_key: PoolKey, initial_tick: i129,
        ) -> Option<u256> {
            if self.initialized.read(key_hash(pool_key)) {
                Option::None
            } else {
                Option::Some(self.initialize_pool(pool_key, initial_tick))
            }
        }

        fn swap(ref self: ContractState, pool_key: PoolKey, params: SwapParameters) -> Delta {
            let locker = self.require_locker();
            let h = key_hash(pool_key);
            assert(self.initialized.read(h), 'NOT_INITIALIZED');
            let hooks = self.hooks_for(pool_key, locker);
            if hooks && self.cp_before_swap.read(pool_key.extension) {
                IExtensionDispatcher { contract_address: pool_key.extension }
                    .before_swap(locker, pool_key, params);
            }
            assert(!params.amount.sign, 'MOCK_EXACT_IN_ONLY');
            let mut num = self.rate_num.read(h);
            let mut den = self.rate_den.read(h);
            if num == 0 || den == 0 {
                num = 1;
                den = 1;
            }
            let amt: u256 = params.amount.mag.into();
            let (token_in, token_out, out) = if params.is_token1 {
                (pool_key.token1, pool_key.token0, amt * den.into() / num.into())
            } else {
                (pool_key.token0, pool_key.token1, amt * num.into() / den.into())
            };
            let out: u128 = out.try_into().unwrap();
            let delta = if params.is_token1 {
                Delta { amount0: I129Trait::new(out, true), amount1: params.amount }
            } else {
                Delta { amount0: params.amount, amount1: I129Trait::new(out, true) }
            };
            self.touch(token_in);
            self.touch(token_out);
            self.plus.write(token_in, self.plus.read(token_in) + amt);
            self.minus.write(token_out, self.minus.read(token_out) + out.into());
            // move the tick a little in the direction of the trade
            let t = self.tick.read(h);
            let step = I129Trait::new(1, !params.is_token1);
            let new_tick = if step.sign == t.sign || t.mag == 0 {
                I129Trait::new(t.mag + 1, step.sign)
            } else {
                I129Trait::new(t.mag - 1, t.sign)
            };
            self.tick.write(h, new_tick);
            if hooks && self.cp_after_swap.read(pool_key.extension) {
                IExtensionDispatcher { contract_address: pool_key.extension }
                    .after_swap(locker, pool_key, params, delta);
            }
            delta
        }

        fn set_call_points(ref self: ContractState, call_points: CallPoints) {
            let ext = get_caller_address();
            self.cp_registered.write(ext, true);
            self.cp_before_init.write(ext, call_points.before_initialize_pool);
            self.cp_before_swap.write(ext, call_points.before_swap);
            self.cp_after_swap.write(ext, call_points.after_swap);
        }

        fn get_call_points(self: @ContractState, extension: ContractAddress) -> CallPoints {
            CallPoints {
                before_initialize_pool: self.cp_before_init.read(extension),
                after_initialize_pool: false,
                before_swap: self.cp_before_swap.read(extension),
                after_swap: self.cp_after_swap.read(extension),
                before_update_position: false,
                after_update_position: false,
                before_collect_fees: false,
                after_collect_fees: false,
            }
        }
    }

    #[abi(embed_v0)]
    impl MockImpl of super::IMockCore<ContractState> {
        fn set_tick(ref self: ContractState, pool_key: PoolKey, tick: i129) {
            self.tick.write(key_hash(pool_key), tick);
        }

        fn set_rate(ref self: ContractState, pool_key: PoolKey, num: u128, den: u128) {
            let h = key_hash(pool_key);
            self.rate_num.write(h, num);
            self.rate_den.write(h, den);
        }
        fn donate(
            ref self: ContractState, token: ContractAddress, to: ContractAddress, amount: u256,
        ) {
            IERC20Dispatcher { contract_address: token }.transfer(to, amount);
        }
        fn is_initialized(self: @ContractState, pool_key: PoolKey) -> bool {
            self.initialized.read(key_hash(pool_key))
        }
    }
}

#[starknet::contract]
pub mod MockPositions {
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_caller_address, get_contract_address};
    use crate::ekubo::{
        Bounds, I129Trait, IClear, ICoreDispatcher, ICoreDispatcherTrait, IPositions,
        MAX_TICK_MAGNITUDE, PoolKey,
    };

    pub const DUST: u256 = 7;

    #[storage]
    struct Storage {
        core: ContractAddress,
        next_id: u64,
        owners: Map<u64, ContractAddress>,
        keys: Map<u64, PoolKey>,
        bounds: Map<u64, Bounds>,
        dep0: Map<u64, u128>,
        dep1: Map<u64, u128>,
        fees0: Map<u64, u128>,
        fees1: Map<u64, u128>,
    }

    #[constructor]
    fn constructor(ref self: ContractState, core: ContractAddress) {
        self.core.write(core);
        self.next_id.write(1);
    }

    #[abi(embed_v0)]
    impl PositionsImpl of IPositions<ContractState> {
        fn get_nft_address(self: @ContractState) -> ContractAddress {
            get_contract_address()
        }

        fn mint_and_deposit(
            ref self: ContractState, pool_key: PoolKey, bounds: Bounds, min_liquidity: u128,
        ) -> (u64, u128) {
            // upstream BoundsTrait::check_valid
            assert(bounds.lower.lt(bounds.upper), 'BOUNDS_ORDER');
            assert(bounds.upper.mag <= MAX_TICK_MAGNITUDE, 'BOUNDS_MAX');
            assert(bounds.lower.mag <= MAX_TICK_MAGNITUDE, 'BOUNDS_MIN');
            assert(
                bounds.lower.mag % pool_key.tick_spacing == 0
                    && bounds.upper.mag % pool_key.tick_spacing == 0,
                'BOUNDS_TICK_SPACING',
            );
            let core = ICoreDispatcher { contract_address: self.core.read() };
            let price = core.get_pool_price(pool_key);
            assert(price.sqrt_ratio != 0, 'NOT_INITIALIZED');
            let tick = price.tick;
            let this = get_contract_address();
            let id = self.next_id.read();
            self.next_id.write(id + 1);
            self.owners.write(id, get_caller_address());
            self.keys.write(id, pool_key);
            self.bounds.write(id, bounds);
            // tick <= lower => all token0; tick >= upper => all token1 (upstream liquidity.cairo)
            let (token, is0) = if !bounds.lower.lt(tick) {
                (pool_key.token0, true)
            } else if !tick.lt(bounds.upper) {
                (pool_key.token1, false)
            } else {
                panic!("NOT_SINGLE_SIDED")
            };
            let erc = IERC20Dispatcher { contract_address: token };
            let bal = erc.balance_of(this);
            assert(bal > DUST, 'NOTHING_TO_DEPOSIT');
            let dep = bal - DUST;
            erc.transfer(core.contract_address, dep);
            let dep128: u128 = dep.try_into().unwrap();
            if is0 {
                self.dep0.write(id, dep128);
            } else {
                self.dep1.write(id, dep128);
            }
            assert(dep128 >= min_liquidity, 'MIN_LIQUIDITY');
            (id, dep128)
        }

        fn mint(ref self: ContractState, pool_key: PoolKey, bounds: Bounds) -> u64 {
            assert(bounds.lower.lt(bounds.upper), 'BOUNDS_ORDER');
            let id = self.next_id.read();
            self.next_id.write(id + 1);
            self.owners.write(id, get_caller_address());
            self.keys.write(id, pool_key);
            self.bounds.write(id, bounds);
            id
        }

        /// Mock: a two-sided deposit at a 1:1 ratio, i.e. uses min(amount0, amount1) of each
        /// side; the rest stays here for `clear`.
        fn deposit_amounts(
            ref self: ContractState,
            id: u64,
            pool_key: PoolKey,
            bounds: Bounds,
            amount0: u128,
            amount1: u128,
            min_liquidity: u128,
        ) -> u128 {
            assert(self.owners.read(id) == get_caller_address(), 'UNAUTHORIZED');
            assert(self.keys.read(id) == pool_key, 'WRONG_POOL_KEY');
            assert(self.bounds.read(id) == bounds, 'WRONG_BOUNDS');
            let used = if amount0 < amount1 {
                amount0
            } else {
                amount1
            };
            if used > 0 {
                let core = self.core.read();
                IERC20Dispatcher { contract_address: pool_key.token0 }.transfer(core, used.into());
                IERC20Dispatcher { contract_address: pool_key.token1 }.transfer(core, used.into());
                self.dep0.write(id, self.dep0.read(id) + used);
                self.dep1.write(id, self.dep1.read(id) + used);
            }
            assert(used >= min_liquidity, 'MIN_LIQUIDITY');
            used
        }

        fn collect_fees(
            ref self: ContractState, id: u64, pool_key: PoolKey, bounds: Bounds,
        ) -> (u128, u128) {
            let caller = get_caller_address();
            assert(self.owners.read(id) == caller, 'UNAUTHORIZED');
            assert(self.keys.read(id) == pool_key, 'WRONG_POOL_KEY');
            assert(self.bounds.read(id) == bounds, 'WRONG_BOUNDS');
            let f0 = self.fees0.read(id);
            let f1 = self.fees1.read(id);
            self.fees0.write(id, 0);
            self.fees1.write(id, 0);
            if f0 > 0 {
                IERC20Dispatcher { contract_address: pool_key.token0 }.transfer(caller, f0.into());
            }
            if f1 > 0 {
                IERC20Dispatcher { contract_address: pool_key.token1 }.transfer(caller, f1.into());
            }
            (f0, f1)
        }
    }

    #[abi(embed_v0)]
    impl ClearImpl of IClear<ContractState> {
        fn clear(self: @ContractState, token: ContractAddress) -> u256 {
            let erc = IERC20Dispatcher { contract_address: token };
            let bal = erc.balance_of(get_contract_address());
            if bal > 0 {
                erc.transfer(get_caller_address(), bal);
            }
            bal
        }
    }

    #[abi(embed_v0)]
    impl MockImpl of super::IMockPositions<ContractState> {
        fn set_fees(ref self: ContractState, id: u64, fees0: u128, fees1: u128) {
            self.fees0.write(id, fees0);
            self.fees1.write(id, fees1);
        }
        fn owner_of(self: @ContractState, id: u64) -> ContractAddress {
            self.owners.read(id)
        }
        fn deposited(self: @ContractState, id: u64) -> (u128, u128) {
            (self.dep0.read(id), self.dep1.read(id))
        }
        fn bounds_of(self: @ContractState, id: u64) -> Bounds {
            self.bounds.read(id)
        }
    }
}

#[starknet::contract]
pub mod MockSwapper {
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_caller_address, get_contract_address};
    use crate::ekubo::{
        I129Trait, ICoreDispatcher, ICoreDispatcherTrait, ILocker, MAX_SQRT_RATIO, MIN_SQRT_RATIO,
        PoolKey, SwapParameters,
    };

    #[storage]
    struct Storage {
        core: ContractAddress,
    }

    #[derive(Copy, Drop, Serde)]
    struct Data {
        pool_key: PoolKey,
        token_in: ContractAddress,
        amount: u128,
        payer: ContractAddress,
    }

    #[constructor]
    fn constructor(ref self: ContractState, core: ContractAddress) {
        self.core.write(core);
    }

    #[abi(embed_v0)]
    impl SwapperImpl of super::IMockSwapper<ContractState> {
        fn swap(
            ref self: ContractState, pool_key: PoolKey, token_in: ContractAddress, amount: u128,
        ) -> u128 {
            let mut buf = array![];
            Data { pool_key, token_in, amount, payer: get_caller_address() }.serialize(ref buf);
            let mut out = ICoreDispatcher { contract_address: self.core.read() }.lock(buf.span());
            Serde::deserialize(ref out).unwrap()
        }
    }

    #[abi(embed_v0)]
    impl LockerImpl of ILocker<ContractState> {
        fn locked(ref self: ContractState, id: u32, data: Span<felt252>) -> Span<felt252> {
            let mut data = data;
            let d: Data = Serde::deserialize(ref data).unwrap();
            let core = ICoreDispatcher { contract_address: self.core.read() };
            let is_token1 = d.pool_key.token1 == d.token_in;
            let delta = core
                .swap(
                    d.pool_key,
                    SwapParameters {
                        amount: I129Trait::new(d.amount, false),
                        is_token1,
                        sqrt_ratio_limit: if is_token1 {
                            MAX_SQRT_RATIO
                        } else {
                            MIN_SQRT_RATIO
                        },
                        skip_ahead: 0,
                    },
                );
            let (din, dout, token_out) = if is_token1 {
                (delta.amount1, delta.amount0, d.pool_key.token0)
            } else {
                (delta.amount0, delta.amount1, d.pool_key.token1)
            };
            let tin = IERC20Dispatcher { contract_address: d.token_in };
            tin.transfer_from(d.payer, get_contract_address(), din.mag.into());
            tin.approve(core.contract_address, din.mag.into());
            core.pay(d.token_in);
            core.withdraw(token_out, d.payer, dout.mag);
            let mut out = array![];
            dout.mag.serialize(ref out);
            out.span()
        }
    }
}

#[starknet::interface]
pub trait IMockBlocklist<T> {
    fn mint(ref self: T, to: ContractAddress, amount: u256);
    fn set_blocked(ref self: T, account: ContractAddress, blocked: bool);
}

/// ERC20 with a USDC-style blocklist: transfers from/to a blocked account revert.
#[starknet::contract]
pub mod MockBlocklistERC20 {
    use openzeppelin_token::erc20::{DefaultConfig, ERC20Component};
    use starknet::ContractAddress;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    component!(path: ERC20Component, storage: erc20, event: ERC20Event);

    #[abi(embed_v0)]
    impl ERC20MixinImpl = ERC20Component::ERC20MixinImpl<ContractState>;
    impl ERC20InternalImpl = ERC20Component::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        erc20: ERC20Component::Storage,
        blocked: Map<ContractAddress, bool>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        ERC20Event: ERC20Component::Event,
    }

    impl Hooks of ERC20Component::ERC20HooksTrait<ContractState> {
        fn before_update(
            ref self: ERC20Component::ComponentState<ContractState>,
            from: ContractAddress,
            recipient: ContractAddress,
            amount: u256,
        ) {
            let state = self.get_contract();
            assert(!state.blocked.read(from) && !state.blocked.read(recipient), 'BLOCKLISTED');
        }
    }

    #[constructor]
    fn constructor(ref self: ContractState) {
        self.erc20.initializer("Blocklist USD", "BUSD");
    }

    #[abi(embed_v0)]
    impl MockImpl of super::IMockBlocklist<ContractState> {
        fn mint(ref self: ContractState, to: ContractAddress, amount: u256) {
            self.erc20.mint(to, amount);
        }
        fn set_blocked(ref self: ContractState, account: ContractAddress, blocked: bool) {
            self.blocked.write(account, blocked);
        }
    }
}
