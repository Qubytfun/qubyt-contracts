use core::num::traits::Zero;
use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt::ekubo::{
    I129Trait, ICoreDispatcher, ICoreDispatcherTrait, ILockerDispatcher, ILockerDispatcherTrait,
    i129,
};
use qubyt::interfaces::{
    ExclusionProposal, IQubytBurnerDispatcherTrait, IQubytFeeRouterDispatcherTrait,
    IQubytLauncherDispatcherTrait, IQubytLauncherSafeDispatcher, IQubytLauncherSafeDispatcherTrait,
    IQubytLauncherSettingsDispatcher, IQubytLauncherSettingsDispatcherTrait,
    IQubytLauncherSettingsSafeDispatcher, IQubytLauncherSettingsSafeDispatcherTrait,
    IQubytTokenDispatcher, IQubytTokenDispatcherTrait,
};
use qubyt::launcher::QubytLauncher;
use qubyt::launcher::QubytLauncher::{EXCLUSION_DELAY, EXCLUSION_EXPIRY};
use qubyt::math::{GRAD_CONFIRM, GRAD_TICKS, MAX_ALIGNED_TICK, TOTAL_SUPPLY, split_fees3};
use qubyt::mocks::{
    IMockBlocklistDispatcherTrait, IMockCoreDispatcherTrait, IMockPositionsDispatcherTrait,
    IMockSwapperDispatcherTrait,
};
use snforge_std::{
    EventSpyAssertionsTrait, spy_events, start_cheat_account_contract_address_global,
    start_cheat_block_timestamp_global,
};
use starknet::ContractAddress;
use crate::utils::{
    CREATION_FEE, E18, Env, EnvTrait, LaunchOpts, T0, alice, approve_as, bal, bob, creator,
    deploy_erc20, launch_as, launch_with, mallory, mint, opts, owner, prank, setup, treasury,
};

const DUST: u256 = 7; // MockPositions leaves this much for `clear`

fn tok(t: ContractAddress) -> IQubytTokenDispatcher {
    IQubytTokenDispatcher { contract_address: t }
}

/// Swap through the mock "router" (a locker), as end user `who` (tx account).
fn buy(env: @Env, token: ContractAddress, who: ContractAddress, strk_in: u128) -> u128 {
    let key = env.l().get_pool_key(token);
    mint(*env.strk, who, strk_in.into());
    approve_as(who, *env.strk, *env.swapper, strk_in.into());
    start_cheat_account_contract_address_global(who);
    prank(*env.swapper, who);
    env.swp().swap(key, *env.strk, strk_in)
}

fn sell(env: @Env, token: ContractAddress, who: ContractAddress, amount: u128) -> u128 {
    let key = env.l().get_pool_key(token);
    approve_as(who, token, *env.swapper, amount.into());
    start_cheat_account_contract_address_global(who);
    prank(*env.swapper, who);
    env.swp().swap(key, token, amount)
}

/// All launch-time invariants for one launch.
fn check_launch(env: @Env, token: ContractAddress, dev_tokens: u256) {
    let info = env.l().get_launch(token);
    let key = env.l().get_pool_key(token);
    assert(info.token == token, 'info token');
    // pool key: sorted, 1% fee, spacing 19802, NO extension (aggregator-routable)
    if info.token_is_token0 {
        assert(key.token0 == token && key.token1 == *env.strk, 'key t0');
    } else {
        assert(key.token1 == token && key.token0 == *env.strk, 'key t1');
    }
    assert(key.fee == qubyt::math::pool_fee_from_bps(info.fee_bps), 'fee');
    assert(key.tick_spacing == 19802, 'spacing');
    assert(key.extension.is_zero(), 'no extension');
    // single-sided bounds + initial tick (mock core moved the tick only if a dev buy happened)
    let aligned = I129Trait::new(10415852, true);
    let b = env.mpos().bounds_of(info.position_id);
    if info.token_is_token0 {
        assert(b.lower == aligned && b.upper == I129Trait::new(MAX_ALIGNED_TICK, false), 'b0');
    } else {
        assert(b.upper == aligned.neg() && b.lower == I129Trait::new(MAX_ALIGNED_TICK, true), 'b1');
    }
    assert(info.lower == b.lower && info.upper == b.upper, 'info bounds');
    // only the token side was deposited
    let (d0, d1) = env.mpos().deposited(info.position_id);
    let dep: u256 = TOTAL_SUPPLY - DUST;
    if info.token_is_token0 {
        assert(d0.into() == dep && d1 == 0, 'dep0');
    } else {
        assert(d1.into() == dep && d0 == 0, 'dep1');
    }
    // NFT owned by the launcher
    assert(env.mpos().owner_of(info.position_id) == *env.launcher, 'nft owner');
    // dust burned, nothing left in launcher/positions
    let e = IERC20Dispatcher { contract_address: token };
    assert(e.total_supply() == TOTAL_SUPPLY - DUST, 'dust burned');
    assert(e.balance_of(*env.launcher) == 0, 'launcher empty');
    assert(e.balance_of(*env.positions) == 0, 'positions empty');
    assert(e.balance_of(*env.core) == dep - dev_tokens, 'core holds liquidity');
    // exclusions
    let q = tok(token);
    assert(q.is_excluded(*env.core) && q.is_excluded(*env.positions), 'ekubo excluded');
    assert(q.is_excluded(*env.launcher) && q.is_excluded(*env.router), 'qubyt excluded');
    assert(q.is_excluded(token) && q.is_excluded(0xdead.try_into().unwrap()), 'self/dead');
    assert(q.eligible_supply() == dev_tokens, 'eligible = circulating');
    assert(
        ICoreDispatcher { contract_address: *env.core }.get_pool_price(key).sqrt_ratio != 0, 'init',
    );
}

#[test]
fn test_launch_end_to_end_no_dev_buy() {
    let env = setup();
    let token = launch_as(@env, creator(), 5000, 0);
    check_launch(@env, token, 0);
    let info = env.l().get_launch(token);
    assert(info.creator == creator(), 'creator');
    assert(info.creator_bps == 5000 && info.protocol_bps == 5000, 'bps');
    assert(info.holder_bps == 5000 && info.burn_bps == 0 && info.fee_bps == 100, 'split');
    assert(info.quote_token == env.strk, 'quote');
    assert(info.created_at == T0, 'times');
    assert(info.launch_index == 0, 'index');
    assert(env.l().launch_count() == 1 && env.l().launch_at(0) == token, 'registry');
    // creation fee went to the fee router
    assert(bal(env.strk, env.router) == CREATION_FEE, 'creation fee');
    assert(bal(env.strk, creator()) == 0, 'creator charged');
    // initial pool tick
    let key = env.l().get_pool_key(token);
    let tick = ICoreDispatcher { contract_address: env.core }.get_pool_price(key).tick;
    if info.token_is_token0 {
        assert(tick == I129Trait::new(10415852, true), 'tick t0');
    } else {
        assert(tick == I129Trait::new(10415852, false), 'tick t1');
    }
    assert(tok(token).creator() == creator(), 'token creator');
}

#[test]
fn test_launch_with_dev_buy() {
    let env = setup();
    // mock rate 1:1 => 1000 STRK buys 1000 tokens
    let token = launch_as(@env, creator(), 10000, 1000 * E18);
    check_launch(@env, token, 1000 * E18);
    assert(bal(token, creator()) == 1000 * E18, 'dev tokens');
    assert(bal(env.strk, env.core) == 1000 * E18, 'core got strk');
    assert(bal(env.strk, env.launcher) == 0, 'launcher holds no strk');
}

