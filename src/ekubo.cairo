//! Minimal local copies of the Ekubo (Starknet) types and interfaces Qubyt needs.
//!
//! Verified on 2026-12-04 against https://github.com/EkuboProtocol/starknet-contracts at both
//! `main` and tag `v5.0.3` (byte-identical for every file referenced below). Serde layouts
//! (field order + types) MUST match upstream exactly because these structs cross contract
//! boundaries as calldata. Do not reorder fields.
//!
//! Only the functions Qubyt calls are declared on ICore / IPositions. A dispatcher only needs the
//! selector (function name) and the Serde layout of arguments/return values to match, so a subset
//! is safe.

use starknet::ContractAddress;

// ---------------------------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------------------------

/// upstream: src/math/ticks.cairo `constants::MIN_SQRT_RATIO`
pub const MIN_SQRT_RATIO: u256 = 18446748437148339061;
/// upstream: src/math/ticks.cairo `constants::MAX_SQRT_RATIO`
pub const MAX_SQRT_RATIO: u256 = 6277100250585753475930931601400621808602321654880405518632;
/// upstream: src/math/ticks.cairo `constants::MAX_TICK_MAGNITUDE` (floor(log_1.000001(2**128)))
pub const MAX_TICK_MAGNITUDE: u128 = 88722883;
/// upstream: src/math/ticks.cairo `constants::MAX_TICK_SPACING`
pub const MAX_TICK_SPACING: u128 = 354892;

// ---------------------------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------------------------

/// upstream: src/types/i129.cairo — `struct i129 { mag: u128, sign: bool }`.
/// sign == true means negative. Negative zero (mag 0, sign true) is treated as zero upstream;
/// we always construct normalized values (sign false when mag == 0).
#[derive(Copy, Drop, Serde, Debug, PartialEq, starknet::Store)]
pub struct i129 {
    pub mag: u128,
    pub sign: bool,
}

#[generate_trait]
pub impl I129Impl of I129Trait {
    fn new(mag: u128, sign: bool) -> i129 {
        i129 { mag, sign: sign & (mag != 0) }
    }
    fn is_negative(self: i129) -> bool {
        self.sign & (self.mag != 0)
    }
    fn neg(self: i129) -> i129 {
        Self::new(self.mag, !self.sign)
    }
    /// Signed equality that treats -0 == +0.
    fn eq_signed(self: i129, other: i129) -> bool {
        (self.mag == other.mag) & ((self.mag == 0) | (self.sign == other.sign))
    }
    /// self < other, signed.
    fn lt(self: i129, other: i129) -> bool {
        let a_neg = self.is_negative();
        let b_neg = other.is_negative();
        if a_neg != b_neg {
            a_neg
        } else if a_neg {
            self.mag > other.mag
        } else {
            self.mag < other.mag
        }
    }
}

/// upstream: src/types/keys.cairo
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct PoolKey {
    pub token0: ContractAddress,
    pub token1: ContractAddress,
    pub fee: u128,
    pub tick_spacing: u128,
    pub extension: ContractAddress,
}

/// upstream: src/types/bounds.cairo
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct Bounds {
    pub lower: i129,
    pub upper: i129,
}

/// upstream: src/types/delta.cairo. Sign convention (from Core's perspective): a positive amount
/// is owed TO core by the locker (locker pays), a negative amount is owed BY core (locker
/// withdraws). See src/components/util.cairo `handle_delta`.
#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct Delta {
    pub amount0: i129,
    pub amount1: i129,
}

/// upstream: src/interfaces/core.cairo. Positive amount = exact input, negative = exact output.
#[derive(Copy, Drop, Serde, Debug)]
pub struct SwapParameters {
    pub amount: i129,
    pub is_token1: bool,
    pub sqrt_ratio_limit: u256,
    pub skip_ahead: u128,
}

/// upstream: src/interfaces/core.cairo
#[derive(Copy, Drop, Serde, Debug)]
pub struct UpdatePositionParameters {
    pub salt: felt252,
    pub bounds: Bounds,
    pub liquidity_delta: i129,
}

/// upstream: src/types/call_points.cairo (field order matters for Serde)
#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct CallPoints {
    pub before_initialize_pool: bool,
    pub after_initialize_pool: bool,
    pub before_swap: bool,
    pub after_swap: bool,
    pub before_update_position: bool,
    pub after_update_position: bool,
    pub before_collect_fees: bool,
    pub after_collect_fees: bool,
}

/// upstream: src/types/pool_price.cairo
#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct PoolPrice {
    pub sqrt_ratio: u256,
    pub tick: i129,
}

// ---------------------------------------------------------------------------------------------
// Interfaces
// ---------------------------------------------------------------------------------------------

