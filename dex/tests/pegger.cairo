use openzeppelin_interfaces::access::ownable::{
    IOwnableTwoStepDispatcher, IOwnableTwoStepDispatcherTrait,
};
use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt_dex::launcher::{
    IQubytDexLauncherDispatcher, IQubytDexLauncherDispatcherTrait, IQubytDexLauncherSafeDispatcher,
    IQubytDexLauncherSafeDispatcherTrait,
};
use qubyt_dex::pegger::{
    IMockPragmaDispatcher, IMockPragmaDispatcherTrait, IQubytDexPeggerDispatcher,
    IQubytDexPeggerDispatcherTrait, IQubytDexPeggerSafeDispatcher,
    IQubytDexPeggerSafeDispatcherTrait, PegParams, grad_for, moved_enough, virtual_for,
};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
    start_cheat_block_timestamp_global,
};
use starknet::ContractAddress;
use starknet::account::Call;

const E18: u256 = 1_000_000_000_000_000_000;
const T0: u64 = 1_700_000_000;
const CREATION_FEE: u256 = E18;
/// launcher's current start/grad (in STRK): the old peg
const START: u256 = 108_504 * E18;
const GRAD: u256 = 1_871_706 * E18;
/// $0.0381 with 8 decimals
const P: u128 = 3_810_000;

fn addr(x: felt252) -> ContractAddress {
    x.try_into().unwrap()
}
fn owner() -> ContractAddress {
    addr('owner')
}
fn alice() -> ContractAddress {
    addr('alice')
}
fn creator() -> ContractAddress {
    addr('creator')
}

#[derive(Drop, Copy)]
struct Env {
    strk: ContractAddress,
    l: IQubytDexLauncherDispatcher,
    ls: IQubytDexLauncherSafeDispatcher,
    peg: IQubytDexPeggerDispatcher,
    pegs: IQubytDexPeggerSafeDispatcher,
    oracle: IMockPragmaDispatcher,
}

fn as_(target: ContractAddress, who: ContractAddress) {
    cheat_caller_address(target, who, CheatSpan::TargetCalls(1));
}

fn params() -> PegParams {
    PegParams {
        target_usd: 4000 * E18,
        grad_x100: 1725,
        max_age: 3600,
        min_sources: 3,
        min_change_bps: 200,
        min_virtual: 2_000 * E18,
        max_virtual: 1_000_000 * E18,
        active: true,
    }
}

fn set_price(e: @Env, price: u128, age: u64, sources: u32) {
    (*e.oracle).set(price, 8, T0 - age, sources);
}

/// Launcher owned by `owner`; pegger deployed but NOT yet the launcher's owner.
fn setup_unowned() -> Env {
    start_cheat_block_timestamp_global(T0);
    let mut c = array![];
    let n: ByteArray = "STRK";
    n.serialize(ref c);
    n.serialize(ref c);
    alice().serialize(ref c);
    (1_000_000_000 * E18).serialize(ref c);
    (1000 * E18).serialize(ref c);
    let (strk, _) = declare("QubytTestToken").unwrap().contract_class().deploy(@c).unwrap();
    let pool_class = *declare("QubytLaunchPool").unwrap().contract_class().class_hash;
    let token_class = *declare("QubytCappedToken").unwrap().contract_class().class_hash;
    let mut lc = array![
        owner().into(), pool_class.into(), token_class.into(), strk.into(),
        addr('fee_router').into(), addr('keeper').into(),
    ];
    CREATION_FEE.serialize(ref lc);
    START.serialize(ref lc);
    GRAD.serialize(ref lc);
    // starting max-wallet exemptions (a locker / router stand-in)
    array![addr('router')].span().serialize(ref lc);
    let (launcher, _) = declare("QubytDexLauncher").unwrap().contract_class().deploy(@lc).unwrap();

    let (oracle, _) = declare("MockPragma").unwrap().contract_class().deploy(@array![]).unwrap();

    let mut pc = array![owner().into(), launcher.into(), oracle.into(), strk.into(), 'STRK/USD'];
    params().serialize(ref pc);
    let (peg, _) = declare("QubytDexPegger").unwrap().contract_class().deploy(@pc).unwrap();

    as_(strk, alice());
    IERC20Dispatcher { contract_address: strk }.transfer(creator(), 100_000 * E18);
    as_(strk, creator());
    IERC20Dispatcher { contract_address: strk }.approve(launcher, 1_000_000 * E18);

    let e = Env {
        strk,
        l: IQubytDexLauncherDispatcher { contract_address: launcher },
        ls: IQubytDexLauncherSafeDispatcher { contract_address: launcher },
        peg: IQubytDexPeggerDispatcher { contract_address: peg },
        pegs: IQubytDexPeggerSafeDispatcher { contract_address: peg },
        oracle: IMockPragmaDispatcher { contract_address: oracle },
    };
    set_price(@e, P, 60, 10);
    e
}