#[test]
fn test_launch_both_orientations() {
    let env = setup();
    let mut seen0 = false;
    let mut seen1 = false;
    let mut i: u32 = 0;
    while i < 8 && !(seen0 && seen1) {
        let token = launch_as(@env, creator(), 0, 0);
        check_launch(@env, token, 0);
        if env.l().get_launch(token).token_is_token0 {
            seen0 = true;
        } else {
            seen1 = true;
        }
        i += 1;
    }
    assert(seen0 && seen1, 'both orientations');
    assert(env.l().launch_count() == i.into(), 'count');
}

/// No dev-buy cap: the creator can buy as much as they want, atomically, first.
#[test]
fn test_dev_buy_no_cap() {
    let env = setup();
    let big = TOTAL_SUPPLY * 30 / 100;
    let token = launch_as(@env, creator(), 0, big);
    assert(bal(token, creator()) == big, '30% dev buy');
}

#[test]
#[should_panic(expected: ('DEV_BUY_SLIPPAGE', 'ENTRYPOINT_FAILED'))]
fn test_dev_buy_min_out() {
    let env = setup();
    mint(env.strk, creator(), CREATION_FEE + 100 * E18);
    approve_as(creator(), env.strk, env.launcher, CREATION_FEE + 100 * E18);
    prank(env.launcher, creator());
    env
        .l()
        .launch("A", "A", "", env.strk, 100, 0, 10000, 0, 100 * E18, 100 * E18 + 1, CREATION_FEE);
}

#[test]
#[should_panic(expected: ('SPLIT_BPS', 'ENTRYPOINT_FAILED'))]
fn test_split_must_sum_to_10000() {
    let env = setup();
    let mut o = opts(@env, 5000, 0);
    o.burn_bps = 1;
    launch_with(@env, creator(), o);
}

#[test]
#[should_panic(
    expected: ('ERC20: insufficient allowance', 'ENTRYPOINT_FAILED', 'ENTRYPOINT_FAILED'),
)]
fn test_launch_requires_creation_fee() {
    let env = setup();
    prank(env.launcher, creator());
    env.l().launch("A", "A", "", env.strk, 100, 0, 10000, 0, 0, 0, CREATION_FEE);
}

#[test]
fn test_live_immediately_max_wallet_window() {
    let env = setup();
    let token = launch_as(@env, creator(), 5000, 0);
    // tradeable from the launch block; for 600s (10 min) a wallet may hold at most 3.33% of supply
    let cap: u128 = (IERC20Dispatcher { contract_address: token }.total_supply() * 333 / 10000)
        .try_into()
        .unwrap();
    let got = buy(@env, token, alice(), cap);
    assert(got == cap, 'bought up to cap');
    assert(bal(token, alice()) == cap.into(), 'alice at cap');
    // selling down frees room again inside the window
    sell(@env, token, alice(), 1_000_000);
    buy(@env, token, alice(), 1000);
    // after the window: no caps at all, a 20% whale goes through
    start_cheat_block_timestamp_global(T0 + 600);
    let big: u128 = (TOTAL_SUPPLY / 5).try_into().unwrap();
    buy(@env, token, bob(), big);
    assert(bal(token, bob()) == big.into(), 'whale after window');
    buy(@env, token, alice(), big);
    assert(bal(token, alice()) > cap.into() + big.into() - 1_000_000, 'alice above cap later');
}

#[test]
#[should_panic(expected: 'MAX_WALLET')]
fn test_max_wallet_blocks_buy_over_cap_in_window() {
    let env = setup();
    let token = launch_as(@env, creator(), 5000, 0);
    start_cheat_block_timestamp_global(T0 + 179);
    let cap: u128 = (IERC20Dispatcher { contract_address: token }.total_supply() * 333 / 10000)
        .try_into()
        .unwrap();
    buy(@env, token, alice(), cap + 1);
}

#[test]
#[should_panic(expected: 'MAX_WALLET')]
fn test_max_wallet_blocks_wallet_to_wallet_in_window() {
    let env = setup();
    let token = launch_as(@env, creator(), 5000, 0);
    let cap: u128 = (IERC20Dispatcher { contract_address: token }.total_supply() * 333 / 10000)
        .try_into()
        .unwrap();
    buy(@env, token, alice(), cap);
    buy(@env, token, bob(), 1000);
    // bob cannot top alice above the cap by transferring to her
    prank(token, bob());
    IERC20Dispatcher { contract_address: token }.transfer(alice(), 1000);
}

#[test]
fn test_max_wallet_creator_exempt() {
    let env = setup();
    // dev buy of 10% lands atomically in the launch tx, creator is exempt
    let dev: u256 = TOTAL_SUPPLY / 10;
    let token = launch_as(@env, creator(), 5000, dev);
    assert(bal(token, creator()) >= dev, 'dev buy above cap');
    // and can buy more inside the window
    buy(@env, token, creator(), 1000);
}

#[test]
fn test_collect_fees_split() {
    let env = setup();
    let token = launch_as(@env, creator(), 4000, 1000 * E18); // creator holds 1000 tokens
    // alice holds tokens too, so holder rewards have a base
    start_cheat_block_timestamp_global(T0 + 1000);
    buy(@env, token, alice(), (3000 * E18).try_into().unwrap());
    let info = env.l().get_launch(token);

    // simulate accrued fees: 1000 STRK + 500 tokens
    let fee_strk: u256 = 1000 * E18;
    let fee_tok: u256 = 500 * E18;
    mint(env.strk, env.positions, fee_strk);
    env.mcore().donate(token, env.positions, fee_tok);
    let (f0, f1) = if info.token_is_token0 {
        (fee_tok, fee_strk)
    } else {
        (fee_strk, fee_tok)
    };
    env.mpos().set_fees(info.position_id, f0.try_into().unwrap(), f1.try_into().unwrap());

    let router_strk_before = bal(env.strk, env.router);
    let supply_before = IERC20Dispatcher { contract_address: token }.total_supply();
    let creator_tok_before = bal(token, creator());

    prank(env.launcher, mallory()); // permissionless
    let (s, t) = env.l().collect_fees(token);
    assert(s == fee_strk && t == fee_tok, 'totals');

    let (sp, sc, sh, sb) = split_fees3(fee_strk, 5000, 4000, 6000, 0);
    let (tp, tc, th, tb) = split_fees3(fee_tok, 5000, 4000, 6000, 0);
    assert(sp == 500 * E18 && sc == 200 * E18 && sh == 300 * E18 && sb == 0, 'strk split');
    assert(tb == 0, 'no burn part');
    assert(bal(env.strk, env.router) - router_strk_before == sp, 'router strk');
    // creator share is accrued (pull), not pushed
    assert(env.l().creator_fees_owed(token, creator()) == (sc, tc), 'creator owed');
    assert(bal(env.strk, creator()) == 0, 'not pushed');
    env.l().claim_creator_fees(token, creator()); // anyone may trigger; pays the creator
    assert(bal(env.strk, creator()) == sc, 'creator strk');
    assert(bal(env.strk, token) == sh, 'holders strk');
    assert(bal(token, env.router) == tp, 'router tokens');
    assert(bal(token, creator()) - creator_tok_before == tc, 'creator tokens');
    assert(
        supply_before - IERC20Dispatcher { contract_address: token }.total_supply() == th, 'burned',
    );
    assert(bal(token, env.launcher) == 0 && bal(env.strk, env.launcher) == 0, 'launcher empty');

    // holder rewards are pro-rata among creator (1000 + creator share) and alice (3000)
    // ... streamed over REWARD_DURATION: nothing is claimable in the collect block
    let q = tok(token);
    assert(q.claimable(creator()) + q.claimable(alice()) == 0, 'streamed, not instant');
    assert(q.rewards_remaining() + q.pending_rewards() == sh, 'stream funded');
    start_cheat_block_timestamp_global(T0 + 1000 + 86400);
    let total_claimable = q.claimable(creator()) + q.claimable(alice());
    assert(total_claimable <= sh && total_claimable + 86400 >= sh, 'distributed');
    prank(token, alice());
    let got = q.claim_rewards();
    assert(got > 0 && bal(env.strk, alice()) == got, 'alice claimed');

    // second collect with no new fees is a no-op
    prank(env.launcher, mallory());
    let (s2, t2) = env.l().collect_fees(token);
    assert(s2 == 0 && t2 == 0, 'nothing');
}