/// upstream: src/interfaces/core.cairo `ILocker`
#[starknet::interface]
pub trait ILocker<TContractState> {
    fn locked(ref self: TContractState, id: u32, data: Span<felt252>) -> Span<felt252>;
}

/// upstream: src/interfaces/core.cairo `IExtension` (all 8 call points, same order/signatures)
#[starknet::interface]
pub trait IExtension<TContractState> {
    fn before_initialize_pool(
        ref self: TContractState, caller: ContractAddress, pool_key: PoolKey, initial_tick: i129,
    );
    fn after_initialize_pool(
        ref self: TContractState, caller: ContractAddress, pool_key: PoolKey, initial_tick: i129,
    );
    fn before_swap(
        ref self: TContractState,
        caller: ContractAddress,
        pool_key: PoolKey,
        params: SwapParameters,
    );
    fn after_swap(
        ref self: TContractState,
        caller: ContractAddress,
        pool_key: PoolKey,
        params: SwapParameters,
        delta: Delta,
    );
    fn before_update_position(
        ref self: TContractState,
        caller: ContractAddress,
        pool_key: PoolKey,
        params: UpdatePositionParameters,
    );
    fn after_update_position(
        ref self: TContractState,
        caller: ContractAddress,
        pool_key: PoolKey,
        params: UpdatePositionParameters,
        delta: Delta,
    );
    fn before_collect_fees(
        ref self: TContractState,
        caller: ContractAddress,
        pool_key: PoolKey,
        salt: felt252,
        bounds: Bounds,
    );
    fn after_collect_fees(
        ref self: TContractState,
        caller: ContractAddress,
        pool_key: PoolKey,
        salt: felt252,
        bounds: Bounds,
        delta: Delta,
    );
}

/// upstream: src/interfaces/core.cairo `ICore` (subset)
#[starknet::interface]
pub trait ICore<TContractState> {
    fn get_pool_price(self: @TContractState, pool_key: PoolKey) -> PoolPrice;
    fn lock(ref self: TContractState, data: Span<felt252>) -> Span<felt252>;
    fn withdraw(
        ref self: TContractState,
        token_address: ContractAddress,
        recipient: ContractAddress,
        amount: u128,
    );
    /// Takes the FULL allowance of the locker for `token_address`. Approve exactly what you owe.
    fn pay(ref self: TContractState, token_address: ContractAddress);
    fn initialize_pool(ref self: TContractState, pool_key: PoolKey, initial_tick: i129) -> u256;
    fn maybe_initialize_pool(
        ref self: TContractState, pool_key: PoolKey, initial_tick: i129,
    ) -> Option<u256>;
    fn swap(ref self: TContractState, pool_key: PoolKey, params: SwapParameters) -> Delta;
    fn set_call_points(ref self: TContractState, call_points: CallPoints);
    fn get_call_points(self: @TContractState, extension: ContractAddress) -> CallPoints;
}

/// upstream: src/interfaces/positions.cairo `IPositions` (subset)
#[starknet::interface]
pub trait IPositions<TContractState> {
    fn get_nft_address(self: @TContractState) -> ContractAddress;
    /// Mints a position NFT to the caller and deposits the Positions contract's ENTIRE balance of
    /// token0/token1 (up to what the bounds/price can use). Leftovers stay in Positions and must be
    /// recovered with `clear` in the same transaction.
    fn mint_and_deposit(
        ref self: TContractState, pool_key: PoolKey, bounds: Bounds, min_liquidity: u128,
    ) -> (u64, u128);
    /// Mints an empty position NFT to the caller.
    fn mint(ref self: TContractState, pool_key: PoolKey, bounds: Bounds) -> u64;
    /// Deposits up to `amount0`/`amount1` (already transferred to Positions) into position `id`.
    /// Unused amounts stay in Positions and must be recovered with `clear` in the same tx.
    fn deposit_amounts(
        ref self: TContractState,
        id: u64,
        pool_key: PoolKey,
        bounds: Bounds,
        amount0: u128,
        amount1: u128,
        min_liquidity: u128,
    ) -> u128;
    /// Withdraws fees to the caller (must be NFT owner/approved). Positions keeps a protocol fee
    /// (20% at time of writing, `PROTOCOL_FEE` in src/positions.cairo) before paying out.
    fn collect_fees(
        ref self: TContractState, id: u64, pool_key: PoolKey, bounds: Bounds,
    ) -> (u128, u128);
}

/// upstream: src/components/clear.cairo `IClear` (embedded in Positions). `token` is an
/// IERC20Dispatcher upstream, which serializes as a single ContractAddress felt.
#[starknet::interface]
pub trait IClear<TContractState> {
    fn clear(self: @TContractState, token: ContractAddress) -> u256;
}
