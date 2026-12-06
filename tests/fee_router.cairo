use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt::ekubo::{ICoreDispatcherTrait, ILockerDispatcher, ILockerDispatcherTrait};
use qubyt::interfaces::{IQubytFeeRouterDispatcherTrait, IQubytLauncherDispatcherTrait};
use qubyt::mocks::IMockCoreDispatcherTrait;
use starknet::ContractAddress;
use crate::utils::{
    CREATION_FEE, E18, Env, EnvTrait, alice, bal, creator, keeper, launch_as, mallory, mint, owner,
    prank, setup, treasury,
};

fn supply(t: ContractAddress) -> u256 {
    IERC20Dispatcher { contract_address: t }.total_supply()
}

/// setup + launch of $QBYT (creator = router, 100% creator share) + native token set
fn setup_native() -> (Env, ContractAddress) {
    let env = setup();
    let qbyt = launch_as(@env, owner(), 10000, 0);
    prank(env.launcher, owner());
    env.l().set_creator(qbyt, env.router);
    prank(env.router, owner());
    env.r().set_native_token(qbyt);
    (env, qbyt)
}

#[test]
fn test_distribute_strk_creation_fees() {
    let env = setup();
    launch_as(@env, creator(), 0, 0);
    launch_as(@env, creator(), 0, 0);
    assert(bal(env.strk, env.router) == 2 * CREATION_FEE, 'fees in');
    prank(env.router, mallory()); // permissionless
    let (t, b) = env.r().distribute(env.strk);
    assert(t == CREATION_FEE && b == CREATION_FEE, 'split');
    assert(bal(env.strk, treasury()) == CREATION_FEE, 'treasury');
    assert(env.r().buyback_reserve(env.strk) == CREATION_FEE, 'reserve');
    assert(env.r().total_to_treasury(env.strk) == CREATION_FEE, 'total');
    // nothing new => no-op
    let (t, b) = env.r().distribute(env.strk);
    assert(t == 0 && b == 0, 'noop');
    // odd amounts: treasury gets the extra wei
    mint(env.strk, env.router, 3);
    let (t, b) = env.r().distribute(env.strk);
    assert(t == 2 && b == 1, 'odd');
    assert(bal(env.strk, env.router) == env.r().buyback_reserve(env.strk), 'invariant');
}

#[test]
fn test_distribute_native_burns_half() {
    let (env, qbyt) = setup_native();
    env.mcore().donate(qbyt, env.router, 1000 * E18);
    let before = supply(qbyt);
    let (t, b) = env.r().distribute(qbyt);
    assert(t == 500 * E18 && b == 500 * E18, 'split');
    assert(bal(qbyt, treasury()) == 500 * E18, 'treasury');
    assert(before - supply(qbyt) == 500 * E18, 'burned');
    assert(env.r().total_qbyt_burned() == 500 * E18, 'total burned');
    assert(env.r().buyback_reserve(qbyt) == 0, 'no reserve');
}

#[test]
fn test_buyback_strk_to_qbyt() {
    let (env, qbyt) = setup_native();
    env.r().distribute(env.strk); // 10 STRK creation fee -> 5 reserve
    let reserve = env.r().buyback_reserve(env.strk);
    assert(reserve == CREATION_FEE / 2, 'reserve');
    let before = supply(qbyt);
    prank(env.router, keeper());
    let out = env.r().buyback_and_burn(env.strk, reserve, reserve); // mock rate 1:1
    assert(out == reserve, 'out');
    assert(before - supply(qbyt) == out, 'burned');
    assert(env.r().total_qbyt_burned() == out, 'total burned');
    assert(env.r().total_buyback_spent(env.strk) == reserve, 'spent');
    assert(env.r().buyback_reserve(env.strk) == 0, 'reserve used');
    assert(bal(env.strk, env.router) == 0 && bal(qbyt, env.router) == 0, 'router empty');
}

