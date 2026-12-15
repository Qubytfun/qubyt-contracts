//! Pure pricing helpers shared by the pair, the router and the tests.
//!
//! Fees are in pips: millionths of the amount in. 500 = 0.05%, 2500 = 0.25%. Each pool has its own
//! fee, set by the factory owner within [MIN_FEE, MAX_FEE], so every pool can be priced below other
//! DEXes on the same pair.

use starknet::ContractAddress;

/// Fee denominator: fees are in millionths ("pips").
pub const FEE_DENOMINATOR: u256 = 1_000_000;
/// Lowest fee a pool can have: 0.0001%. Never zero (a free pool can be gamed).
pub const MIN_FEE: u32 = 1;
/// Highest fee a pool can ever have: 1%. Hard-coded, so no owner can raise it past this.
pub const MAX_FEE: u32 = 10_000;
/// LP tokens locked forever on a pool's first deposit, so the share price can't be gamed.
pub const MINIMUM_LIQUIDITY: u256 = 1000;
/// Reserves are capped at 2^104 - 1 (~2e31: 20 trillion tokens at 18 decimals) so `balance * 1e6`
/// products fit in a u256.
pub const MAX_RESERVE: u256 = 0xffffffffffffffffffffffffff;
/// Where the `MINIMUM_LIQUIDITY` goes (no one holds this key).
pub const DEAD: felt252 = 0xdead;

fn to_u256(a: ContractAddress) -> u256 {
    let f: felt252 = a.into();
    f.into()
}

pub fn check_fee(fee: u32) {
    assert(fee >= MIN_FEE && fee <= MAX_FEE, 'INVALID_FEE');
}

/// Orders two token addresses the way pairs store them (token0 < token1).
pub fn sort_tokens(a: ContractAddress, b: ContractAddress) -> (ContractAddress, ContractAddress) {
    assert(a != b, 'IDENTICAL_ADDRESSES');
    let (t0, t1) = if to_u256(a) < to_u256(b) {
        (a, b)
    } else {
        (b, a)
    };
    let zero: ContractAddress = 0.try_into().unwrap();
    assert(t0 != zero, 'ZERO_ADDRESS');
    (t0, t1)
}

/// Amount of B worth `amount_a` of A at the pool's current ratio (no fee).
pub fn quote(amount_a: u256, reserve_a: u256, reserve_b: u256) -> u256 {
    assert(amount_a > 0, 'INSUFFICIENT_AMOUNT');
    assert(reserve_a > 0 && reserve_b > 0, 'INSUFFICIENT_LIQUIDITY');
    amount_a * reserve_b / reserve_a
}

/// Output for an exact input, after a fee of `fee` pips.
pub fn get_amount_out(amount_in: u256, reserve_in: u256, reserve_out: u256, fee: u32) -> u256 {
    assert(amount_in > 0, 'INSUFFICIENT_INPUT_AMOUNT');
    assert(reserve_in > 0 && reserve_out > 0, 'INSUFFICIENT_LIQUIDITY');
    let in_with_fee = amount_in * (FEE_DENOMINATOR - fee.into());
    in_with_fee * reserve_out / (reserve_in * FEE_DENOMINATOR + in_with_fee)
}

/// How much of `amount_in` to swap so the rest plus the swap's output can be added as liquidity at
/// the new price (the solution of the constant-product + fee equations; Alpha Homora's formula with
/// fee in pips):
///   s = (sqrt(r^2 (F+g)^2 + 4 a r g F) - r (F+g)) / (2 g),   F = 1e6, g = F - fee.
pub fn optimal_swap_in(amount_in: u256, reserve_in: u256, fee: u32) -> u256 {
    assert(amount_in > 0, 'INSUFFICIENT_INPUT_AMOUNT');
    assert(reserve_in > 0, 'INSUFFICIENT_LIQUIDITY');
    let g = FEE_DENOMINATOR - fee.into();
    let fg = FEE_DENOMINATOR + g;
    let r = reserve_in;
    let inner = r * r * fg * fg + 4 * amount_in * r * g * FEE_DENOMINATOR;
    let root: u256 = core::num::traits::Sqrt::sqrt(inner).into();
    (root - r * fg) / (2 * g)
}

/// Input needed for an exact output, after a fee of `fee` pips (rounded up).
pub fn get_amount_in(amount_out: u256, reserve_in: u256, reserve_out: u256, fee: u32) -> u256 {
    assert(amount_out > 0, 'INSUFFICIENT_OUTPUT_AMOUNT');
    assert(reserve_in > 0 && reserve_out > 0, 'INSUFFICIENT_LIQUIDITY');
    assert(amount_out < reserve_out, 'INSUFFICIENT_LIQUIDITY');
    reserve_in
        * amount_out
        * FEE_DENOMINATOR
        / ((reserve_out - amount_out) * (FEE_DENOMINATOR - fee.into()))
        + 1
}