#[test]
fn test_collect_fees_works_while_paused_and_uses_frozen_bps() {
    let env = setup();
    let token = launch_as(@env, creator(), 10000, 0);
    prank(env.launcher, owner());
    env.l().set_protocol_bps(1000);
    prank(env.launcher, owner());
    env.l().set_paused(true);
    prank(env.launcher, owner());
    let info = env.l().get_launch(token);
    assert(info.protocol_bps == 5000, 'frozen');
    mint(env.strk, env.positions, 100);
    let (f0, f1) = if info.token_is_token0 {
        (0, 100)
    } else {
        (100, 0)
    };
    env.mpos().set_fees(info.position_id, f0, f1);
    let before = bal(env.strk, env.router);
    prank(env.launcher, owner());
    env.l().collect_fees(token);
    assert(bal(env.strk, env.router) - before == 50, 'protocol 50% frozen');
    env.l().claim_creator_fees(token, creator());
    assert(bal(env.strk, creator()) == 50, 'creator 100% of rest');
}

#[test]
#[should_panic(expected: ('UNKNOWN_TOKEN', 'ENTRYPOINT_FAILED'))]
fn test_collect_fees_unknown_token() {
    let env = setup();
    env.l().collect_fees(mallory());
}

#[test]
fn test_set_creator() {
    let env = setup();
    let token = launch_as(@env, creator(), 5000, 0);
    prank(env.launcher, creator());
    env.l().set_creator(token, bob());
    assert(env.l().get_launch(token).creator == bob(), 'launch creator');
    assert(tok(token).creator() == bob(), 'token creator');
}

#[test]
#[should_panic(expected: ('ONLY_CREATOR', 'ENTRYPOINT_FAILED'))]
fn test_set_creator_only_creator() {
    let env = setup();
    let token = launch_as(@env, creator(), 5000, 0);
    prank(env.launcher, owner());
    env.l().set_creator(token, mallory());
}

#[test]
#[should_panic(expected: ('PAUSED', 'ENTRYPOINT_FAILED'))]
fn test_paused_blocks_launch() {
    let env = setup();
    prank(env.launcher, owner());
    env.l().set_paused(true);
    launch_as(@env, creator(), 0, 0);
}