/// The mainnet handover, as the treasury would sign it: transfer_ownership(pegger), then
/// pegger.execute([launcher.accept_ownership()]).
fn hand_over(e: @Env) {
    let l = (*e.l).contract_address;
    let peg = (*e.peg).contract_address;
    as_(l, owner());
    IOwnableTwoStepDispatcher { contract_address: l }.transfer_ownership(peg);
    as_(peg, owner());
    (*e.peg)
        .execute(
            array![
                Call { to: l, selector: selector!("accept_ownership"), calldata: array![].span() }
            ],
        );
}

fn setup() -> Env {
    let e = setup_unowned();
    hand_over(@e);
    e
}

fn launch(e: @Env) -> ContractAddress {
    as_((*e.l).contract_address, creator());
    (*e.l).launch("Coin", "COIN", "ipfs://x", *e.strk, 10000, 5000, 3000, 2000, 0, 0, CREATION_FEE)
}

/// revert data contains the reason (nested calls add ENTRYPOINT_FAILED around it)
fn has(err: Array<felt252>, reason: felt252) -> bool {
    let mut found = false;
    for x in err {
        if x == reason {
            found = true;
        }
    }
    found
}

fn expected_virtual(price: u128) -> u256 {
    4000 * E18 * 100_000_000 / price.into()
}

#[test]
fn math_helpers() {
    // $0.0381 -> 104,986.87 STRK for $4,000
    let v = virtual_for(4000 * E18, P, 8);
    assert(v == expected_virtual(P), 'virtual');
    assert(v / E18 == 104_986, 'virtual whole');
    assert(grad_for(100 * E18, 1725) == 1725 * E18, 'grad');
    assert(moved_enough(102 * E18, 100 * E18, 200), '2% up counts');
    assert(moved_enough(98 * E18, 100 * E18, 200), '2% down counts');
    assert(!moved_enough(101 * E18, 100 * E18, 200), '1% is noise');
    assert(moved_enough(1, 0, 200), 'from zero');
}

#[test]
fn handover_makes_pegger_owner() {
    let e = setup();
    let o = IOwnableTwoStepDispatcher { contract_address: e.l.contract_address };
    assert(o.owner() == e.peg.contract_address, 'pegger owns launcher');
    assert(
        IOwnableTwoStepDispatcher { contract_address: e.peg.contract_address }.owner() == owner(),
        'owner owns pegger',
    );
}

#[test]
fn repeg_sets_start_to_4k_usd() {
    let e = setup();
    let pv = e.peg.preview();
    assert(pv.would_change, 'should change');
    assert(pv.current_virtual == START, 'current');
    // anyone can call
    as_(e.peg.contract_address, addr('random'));
    assert(e.peg.repeg(), 'changed');
    let cfg = e.l.quote_config(e.strk);
    assert(cfg.enabled, 'still enabled');
    assert(cfg.virtual_quote == expected_virtual(P), 'start');
    assert(cfg.grad_mcap == expected_virtual(P) * 1725 / 100, 'grad 17.25x');
    // a second call right away is a no-op
    assert(!e.peg.repeg(), 'no churn');
    assert(!e.peg.preview().would_change, 'preview no churn');
}

#[test]
fn small_moves_are_ignored_big_moves_applied() {
    let e = setup();
    e.peg.repeg();
    let first = e.l.quote_config(e.strk).virtual_quote;
    // STRK +1.5%: below the 2% threshold
    set_price(@e, P * 1015 / 1000, 10, 10);
    assert(!e.peg.repeg(), 'ignored');
    assert(e.l.quote_config(e.strk).virtual_quote == first, 'unchanged');
    // STRK -10%: start goes up in STRK, same dollars
    set_price(@e, P * 90 / 100, 10, 10);
    assert(e.peg.repeg(), 'applied');
    assert(e.l.quote_config(e.strk).virtual_quote == expected_virtual(P * 90 / 100), 'new start');
}

#[test]
fn existing_coins_keep_their_start() {
    let e = setup();
    let old_coin = launch(@e);
    e.peg.repeg();
    let new_coin = launch(@e);
    assert(e.l.get_launch(old_coin).virtual_quote == START, 'old coin unchanged');
    assert(e.l.get_launch(old_coin).grad_mcap == GRAD, 'old grad unchanged');
    assert(e.l.get_launch(new_coin).virtual_quote == expected_virtual(P), 'new coin at $4k');
}

