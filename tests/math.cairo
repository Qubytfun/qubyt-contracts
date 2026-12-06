use core::num::traits::Bounded;
use qubyt::ekubo::{I129Trait, i129};
use qubyt::math::{
    ACC_SCALE, MAX_ALIGNED_TICK, MIN_ELIGIBLE_SUPPLY, TICK_SPACING, TOTAL_SUPPLY, accrued,
    distribute_rewards, floor_to_spacing, launch_ticks, mul_div, split_fees, split_half,
};

fn t(mag: u128, neg: bool) -> i129 {
    I129Trait::new(mag, neg)
}

#[test]
fn test_constants() {
    // 1% fee = floor(2**128 / 100)
    let two128: u256 = 0x100000000000000000000000000000000;
    assert(qubyt::math::POOL_FEE.into() == two128 / 100, 'fee');
    // max aligned tick = floor(MAX_TICK_MAGNITUDE / spacing) * spacing
    assert(
        MAX_ALIGNED_TICK == (qubyt::ekubo::MAX_TICK_MAGNITUDE / TICK_SPACING) * TICK_SPACING,
        'max aligned',
    );
    assert(TICK_SPACING <= qubyt::ekubo::MAX_TICK_SPACING, 'spacing');
    assert(TOTAL_SUPPLY == 1_000_000_000 * 1_000_000_000_000_000_000, 'supply');
}

#[test]
fn test_split_fees_defaults() {
    // 30% protocol, creator 50% of the remaining 70%
    let (p, c, h) = split_fees(1000, 3000, 5000);
    assert(p == 300 && c == 350 && h == 350, 'split');
    // creator takes all
    let (p, c, h) = split_fees(1000, 3000, 10000);
    assert(p == 300 && c == 700 && h == 0, 'all creator');
    // holders take all
    let (p, c, h) = split_fees(1000, 3000, 0);
    assert(p == 300 && c == 0 && h == 700, 'all holders');
    // max protocol cap
    let (p, c, h) = split_fees(1000, 5000, 2500);
    assert(p == 500 && c == 125 && h == 375, 'cap');
}

#[test]
fn test_split_fees_sums_exactly() {
    let amounts: Array<u256> = array![
        0, 1, 2, 3, 7, 9999, 10001, 123456789, 340282366920938463463374607431768211455
    ];
    let bps: Array<u16> = array![0, 1, 2999, 3000, 3333, 5000, 9999, 10000];
    for a in amounts.span() {
        for pb in bps.span() {
            for cb in bps.span() {
                let (p, c, h) = split_fees(*a, *pb, *cb);
                assert(p + c + h == *a, 'sum');
            }
        }
    }
}

#[test]
#[should_panic(expected: 'BPS')]
fn test_split_fees_rejects_bad_bps() {
    split_fees(100, 3000, 10001);
}

#[test]
fn test_split_half() {
    let (a, b) = split_half(11);
    assert(a == 6 && b == 5, 'odd');
    let (a, b) = split_half(10);
    assert(a == 5 && b == 5, 'even');
    let (a, b) = split_half(0);
    assert(a == 0 && b == 0, 'zero');
}

#[test]
fn test_mul_div() {
    assert(mul_div(Bounded::MAX, Bounded::MAX, Bounded::MAX) == Bounded::MAX, 'max');
    assert(mul_div(10, 3, 4) == 7, 'floor');
}

#[test]
#[should_panic(expected: 'MUL_DIV_OVERFLOW')]
fn test_mul_div_overflow() {
    mul_div(Bounded::MAX, 2, 1);
}

#[test]
fn test_floor_to_spacing() {
    assert(floor_to_spacing(t(0, false), 19802) == t(0, false), '0');
    assert(floor_to_spacing(t(19801, false), 19802) == t(0, false), 'pos down');
    assert(floor_to_spacing(t(19802, false), 19802) == t(19802, false), 'pos exact');
    assert(floor_to_spacing(t(1, true), 19802) == t(19802, true), 'neg down');
    assert(floor_to_spacing(t(19802, true), 19802) == t(19802, true), 'neg exact');
    assert(floor_to_spacing(t(10414291, true), 19802) == t(10415852, true), 'fdv');
    // -0 normalizes to +0
    assert(floor_to_spacing(t(0, true), 19802) == t(0, false), 'neg zero');
    let neg0 = i129 { mag: 0, sign: true };
    assert(floor_to_spacing(neg0, 19802) == t(0, false), 'raw neg zero');
}