#[test]
fn test_admin_setters() {
    let env = setup();
    prank(env.launcher, owner());
    env.l().set_creation_fee(5 * E18);
    prank(env.launcher, owner());
    env.l().set_protocol_bps(5000);
    prank(env.launcher, owner());
    env.l().set_fee_router(treasury());
    prank(env.launcher, owner());
    env.l().set_quote(env.strk, true, 18, I129Trait::new(100, false));
    let c = env.l().config();
    assert(c.creation_fee == 5 * E18 && env.l().creation_fee() == 5 * E18, 'fee');
    assert(c.protocol_bps == 5000 && env.l().protocol_bps() == 5000, 'bps');
    assert(c.fee_router == treasury(), 'router');
    assert(env.l().quote_config(env.strk).starting_tick == I129Trait::new(100, false), 'tick');
    assert(c.core == env.core && c.positions == env.positions, 'addrs');
    assert(c.burner == env.burner, 'burner');
    assert(c.tick_spacing == 19802 && c.min_fee_bps == 100 && c.max_fee_bps == 500, 'consts');
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_creation_fee_only_owner() {
    let env = setup();
    prank(env.launcher, mallory());
    env.l().set_creation_fee(0);
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_protocol_bps_only_owner() {
    let env = setup();
    prank(env.launcher, mallory());
    env.l().set_protocol_bps(0);
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_fee_router_only_owner() {
    let env = setup();
    prank(env.launcher, mallory());
    env.l().set_fee_router(mallory());
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_quote_only_owner() {
    let env = setup();
    prank(env.launcher, mallory());
    env.l().set_quote(env.strk, false, 18, I129Trait::new(0, false));
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_set_paused_only_owner() {
    let env = setup();
    prank(env.launcher, mallory());
    env.l().set_paused(true);
}

#[test]
#[should_panic(expected: ('PROTOCOL_BPS_CAP', 'ENTRYPOINT_FAILED'))]
fn test_protocol_bps_cap() {
    let env = setup();
    prank(env.launcher, owner());
    env.l().set_protocol_bps(5001);
}

#[test]
#[should_panic(expected: ('CREATION_FEE_CAP', 'ENTRYPOINT_FAILED'))]
fn test_creation_fee_cap() {
    let env = setup();
    prank(env.launcher, owner());
    env.l().set_creation_fee(10_001 * E18);
}

#[test]
#[should_panic(expected: ('START_TICK_RANGE', 'ENTRYPOINT_FAILED'))]
fn test_starting_tick_range() {
    let env = setup();
    prank(env.launcher, owner());
    env.l().set_quote(env.strk, true, 18, I129Trait::new(MAX_ALIGNED_TICK, false));
}

#[test]
#[should_panic(expected: ('ZERO_FEE_ROUTER', 'ENTRYPOINT_FAILED'))]
fn test_fee_router_nonzero() {
    let env = setup();
    prank(env.launcher, owner());
    env.l().set_fee_router(0.try_into().unwrap());
}

#[test]
#[should_panic(expected: ('ONLY_CORE', 'ENTRYPOINT_FAILED'))]
fn test_locked_only_core() {
    let env = setup();
    prank(env.launcher, mallory());
    ILockerDispatcher { contract_address: env.launcher }.locked(0, array![].span());
}

#[test]
#[should_panic(expected: ('NOT_IN_DEV_BUY', 'ENTRYPOINT_FAILED'))]
fn test_locked_outside_launch() {
    let env = setup();
    // even Core can't trigger the launcher's lock callback outside of `launch`
    prank(env.launcher, env.core);
    ILockerDispatcher { contract_address: env.launcher }.locked(0, array![].span());
}

#[test]
fn test_set_fee_router_new_launches_use_it() {
    let env = setup();
    prank(env.launcher, owner());
    env.l().set_fee_router(treasury());
    let token = launch_as(@env, creator(), 0, 0);
    assert(bal(env.strk, treasury()) == CREATION_FEE, 'fee to new router');
    assert(tok(token).is_excluded(treasury()), 'new router excluded');
}

#[test]
fn test_two_step_ownership() {
    let env = setup();
    let o = openzeppelin_interfaces::ownable::IOwnableTwoStepDispatcher {
        contract_address: env.launcher,
    };
    prank(env.launcher, owner());
    openzeppelin_interfaces::ownable::IOwnableTwoStepDispatcherTrait::transfer_ownership(o, bob());
    assert(
        openzeppelin_interfaces::ownable::IOwnableTwoStepDispatcherTrait::owner(o) == owner(),
        'pending',
    );
    prank(env.launcher, bob());
    openzeppelin_interfaces::ownable::IOwnableTwoStepDispatcherTrait::accept_ownership(o);
    assert(
        openzeppelin_interfaces::ownable::IOwnableTwoStepDispatcherTrait::owner(o) == bob(),
        'accepted',
    );
}

// ---------------------------------------------------------------------------------------------
// Audit regressions
// ---------------------------------------------------------------------------------------------

/// LOW-2: an owner fee change landing before the creator's launch can't overcharge them.
#[test]
#[should_panic(expected: ('FEE_TOO_HIGH', 'ENTRYPOINT_FAILED'))]
fn test_audit_creation_fee_frontrun_reverts() {
    let env = setup();
    let big: u256 = 20_000 * E18;
    mint(env.strk, creator(), big);
    approve_as(creator(), env.strk, env.launcher, big); // generous approval
    prank(env.launcher, owner());
    env.l().set_creation_fee(10_000 * E18); // lands first
    prank(env.launcher, creator());
    env.l().launch("T", "T", "u", env.strk, 100, 0, 10000, 0, 0, 0, CREATION_FEE);
}

#[test]
fn test_max_creation_fee_exact_ok() {
    let env = setup();
    launch_as(@env, creator(), 0, 0); // max == fee
    assert(bal(env.strk, env.router) == CREATION_FEE, 'charged exactly');
}

/// HIGH-1 (mock stack): buy -> collect_fees -> claim -> sell in one block yields 0 rewards; the
/// long-term holder receives the stream.
#[test]
fn test_audit_jit_capture_gets_nothing() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0); // creator_bps 0 => 50% to holders
    start_cheat_block_timestamp_global(T0 + 10_000);
    buy(@env, token, alice(), (1_000_000 * E18).try_into().unwrap());
    let info = env.l().get_launch(token);
    let fee: u256 = 1000 * E18;
    mint(env.strk, env.positions, fee);
    let (f0, f1) = if info.token_is_token0 {
        (0_u128, fee.try_into().unwrap())
    } else {
        (fee.try_into().unwrap(), 0_u128)
    };
    env.mpos().set_fees(info.position_id, f0, f1);

    let got = buy(@env, token, mallory(), (9_000_000 * E18).try_into().unwrap());
    prank(env.launcher, mallory());
    env.l().collect_fees(token);
    prank(token, mallory());
    let m = tok(token).claim_rewards();
    sell(@env, token, mallory(), got);
    assert(m == 0, 'jit captured nothing');
    assert(bal(token, mallory()) == 0, 'mallory exited');

    start_cheat_block_timestamp_global(T0 + 10_000 + 86400);
    let a = tok(token).claimable(alice());
    assert(a > 499 * E18 && a <= 500 * E18, 'alice gets the stream');
    assert(tok(token).claimable(mallory()) == 0, 'mallory nothing later');
}

fn warp(secs: u64) {
    start_cheat_block_timestamp_global(starknet::get_block_timestamp() + secs);
}

/// propose (owner) -> wait 48h -> execute (anyone)
fn timelocked_exclusion(env: @Env, token: ContractAddress, account: ContractAddress, ex: bool) {
    prank(*env.launcher, owner());
    env.l().propose_reward_exclusion(token, account, ex);
    warp(EXCLUSION_DELAY);
    prank(*env.launcher, mallory()); // permissionless
    env.l().execute_reward_exclusion(token, account);
}

/// MEDIUM-1 (round 1) via the round-2 timelock: the owner can exclude a third-party contract
/// holder after 48h notice; what it earned stays claimable, it earns nothing afterwards, and it
/// can be re-included the same way.
#[test]
fn test_audit_reward_exclusion_timelocked() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0);
    start_cheat_block_timestamp_global(T0 + 10_000);
    let pair = crate::utils::addr('jediswap_pair');
    let got = buy(@env, token, alice(), (1_000_000 * E18).try_into().unwrap());
    prank(token, alice());
    IERC20Dispatcher { contract_address: token }.transfer(pair, got.into() / 2);
    // 100 STRK stream: the pair earns half of it
    mint(env.strk, bob(), 100 * E18);
    approve_as(bob(), env.strk, token, 100 * E18);
    prank(token, bob());
    tok(token).deposit_rewards(100 * E18);

    let mut spy = spy_events();
    prank(env.launcher, owner());
    env.l().propose_reward_exclusion(token, pair, true);
    let ready = T0 + 10_000 + EXCLUSION_DELAY;
    let expires = ready + EXCLUSION_EXPIRY;
    assert(
        env
            .l()
            .get_reward_exclusion_proposal(
                token, pair,
            ) == ExclusionProposal { excluded: true, ready_at: ready, expires_at: expires },
        'proposal view',
    );
    // nothing happens before the timelock
    assert(!tok(token).is_excluded(pair), 'not yet');
    warp(EXCLUSION_DELAY);
    prank(env.launcher, mallory());
    env.l().execute_reward_exclusion(token, pair);
    spy
        .assert_emitted(
            @array![
                (
                    env.launcher,
                    QubytLauncher::Event::RewardExclusionProposed(
                        QubytLauncher::RewardExclusionProposed {
                            token,
                            account: pair,
                            excluded: true,
                            ready_at: ready,
                            expires_at: expires,
                        },
                    ),
                ),
                (
                    env.launcher,
                    QubytLauncher::Event::RewardExclusionExecuted(
                        QubytLauncher::RewardExclusionExecuted {
                            token, account: pair, excluded: true
                        },
                    ),
                ),
            ],
        );
    assert(tok(token).is_excluded(pair), 'excluded');
    assert(env.l().get_reward_exclusion_proposal(token, pair).ready_at == 0, 'consumed');
    // the 24h stream finished during the 48h notice: the pair got its full half
    let before = tok(token).claimable(pair);
    assert(before > 49 * E18 && before <= 50 * E18, 'pair earned during notice');
    // later streams skip the pair; earned rewards stay claimable
    mint(env.strk, bob(), 100 * E18);
    approve_as(bob(), env.strk, token, 100 * E18);
    prank(token, bob());
    tok(token).deposit_rewards(100 * E18);
    warp(86400);
    assert(tok(token).claimable(pair) == before, 'frozen');
    assert(tok(token).claimable(alice()) > 149 * E18, 'alice gets new stream');
    // re-include (also timelocked)
    timelocked_exclusion(@env, token, pair, false);
    assert(!tok(token).is_excluded(pair), 'included');
    prank(token, pair);
    assert(tok(token).claim_rewards() == before, 'pair claims what it earned');
}

/// Round 2 M-1 regression: the owner can no longer redirect the stream instantly. The exclusion
/// is visible for 48h and the in-flight 24h stream is paid to the real holders before it lands.
#[test]
#[feature("safe_dispatcher")]
fn test_audit2_m1_owner_cannot_redirect_stream() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0);
    start_cheat_block_timestamp_global(T0 + 10_000);
    let a = buy(@env, token, alice(), (1_000_000 * E18).try_into().unwrap());
    let m = buy(@env, token, mallory(), (1_000 * E18).try_into().unwrap()); // owner's puppet
    assert(Into::<u128, u256>::into(m) * 999 < Into::<u128, u256>::into(a), 'tiny share');
    mint(env.strk, bob(), 1000 * E18);
    approve_as(bob(), env.strk, token, 1000 * E18);
    prank(token, bob());
    tok(token).deposit_rewards(1000 * E18);
    warp(3600);
    // the instant path is gone: a proposal is the only way, and it can't execute early
    prank(env.launcher, owner());
    env.l().propose_reward_exclusion(token, alice(), true);
    prank(env.launcher, owner());
    let r = IQubytLauncherSafeDispatcher { contract_address: env.launcher }
        .execute_reward_exclusion(token, alice());
    match r {
        Result::Ok(_) => panic!("executed early"),
        Result::Err(e) => assert(*e.at(0) == 'TIMELOCK_NOT_PASSED', 'wrong revert'),
    }
    assert(!tok(token).is_excluded(alice()), 'alice still eligible');
    warp(EXCLUSION_DELAY);
    prank(env.launcher, mallory());
    env.l().execute_reward_exclusion(token, alice());
    // the whole in-flight stream went to the real holder; the puppet got its 0.1%
    assert(tok(token).claimable(alice()) > 998 * E18, 'alice got the stream');
    assert(tok(token).claimable(mallory()) < 2 * E18, 'puppet got ~0.1%');
}

