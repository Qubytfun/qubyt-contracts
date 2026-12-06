// QubytBurner: creator-chosen buyback & burn buckets.
use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt::burner::QubytBurner;
use qubyt::ekubo::{ILockerDispatcher, ILockerDispatcherTrait};
use qubyt::interfaces::{
    IQubytBurnerDispatcherTrait, IQubytFeeRouterDispatcherTrait, IQubytLauncherDispatcherTrait,
};
use qubyt::mocks::{IMockPositionsDispatcherTrait, IMockSwapperDispatcherTrait};
use snforge_std::{
    EventSpyAssertionsTrait, spy_events, start_cheat_account_contract_address_global,
    start_cheat_block_timestamp_global,
};
use starknet::ContractAddress;
use crate::utils::{
    E18, Env, EnvTrait, T0, alice, approve_as, bal, creator, keeper, launch_with, mallory, mint,
    opts, owner, prank, setup,
};

/// Launch with 100% of the creator side to burn, trade, collect 1000 STRK of fees
/// => 500 STRK protocol, 500 STRK in the burn bucket.
fn funded(start: u64) -> (Env, ContractAddress) {
    let env = setup();
    let mut o = opts(@env, 0, 0);
    o.holder_bps = 0;
    o.burn_bps = 10000;
    let token = launch_with(@env, creator(), o);
    start_cheat_block_timestamp_global(if start > T0 {
        start
    } else {
        T0
    });
    // someone buys so the pool has STRK for later and tokens circulate
    let key = env.l().get_pool_key(token);
    mint(env.strk, alice(), 5000 * E18);
    approve_as(alice(), env.strk, env.swapper, 5000 * E18);
    start_cheat_account_contract_address_global(alice());
    prank(env.swapper, alice());
    env.swp().swap(key, env.strk, (5000 * E18).try_into().unwrap());
    let info = env.l().get_launch(token);
    mint(env.strk, env.positions, 1000 * E18);
    let (f0, f1): (u128, u128) = if info.token_is_token0 {
        (0, (1000 * E18).try_into().unwrap())
    } else {
        ((1000 * E18).try_into().unwrap(), 0)
    };
    env.mpos().set_fees(info.position_id, f0, f1);
    env.l().collect_fees(token);
    (env, token)
}

#[test]
fn test_bucket_funded_by_collect() {
    let (env, token) = funded(0);
    assert(env.b().burn_bucket(token) == 500 * E18, 'bucket');
    assert(bal(env.strk, env.burner) == 500 * E18, 'held');
    assert(env.b().launcher() == env.launcher && env.b().keeper() == keeper(), 'wiring');
}

#[test]
fn test_keeper_buyback_burns_token() {
    let (env, token) = funded(0);
    let supply0 = IERC20Dispatcher { contract_address: token }.total_supply();
    let mut spy = spy_events();
    prank(env.burner, keeper());
    let burned = env.b().buyback_and_burn(token, 200 * E18, 200 * E18); // mock rate 1:1
    assert(burned == 200 * E18, 'bought');
    assert(
        supply0 - IERC20Dispatcher { contract_address: token }.total_supply() == burned, 'burned',
    );
    assert(env.b().burn_bucket(token) == 300 * E18, 'bucket left');
    assert(env.b().total_burned_via_buyback(token) == 200 * E18, 'total burned');
    assert(env.b().total_quote_spent(token) == 200 * E18, 'spent');
    assert(bal(token, env.burner) == 0, 'no tokens left');
    spy
        .assert_emitted(
            @array![
                (
                    env.burner,
                    QubytBurner::Event::CreatorBuybackBurn(
                        QubytBurner::CreatorBuybackBurn {
                            token, quote: env.strk, quote_in: 200 * E18, tokens_burned: 200 * E18,
                        },
                    ),
                ),
            ],
        );
    // the burn bucket never mixes with protocol revenue
    env.r().distribute(env.strk);
    assert(env.b().burn_bucket(token) == 300 * E18, 'bucket untouched');
}

#[test]
#[should_panic(expected: ('MIN_TOKENS_OUT', 'ENTRYPOINT_FAILED'))]
fn test_min_tokens_out() {
    let (env, token) = funded(0);
    prank(env.burner, keeper());
    env.b().buyback_and_burn(token, 100 * E18, 100 * E18 + 1);
}

#[test]
#[should_panic(expected: ('EXCEEDS_BUCKET', 'ENTRYPOINT_FAILED'))]
fn test_exceeds_bucket() {
    let (env, token) = funded(0);
    prank(env.burner, keeper());
    env.b().buyback_and_burn(token, 500 * E18 + 1, 0);
}

#[test]
#[should_panic(expected: ('EXCEEDS_MAX_PER_CALL', 'ENTRYPOINT_FAILED'))]
fn test_per_quote_cap() {
    let (env, token) = funded(0);
    prank(env.burner, owner());
    env.b().set_max_buyback_per_call(env.strk, 50 * E18);
    assert(env.b().max_buyback_per_call(env.strk) == 50 * E18, 'cap view');
    prank(env.burner, keeper());
    env.b().buyback_and_burn(token, 50 * E18 + 1, 0);
}

