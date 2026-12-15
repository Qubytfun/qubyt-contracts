use openzeppelin_interfaces::access::ownable::{
    IOwnableTwoStepDispatcher, IOwnableTwoStepDispatcherTrait,
};
use qubyt::ekubo::{I129Trait, i129};
use qubyt::interfaces::{IQubytLauncherDispatcher, IQubytLauncherDispatcherTrait};
use qubyt_dex::ekubo_pegger::{
    EkuboPegParams, IQubytEkuboPeggerDispatcher, IQubytEkuboPeggerDispatcherTrait,
    IQubytEkuboPeggerSafeDispatcher, IQubytEkuboPeggerSafeDispatcherTrait, mcap_at_steps,
    mcap_for_tick, steps_for_mcap,
};
use qubyt_dex::pegger::{IMockPragmaDispatcher, IMockPragmaDispatcherTrait};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
    start_cheat_block_timestamp_global,
};
use starknet::ContractAddress;
use starknet::account::Call;

const E18: u256 = 1_000_000_000_000_000_000;
const T0: u64 = 1_700_000_000;
/// $0.0381 with 8 decimals
const P: u128 = 3_810_000;
/// mainnet start today: -461 steps = 108,505 STRK
const START_STEPS: u128 = 461;

fn addr(x: felt252) -> ContractAddress {
    x.try_into().unwrap()
}
fn owner() -> ContractAddress {
    addr('owner')
}
fn strk() -> ContractAddress {
    addr('strk')
}
fn neg(mag: u128) -> i129 {
    I129Trait::new(mag, true)
}

#[derive(Drop, Copy)]
struct Env {
    l: IQubytLauncherDispatcher,
    peg: IQubytEkuboPeggerDispatcher,
    pegs: IQubytEkuboPeggerSafeDispatcher,
    oracle: IMockPragmaDispatcher,
}

fn as_(target: ContractAddress, who: ContractAddress) {
    cheat_caller_address(target, who, CheatSpan::TargetCalls(1));
}

fn params() -> EkuboPegParams {
    EkuboPegParams {
        target_usd: 4000 * E18,
        max_age: 3600,
        min_sources: 3,
        min_change_bps: 150,
        min_virtual: 2_000 * E18,
        max_virtual: 1_000_000 * E18,
        active: true,
    }
}

fn set_price(e: @Env, price: u128) {
    (*e.oracle).set(price, 8, T0 - 60, 10);
}

fn setup_unowned() -> Env {
    start_cheat_block_timestamp_global(T0);
    let mut lc = array![owner().into(), strk().into()];
    neg(START_STEPS * 19802).serialize(ref lc);
    let (launcher, _) = declare("MockEkuboLauncher").unwrap().contract_class().deploy(@lc).unwrap();
    let (oracle, _) = declare("MockPragma").unwrap().contract_class().deploy(@array![]).unwrap();
    let mut pc = array![owner().into(), launcher.into(), oracle.into(), strk().into(), 'STRK/USD'];
    params().serialize(ref pc);
    let (peg, _) = declare("QubytEkuboPegger").unwrap().contract_class().deploy(@pc).unwrap();
    let e = Env {
        l: IQubytLauncherDispatcher { contract_address: launcher },
        peg: IQubytEkuboPeggerDispatcher { contract_address: peg },
        pegs: IQubytEkuboPeggerSafeDispatcher { contract_address: peg },
        oracle: IMockPragmaDispatcher { contract_address: oracle },
    };
    set_price(@e, P);
    e
}

fn setup() -> Env {
    let e = setup_unowned();
    let l = e.l.contract_address;
    as_(l, owner());
    IOwnableTwoStepDispatcher { contract_address: l }.transfer_ownership(e.peg.contract_address);
    as_(e.peg.contract_address, owner());
    e
        .peg
        .execute(
            array![
                Call { to: l, selector: selector!("accept_ownership"), calldata: array![].span() }
            ],
        );
    e
}

fn has(err: Array<felt252>, reason: felt252) -> bool {
    let mut found = false;
    for x in err {
        if x == reason {
            found = true;
        }
    }
    found
}

/// |a - b| <= b / 1e15
fn close(a: u256, b: u256) -> bool {
    let d = if a > b {
        a - b
    } else {
        b - a
    };
    d * 1_000_000_000_000_000 <= b
}

#[test]
fn step_math_matches_exact_values() {
    // exact values from 1e27 * 1.000001^(-19802 k) at 80 digits
    assert(close(mcap_at_steps(1), 980392781566055022084454171), 'k=1');
    assert(close(mcap_at_steps(461), 108504660103649765573852), 'k=461');
    assert(close(mcap_at_steps(462), 106377185531896549692185), 'k=462');
    // the stored mainnet tick -9,128,722 is exactly 461 steps
    assert(mcap_for_tick(neg(9128722)) == mcap_at_steps(461), 'tick');
    // an unaligned tick floors toward -inf (one more step), like the launcher
    assert(mcap_for_tick(neg(9128722 + 1)) == mcap_at_steps(462), 'floor');
    assert(mcap_for_tick(I129Trait::new(5, false)) == 0, 'positive unsupported');
}

