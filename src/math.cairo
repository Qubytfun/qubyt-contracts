//! Pure math used by the contracts, factored out so it can be unit-tested directly.

use core::num::traits::WideMul;
use crate::ekubo::{Bounds, I129Trait, i129};

pub const BPS: u256 = 10000;
/// 1,000,000,000 tokens with 18 decimals.
pub const TOTAL_SUPPLY: u256 = 1_000_000_000_000_000_000_000_000_000;
/// 1% fee as 0.128 fixed point: floor(2**128 / 100).
pub const POOL_FEE: u128 = 3402823669209384634633746074317682114;
pub const TICK_SPACING: u128 = 19802;
/// floor(MAX_TICK_MAGNITUDE / TICK_SPACING) * TICK_SPACING = 4480 * 19802.
pub const MAX_ALIGNED_TICK: u128 = 88712960;
/// Reward accumulator scale.
pub const ACC_SCALE: u256 = 1_000_000_000_000_000_000_000_000_000_000_000_000; // 1e36
/// Rewards are only distributed while eligible supply is at least this (1 whole token).
/// Below it, deposits are carried. Bounds acc_per_token growth so balance * acc can't overflow.
pub const MIN_ELIGIBLE_SUPPLY: u256 = 1_000_000_000_000_000_000;

/// floor(a * b / c) with a 512-bit intermediate. Panics if c == 0 or the result exceeds u256.
pub fn mul_div(a: u256, b: u256, c: u256) -> u256 {
    let c_nz: NonZero<u256> = c.try_into().expect('MUL_DIV_ZERO');
    let prod = WideMul::wide_mul(a, b);
    let (q, _r) = core::integer::u512_safe_div_rem_by_u256(prod, c_nz);
    assert(q.limb2 == 0 && q.limb3 == 0, 'MUL_DIV_OVERFLOW');
    u256 { low: q.limb0, high: q.limb1 }
}

/// Splits collected fees.
/// Returns (protocol, creator, holders), always summing exactly to `amount`.
pub fn split_fees(amount: u256, protocol_bps: u16, creator_bps: u16) -> (u256, u256, u256) {
    assert(protocol_bps.into() <= BPS, 'BPS');
    assert(creator_bps.into() <= BPS, 'BPS');
    let protocol = mul_div(amount, protocol_bps.into(), BPS);
    let rest = amount - protocol;
    let creator = mul_div(rest, creator_bps.into(), BPS);
    (protocol, creator, rest - creator)
}

/// FeeRouter 50/50 split. Returns (treasury, buyback). Odd wei goes to treasury.
pub fn split_half(amount: u256) -> (u256, u256) {
    let buyback = amount / 2;
    (amount - buyback, buyback)
}

/// Rounds a tick down (toward -inf) to a multiple of `spacing`. Result is normalized.
pub fn floor_to_spacing(tick: i129, spacing: u128) -> i129 {
    let r = tick.mag % spacing;
    if !tick.is_negative() {
        I129Trait::new(tick.mag - r, false)
    } else if r == 0 {
        I129Trait::new(tick.mag, true)
    } else {
        I129Trait::new(tick.mag + spacing - r, true)
    }
}

/// `starting_tick` is log_1.000001(price of 1 token in STRK) — i.e. the pool tick when the token
/// is token0 (Ekubo price = token1/token0). Returns (initial pool tick, single-sided bounds) such
/// that 100% of the position is the launched token:
/// - token0: bounds [aligned, MAX_ALIGNED]; initial tick == lower  => sqrt_ratio <= sqrt_lower
///           => only token0 is deposited (upstream math/liquidity.cairo).
/// - token1: bounds [-MAX_ALIGNED, -aligned]; initial tick == upper => sqrt_ratio >= sqrt_upper
///           => only token1 is deposited.
/// Both cases give the same STRK-per-token starting price.
pub fn launch_ticks(starting_tick: i129, token_is_token0: bool) -> (i129, Bounds) {
    let aligned = floor_to_spacing(starting_tick, TICK_SPACING);
    assert(is_valid_aligned_start(aligned), 'START_TICK_RANGE');
    let max = I129Trait::new(MAX_ALIGNED_TICK, false);
    if token_is_token0 {
        (aligned, Bounds { lower: aligned, upper: max })
    } else {
        let upper = aligned.neg();
        (upper, Bounds { lower: max.neg(), upper })
    }
}