#[test]
fn test_per_quote_cap_at_cap_ok() {
    let (env, token) = funded(0);
    prank(env.burner, owner());
    env.b().set_max_buyback_per_call(env.strk, 50 * E18);
    prank(env.burner, keeper());
    assert(env.b().buyback_and_burn(token, 50 * E18, 0) == 50 * E18, 'ok');
}

/// Audit round 3 M-1: a quote without a cap can't be bought back (0 is not "unlimited").
#[test]
#[should_panic(expected: ('NO_CAP', 'ENTRYPOINT_FAILED'))]
fn test_no_cap_means_disabled() {
    let env = setup();
    let q = crate::utils::deploy_erc20('nocap');
    prank(env.launcher, owner());
    env.l().set_quote(q, true, 18, qubyt::ekubo::I129Trait::new(31_000_000, true));
    let mut o = opts(@env, 0, 0);
    o.quote = q;
    o.holder_bps = 0;
    o.burn_bps = 10000;
    let token = launch_with(@env, creator(), o);
    mint(q, env.launcher, 10 * E18);
    approve_as(env.launcher, q, env.burner, 10 * E18);
    prank(env.burner, env.launcher);
    env.b().deposit(token, 10 * E18);
    prank(env.burner, keeper());
    env.b().buyback_and_burn(token, 1 * E18, 0);
}

#[test]
fn test_burner_cap_lower_instant_raise_timelocked() {
    let env = setup();
    prank(env.burner, owner());
    env.b().set_max_buyback_per_call(env.strk, 10 * E18);
    assert(env.b().max_buyback_per_call(env.strk) == 10 * E18, 'lowered');
    prank(env.burner, owner());
    env.b().set_max_buyback_per_call(env.strk, 20 * E18);
    assert(env.b().max_buyback_per_call(env.strk) == 10 * E18, 'not yet');
    assert(env.b().pending_max_buyback_per_call(env.strk).amount == 20 * E18, 'pending');
    start_cheat_block_timestamp_global(T0 + 172800);
    env.b().execute_max_buyback_per_call(env.strk);
    assert(env.b().max_buyback_per_call(env.strk) == 20 * E18, 'raised');
}

#[test]
#[should_panic(expected: ('CEILING_ALREADY_SET', 'ENTRYPOINT_FAILED'))]
fn test_burner_ceiling_write_once() {
    let env = setup();
    prank(env.burner, owner());
    env.b().set_cap_ceiling(env.strk, 1);
}

#[test]
#[should_panic(expected: ('TIMELOCK_NOT_PASSED', 'ENTRYPOINT_FAILED'))]
fn test_burner_keeper_not_early() {
    let env = setup();
    prank(env.burner, owner());
    env.b().propose_keeper(alice());
    env.b().execute_keeper();
}

#[test]
#[should_panic(expected: ('ONLY_KEEPER', 'ENTRYPOINT_FAILED'))]
fn test_only_keeper() {
    let (env, token) = funded(0);
    prank(env.burner, owner());
    env.b().buyback_and_burn(token, 1, 0);
}

#[test]
#[should_panic(expected: ('ONLY_LAUNCHER', 'ENTRYPOINT_FAILED'))]
fn test_deposit_only_launcher() {
    let (env, token) = funded(0);
    prank(env.burner, mallory());
    env.b().deposit(token, 1);
}

#[test]
#[should_panic(expected: ('UNKNOWN_TOKEN', 'ENTRYPOINT_FAILED'))]
fn test_unknown_token() {
    let env = setup();
    prank(env.burner, keeper());
    env.b().buyback_and_burn(env.strk, 1, 0);
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_cap_only_owner() {
    let env = setup();
    prank(env.burner, keeper());
    env.b().set_max_buyback_per_call(env.strk, 1);
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_propose_keeper_only_owner() {
    let env = setup();
    prank(env.burner, mallory());
    env.b().propose_keeper(mallory());
}

#[test]
#[should_panic(expected: ('LAUNCHER_ALREADY_SET', 'ENTRYPOINT_FAILED'))]
fn test_set_launcher_once() {
    let env = setup();
    prank(env.burner, owner());
    env.b().set_launcher(mallory());
}

#[test]
#[should_panic(expected: ('ONLY_CORE', 'ENTRYPOINT_FAILED'))]
fn test_locked_only_core() {
    let env = setup();
    prank(env.burner, mallory());
    ILockerDispatcher { contract_address: env.burner }.locked(0, array![].span());
}

#[test]
#[should_panic(expected: ('NOT_IN_LOCK', 'ENTRYPOINT_FAILED'))]
fn test_locked_outside_buyback() {
    let env = setup();
    prank(env.burner, env.core);
    ILockerDispatcher { contract_address: env.burner }.locked(0, array![].span());
}

#[test]
fn test_owner_can_rotate_keeper_after_timelock() {
    let (env, token) = funded(0);
    prank(env.burner, owner());
    env.b().propose_keeper(alice());
    assert(env.b().pending_keeper().keeper == alice(), 'pending');
    start_cheat_block_timestamp_global(T0 + 172800);
    env.b().execute_keeper();
    prank(env.burner, alice());
    env.b().buyback_and_burn(token, 1 * E18, 0);
}