#[test]
#[feature("safe_dispatcher")]
fn bad_oracle_answers_revert() {
    let e = setup();
    set_price(@e, P, 4000, 10); // older than max_age 3600
    assert(has(e.pegs.repeg().unwrap_err(), 'STALE_PRICE'), 'stale');
    set_price(@e, P, 10, 2);
    assert(has(e.pegs.repeg().unwrap_err(), 'FEW_SOURCES'), 'sources');
    set_price(@e, 0, 10, 10);
    assert(has(e.pegs.repeg().unwrap_err(), 'ZERO_PRICE'), 'zero');
    // STRK at $10 -> 400 STRK start, below the 2,000 STRK band
    set_price(@e, 1_000_000_000, 10, 10);
    assert(has(e.pegs.repeg().unwrap_err(), 'BELOW_BAND'), 'below');
    // STRK at $0.001 -> 4M STRK start, above the 1M band
    set_price(@e, 100_000, 10, 10);
    assert(has(e.pegs.repeg().unwrap_err(), 'ABOVE_BAND'), 'above');
    assert(!e.peg.preview().would_change, 'preview says no');
    assert(e.l.quote_config(e.strk).virtual_quote == START, 'nothing applied');
}

#[test]
fn inactive_does_nothing() {
    let e = setup();
    let mut p = params();
    p.active = false;
    as_(e.peg.contract_address, owner());
    e.peg.set_params(p);
    assert(!e.peg.repeg(), 'inactive');
    assert(e.l.quote_config(e.strk).virtual_quote == START, 'unchanged');
}

#[test]
fn grad_multiple_change_is_applied() {
    let e = setup();
    e.peg.repeg();
    let mut p = params();
    p.grad_x100 = 2000;
    as_(e.peg.contract_address, owner());
    e.peg.set_params(p);
    assert(e.peg.repeg(), 'applied');
    assert(e.l.quote_config(e.strk).grad_mcap == expected_virtual(P) * 20, 'grad 20x');
}

#[test]
fn disabled_quote_stays_disabled() {
    let e = setup();
    as_(e.peg.contract_address, owner());
    e
        .peg
        .execute(
            array![
                Call {
                    to: e.l.contract_address,
                    selector: selector!("set_quote"),
                    calldata: array![e.strk.into(), 0, START.low.into(), 0, GRAD.low.into(), 0]
                        .span(),
                },
            ],
        );
    assert(!e.l.quote_config(e.strk).enabled, 'disabled');
    e.peg.repeg();
    let cfg = e.l.quote_config(e.strk);
    assert(!cfg.enabled, 'still disabled');
    assert(cfg.virtual_quote == expected_virtual(P), 'but repegged');
}

#[test]
#[feature("safe_dispatcher")]
fn only_owner_admin() {
    let e = setup();
    let mallory = addr('mallory');
    as_(e.peg.contract_address, mallory);
    assert(has(e.pegs.set_params(params()).unwrap_err(), 'Caller is not the owner'), 'set_params');
    as_(e.peg.contract_address, mallory);
    let r = e
        .pegs
        .execute(
            array![
                Call {
                    to: e.l.contract_address,
                    selector: selector!("set_paused"),
                    calldata: array![1].span()
                }
            ],
        );
    assert(has(r.unwrap_err(), 'Caller is not the owner'), 'execute');
    // and nobody but the pegger can set the quote on the launcher any more
    as_(e.l.contract_address, owner());
    assert(
        has(e.ls.set_quote(e.strk, true, START, GRAD).unwrap_err(), 'Caller is not the owner'),
        'direct',
    );
}

#[test]
fn owner_runs_launcher_admin_through_execute() {
    let e = setup();
    as_(e.peg.contract_address, owner());
    e
        .peg
        .execute(
            array![
                Call {
                    to: e.l.contract_address,
                    selector: selector!("set_creation_fee"),
                    calldata: array![(2 * E18).low.into(), 0].span(),
                },
            ],
        );
    assert(e.l.creation_fee() == 2 * E18, 'fee via execute');
}

#[test]
fn owner_can_take_launcher_back() {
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
    assert(o.owner() == owner(), 'back to owner');
}

#[test]
#[feature("safe_dispatcher")]
fn repeg_needs_ownership() {
    let e = setup_unowned();
    assert(has(e.pegs.repeg().unwrap_err(), 'Caller is not the owner'), 'not owner yet');
}

#[test]
#[feature("safe_dispatcher")]
fn params_are_validated() {
    let e = setup();
    let mut p = params();
    p.grad_x100 = 100;
    as_(e.peg.contract_address, owner());
    assert(has(e.pegs.set_params(p).unwrap_err(), 'GRAD_X100'), 'grad');
    let mut p = params();
    p.max_virtual = p.min_virtual - 1;
    as_(e.peg.contract_address, owner());
    assert(has(e.pegs.set_params(p).unwrap_err(), 'VIRTUAL_BAND'), 'band');
    let mut p = params();
    p.target_usd = 0;
    as_(e.peg.contract_address, owner());
    assert(has(e.pegs.set_params(p).unwrap_err(), 'TARGET_USD'), 'target');
}