#[test]
fn steps_pick_the_nearest_step() {
    // exactly on a step
    assert(steps_for_mcap(mcap_at_steps(461)) == 461, 'exact');
    // $4,000 at $0.0381 = 104,987 STRK: between 462 (106,377) and 463 (~104,291): nearer 463
    let t = 4000 * E18 * 100_000_000 / P.into();
    let s = steps_for_mcap(t);
    assert(s == 463, 'nearest');
    // always within half a step (~1%) of the target
    let m = mcap_at_steps(s);
    let d = if m > t {
        m - t
    } else {
        t - m
    };
    assert(d * 10000 <= t * 100, 'within 1%');
}

#[test]
fn repeg_moves_start_to_nearest_4k_step() {
    let e = setup();
    let pv = e.peg.preview();
    assert(pv.would_change, 'should change');
    as_(e.peg.contract_address, addr('anyone'));
    assert(e.peg.repeg(), 'changed');
    let cfg = e.l.quote_config(strk());
    assert(cfg.starting_tick == neg(463 * 19802), 'tick');
    assert(cfg.enabled && cfg.decimals == 18, 'kept enabled/decimals');
    assert(!e.peg.repeg(), 'no churn');
}

#[test]
fn no_flip_flop_near_a_midpoint() {
    let e = setup();
    e.peg.repeg();
    // a small move inside the dead band does nothing
    set_price(@e, P * 1005 / 1000);
    assert(!e.peg.preview().would_change, '+0.5% stays');
    // STRK wobbling back and forth by 1% (across a step midpoint): the start moves at most once,
    // never back and forth
    let mut changes: u32 = 0;
    let mut i: u32 = 0;
    while i < 6 {
        set_price(@e, if i % 2 == 0 {
            P * 99 / 100
        } else {
            P
        });
        if e.peg.repeg() {
            changes += 1;
        }
        i += 1;
    }
    assert(changes <= 1, 'flip-flop');
    // a real move (STRK -10%) is applied
    set_price(@e, P * 90 / 100);
    assert(e.peg.repeg(), 'big move applied');
    let t = 4000 * E18 * 100_000_000 / (P * 90 / 100).into();
    let m = mcap_for_tick(e.l.quote_config(strk()).starting_tick);
    let d = if m > t {
        m - t
    } else {
        t - m
    };
    assert(d * 10000 <= t * 100, 'within 1% after');
}

#[test]
#[feature("safe_dispatcher")]
fn guards() {
    let e = setup();
    (e.oracle).set(P, 8, T0 - 4000, 10);
    assert(has(e.pegs.repeg().unwrap_err(), 'STALE_PRICE'), 'stale');
    (e.oracle).set(P, 8, T0, 2);
    assert(has(e.pegs.repeg().unwrap_err(), 'FEW_SOURCES'), 'sources');
    set_price(@e, 1_000_000_000); // $10
    assert(has(e.pegs.repeg().unwrap_err(), 'BELOW_BAND'), 'below');
    set_price(@e, 100_000); // $0.001
    assert(has(e.pegs.repeg().unwrap_err(), 'ABOVE_BAND'), 'above');
    assert(e.l.quote_config(strk()).starting_tick == neg(START_STEPS * 19802), 'unchanged');
    // admin is owner-only, and min_change must stay above half a step
    as_(e.peg.contract_address, addr('mallory'));
    assert(has(e.pegs.set_params(params()).unwrap_err(), 'Caller is not the owner'), 'set_params');
    let mut p = params();
    p.min_change_bps = 100;
    as_(e.peg.contract_address, owner());
    assert(has(e.pegs.set_params(p).unwrap_err(), 'MIN_CHANGE_BPS'), 'hysteresis');
    as_(e.peg.contract_address, addr('mallory'));
    let r = e
        .pegs
        .execute(
            array![
                Call {
                    to: e.l.contract_address,
                    selector: selector!("transfer_ownership"),
                    calldata: array![1].span()
                }
            ],
        );
    assert(has(r.unwrap_err(), 'Caller is not the owner'), 'execute');
}

#[test]
#[feature("safe_dispatcher")]
fn needs_ownership_and_can_hand_back() {
    let e = setup_unowned();
    assert(has(e.pegs.repeg().unwrap_err(), 'Caller is not the owner'), 'not owner yet');
    let e = setup();
    as_(e.peg.contract_address, owner());
    e
        .peg
        .execute(
            array![
                Call {
                    to: e.l.contract_address,
                    selector: selector!("transfer_ownership"),
                    calldata: array![owner().into()].span(),
                },
            ],
        );
    let o = IOwnableTwoStepDispatcher { contract_address: e.l.contract_address };
    as_(e.l.contract_address, owner());
    o.accept_ownership();
    assert(o.owner() == owner(), 'back');
}

#[test]
fn inactive_does_nothing() {
    let e = setup();
    let mut p = params();
    p.active = false;
    as_(e.peg.contract_address, owner());
    e.peg.set_params(p);
    assert(!e.peg.repeg(), 'inactive');
    assert(e.l.quote_config(strk()).starting_tick == neg(START_STEPS * 19802), 'unchanged');
}