#[test]
fn test_exclusion_cancel() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0);
    prank(env.launcher, owner());
    env.l().propose_reward_exclusion(token, alice(), true);
    let mut spy = spy_events();
    prank(env.launcher, owner());
    env.l().cancel_reward_exclusion(token, alice());
    spy
        .assert_emitted(
            @array![
                (
                    env.launcher,
                    QubytLauncher::Event::RewardExclusionCancelled(
                        QubytLauncher::RewardExclusionCancelled { token, account: alice() },
                    ),
                ),
            ],
        );
    assert(env.l().get_reward_exclusion_proposal(token, alice()).ready_at == 0, 'cleared');
}

#[test]
#[should_panic(expected: ('NO_PROPOSAL', 'ENTRYPOINT_FAILED'))]
fn test_exclusion_cancelled_cannot_execute() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0);
    prank(env.launcher, owner());
    env.l().propose_reward_exclusion(token, alice(), true);
    prank(env.launcher, owner());
    env.l().cancel_reward_exclusion(token, alice());
    warp(EXCLUSION_DELAY);
    env.l().execute_reward_exclusion(token, alice());
}

#[test]
#[should_panic(expected: ('PROPOSAL_EXPIRED', 'ENTRYPOINT_FAILED'))]
fn test_exclusion_expires() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0);
    prank(env.launcher, owner());
    env.l().propose_reward_exclusion(token, alice(), true);
    warp(EXCLUSION_DELAY + EXCLUSION_EXPIRY + 1);
    env.l().execute_reward_exclusion(token, alice());
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_propose_exclusion_only_owner() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0);
    prank(env.launcher, creator());
    env.l().propose_reward_exclusion(token, alice(), true);
}

#[test]
#[should_panic(expected: ('Caller is not the owner', 'ENTRYPOINT_FAILED'))]
fn test_cancel_exclusion_only_owner() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0);
    prank(env.launcher, owner());
    env.l().propose_reward_exclusion(token, alice(), true);
    prank(env.launcher, alice());
    env.l().cancel_reward_exclusion(token, alice());
}

#[test]
#[should_panic(expected: ('UNKNOWN_TOKEN', 'ENTRYPOINT_FAILED'))]
fn test_propose_exclusion_unknown_token() {
    let env = setup();
    prank(env.launcher, owner());
    env.l().propose_reward_exclusion(env.strk, alice(), true);
}

#[test]
#[feature("safe_dispatcher")]
fn test_protected_exclusions() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0);
    // change the fee router: the old one stays protected
    prank(env.launcher, owner());
    env.l().set_fee_router(treasury());
    let protected = array![
        env.core, env.positions, env.launcher, env.router, treasury(), token,
        0xdead.try_into().unwrap(), 0.try_into().unwrap(),
    ];
    for a in protected.span() {
        assert(env.l().is_protected_exclusion(token, *a), 'protected');
        prank(env.launcher, owner());
        let r = IQubytLauncherSafeDispatcher { contract_address: env.launcher }
            .propose_reward_exclusion(token, *a, false);
        match r {
            Result::Ok(_) => panic!("protected account re-include proposed"),
            Result::Err(e) => assert(*e.at(0) == 'PROTECTED_EXCLUSION', 'wrong revert'),
        }
        if *a != treasury() {
            assert(tok(token).is_excluded(*a), 'still excluded');
        }
    }
    assert(!env.l().is_protected_exclusion(token, alice()), 'alice not protected');
    // a fee router set after this token launched is not auto-excluded on it, but the owner can
    // exclude it (timelocked) and it can never be re-included
    assert(!tok(token).is_excluded(treasury()), 'new router not auto-excluded');
    timelocked_exclusion(@env, token, treasury(), true);
    assert(tok(token).is_excluded(treasury()), 'new router excluded');
}

/// A proposal to re-include an account that becomes protected meanwhile (it was made a fee
/// router) cannot be executed.
#[test]
#[should_panic(expected: ('PROTECTED_EXCLUSION', 'ENTRYPOINT_FAILED'))]
fn test_exclusion_protection_rechecked_at_execute() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 0);
    timelocked_exclusion(@env, token, bob(), true);
    prank(env.launcher, owner());
    env.l().propose_reward_exclusion(token, bob(), false);
    prank(env.launcher, owner());
    env.l().set_fee_router(bob());
    warp(EXCLUSION_DELAY);
    env.l().execute_reward_exclusion(token, bob());
}

// ---------------------------------------------------------------------------------------------
// Creator-chosen fee tier, 3-way split, multi-quote
// ---------------------------------------------------------------------------------------------

fn add_quote(env: @Env, decimals: u8) -> ContractAddress {
    let q = deploy_erc20('quote');
    prank(*env.launcher, owner());
    // a different starting tick than STRK, as e.g. a 6-decimal quote would have
    env.l().set_quote(q, true, decimals, I129Trait::new(31_000_000, true));
    crate::utils::set_big_caps(*env.router, *env.burner, q);
    q
}

#[test]
fn test_fee_tiers_set_pool_fee() {
    let env = setup();
    let tiers: Array<u16> = array![100, 300, 500];
    for f in tiers.span() {
        let mut o = opts(@env, 5000, 0);
        o.fee_bps = *f;
        let token = launch_with(@env, creator(), o);
        let info = env.l().get_launch(token);
        assert(info.fee_bps == *f, 'stored');
        let key = env.l().get_pool_key(token);
        let two128: u256 = 0x100000000000000000000000000000000;
        let want: u256 = two128 * (*f).into() / 10000;
        assert(key.fee.into() == want, 'pool fee');
        check_launch(@env, token, 0);
    }
}

#[test]
#[feature("safe_dispatcher")]
fn test_fee_bps_out_of_range_rejected() {
    let env = setup();
    let bad: Array<u16> = array![0, 50, 150, 600, 1000];
    for f in bad.span() {
        mint(env.strk, creator(), CREATION_FEE);
        approve_as(creator(), env.strk, env.launcher, CREATION_FEE);
        prank(env.launcher, creator());
        let r = IQubytLauncherSafeDispatcher { contract_address: env.launcher }
            .launch("A", "A", "", env.strk, *f, 0, 10000, 0, 0, 0, CREATION_FEE);
        match r {
            Result::Ok(_) => panic!("fee tier accepted"),
            Result::Err(e) => assert(*e.at(0) == 'FEE_BPS', 'wrong revert'),
        }
    }
}

#[test]
fn test_three_way_split_and_burn_bucket() {
    let env = setup();
    let mut o = opts(@env, 2000, 0);
    o.holder_bps = 3000;
    o.burn_bps = 5000;
    let token = launch_with(@env, creator(), o);
    start_cheat_block_timestamp_global(T0 + 10);
    buy(@env, token, alice(), (1000 * E18).try_into().unwrap());
    let info = env.l().get_launch(token);
    assert(info.creator_bps == 2000 && info.holder_bps == 3000 && info.burn_bps == 5000, 'frozen');
    let fee_q: u256 = 1000 * E18;
    let fee_t: u256 = 400 * E18;
    mint(env.strk, env.positions, fee_q);
    env.mcore().donate(token, env.positions, fee_t);
    let (f0, f1) = if info.token_is_token0 {
        (fee_t, fee_q)
    } else {
        (fee_q, fee_t)
    };
    env.mpos().set_fees(info.position_id, f0.try_into().unwrap(), f1.try_into().unwrap());
    let router0 = bal(env.strk, env.router);
    let supply0 = IERC20Dispatcher { contract_address: token }.total_supply();
    env.l().collect_fees(token);
    // quote: 50% protocol, then 20/30/50 of the other 500
    assert(bal(env.strk, env.router) - router0 == 500 * E18, 'protocol');
    env.l().claim_creator_fees(token, creator());
    assert(bal(env.strk, creator()) == 100 * E18, 'creator');
    assert(bal(env.strk, token) == 150 * E18, 'holders');
    assert(env.b().burn_bucket(token) == 250 * E18, 'burn bucket');
    assert(bal(env.strk, env.burner) == 250 * E18, 'burner holds it');
    // token side: 200 protocol, 40 creator, (60 + 100) burned
    assert(bal(token, env.router) == 200 * E18, 'token protocol');
    assert(bal(token, creator()) == 40 * E18, 'token creator');
    let burned = supply0 - IERC20Dispatcher { contract_address: token }.total_supply();
    assert(burned == 160 * E18, 'burned');
    assert(env.l().total_burned_via_fees(token) == 160 * E18, 'burned view');
    // protocol buckets never include the burn bucket
    prank(env.router, mallory());
    env.r().distribute(env.strk);
    assert(env.b().burn_bucket(token) == 250 * E18, 'bucket untouched');
}