#[test]
fn test_buyback_launched_token_two_legs() {
    let (env, qbyt) = setup_native();
    let x = launch_as(@env, creator(), 0, 0);
    env.mcore().donate(x, env.router, 200 * E18);
    env.r().distribute(x);
    assert(env.r().buyback_reserve(x) == 100 * E18, 'reserve');
    // X->STRK at 1:1 and STRK->QBYT at 1:2 (set via the QBYT pool rate)
    let qkey = env.l().get_pool_key(qbyt);
    if qkey.token0 == qbyt {
        env.mcore().set_rate(qkey, 1, 2); // token1(STRK) per token0(QBYT) = 1/2 => 2 QBYT per STRK
    } else {
        env.mcore().set_rate(qkey, 2, 1); // token1(QBYT) per token0(STRK) = 2
    }
    let before = supply(qbyt);
    prank(env.router, keeper());
    let out = env.r().buyback_and_burn(x, 100 * E18, 200 * E18);
    assert(out == 200 * E18, 'out');
    assert(before - supply(qbyt) == 200 * E18, 'burned');
    assert(env.r().buyback_reserve(x) == 0, 'reserve');
    assert(env.r().total_buyback_spent(x) == 100 * E18, 'spent');
    assert(bal(x, env.router) == 0 && bal(qbyt, env.router) == 0, 'empty');
    // undistributed creation fees are still sitting there; after distribute the invariant holds
    env.r().distribute(env.strk);
    assert(bal(env.strk, env.router) == env.r().buyback_reserve(env.strk), 'strk invariant');
}

#[test]
#[should_panic(expected: ('MIN_QBYT_OUT', 'ENTRYPOINT_FAILED'))]
fn test_buyback_min_out() {
    let (env, _) = setup_native();
    env.r().distribute(env.strk);
    let reserve = env.r().buyback_reserve(env.strk);
    prank(env.router, keeper());
    env.r().buyback_and_burn(env.strk, reserve, reserve + 1);
}

#[test]
#[should_panic(expected: ('EXCEEDS_RESERVE', 'ENTRYPOINT_FAILED'))]
fn test_buyback_exceeds_reserve() {
    let (env, _) = setup_native();
    env.r().distribute(env.strk);
    let reserve = env.r().buyback_reserve(env.strk);
    prank(env.router, keeper());
    env.r().buyback_and_burn(env.strk, reserve + 1, 0);
}

#[test]
#[should_panic(expected: ('ONLY_KEEPER', 'ENTRYPOINT_FAILED'))]
fn test_buyback_only_keeper() {
    let (env, _) = setup_native();
    env.r().distribute(env.strk);
    prank(env.router, owner());
    env.r().buyback_and_burn(env.strk, 1, 0);
}

#[test]
#[should_panic(expected: ('NATIVE_NOT_SET', 'ENTRYPOINT_FAILED'))]
fn test_buyback_requires_native() {
    let env = setup();
    launch_as(@env, creator(), 0, 0);
    env.r().distribute(env.strk);
    prank(env.router, keeper());
    env.r().buyback_and_burn(env.strk, 1, 0);
}

#[test]
#[should_panic(expected: ('NOT_LAUNCHED', 'ENTRYPOINT_FAILED'))]
fn test_set_native_requires_launched() {
    let env = setup();
    prank(env.router, owner());
    env.r().set_native_token(env.strk);
}