// ---------------------------------------------------------------------------------------------
// Graduation (milestone, no migration): the token keeps trading in the same Ekubo pool. Once its
// price has risen GRAD_TICKS above the launch price (ln(17.25)/ln(1.000001) ~= 2_847_814 ticks, i.e.
// 17.25x: ~$69k market cap for a ~$4k launch FDV) and stayed there for GRAD_CONFIRM seconds, it
// is graduated forever and half of every fee bucket is added to the pool's locked liquidity.
// ---------------------------------------------------------------------------------------------
pub const GRAD_TICKS: u128 = 2847814;
pub const GRAD_CONFIRM: u64 = 600;

/// i129 -> i128 (every Ekubo tick fits).
pub fn i129_to_i128(x: i129) -> i128 {
    to_i128(x)
}

/// i128 -> normalized i129 (sign false for zero).
pub fn i128_to_i129(x: i128) -> i129 {
    if x < 0 {
        let m: u128 = (-x).try_into().unwrap();
        I129Trait::new(m, true)
    } else {
        let m: u128 = x.try_into().unwrap();
        I129Trait::new(m, false)
    }
}

fn to_i128(x: i129) -> i128 {
    let m: i128 = x.mag.try_into().unwrap();
    if x.sign {
        -m
    } else {
        m
    }
}

/// True when `tick` is at/above the graduation price of the token. `launch_tick` is the pool's
/// initial tick (Bounds.lower for token0, Bounds.upper for token1). For token0 the token's price
/// in the quote rises with the tick; for token1 it rises as the tick falls.
pub fn graduation_reached(tick: i129, launch_tick: i129, token_is_token0: bool) -> bool {
    let t = to_i128(tick);
    let l = to_i128(launch_tick);
    let g: i128 = GRAD_TICKS.try_into().unwrap();
    if token_is_token0 {
        t >= l + g
    } else {
        t <= l - g
    }
}

/// Full-range bounds for the graduation liquidity position (always needs both tokens).
pub fn full_range_bounds() -> Bounds {
    let max = I129Trait::new(MAX_ALIGNED_TICK, false);
    Bounds { lower: max.neg(), upper: max }
}

/// The aligned start tick must lie strictly inside (-MAX_ALIGNED, MAX_ALIGNED) so the bounds
/// are non-empty in both orientations.
pub fn is_valid_aligned_start(aligned: i129) -> bool {
    aligned.mag < MAX_ALIGNED_TICK
}

/// Reward owed for `balance` held while the accumulator moved from `snapshot` to `acc`.
/// Per-account snapshots (rather than a "reward debt" product) make every accrual a single floor,
/// which together with `distribute_rewards` keeps the contract provably solvent.
pub fn accrued(balance: u256, acc: u256, snapshot: u256) -> u256 {
    if acc <= snapshot || balance == 0 {
        return 0;
    }
    mul_div(balance, acc - snapshot, ACC_SCALE)
}

/// Returns (acc increment, amount consumed, remainder to carry).
/// Carries everything if eligible supply is below MIN_ELIGIBLE_SUPPLY.
///
/// Solvency: inc = floor((amount - 1) * S / E) so the exact owed total E * inc / S <= amount - 1.
/// We account `consumed = floor(E * inc / S) + 1`, which is strictly greater than the exact owed
/// total and <= amount. Each account's accrual is a floor of its exact share, so the sum of all
/// claims never exceeds the sum of `consumed` over all distributions.
pub fn distribute_rewards(amount: u256, eligible: u256) -> (u256, u256, u256) {
    if eligible < MIN_ELIGIBLE_SUPPLY || amount < 2 {
        return (0, 0, amount);
    }
    let inc = mul_div(amount - 1, ACC_SCALE, eligible);
    if inc == 0 {
        return (0, 0, amount);
    }
    let consumed = mul_div(inc, eligible, ACC_SCALE) + 1;
    (inc, consumed, amount - consumed)
}

/// Holder rewards are streamed over this period (24h). Long enough that a one-block round trip
/// (buy -> collect -> claim -> sell) earns ~1/86400 of a day's rewards per second held, versus
/// ~2% paid in pool fees; short enough that holders see rewards the same day.
pub const REWARD_DURATION: u64 = 86400;

/// Amount emitted by a stream of `rate` wei/s between `last` and min(now, finish).
/// Returns (emitted, new last_update). Never moves last_update backwards.
pub fn stream_emitted(rate: u256, last: u64, finish: u64, now: u64) -> (u256, u64) {
    let t = if now < finish {
        now
    } else {
        finish
    };
    if t <= last {
        return (0, last);
    }
    (rate * (t - last).into(), t)
}