#[test]
fn test_quote_allowlist_and_views() {
    let env = setup();
    let q = add_quote(@env, 18);
    let qs = env.l().quote_tokens();
    assert(qs.len() == 2 && *qs.at(0) == env.strk && *qs.at(1) == q, 'list');
    assert(env.l().is_quote_token(q) && env.l().is_quote_token(env.strk), 'is_quote');
    let c = env.l().quote_config(q);
    assert(c.enabled && c.decimals == 18, 'cfg');
    // re-setting does not duplicate the list entry
    prank(env.launcher, owner());
    env.l().set_quote(q, false, 18, I129Trait::new(31_000_000, true));
    assert(env.l().quote_tokens().len() == 2, 'no dup');
    assert(!env.l().quote_config(q).enabled && env.l().is_quote_token(q), 'disabled but known');
}

#[test]
#[should_panic(expected: ('QUOTE_NOT_ALLOWED', 'ENTRYPOINT_FAILED'))]
fn test_unknown_quote_rejected() {
    let env = setup();
    let q = deploy_erc20('nope');
    let mut o = opts(@env, 5000, 0);
    o.quote = q;
    launch_with(@env, creator(), o);
}

#[test]
#[should_panic(expected: ('QUOTE_NOT_ALLOWED', 'ENTRYPOINT_FAILED'))]
fn test_disabled_quote_blocks_new_launches() {
    let env = setup();
    let q = add_quote(@env, 18);
    prank(env.launcher, owner());
    env.l().set_quote(q, false, 18, I129Trait::new(31_000_000, true));
    let mut o = opts(@env, 5000, 0);
    o.quote = q;
    launch_with(@env, creator(), o);
}

#[test]
#[should_panic(expected: ('QUOTE_IS_LAUNCH', 'ENTRYPOINT_FAILED'))]
fn test_launched_token_cannot_be_quote() {
    let env = setup();
    let t = launch_as(@env, creator(), 0, 0);
    prank(env.launcher, owner());
    env.l().set_quote(t, true, 18, I129Trait::new(0, false));
}

#[test]
fn test_non_strk_quote_launch_end_to_end() {
    let env = setup();
    let q = add_quote(@env, 18);
    let o = LaunchOpts {
        quote: q,
        fee_bps: 300,
        creator_bps: 2000,
        holder_bps: 5000,
        burn_bps: 3000,
        dev_buy: 777 * E18,
    };
    let token = launch_with(@env, creator(), o);
    let info = env.l().get_launch(token);
    let key = env.l().get_pool_key(token);
    assert(info.quote_token == q, 'quote stored');
    if info.token_is_token0 {
        assert(key.token0 == token && key.token1 == q, 'key t0');
        assert(info.lower == I129Trait::new(31_009_932, true), 'start tick t0');
    } else {
        assert(key.token1 == token && key.token0 == q, 'key t1');
        assert(info.upper == I129Trait::new(31_009_932, false), 'start tick t1');
    }
    // creation fee in STRK, dev buy in the quote
    assert(bal(env.strk, env.router) == CREATION_FEE, 'fee in strk');
    assert(bal(q, env.core) == 777 * E18, 'dev buy paid in quote');
    assert(bal(token, creator()) == 777 * E18, 'dev tokens');
    // rewards are paid in the quote
    assert(tok(token).reward_token() == q, 'reward token');
    assert(tok(token).is_excluded(env.burner), 'burner excluded');
}

#[test]
fn test_burner_is_protected_exclusion() {
    let env = setup();
    let t = launch_as(@env, creator(), 0, 0);
    assert(env.l().is_protected_exclusion(t, env.burner), 'burner protected');
}

/// Audit round 3 H-1: there is no pre-trading window. Pool creation, liquidity and the dev buy
/// happen inside the launch tx; the pool is tradable by anyone right after it, and the dev buy is
/// the first trade.
#[test]
fn test_audit3_no_pre_trading_window() {
    let env = setup();
    let token = launch_as(@env, creator(), 0, 1000 * E18);
    let info = env.l().get_launch(token);
    assert(info.created_at == T0, 'live at launch');
    // the dev buy was executed in the launch tx (first trade, launcher-funded from the creator)
    assert(bal(token, creator()) == 1000 * E18, 'dev buy in launch tx');
    // same block, right after: anyone trades
    let got = buy(@env, token, alice(), (10 * E18).try_into().unwrap());
    assert(got.into() == 10 * E18, 'immediately tradable');
}

// ---------------------------------------------------------------------------------------------
// Audit round 3 L-1 (pull creator fees) and I-1 (quote decimals)
// ---------------------------------------------------------------------------------------------

fn blocklist_quote(env: @Env) -> ContractAddress {
    let q = crate::utils::deploy("MockBlocklistERC20", array![]);
    prank(*env.launcher, owner());
    env.l().set_quote(q, true, 18, I129Trait::new(31_000_000, true));
    crate::utils::set_big_caps(*env.router, *env.burner, q);
    q
}

fn seed_quote_fees(env: @Env, token: ContractAddress, q: ContractAddress, amount: u256) {
    let info = env.l().get_launch(token);
    qubyt::mocks::IMockBlocklistDispatcher { contract_address: q }.mint(*env.positions, amount);
    let (f0, f1): (u128, u128) = if info.token_is_token0 {
        (0, amount.try_into().unwrap())
    } else {
        (amount.try_into().unwrap(), 0)
    };
    env.mpos().set_fees(info.position_id, f0, f1);
}

#[test]
#[feature("safe_dispatcher")]
fn test_audit3_blocklisted_creator_cannot_block_collect() {
    let env = setup();
    let q = blocklist_quote(@env);
    let mut o = opts(@env, 10000, 0);
    o.quote = q;
    o.holder_bps = 0;
    let token = launch_with(@env, creator(), o);
    qubyt::mocks::IMockBlocklistDispatcher { contract_address: q }.set_blocked(creator(), true);
    seed_quote_fees(@env, token, q, 1000 * E18);
    // collect_fees succeeds even though the creator can't receive the quote token
    prank(env.launcher, mallory());
    env.l().collect_fees(token);
    let (owed_q, _) = env.l().creator_fees_owed(token, creator());
    assert(owed_q == 500 * E18, 'accrued');
    // the creator's own claim fails while blocked ...
    let r = IQubytLauncherSafeDispatcher { contract_address: env.launcher }
        .claim_creator_fees(token, creator());
    assert(r.is_err(), 'blocked claim reverts');
    assert(env.l().creator_fees_owed(token, creator()) == (500 * E18, 0), 'still owed');
    // ... and works once unblocked
    qubyt::mocks::IMockBlocklistDispatcher { contract_address: q }.set_blocked(creator(), false);
    env.l().claim_creator_fees(token, creator());
    assert(bal(q, creator()) == 500 * E18, 'claimed');
    assert(env.l().creator_fees_owed(token, creator()) == (0, 0), 'cleared');
}