#[test]
#[should_panic(expected: ('NATIVE_ALREADY_SET', 'ENTRYPOINT_FAILED'))]
fn test_set_native_once() {
    let (env, qbyt) = setup_native();
    prank(env.router, owner());
    env.r().set_native_token(qbyt);
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_native_only_owner() {
    let env = setup();
    let t = launch_as(@env, creator(), 0, 0);
    prank(env.router, mallory());
    env.r().set_native_token(t);
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_treasury_only_owner() {
    let env = setup();
    prank(env.router, mallory());
    env.r().set_treasury(mallory());
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_propose_keeper_only_owner() {
    let env = setup();
    prank(env.router, mallory());
    env.r().propose_keeper(mallory());
}

#[test]
#[should_panic(expected: ('LAUNCHER_ALREADY_SET', 'ENTRYPOINT_FAILED'))]
fn test_set_launcher_once() {
    let env = setup();
    prank(env.router, owner());
    env.r().set_launcher(mallory());
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_launcher_only_owner() {
    let env = setup();
    prank(env.router, mallory());
    env.r().set_launcher(mallory());
}

#[test]
fn test_owner_setters() {
    let env = setup();
    prank(env.router, owner());
    env.r().set_treasury(mallory());
    assert(env.r().treasury() == mallory() && env.r().keeper() == keeper(), 'set');
    assert(env.r().launcher() == env.launcher, 'launcher');
}

#[test]
#[should_panic(expected: ('ONLY_CORE', 'ENTRYPOINT_FAILED'))]
fn test_locked_only_core() {
    let env = setup();
    prank(env.router, mallory());
    ILockerDispatcher { contract_address: env.router }.locked(0, array![].span());
}

#[test]
#[should_panic(expected: ('NOT_IN_LOCK', 'ENTRYPOINT_FAILED'))]
fn test_locked_outside_buyback() {
    let env = setup();
    prank(env.router, env.core);
    ILockerDispatcher { contract_address: env.router }.locked(0, array![].span());
}

#[test]
fn test_claim_token_rewards_excluded_is_zero() {
    let env = setup();
    let t = launch_as(@env, creator(), 0, 0);
    assert(env.r().claim_token_rewards(t) == 0, 'excluded earns nothing');
}

#[test]
fn test_native_launch_fees_flow_to_router() {
    // native token: creator = router with 100% creator share => all non-protocol fees to router
    let (env, qbyt) = setup_native();
    let info = env.l().get_launch(qbyt);
    assert(info.creator == env.router, 'creator');
    mint(env.strk, env.positions, 1000);
    let (f0, f1) = if info.token_is_token0 {
        (0, 1000)
    } else {
        (1000, 0)
    };
    qubyt::mocks::IMockPositionsDispatcherTrait::set_fees(env.mpos(), info.position_id, f0, f1);
    let before = bal(env.strk, env.router);
    env.l().collect_fees(qbyt);
    env.l().claim_creator_fees(qbyt, env.router);
    assert(bal(env.strk, env.router) - before == 1000, 'all to router');
}

// ---------------------------------------------------------------------------------------------
// Audit LOW-3
// ---------------------------------------------------------------------------------------------

#[test]
fn test_max_buyback_per_call() {
    let (env, _) = setup_native();
    env.r().distribute(env.strk);
    let reserve = env.r().buyback_reserve(env.strk);
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(env.strk, reserve / 2);
    assert(env.r().max_buyback_per_call(env.strk) == reserve / 2, 'view');
    prank(env.router, keeper());
    env.r().buyback_and_burn(env.strk, reserve / 2, 0); // at the cap: ok
    assert(env.r().buyback_reserve(env.strk) == reserve - reserve / 2, 'spent half');
}

#[test]
#[should_panic(expected: ('EXCEEDS_MAX_PER_CALL', 'ENTRYPOINT_FAILED'))]
fn test_max_buyback_per_call_enforced() {
    let (env, _) = setup_native();
    env.r().distribute(env.strk);
    let reserve = env.r().buyback_reserve(env.strk);
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(env.strk, reserve / 2);
    prank(env.router, keeper());
    env.r().buyback_and_burn(env.strk, reserve / 2 + 1, 0);
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_max_buyback_only_owner() {
    let env = setup();
    prank(env.router, keeper());
    env.r().set_max_buyback_per_call(env.strk, 1);
}

#[test]
fn test_sweep_foreign_token_clears_reserve() {
    let (env, _) = setup_native();
    let junk = crate::utils::deploy_erc20('junk');
    mint(junk, env.router, 1000);
    env.r().distribute(junk); // creates a meaningless reserve for it
    assert(env.r().buyback_reserve(junk) == 500, 'reserve');
    prank(env.router, owner());
    let swept = env.r().sweep(junk, treasury());
    assert(swept == 500, 'swept rest');
    assert(env.r().buyback_reserve(junk) == 0, 'reserve cleared');
    assert(bal(junk, treasury()) == 1000, 'all to treasury');
}

#[test]
#[should_panic(expected: ('CANNOT_SWEEP', 'ENTRYPOINT_FAILED'))]
fn test_sweep_strk_forbidden() {
    let (env, _) = setup_native();
    prank(env.router, owner());
    env.r().sweep(env.strk, owner());
}

#[test]
#[should_panic(expected: ('CANNOT_SWEEP', 'ENTRYPOINT_FAILED'))]
fn test_sweep_native_forbidden() {
    let (env, qbyt) = setup_native();
    prank(env.router, owner());
    env.r().sweep(qbyt, owner());
}

#[test]
#[should_panic(expected: ('CANNOT_SWEEP', 'ENTRYPOINT_FAILED'))]
fn test_sweep_launched_token_forbidden() {
    let (env, _) = setup_native();
    let x = launch_as(@env, creator(), 0, 0);
    env.mcore().donate(x, env.router, 100);
    env.r().distribute(x);
    prank(env.router, owner());
    env.r().sweep(x, owner());
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_sweep_only_owner() {
    let (env, _) = setup_native();
    let junk = crate::utils::deploy_erc20('junk');
    prank(env.router, keeper());
    env.r().sweep(junk, keeper());
}

// ---------------------------------------------------------------------------------------------
// Audit round 3 M-1: timelocked keeper, mandatory caps, write-once ceilings, timelocked raises
// ---------------------------------------------------------------------------------------------

fn warp_by(secs: u64) {
    snforge_std::start_cheat_block_timestamp_global(starknet::get_block_timestamp() + secs);
}

#[test]
fn test_keeper_rotation_is_timelocked() {
    let (env, _) = setup_native();
    env.r().distribute(env.strk);
    prank(env.router, owner());
    env.r().propose_keeper(mallory());
    let p = env.r().pending_keeper();
    assert(p.keeper == mallory() && p.ready_at == crate::utils::T0 + 172800, 'proposal');
    assert(env.r().keeper() == keeper(), 'unchanged during notice');
    // the old keeper keeps working during the notice period
    prank(env.router, keeper());
    env.r().buyback_and_burn(env.strk, 1 * E18, 0);
    warp_by(172800);
    prank(env.router, alice()); // permissionless execution
    env.r().execute_keeper();
    assert(env.r().keeper() == mallory(), 'rotated');
    assert(env.r().pending_keeper().ready_at == 0, 'consumed');
}

#[test]
#[should_panic(expected: ('TIMELOCK_NOT_PASSED', 'ENTRYPOINT_FAILED'))]
fn test_keeper_rotation_not_early() {
    let env = setup();
    prank(env.router, owner());
    env.r().propose_keeper(mallory());
    warp_by(172799);
    env.r().execute_keeper();
}

#[test]
#[should_panic(expected: ('PROPOSAL_EXPIRED', 'ENTRYPOINT_FAILED'))]
fn test_keeper_rotation_expires() {
    let env = setup();
    prank(env.router, owner());
    env.r().propose_keeper(mallory());
    warp_by(172800 + 604800 + 1);
    env.r().execute_keeper();
}

#[test]
#[should_panic(expected: ('NO_PROPOSAL', 'ENTRYPOINT_FAILED'))]
fn test_keeper_rotation_cancel() {
    let env = setup();
    prank(env.router, owner());
    env.r().propose_keeper(mallory());
    prank(env.router, owner());
    env.r().cancel_keeper();
    warp_by(172800);
    env.r().execute_keeper();
}

/// A fresh router has no caps: buybacks are disabled until a cap is set (0 is not "unlimited").
#[test]
#[should_panic(expected: ('NO_CAP', 'ENTRYPOINT_FAILED'))]
fn test_zero_cap_means_disabled() {
    let env = setup();
    let qbyt = launch_as(@env, owner(), 10000, 0);
    let r2 = crate::utils::deploy(
        "QubytFeeRouter",
        array![
            owner().into(), env.core.into(), env.strk.into(), crate::utils::treasury().into(),
            keeper().into()
        ],
    );
    let rr = qubyt::interfaces::IQubytFeeRouterDispatcher { contract_address: r2 };
    prank(r2, owner());
    rr.set_launcher(env.launcher);
    prank(env.launcher, owner());
    env.l().set_creator(qbyt, r2);
    prank(r2, owner());
    rr.set_native_token(qbyt);
    mint(env.strk, r2, 10 * E18);
    rr.distribute(env.strk);
    prank(r2, keeper());
    rr.buyback_and_burn(env.strk, 1 * E18, 0);
}

#[test]
fn test_cap_lower_instant_raise_timelocked() {
    let env = setup();
    let big = crate::utils::BIG_CAP;
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(env.strk, 100 * E18); // lower: instant
    assert(env.r().max_buyback_per_call(env.strk) == 100 * E18, 'lowered');
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(env.strk, 200 * E18); // raise: proposal only
    assert(env.r().max_buyback_per_call(env.strk) == 100 * E18, 'not raised yet');
    assert(env.r().pending_max_buyback_per_call(env.strk).amount == 200 * E18, 'pending');
    warp_by(172800);
    env.r().execute_max_buyback_per_call(env.strk);
    assert(env.r().max_buyback_per_call(env.strk) == 200 * E18, 'raised after 48h');
    assert(env.r().cap_ceiling(env.strk) == big, 'ceiling');
}

#[test]
#[should_panic(expected: ('TIMELOCK_NOT_PASSED', 'ENTRYPOINT_FAILED'))]
fn test_cap_raise_not_early() {
    let env = setup();
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(env.strk, 100 * E18);
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(env.strk, 200 * E18);
    warp_by(3600);
    env.r().execute_max_buyback_per_call(env.strk);
}

#[test]
#[should_panic(expected: ('ABOVE_CEILING', 'ENTRYPOINT_FAILED'))]
fn test_cap_above_ceiling_rejected() {
    let env = setup();
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(env.strk, crate::utils::BIG_CAP + 1);
}

#[test]
#[should_panic(expected: ('ZERO_CAP', 'ENTRYPOINT_FAILED'))]
fn test_cap_zero_rejected() {
    let env = setup();
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(env.strk, 0);
}

#[test]
#[should_panic(expected: ('CEILING_ALREADY_SET', 'ENTRYPOINT_FAILED'))]
fn test_ceiling_write_once() {
    let env = setup();
    prank(env.router, owner());
    env.r().set_cap_ceiling(env.strk, 1);
}

#[test]
#[should_panic(expected: ('NO_CEILING', 'ENTRYPOINT_FAILED'))]
fn test_cap_needs_ceiling() {
    let env = setup();
    let q = crate::utils::deploy_erc20('q2');
    prank(env.launcher, owner());
    env.l().set_quote(q, true, 18, qubyt::ekubo::I129Trait::new(31_000_000, true));
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(q, 1);
}

#[test]
#[should_panic(expected: ('NOT_A_QUOTE', 'ENTRYPOINT_FAILED'))]
fn test_ceiling_only_for_quotes() {
    let env = setup();
    let t = launch_as(@env, creator(), 0, 0);
    prank(env.router, owner());
    env.r().set_cap_ceiling(t, 1);
}

/// Launched-token buckets have no amount cap of their own: they are bounded by the non-zero
/// caps of the quote/STRK legs they are routed through.
#[test]
#[should_panic(
    expected: (
        'EXCEEDS_MAX_PER_CALL', 'ENTRYPOINT_FAILED', 'ENTRYPOINT_FAILED', 'ENTRYPOINT_FAILED',
    ),
)]
fn test_launched_token_bounded_by_strk_leg_cap() {
    let (env, _) = setup_native();
    let x = launch_as(@env, creator(), 0, 0);
    env.mcore().donate(x, env.router, 200 * E18);
    env.r().distribute(x); // 100 X reserve, 1:1 => 100 STRK in the STRK leg
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(env.strk, 50 * E18);
    prank(env.router, keeper());
    env.r().buyback_and_burn(x, 100 * E18, 0);
}

// ---------------------------------------------------------------------------------------------
// Multi-quote: conversion pools and 2-/3-leg routes
// ---------------------------------------------------------------------------------------------

/// A non-STRK quote Q, allowlisted, with a plain (extension 0) Q/STRK conversion pool on the mock
/// core at rate STRK-per-Q = 2.
fn with_quote(env: @Env) -> (ContractAddress, qubyt::ekubo::PoolKey) {
    let q = crate::utils::deploy_erc20('quoteQ');
    prank(*env.launcher, owner());
    env.l().set_quote(q, true, 18, qubyt::ekubo::I129Trait::new(31_000_000, true));
    crate::utils::set_big_caps(*env.router, *env.burner, q);
    let qf: felt252 = q.into();
    let sf: felt252 = (*env.strk).into();
    let qu: u256 = qf.into();
    let su: u256 = sf.into();
    let (t0, t1) = if qu < su {
        (q, *env.strk)
    } else {
        (*env.strk, q)
    };
    let key = qubyt::ekubo::PoolKey {
        token0: t0,
        token1: t1,
        fee: 170141183460469231731687303715884105,
        tick_spacing: 1000,
        extension: 0.try_into().unwrap(),
    };
    qubyt::ekubo::ICoreDispatcher { contract_address: *env.core }
        .initialize_pool(key, qubyt::ekubo::I129Trait::new(0, false));
    // rate = token1 per token0; want 2 STRK per Q
    if t0 == q {
        env.mcore().set_rate(key, 2, 1);
    } else {
        env.mcore().set_rate(key, 1, 2);
    }
    // the conversion pool needs STRK to pay out
    mint(*env.strk, *env.core, 1_000_000 * E18);
    (q, key)
}

#[test]
fn test_conversion_pool_set_and_view() {
    let (env, _) = setup_native();
    let (q, key) = with_quote(@env);
    prank(env.router, owner());
    env.r().set_conversion_pool(q, key);
    assert(env.r().conversion_pool(q) == key, 'view');
}

#[test]
#[should_panic(expected: ('NOT_A_QUOTE', 'ENTRYPOINT_FAILED'))]
fn test_conversion_pool_requires_allowlisted_quote() {
    let (env, _) = setup_native();
    let (_, key) = with_quote(@env);
    let other = crate::utils::deploy_erc20('other');
    prank(env.router, owner());
    env.r().set_conversion_pool(other, key);
}

#[test]
#[should_panic(expected: ('BAD_POOL_KEY', 'ENTRYPOINT_FAILED'))]
fn test_conversion_pool_must_be_quote_strk() {
    let (env, qbyt) = setup_native();
    let (q, _) = with_quote(@env);
    prank(env.router, owner());
    env.r().set_conversion_pool(q, env.l().get_pool_key(qbyt));
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_conversion_pool_only_owner() {
    let (env, _) = setup_native();
    let (q, key) = with_quote(@env);
    prank(env.router, keeper());
    env.r().set_conversion_pool(q, key);
}

#[test]
fn test_buyback_quote_two_legs() {
    let (env, qbyt) = setup_native();
    let (q, key) = with_quote(@env);
    prank(env.router, owner());
    env.r().set_conversion_pool(q, key);
    mint(q, env.router, 200 * E18);
    env.r().distribute(q); // 100 Q treasury (as-is), 100 Q bucket
    assert(bal(q, treasury()) == 100 * E18, 'treasury in quote');
    let supply0 = supply(qbyt);
    prank(env.router, keeper());
    let out = env.r().buyback_and_burn(q, 100 * E18, 200 * E18); // 100 Q -> 200 STRK -> 200 QBYT
    assert(out == 200 * E18, 'out');
    assert(supply0 - supply(qbyt) == 200 * E18, 'burned');
    assert(bal(q, env.router) == 0 && env.r().buyback_reserve(q) == 0, 'spent');
}

#[test]
fn test_buyback_launched_token_on_quote_three_legs() {
    let (env, qbyt) = setup_native();
    let (q, key) = with_quote(@env);
    prank(env.router, owner());
    env.r().set_conversion_pool(q, key);
    let mut o = crate::utils::opts(@env, 5000, 0);
    o.quote = q;
    let x = crate::utils::launch_with(@env, creator(), o);
    // pool X/Q needs Q liquidity to pay out leg 1
    mint(q, env.core, 1_000_000 * E18);
    env.mcore().donate(x, env.router, 60 * E18);
    env.r().distribute(x); // 30 X bucket
    let supply0 = supply(qbyt);
    prank(env.router, keeper());
    // X -(1:1)-> 30 Q -(x2)-> 60 STRK -(1:1)-> 60 QBYT
    let out = env.r().buyback_and_burn(x, 30 * E18, 60 * E18);
    assert(out == 60 * E18, 'three legs');
    assert(supply0 - supply(qbyt) == 60 * E18, 'burned');
    assert(bal(q, env.router) == 0, 'no quote left');
}

#[test]
#[should_panic(
    expected: (
        'EXCEEDS_MAX_PER_CALL', 'ENTRYPOINT_FAILED', 'ENTRYPOINT_FAILED', 'ENTRYPOINT_FAILED',
    ),
)]
fn test_quote_leg_capped() {
    let (env, _) = setup_native();
    let (q, key) = with_quote(@env);
    prank(env.router, owner());
    env.r().set_conversion_pool(q, key);
    let mut o = crate::utils::opts(@env, 5000, 0);
    o.quote = q;
    let x = crate::utils::launch_with(@env, creator(), o);
    mint(q, env.core, 1_000_000 * E18);
    env.mcore().donate(x, env.router, 60 * E18);
    env.r().distribute(x);
    prank(env.router, owner());
    env.r().set_max_buyback_per_call(q, 10 * E18); // per-quote cap on the Q leg
    prank(env.router, keeper());
    env.r().buyback_and_burn(x, 30 * E18, 0);
}

#[test]
#[should_panic(expected: ('NO_CONVERSION_POOL', 'ENTRYPOINT_FAILED'))]
fn test_buyback_quote_needs_conversion_pool() {
    let (env, _) = setup_native();
    let (q, _) = with_quote(@env);
    mint(q, env.router, 20 * E18);
    env.r().distribute(q);
    prank(env.router, keeper());
    env.r().buyback_and_burn(q, 10 * E18, 0);
}

#[test]
#[should_panic(expected: ('CANNOT_SWEEP', 'ENTRYPOINT_FAILED'))]
fn test_sweep_quote_forbidden() {
    let (env, _) = setup_native();
    let (q, _) = with_quote(@env);
    prank(env.router, owner());
    env.r().sweep(q, owner());
}

#[test]
#[should_panic(expected: ('NATIVE_QUOTE_NOT_STRK', 'ENTRYPOINT_FAILED'))]
fn test_native_must_be_strk_quoted() {
    let env = setup();
    let (q, _) = with_quote(@env);
    let mut o = crate::utils::opts(@env, 10000, 0);
    o.quote = q;
    let t = crate::utils::launch_with(@env, owner(), o);
    prank(env.router, owner());
    env.r().set_native_token(t);
}