/// Not-yet-emitted part of the current stream.
pub fn stream_remaining(rate: u256, finish: u64, now: u64) -> u256 {
    if now >= finish {
        0
    } else {
        rate * (finish - now).into()
    }
}

/// New stream for `total` over `duration`. Returns (rate, leftover) with
/// rate * duration + leftover == total exactly (leftover < duration is carried).
pub fn new_stream(total: u256, duration: u64) -> (u256, u256) {
    let d: u256 = duration.into();
    let rate = total / d;
    (rate, total - rate * d)
}

/// Carried rewards are re-streamed by a zero-amount deposit only if no stream is running and at
/// least this much is carried (so the rate is >= 1 wei/s; smaller dust waits for the next real
/// deposit).
pub const MIN_RESTREAM: u256 = 86400;

/// Stream (re)start rule (audit round 2, L-1). Inputs are taken AFTER the accumulator has been
/// advanced to `now`. Returns None for a no-op, else Some((rate, leftover, new_finish)) with
///   rate * (new_finish - now) + leftover == amount + remaining + pending   (exact conservation).
///
/// - amount == 0: no-op while a stream is running (remaining > 0). With no stream running,
///   re-streams the carried `pending` over `duration` if pending >= MIN_RESTREAM.
/// - amount > 0, no stream running: stream amount + pending over `duration`.
/// - amount > 0, stream running:
///     new_finish = max(old_finish, now + duration * amount / (amount + remaining))
///   i.e. the end moves out only in proportion to the new money's share of what is left:
///   (a) dust or zero barely moves the end, so nobody can delay payouts by spamming tiny
///       deposits; (b) a deposit that dominates what is left streams over ~the full duration, so
///       new money is never paid out quickly just because the old stream ends soon (no JIT).
pub fn restream(
    amount: u256, remaining: u256, pending: u256, now: u64, old_finish: u64, duration: u64,
) -> Option<(u256, u256, u64)> {
    let running = remaining > 0 && old_finish > now;
    let new_finish = if amount == 0 {
        if running || pending < MIN_RESTREAM {
            return Option::None;
        }
        now + duration
    } else if !running {
        now + duration
    } else {
        let ext: u256 = duration.into() * amount / (amount + remaining);
        let ext: u64 = ext.try_into().unwrap(); // <= duration
        let candidate = now + ext;
        if candidate > old_finish {
            candidate
        } else {
            old_finish
        }
    };
    let total = amount + remaining + pending;
    let (rate, leftover) = new_stream(total, new_finish - now);
    Option::Some((rate, leftover, new_finish))
}

/// Creator-selectable pool fee: whole percent from 1% to 5%.
pub const MIN_FEE_BPS: u16 = 100;
pub const MAX_FEE_BPS: u16 = 500;

pub fn is_valid_fee_bps(fee_bps: u16) -> bool {
    fee_bps >= MIN_FEE_BPS && fee_bps <= MAX_FEE_BPS && fee_bps % 100 == 0
}

/// Ekubo pool fee (0.128 fixed point) for `fee_bps`: floor(fee_bps * 2^128 / 10000).
/// For 100 bps this is exactly floor(2^128 / 100), Ekubo's canonical 1% tier.
pub fn pool_fee_from_bps(fee_bps: u16) -> u128 {
    let two128: u256 = 0x100000000000000000000000000000000;
    let f: u256 = two128 * fee_bps.into() / BPS;
    f.try_into().unwrap()
}

/// Splits collected fees: protocol share first, then the creator side three ways.
/// Returns (protocol, creator, holders, burn), always summing exactly to `amount`
/// (rounding dust goes to holders).
pub fn split_fees3(
    amount: u256, protocol_bps: u16, creator_bps: u16, holder_bps: u16, burn_bps: u16,
) -> (u256, u256, u256, u256) {
    assert(protocol_bps.into() <= BPS, 'BPS');
    assert(
        creator_bps.into() + holder_bps.into() + Into::<u16, u256>::into(burn_bps) == BPS,
        'SPLIT_BPS',
    );
    let protocol = mul_div(amount, protocol_bps.into(), BPS);
    let rest = amount - protocol;
    let creator = mul_div(rest, creator_bps.into(), BPS);
    let burn = mul_div(rest, burn_bps.into(), BPS);
    (protocol, creator, rest - creator - burn, burn)
}

/// Admin timelock (audit round 3, M-1) for keeper rotation and cap raises, and how long a ready
/// proposal stays executable.
pub const ADMIN_DELAY: u64 = 2 * 86400;
pub const ADMIN_EXPIRY: u64 = 7 * 86400;