/// set_creator moves FUTURE accruals; fees accrued before stay claimable by the old creator.
#[test]
fn test_audit3_set_creator_keeps_old_accruals() {
    let env = setup();
    let token = launch_as(@env, creator(), 10000, 0);
    let info = env.l().get_launch(token);
    let seed = |amount: u256| {
        mint(env.strk, env.positions, amount);
        let (f0, f1): (u128, u128) = if info.token_is_token0 {
            (0, amount.try_into().unwrap())
        } else {
            (amount.try_into().unwrap(), 0)
        };
        env.mpos().set_fees(info.position_id, f0, f1);
    };
    seed(100);
    env.l().collect_fees(token);
    prank(env.launcher, creator());
    env.l().set_creator(token, bob());
    seed(200);
    env.l().collect_fees(token);
    assert(env.l().creator_fees_owed(token, creator()) == (50, 0), 'old creator keeps');
    assert(env.l().creator_fees_owed(token, bob()) == (100, 0), 'new creator gets new');
    env.l().claim_creator_fees(token, creator());
    env.l().claim_creator_fees(token, bob());
    assert(bal(env.strk, creator()) == 50 && bal(env.strk, bob()) == 100, 'paid');
}

#[test]
#[should_panic(expected: ('QUOTE_DECIMALS', 'ENTRYPOINT_FAILED'))]
fn test_audit3_quote_decimals_checked_on_chain() {
    let env = setup();
    let q = deploy_erc20('dec'); // 18 decimals
    prank(env.launcher, owner());
    env.l().set_quote(q, true, 6, I129Trait::new(31_000_000, true));
}

// =================================================================================================
// Graduation: milestone + half of every fee bucket into locked full-range liquidity
// =================================================================================================

/// Pool tick at which `token` counts as graduated (launch tick moved GRAD_TICKS in its favour).
fn grad_tick(env: @Env, token: ContractAddress, extra: u128) -> i129 {
    let info = env.l().get_launch(token);
    let d: i128 = (GRAD_TICKS + extra).try_into().unwrap();
    let (base, sign_up): (i129, bool) = if info.token_is_token0 {
        (info.lower, true)
    } else {
        (info.upper, false)
    };
    let b: i128 = if base.sign {
        -(base.mag.try_into().unwrap())
    } else {
        base.mag.try_into().unwrap()
    };
    let t: i128 = if sign_up {
        b + d
    } else {
        b - d
    };
    if t < 0 {
        I129Trait::new((-t).try_into().unwrap(), true)
    } else {
        I129Trait::new(t.try_into().unwrap(), false)
    }
}

fn set_tick(env: @Env, token: ContractAddress, t: i129) {
    env.mcore().set_tick(env.l().get_pool_key(token), t);
}

fn graduate(env: @Env, token: ContractAddress) {
    set_tick(env, token, grad_tick(env, token, 0));
    env.l().poke_graduation(token);
    start_cheat_block_timestamp_global(starknet::get_block_timestamp() + GRAD_CONFIRM);
    assert(env.l().poke_graduation(token), 'graduated');
}

#[test]
fn test_graduation_needs_hold_and_is_sticky() {
    let env = setup();
    let token = launch_as(@env, creator(), 5000, 0);
    start_cheat_block_timestamp_global(T0 + 1000);
    // just below the line: nothing
    set_tick(@env, token, grad_tick(@env, token, 0));
    let below = {
        let info = env.l().get_launch(token);
        let t = grad_tick(@env, token, 0);
        // one tick worse for the token
        if info.token_is_token0 {
            if t.sign {
                I129Trait::new(t.mag + 1, true)
            } else {
                I129Trait::new(t.mag - 1, false)
            }
        } else {
            if t.sign {
                I129Trait::new(t.mag - 1, true)
            } else {
                I129Trait::new(t.mag + 1, false)
            }
        }
    };
    set_tick(@env, token, below);
    assert(!env.l().poke_graduation(token), 'below line');
    assert(env.l().graduation(token).seen_at == 0, 'not seen');
    // at the line: seen, but must hold GRAD_CONFIRM
    set_tick(@env, token, grad_tick(@env, token, 0));
    assert(!env.l().poke_graduation(token), 'first sighting');
    assert(env.l().graduation(token).seen_at == T0 + 1000, 'seen_at');
    start_cheat_block_timestamp_global(T0 + 1000 + GRAD_CONFIRM - 1);
    assert(!env.l().poke_graduation(token), 'not held long enough');
    start_cheat_block_timestamp_global(T0 + 1000 + GRAD_CONFIRM);
    let mut spy = spy_events();
    assert(env.l().poke_graduation(token), 'graduated');
    spy
        .assert_emitted(
            @array![
                (
                    env.launcher,
                    QubytLauncher::Event::Graduated(
                        QubytLauncher::Graduated {
                            token,
                            tick: grad_tick(@env, token, 0),
                            graduated_at: T0 + 1000 + GRAD_CONFIRM,
                        },
                    ),
                ),
            ],
        );
    // sticky: price falls back, still graduated
    set_tick(@env, token, below);
    assert(env.l().poke_graduation(token) && env.l().is_graduated(token), 'sticky');
}

#[test]
fn test_graduation_flash_push_resets() {
    let env = setup();
    let token = launch_as(@env, creator(), 5000, 0);
    start_cheat_block_timestamp_global(T0 + 1000);
    set_tick(@env, token, grad_tick(@env, token, 5));
    env.l().poke_graduation(token); // seen
    // price drops back before the hold elapses: the sighting is reset
    let info = env.l().get_launch(token);
    set_tick(@env, token, if info.token_is_token0 {
        info.lower
    } else {
        info.upper
    });
    env.l().poke_graduation(token);
    assert(env.l().graduation(token).seen_at == 0, 'reset');
    start_cheat_block_timestamp_global(T0 + 1000 + GRAD_CONFIRM);
    set_tick(@env, token, grad_tick(@env, token, 5));
    assert(!env.l().poke_graduation(token), 'needs a fresh hold');
}

#[test]
fn test_collect_before_graduation_has_no_lp_share() {
    let env = setup();
    let token = launch_as(@env, creator(), 10000, 0);
    start_cheat_block_timestamp_global(T0 + 1000);
    // above the line but not confirmed yet: fees are split exactly as before
    set_tick(@env, token, grad_tick(@env, token, 0));
    let info = env.l().get_launch(token);
    let fee_strk: u256 = 1000 * E18;
    mint(env.strk, env.positions, fee_strk);
    let (f0, f1) = if info.token_is_token0 {
        (0, fee_strk)
    } else {
        (fee_strk, 0)
    };
    env.mpos().set_fees(info.position_id, f0.try_into().unwrap(), f1.try_into().unwrap());
    let router_before = bal(env.strk, env.router);
    prank(env.launcher, mallory());
    env.l().collect_fees(token);
    assert(bal(env.strk, env.router) - router_before == 500 * E18, 'full platform share');
    let (c, _) = env.l().creator_fees_owed(token, creator());
    assert(c == 500 * E18, 'full creator share');
    assert(env.l().graduation(token).lp_position_id == 0, 'no lp');
}