#[test]
fn test_launch_ticks_token0() {
    let (init, b) = launch_ticks(t(10414291, true), true);
    assert(init == t(10415852, true), 'init');
    assert(b.lower == init, 'lower==init');
    assert(b.upper == t(MAX_ALIGNED_TICK, false), 'upper');
    assert(b.lower.mag % TICK_SPACING == 0 && b.upper.mag % TICK_SPACING == 0, 'aligned');
    assert(b.lower.lt(b.upper), 'order');
}

#[test]
fn test_launch_ticks_token1() {
    let (init, b) = launch_ticks(t(10414291, true), false);
    // price token0/token1 = STRK per token ... inverted: tick negated
    assert(init == t(10415852, false), 'init');
    assert(b.upper == init, 'upper==init');
    assert(b.lower == t(MAX_ALIGNED_TICK, true), 'lower');
    assert(b.lower.lt(b.upper), 'order');
}

#[test]
fn test_launch_ticks_positive_start_and_zero() {
    let (init, b) = launch_ticks(t(40000, false), true);
    assert(init == t(39604, false) && b.lower == init, 'pos t0');
    let (init, b) = launch_ticks(t(40000, false), false);
    assert(init == t(39604, true) && b.upper == init, 'pos t1');
    let (init, b) = launch_ticks(t(0, false), false);
    assert(init == t(0, false) && b.upper == t(0, false), 'zero t1');
    assert(!init.sign, 'normalized');
}

#[test]
#[should_panic(expected: 'START_TICK_RANGE')]
fn test_launch_ticks_out_of_range() {
    launch_ticks(t(MAX_ALIGNED_TICK, false), true);
}

#[test]
#[should_panic(expected: 'START_TICK_RANGE')]
fn test_launch_ticks_out_of_range_neg() {
    // floors to -MAX_ALIGNED - spacing ... or exactly -MAX_ALIGNED: both invalid
    launch_ticks(t(MAX_ALIGNED_TICK - 1, true), true);
}

#[test]
fn test_distribute_rewards_math() {
    // below threshold: carry everything
    let (inc, used, carry) = distribute_rewards(1000, MIN_ELIGIBLE_SUPPLY - 1);
    assert(inc == 0 && used == 0 && carry == 1000, 'carry');
    // amount < 2: carry
    let (_, used, carry) = distribute_rewards(1, MIN_ELIGIBLE_SUPPLY);
    assert(used == 0 && carry == 1, 'tiny');
    // normal
    let e = 400 * MIN_ELIGIBLE_SUPPLY;
    let amt = 1000 * MIN_ELIGIBLE_SUPPLY;
    let (inc, used, carry) = distribute_rewards(amt, e);
    assert(used + carry == amt, 'conserve');
    assert(used <= amt && carry <= 2, 'mostly used');
    // exact owed total never exceeds consumed
    assert(mul_div(inc, e, ACC_SCALE) < used, 'solvent');
}

#[test]
fn test_accrued() {
    assert(accrued(100, 5 * ACC_SCALE, 2 * ACC_SCALE) == 300, 'basic');
    assert(accrued(100, 2 * ACC_SCALE, 5 * ACC_SCALE) == 0, 'no negative');
    assert(accrued(0, 5 * ACC_SCALE, 0) == 0, 'zero bal');
}

#[test]
fn test_reward_solvency_many_holders() {
    // Simulate N holders with awkward balances and several deposits; the sum of per-account
    // floored accruals must never exceed the total consumed.
    let balances: Array<u256> = array![
        1_000_000_000_000_000_001, 3_333_333_333_333_333_333, 7, 999_999_999_999_999_999_999,
        12_345_678_901_234_567_890, 1,
    ];
    let mut eligible: u256 = 0;
    for b in balances.span() {
        eligible += *b;
    }
    let deposits: Array<u256> = array![
        1_000_000_000_000_000_007, 3, 999, 777_777_777_777_777_777_777
    ];
    let mut acc: u256 = 0;
    let mut consumed_total: u256 = 0;
    for d in deposits.span() {
        let (inc, used, _carry) = distribute_rewards(*d, eligible);
        acc += inc;
        consumed_total += used;
    }
    let mut claimed: u256 = 0;
    for b in balances.span() {
        claimed += accrued(*b, acc, 0);
    }
    assert(claimed <= consumed_total, 'insolvent');
}