#[test]
fn test_collect_after_graduation_tenth_of_creator_side_to_lp() {
    let env = setup();
    // creator 40% / holders 60%, so platform, creator and holder buckets are all non-zero
    let token = launch_as(@env, creator(), 4000, 1000 * E18);
    start_cheat_block_timestamp_global(T0 + 1000);
    buy(@env, token, alice(), (3000 * E18).try_into().unwrap());
    graduate(@env, token);
    let info = env.l().get_launch(token);

    let fee_strk: u256 = 1000 * E18;
    let fee_tok: u256 = 600 * E18;
    mint(env.strk, env.positions, fee_strk);
    env.mcore().donate(token, env.positions, fee_tok);
    let (f0, f1) = if info.token_is_token0 {
        (fee_tok, fee_strk)
    } else {
        (fee_strk, fee_tok)
    };
    env.mpos().set_fees(info.position_id, f0.try_into().unwrap(), f1.try_into().unwrap());

    let router_strk_before = bal(env.strk, env.router);
    let supply_before = IERC20Dispatcher { contract_address: token }.total_supply();
    prank(env.launcher, mallory());
    let (s, t) = env.l().collect_fees(token);
    assert(s == fee_strk && t == fee_tok, 'totals');

    let (sp, sc, sh, _) = split_fees3(fee_strk, 5000, 4000, 6000, 0);
    let (tp, tc, th, _) = split_fees3(fee_tok, 5000, 4000, 6000, 0);
    // Qubyt's share is whole; 10% of the creator and holder buckets goes to the LP
    assert(bal(env.strk, env.router) - router_strk_before == sp, 'router whole');
    assert(
        env.l().creator_fees_owed(token, creator()) == (sc - sc / 10, tc - tc / 10), 'creator 90%',
    );
    assert(bal(env.strk, token) == sh - sh / 10, 'holders 90%');
    assert(bal(token, env.router) == tp, 'router tokens whole');
    assert(
        supply_before - IERC20Dispatcher { contract_address: token }.total_supply() == th - th / 10,
        'burn 90%',
    );
    let q_lp = sc / 10 + sh / 10;
    let t_lp = tc / 10 + th / 10;
    // 10% of the creator side = 5% of all fees here (Qubyt's share is 50% on Ekubo)
    assert(q_lp == fee_strk / 20 && t_lp == fee_tok / 20, '5% of all fees');
    let g = env.l().graduation(token);
    assert(g.lp_position_id != 0, 'lp minted');
    assert(env.mpos().owner_of(g.lp_position_id) == env.launcher, 'launcher owns lp');
    // mock deposits 1:1, so min(q_lp, t_lp) of each went in, the rest is pending
    let used = if q_lp < t_lp {
        q_lp
    } else {
        t_lp
    };
    assert(g.lp_quote_added == used && g.lp_token_added == used, 'added');
    assert(g.pending_quote == q_lp - used && g.pending_token == t_lp - used, 'pending');
    assert(g.lp_liquidity.into() == used, 'liquidity');
    // the launcher only keeps creator-owed + pending
    let (oq, ot) = env.l().creator_fees_owed(token, creator());
    assert(bal(env.strk, env.launcher) == oq + g.pending_quote, 'launcher strk');
    assert(bal(token, env.launcher) == ot + g.pending_token, 'launcher tokens');

    // pending is used first on the next collect
    let extra_tok: u256 = (q_lp - used) + 5 * E18; // enough tokens to match the pending quote
    env.mcore().donate(token, env.positions, extra_tok * 40);
    let (e0, e1) = if info.token_is_token0 {
        (extra_tok * 40, 0)
    } else {
        (0, extra_tok * 40)
    };
    env.mpos().set_fees(info.position_id, e0.try_into().unwrap(), e1.try_into().unwrap());
    prank(env.launcher, mallory());
    env.l().collect_fees(token);
    let g2 = env.l().graduation(token);
    assert(g2.pending_quote == 0, 'pending quote used');
    assert(g2.lp_quote_added == q_lp, 'all quote in lp');
}

#[test]
fn test_lp_position_fees_are_collected() {
    let env = setup();
    let token = launch_as(@env, creator(), 10000, 0);
    start_cheat_block_timestamp_global(T0 + 1000);
    graduate(@env, token);
    let info = env.l().get_launch(token);
    // seed the LP with one balanced collect
    let x: u256 = 100 * E18;
    mint(env.strk, env.positions, x * 4);
    env.mcore().donate(token, env.positions, x * 4);
    env.mpos().set_fees(info.position_id, (x * 4).try_into().unwrap(), (x * 4).try_into().unwrap());
    env.l().collect_fees(token);
    let g = env.l().graduation(token);
    assert(g.lp_position_id != 0, 'lp');
    // the LP position itself earns: its fees are collected and split too
    mint(env.strk, env.positions, x);
    let (l0, l1) = if info.token_is_token0 {
        (0, x)
    } else {
        (x, 0)
    };
    env.mpos().set_fees(g.lp_position_id, l0.try_into().unwrap(), l1.try_into().unwrap());
    let (s, _) = env.l().collect_fees(token);
    assert(s == x, 'lp fees included');
}


/// The liquidity share is an owner setting and applies to coins already live.
#[test]
#[feature("safe_dispatcher")]
fn test_grad_lp_share_is_a_setting() {
    let env = setup();
    let token = launch_as(@env, creator(), 4000, 1000 * E18);
    start_cheat_block_timestamp_global(T0 + 1000);
    buy(@env, token, alice(), (3000 * E18).try_into().unwrap());
    graduate(@env, token);
    let info = env.l().get_launch(token);
    let settings = IQubytLauncherSettingsDispatcher { contract_address: env.launcher };
    let safe = IQubytLauncherSettingsSafeDispatcher { contract_address: env.launcher };
    assert(settings.grad_lp_bps() == 1000, 'default 10%');
    prank(env.launcher, mallory());
    assert(safe.set_grad_lp_bps(0).is_err(), 'stranger');
    prank(env.launcher, owner());
    assert(safe.set_grad_lp_bps(5001).is_err(), 'above the cap');
    // 0 = nothing to the LP: every bucket is paid whole
    prank(env.launcher, owner());
    settings.set_grad_lp_bps(0);
    let fee_strk: u256 = 1000 * E18;
    mint(env.strk, env.positions, fee_strk);
    let (f0, f1) = if info.token_is_token0 {
        (0, fee_strk)
    } else {
        (fee_strk, 0)
    };
    env.mpos().set_fees(info.position_id, f0.try_into().unwrap(), f1.try_into().unwrap());
    prank(env.launcher, mallory());
    env.l().collect_fees(token);
    let (sp, sc, _, _) = split_fees3(fee_strk, 5000, 4000, 6000, 0);
    let (c0, _) = env.l().creator_fees_owed(token, creator());
    assert(c0 == sc, 'creator whole at 0');
    assert(env.l().graduation(token).pending_quote == 0, 'nothing set aside');
    // 30%: three tenths of the creator side is set aside for the LP, Qubyt's share still whole
    prank(env.launcher, owner());
    settings.set_grad_lp_bps(3000);
    let router_before = bal(env.strk, env.router);
    mint(env.strk, env.positions, fee_strk);
    env.mpos().set_fees(info.position_id, f0.try_into().unwrap(), f1.try_into().unwrap());
    prank(env.launcher, mallory());
    env.l().collect_fees(token);
    assert(bal(env.strk, env.router) - router_before == sp, 'qubyt whole');
    let (c1, _) = env.l().creator_fees_owed(token, creator());
    assert(c1 - c0 == sc - sc * 3 / 10, 'creator 70%');
    assert(env.l().graduation(token).pending_quote == (fee_strk - sp) * 3 / 10, '30% set aside');
}

#[test]
#[feature("safe_dispatcher")]
fn test_token_class_is_a_setting_for_future_launches() {
    let env = setup();
    let settings = IQubytLauncherSettingsDispatcher { contract_address: env.launcher };
    let safe = IQubytLauncherSettingsSafeDispatcher { contract_address: env.launcher };
    let before = env.l().config().token_class_hash;
    let other: starknet::ClassHash = 0x1234.try_into().unwrap();
    prank(env.launcher, mallory());
    assert(safe.set_token_class_hash(other).is_err(), 'stranger');
    prank(env.launcher, owner());
    assert(safe.set_token_class_hash(0.try_into().unwrap()).is_err(), 'zero');
    prank(env.launcher, owner());
    settings.set_token_class_hash(other);
    assert(env.l().config().token_class_hash == other && other != before, 'set');
}