#[test]
fn test_stream_math() {
    let (rate, left) = qubyt::math::new_stream(864 * 1_000_000_000_000_000_000 + 5, 86400);
    assert(rate * 86400 + left == 864 * 1_000_000_000_000_000_000 + 5, 'exact');
    assert(left < 86400, 'left small');
    // emission clamps to finish and never goes backwards
    assert(qubyt::math::stream_emitted(10, 100, 200, 150) == (500, 150), 'mid');
    assert(qubyt::math::stream_emitted(10, 100, 200, 999) == (1000, 200), 'clamp');
    assert(qubyt::math::stream_emitted(10, 200, 200, 999) == (0, 200), 'ended');
    assert(qubyt::math::stream_emitted(10, 300, 200, 999) == (0, 300), 'no backwards');
    assert(qubyt::math::stream_remaining(10, 200, 150) == 500, 'remaining');
    assert(qubyt::math::stream_remaining(10, 200, 200) == 0, 'none');
}

#[test]
fn test_restream_rule() {
    let d: u64 = 86400;
    // zero while running: no-op
    assert(qubyt::math::restream(0, 1000, 999_999, 100, 200, d).is_none(), 'zero running');
    // zero idle: only if carry >= qubyt::math::MIN_RESTREAM
    assert(
        qubyt::math::restream(0, 0, qubyt::math::MIN_RESTREAM - 1, 100, 50, d).is_none(),
        'dust carry',
    );
    let (rate, left, fin) = qubyt::math::restream(
        0, 0, qubyt::math::MIN_RESTREAM * 3 + 5, 100, 50, d,
    )
        .unwrap();
    assert(
        fin == 100 + d && rate * d.into() + left == qubyt::math::MIN_RESTREAM * 3 + 5,
        'idle restream',
    );
    // idle deposit: full duration
    let (_, _, fin) = qubyt::math::restream(10, 0, 0, 100, 50, d).unwrap();
    assert(fin == 100 + d, 'idle deposit');
    // running: dust barely moves the end
    let (_, _, fin) = qubyt::math::restream(1, 1_000_000_000_000_000_000, 0, 100, 1000, d).unwrap();
    assert(fin == 1000, 'dust keeps finish');
    // running: dominant deposit ~ full duration
    let (_, _, fin) = qubyt::math::restream(1_000_000, 1, 0, 100, 101, d).unwrap();
    assert(fin >= 100 + d - 1, 'dominant ~full');
    // running: equal share -> max(old, now + d/2)
    let (rate, left, fin) = qubyt::math::restream(500, 500, 7, 0, 10, d).unwrap();
    assert(fin == d / 2, 'half');
    assert(rate * (fin.into()) + left == 1007, 'conservation');
}

#[test]
fn test_fee_tiers() {
    let two128: u256 = 0x100000000000000000000000000000000;
    // 1% is exactly Ekubo's canonical floor(2^128 / 100) tier (SPEC constant)
    assert(qubyt::math::pool_fee_from_bps(100) == 3402823669209384634633746074317682114, '1%');
    assert(qubyt::math::pool_fee_from_bps(100) == qubyt::math::POOL_FEE, 'POOL_FEE');
    let allowed: Array<u16> = array![100, 200, 300, 400, 500];
    for b in allowed.span() {
        assert(qubyt::math::is_valid_fee_bps(*b), 'allowed');
        let f: u256 = qubyt::math::pool_fee_from_bps(*b).into();
        assert(f == two128 * (*b).into() / 10000, 'floor');
    }
    let rejected: Array<u16> = array![0, 50, 99, 101, 150, 250, 600, 1000, 10000, 65535];
    for b in rejected.span() {
        assert(!qubyt::math::is_valid_fee_bps(*b), 'rejected');
    }
}

#[test]
fn test_split_fees3() {
    // 50% protocol; creator side 40/30/30
    let (p, c, h, b) = qubyt::math::split_fees3(1000, 5000, 4000, 3000, 3000);
    assert(p == 500 && c == 200 && h == 150 && b == 150, 'split');
    // dust goes to holders, sum exact
    let amounts: Array<u256> = array![
        0, 1, 3, 7, 999, 10001, 123456789, 340282366920938463463374607431768211455
    ];
    let splits: Array<(u16, u16, u16)> = array![
        (10000, 0, 0), (0, 10000, 0), (0, 0, 10000), (3333, 3333, 3334), (1, 9998, 1)
    ];
    for a in amounts.span() {
        for sp in splits.span() {
            let (cb, hb, bb) = *sp;
            let (p, c, h, b) = qubyt::math::split_fees3(*a, 5000, cb, hb, bb);
            assert(p + c + h + b == *a, 'sum');
        }
    }
}

#[test]
#[should_panic(expected: 'SPLIT_BPS')]
fn test_split_fees3_rejects_bad_sum() {
    qubyt::math::split_fees3(100, 5000, 5000, 5000, 1);
}
