use core::num::traits::Sqrt;
use openzeppelin_interfaces::erc20::{
    IERC20Dispatcher, IERC20DispatcherTrait, IERC20MetadataDispatcher,
    IERC20MetadataDispatcherTrait,
};
use qubyt_dex::factory::{IQubytFactoryDispatcher, IQubytFactoryDispatcherTrait};
use qubyt_dex::math::{DEAD, MAX_FEE, MINIMUM_LIQUIDITY, get_amount_in, get_amount_out, sort_tokens};
use qubyt_dex::pair::{IQubytPairDispatcher, IQubytPairDispatcherTrait};
use qubyt_dex::router::{IQubytRouterDispatcher, IQubytRouterDispatcherTrait};
use qubyt_dex::test_token::{ITestTokenDispatcher, ITestTokenDispatcherTrait};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
    start_cheat_block_timestamp_global, start_cheat_caller_address, stop_cheat_caller_address,
};
use starknet::ContractAddress;

const E18: u256 = 1_000_000_000_000_000_000;
const T0: u64 = 1_700_000_000;
const DL: u64 = T0 + 600;
/// Default pool fee in the tests: 0.25%.
const FEE: u32 = 2500;

fn addr(x: felt252) -> ContractAddress {
    x.try_into().unwrap()
}
fn owner() -> ContractAddress {
    addr('owner')
}
fn alice() -> ContractAddress {
    addr('alice')
}
fn bob() -> ContractAddress {
    addr('bob')
}
fn treasury() -> ContractAddress {
    addr('treasury')
}
fn zero() -> ContractAddress {
    0.try_into().unwrap()
}

#[derive(Drop, Copy)]
struct Env {
    factory: IQubytFactoryDispatcher,
    router: IQubytRouterDispatcher,
    a: ContractAddress,
    b: ContractAddress,
    c: ContractAddress,
}

fn token(name: ByteArray) -> ContractAddress {
    let class = declare("QubytTestToken").unwrap().contract_class();
    let mut calldata = array![];
    name.serialize(ref calldata);
    name.serialize(ref calldata);
    alice().serialize(ref calldata);
    (1_000_000_000 * E18).serialize(ref calldata);
    (1000 * E18).serialize(ref calldata);
    let (t, _) = class.deploy(@calldata).unwrap();
    t
}

fn setup() -> Env {
    start_cheat_block_timestamp_global(T0);
    let pair_class = *declare("QubytPair").unwrap().contract_class().class_hash;
    let (factory, _) = declare("QubytFactory")
        .unwrap()
        .contract_class()
        .deploy(@array![owner().into(), pair_class.into(), 0, FEE.into()])
        .unwrap();
    let (router, _) = declare("QubytRouter")
        .unwrap()
        .contract_class()
        .deploy(@array![factory.into()])
        .unwrap();
    let env = Env {
        factory: IQubytFactoryDispatcher { contract_address: factory },
        router: IQubytRouterDispatcher { contract_address: router },
        a: token("AAA"),
        b: token("BBB"),
        c: token("CCC"),
    };
    // alice approves the router for everything
    for t in array![env.a, env.b, env.c] {
        cheat_caller_address(t, alice(), CheatSpan::TargetCalls(1));
        IERC20Dispatcher { contract_address: t }.approve(router, 1_000_000_000 * E18);
    }
    env
}

fn bal(t: ContractAddress, who: ContractAddress) -> u256 {
    IERC20Dispatcher { contract_address: t }.balance_of(who)
}

fn send(t: ContractAddress, from: ContractAddress, to: ContractAddress, amount: u256) {
    cheat_caller_address(t, from, CheatSpan::TargetCalls(1));
    IERC20Dispatcher { contract_address: t }.transfer(to, amount);
}

fn add(env: Env, x: ContractAddress, y: ContractAddress, ax: u256, ay: u256) -> (u256, u256, u256) {
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    env.router.add_liquidity(x, y, ax, ay, 0, 0, alice(), DL)
}

fn pair(env: Env, x: ContractAddress, y: ContractAddress) -> IQubytPairDispatcher {
    IQubytPairDispatcher { contract_address: env.factory.get_pair(x, y) }
}

fn swap_in(env: Env, amount: u256, min_out: u256, path: Array<ContractAddress>) -> Array<u256> {
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    env.router.swap_exact_tokens_for_tokens(amount, min_out, path.span(), bob(), DL)
}

// ---------- factory ----------

#[test]
fn create_pair_both_orders() {
    let env = setup();
    let p = env.factory.create_pair(env.b, env.a);
    assert(env.factory.get_pair(env.a, env.b) == p, 'a,b');
    assert(env.factory.get_pair(env.b, env.a) == p, 'b,a');
    assert(env.factory.all_pairs_length() == 1, 'len');
    assert(env.factory.all_pairs(0) == p, 'idx');
    let (t0, t1) = sort_tokens(env.a, env.b);
    let pd = IQubytPairDispatcher { contract_address: p };
    assert(pd.token0() == t0 && pd.token1() == t1, 'sorted');
    assert(pd.factory() == env.factory.contract_address, 'factory');
    let lp = IERC20MetadataDispatcher { contract_address: p };
    assert(lp.decimals() == 18, 'dec');
    assert(lp.symbol() == "QDLP", 'sym');
}

#[test]
#[should_panic(expected: 'PAIR_EXISTS')]
fn create_pair_twice_fails() {
    let env = setup();
    env.factory.create_pair(env.a, env.b);
    env.factory.create_pair(env.b, env.a);
}

#[test]
#[should_panic(expected: 'IDENTICAL_ADDRESSES')]
fn create_pair_identical_fails() {
    let env = setup();
    env.factory.create_pair(env.a, env.a);
}

#[test]
#[should_panic(expected: 'ZERO_ADDRESS')]
fn create_pair_zero_fails() {
    let env = setup();
    env.factory.create_pair(zero(), env.a);
}

#[test]
#[should_panic(expected: 'Caller is not the owner')]
fn set_fee_to_owner_only() {
    let env = setup();
    cheat_caller_address(env.factory.contract_address, alice(), CheatSpan::TargetCalls(1));
    env.factory.set_fee_to(alice());
}

// ---------- liquidity ----------

#[test]
fn first_deposit_locks_minimum() {
    let env = setup();
    let (amt_a, amt_b, liq) = add(env, env.a, env.b, 100 * E18, 400 * E18);
    assert(amt_a == 100 * E18 && amt_b == 400 * E18, 'amounts');
    let root: u256 = (100 * E18 * 400 * E18).sqrt().into();
    assert(liq == root - MINIMUM_LIQUIDITY, 'liq');
    let p = pair(env, env.a, env.b);
    let lp = IERC20Dispatcher { contract_address: p.contract_address };
    assert(lp.balance_of(DEAD.try_into().unwrap()) == MINIMUM_LIQUIDITY, 'dead');
    assert(lp.balance_of(alice()) == liq, 'alice lp');
    let (ra, rb) = env.router.get_reserves(env.a, env.b);
    assert(ra == 100 * E18 && rb == 400 * E18, 'reserves');
}

#[test]
fn second_deposit_uses_pool_ratio() {
    let env = setup();
    add(env, env.a, env.b, 100 * E18, 400 * E18);
    let before_b = bal(env.b, alice());
    // offers 10 A + 100 B; at 1:4 only 40 B is taken
    let (amt_a, amt_b, liq) = add(env, env.a, env.b, 10 * E18, 100 * E18);
    assert(amt_a == 10 * E18 && amt_b == 40 * E18, 'optimal');
    assert(before_b - bal(env.b, alice()) == 40 * E18, 'pulled');
    let lp = IERC20Dispatcher { contract_address: pair(env, env.a, env.b).contract_address };
    // 10% more of each -> 10% more supply
    assert(liq == lp.total_supply() / 11, 'share');
}

#[test]
#[should_panic(expected: 'INSUFFICIENT_B_AMOUNT')]
fn deposit_min_b_enforced() {
    let env = setup();
    add(env, env.a, env.b, 100 * E18, 400 * E18);
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    env.router.add_liquidity(env.a, env.b, 10 * E18, 100 * E18, 0, 50 * E18, alice(), DL);
}

#[test]
fn remove_liquidity_pays_share() {
    let env = setup();
    let (_, _, liq) = add(env, env.a, env.b, 100 * E18, 400 * E18);
    let p = pair(env, env.a, env.b).contract_address;
    cheat_caller_address(p, alice(), CheatSpan::TargetCalls(1));
    IERC20Dispatcher { contract_address: p }.approve(env.router.contract_address, liq);
    let a0 = bal(env.a, bob());
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    let (out_a, out_b) = env.router.remove_liquidity(env.a, env.b, liq, 0, 0, bob(), DL);
    assert(bal(env.a, bob()) - a0 == out_a, 'paid a');
    // everything but the locked minimum comes back (rounded down)
    assert(out_a > 100 * E18 - E18 / 1_000_000_000 && out_a < 100 * E18, 'out a');
    assert(out_b > 400 * E18 - E18 / 1_000_000_000 && out_b < 400 * E18, 'out b');
    assert(IERC20Dispatcher { contract_address: p }.balance_of(alice()) == 0, 'burned');
}

#[test]
#[should_panic(expected: 'INSUFFICIENT_A_AMOUNT')]
fn remove_liquidity_min_enforced() {
    let env = setup();
    let (_, _, liq) = add(env, env.a, env.b, 100 * E18, 400 * E18);
    let p = pair(env, env.a, env.b).contract_address;
    cheat_caller_address(p, alice(), CheatSpan::TargetCalls(1));
    IERC20Dispatcher { contract_address: p }.approve(env.router.contract_address, liq);
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    env.router.remove_liquidity(env.a, env.b, liq, 100 * E18, 0, bob(), DL);
}

#[test]
#[should_panic(expected: 'INSUFFICIENT_LIQUIDITY_MINTED')]
fn tiny_first_deposit_fails() {
    let env = setup();
    add(env, env.a, env.b, 1000, 1000);
}

// ---------- swaps ----------

#[test]
fn swap_exact_in_matches_formula() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 2000 * E18);
    let expected = get_amount_out(10 * E18, 1000 * E18, 2000 * E18, FEE);
    let amounts = swap_in(env, 10 * E18, expected, array![env.a, env.b]);
    assert(*amounts.at(1) == expected, 'amount');
    assert(bal(env.b, bob()) == expected, 'bob got');
    // ~19.75 B for 10 A at 1:2 with 0.25% fee and price impact
    assert(expected > 19_70 * E18 / 100 && expected < 19_80 * E18 / 100, 'range');
    let (ra, rb) = env.router.get_reserves(env.a, env.b);
    assert(ra == 1010 * E18 && rb == 2000 * E18 - expected, 'reserves');
    assert(ra * rb > 1000 * E18 * 2000 * E18, 'k grew');
}

#[test]
fn swap_both_directions() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    swap_in(env, 5 * E18, 0, array![env.a, env.b]);
    let b_got = bal(env.b, bob());
    swap_in(env, 5 * E18, 0, array![env.b, env.a]);
    let a_got = bal(env.a, bob());
    assert(b_got > 0 && a_got > 0, 'both ways');
}

#[test]
fn swap_exact_out() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 2000 * E18);
    let need = get_amount_in(20 * E18, 1000 * E18, 2000 * E18, FEE);
    let a0 = bal(env.a, alice());
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    let amounts = env
        .router
        .swap_tokens_for_exact_tokens(20 * E18, need, array![env.a, env.b].span(), bob(), DL);
    assert(*amounts.at(0) == need, 'in');
    assert(a0 - bal(env.a, alice()) == need, 'paid');
    assert(bal(env.b, bob()) == 20 * E18, 'exact out');
}

#[test]
#[should_panic(expected: 'EXCESSIVE_INPUT_AMOUNT')]
fn swap_exact_out_max_enforced() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 2000 * E18);
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    env
        .router
        .swap_tokens_for_exact_tokens(20 * E18, 10 * E18, array![env.a, env.b].span(), bob(), DL);
}

#[test]
fn multi_hop_route() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    add(env, env.b, env.c, 1000 * E18, 3000 * E18);
    let quote = env.router.get_amounts_out(10 * E18, array![env.a, env.b, env.c].span());
    assert(quote.len() == 3, 'len');
    let back = env.router.get_amounts_in(*quote.at(2), array![env.a, env.b, env.c].span());
    assert(*back.at(0) >= 10 * E18 - 3 && *back.at(0) <= 10 * E18, 'in/out agree');
    let amounts = swap_in(env, 10 * E18, *quote.at(2), array![env.a, env.b, env.c]);
    assert(bal(env.c, bob()) == *amounts.at(2), 'c out');
    assert(bal(env.b, bob()) == 0, 'no b left over');
}

#[test]
#[should_panic(expected: 'INSUFFICIENT_OUTPUT_AMOUNT')]
fn slippage_min_out_enforced() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 2000 * E18);
    swap_in(env, 10 * E18, 20 * E18, array![env.a, env.b]);
}

#[test]
#[should_panic(expected: 'EXPIRED')]
fn deadline_enforced() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 2000 * E18);
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    env.router.swap_exact_tokens_for_tokens(E18, 0, array![env.a, env.b].span(), bob(), T0 - 1);
}

#[test]
#[should_panic(expected: 'PAIR_NOT_FOUND')]
fn swap_without_pair_fails() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 2000 * E18);
    swap_in(env, E18, 0, array![env.a, env.c]);
}

#[test]
#[should_panic(expected: 'INVALID_PATH')]
fn swap_short_path_fails() {
    let env = setup();
    swap_in(env, E18, 0, array![env.a]);
}

// ---------- pair safety ----------

#[test]
#[should_panic(expected: 'K')]
fn pair_swap_must_pay_fee() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    let p = pair(env, env.a, env.b);
    // pay in exactly the no-fee amount: must be rejected
    send(env.a, alice(), p.contract_address, 10 * E18);
    let no_fee_out = 1000 * E18 - 1000 * E18 * 1000 * E18 / (1010 * E18);
    let (t0, _) = sort_tokens(env.a, env.b);
    if t0 == env.a {
        p.swap(0, no_fee_out, bob());
    } else {
        p.swap(no_fee_out, 0, bob());
    }
}

#[test]
#[should_panic(expected: 'INSUFFICIENT_INPUT_AMOUNT')]
fn pair_swap_without_payment_fails() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    pair(env, env.a, env.b).swap(E18, 0, bob());
}

#[test]
#[should_panic(expected: 'INVALID_TO')]
fn pair_swap_to_token_fails() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    let p = pair(env, env.a, env.b);
    send(env.a, alice(), p.contract_address, 10 * E18);
    p.swap(E18, 0, p.token0());
}

#[test]
fn skim_and_sync() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    let p = pair(env, env.a, env.b);
    send(env.a, alice(), p.contract_address, 7 * E18);
    p.skim(bob());
    assert(bal(env.a, bob()) == 7 * E18, 'skimmed');
    send(env.a, alice(), p.contract_address, 5 * E18);
    p.sync();
    let (ra, _) = env.router.get_reserves(env.a, env.b);
    assert(ra == 1005 * E18, 'synced');
}

#[test]
#[should_panic(expected: 'OVERFLOW')]
fn reserves_capped() {
    let env = setup();
    let big = token("BIG");
    // alice holds 1e9 tokens = 1e27 units, below 2^112 (~5.19e33): mint more via a fresh huge token
    let class = declare("QubytTestToken").unwrap().contract_class();
    let mut calldata = array![];
    let n: ByteArray = "HUGE";
    n.serialize(ref calldata);
    n.serialize(ref calldata);
    alice().serialize(ref calldata);
    let huge_amount: u256 = 0x10000000000000000000000000000; // 2^112
    huge_amount.serialize(ref calldata);
    let z: u256 = 0;
    z.serialize(ref calldata);
    let (huge, _) = class.deploy(@calldata).unwrap();
    let p = env.factory.create_pair(big, huge);
    send(big, alice(), p, E18);
    send(huge, alice(), p, huge_amount);
    IQubytPairDispatcher { contract_address: p }.mint(alice());
}

// ---------- protocol fee ----------

#[test]
fn protocol_fee_is_one_sixth() {
    let env = setup();
    start_cheat_caller_address(env.factory.contract_address, owner());
    env.factory.set_fee_to(treasury());
    stop_cheat_caller_address(env.factory.contract_address);
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    let p = pair(env, env.a, env.b);
    assert(p.k_last() == 1000 * E18 * 1000 * E18, 'k_last set');
    // volume: 10 round trips of 100
    for _ in 0..10_u32 {
        swap_in(env, 100 * E18, 0, array![env.a, env.b]);
        let got = bal(env.b, bob());
        send(env.b, bob(), alice(), got);
        swap_in(env, got, 0, array![env.b, env.a]);
        let back = bal(env.a, bob());
        send(env.a, bob(), alice(), back);
    }
    let lp = IERC20Dispatcher { contract_address: p.contract_address };
    assert(lp.balance_of(treasury()) == 0, 'not yet');
    // the fee is collected on the next liquidity event
    add(env, env.a, env.b, E18, E18);
    let fee_lp = lp.balance_of(treasury());
    assert(fee_lp > 0, 'fee minted');
    // treasury's claim vs the LPs' growth: about 1/6 of all fees
    let (ra, rb) = env.router.get_reserves(env.a, env.b);
    let root_k: u256 = (ra * rb).sqrt().into();
    let supply = lp.total_supply();
    let treasury_value = fee_lp * root_k / supply;
    let growth = root_k - 1001 * E18; // pool started at sqrt(k) = 1000, then +1 deposit
    assert(
        treasury_value * 6 > growth * 95 / 100 && treasury_value * 6 < growth * 105 / 100,
        'one sixth',
    );
}

#[test]
fn protocol_fee_off_by_default() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    let p = pair(env, env.a, env.b);
    assert(p.k_last() == 0, 'no k_last');
    swap_in(env, 100 * E18, 0, array![env.a, env.b]);
    add(env, env.a, env.b, E18, E18);
    assert(
        IERC20Dispatcher { contract_address: p.contract_address }.balance_of(treasury()) == 0,
        'no fee',
    );
}

// ---------- test token ----------

#[test]
fn faucet_once_per_day() {
    let env = setup();
    let t = ITestTokenDispatcher { contract_address: env.a };
    cheat_caller_address(env.a, bob(), CheatSpan::TargetCalls(1));
    t.faucet();
    assert(bal(env.a, bob()) == 1000 * E18, 'claimed');
    assert(t.next_claim_at(bob()) == T0 + 86400, 'next');
}

#[test]
#[should_panic(expected: 'FAUCET_COOLDOWN')]
fn faucet_cooldown() {
    let env = setup();
    let t = ITestTokenDispatcher { contract_address: env.a };
    cheat_caller_address(env.a, bob(), CheatSpan::TargetCalls(2));
    t.faucet();
    t.faucet();
}

// ---------- per-pool fees ----------

fn set_pair_fee(env: Env, x: ContractAddress, y: ContractAddress, fee: u32) {
    cheat_caller_address(env.factory.contract_address, owner(), CheatSpan::TargetCalls(1));
    env.factory.set_pair_fee(x, y, fee);
}

#[test]
fn new_pool_gets_default_fee() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    assert(pair(env, env.a, env.b).fee() == FEE, 'default');
    assert(env.factory.default_fee() == FEE, 'factory default');
}

#[test]
fn owner_lowers_pair_fee_and_swaps_get_more() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    let before = env.router.get_amounts_out(10 * E18, array![env.a, env.b].span());
    set_pair_fee(env, env.b, env.a, 400); // 0.04%, below Ekubo's 0.05%
    assert(pair(env, env.a, env.b).fee() == 400, 'set');
    let after = env.router.get_amounts_out(10 * E18, array![env.a, env.b].span());
    assert(*after.at(1) > *before.at(1), 'cheaper');
    assert(*after.at(1) == get_amount_out(10 * E18, 1000 * E18, 1000 * E18, 400), 'formula');
    let amounts = swap_in(env, 10 * E18, *after.at(1), array![env.a, env.b]);
    assert(bal(env.b, bob()) == *amounts.at(1), 'swapped at new fee');
}

#[test]
#[should_panic(expected: 'K')]
fn pair_enforces_its_own_fee() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    set_pair_fee(env, env.a, env.b, 10_000); // 1%
    let p = pair(env, env.a, env.b);
    // ask for what a 0.25% pool would pay: must be refused at 1%
    send(env.a, alice(), p.contract_address, 10 * E18);
    let out = get_amount_out(10 * E18, 1000 * E18, 1000 * E18, FEE);
    let (t0, _) = sort_tokens(env.a, env.b);
    if t0 == env.a {
        p.swap(0, out, bob());
    } else {
        p.swap(out, 0, bob());
    }
}

#[test]
#[should_panic(expected: 'Caller is not the owner')]
fn set_pair_fee_owner_only() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    cheat_caller_address(env.factory.contract_address, alice(), CheatSpan::TargetCalls(1));
    env.factory.set_pair_fee(env.a, env.b, 100);
}

#[test]
#[should_panic(expected: 'INVALID_FEE')]
fn fee_capped_at_one_percent() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    set_pair_fee(env, env.a, env.b, MAX_FEE + 1);
}

#[test]
#[should_panic(expected: 'INVALID_FEE')]
fn fee_never_zero() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    set_pair_fee(env, env.a, env.b, 0);
}

#[test]
#[should_panic(expected: 'ONLY_FACTORY')]
fn pair_set_fee_only_factory() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    pair(env, env.a, env.b).set_fee(1);
}

#[test]
fn default_fee_change_applies_to_new_pools_only() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    cheat_caller_address(env.factory.contract_address, owner(), CheatSpan::TargetCalls(1));
    env.factory.set_default_fee(500);
    add(env, env.b, env.c, 1000 * E18, 1000 * E18);
    assert(pair(env, env.a, env.b).fee() == FEE, 'old pool unchanged');
    assert(pair(env, env.b, env.c).fee() == 500, 'new pool');
}

#[test]
#[should_panic(expected: 'PAIR_NOT_FOUND')]
fn set_fee_on_missing_pair_fails() {
    let env = setup();
    set_pair_fee(env, env.a, env.b, 100);
}

#[test]
fn multi_hop_uses_each_pools_fee() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 1000 * E18);
    add(env, env.b, env.c, 1000 * E18, 1000 * E18);
    set_pair_fee(env, env.b, env.c, 100);
    let amounts = env.router.get_amounts_out(10 * E18, array![env.a, env.b, env.c].span());
    let hop1 = get_amount_out(10 * E18, 1000 * E18, 1000 * E18, FEE);
    let hop2 = get_amount_out(hop1, 1000 * E18, 1000 * E18, 100);
    assert(*amounts.at(1) == hop1 && *amounts.at(2) == hop2, 'per-hop fees');
}

// ---------- zap: add liquidity with one token ----------

#[test]
fn zap_in_with_one_token() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 2000 * E18);
    let p = pair(env, env.a, env.b);
    let lp = IERC20Dispatcher { contract_address: p.contract_address };
    let a0 = bal(env.a, alice());
    let b0 = bal(env.b, alice());
    let lp0 = lp.balance_of(alice());
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    let minted = env.router.zap_in(env.a, env.b, 100 * E18, 0, 0, alice(), DL);
    assert(minted > 0 && lp.balance_of(alice()) - lp0 == minted, 'lp minted');
    // spent (almost) exactly 100 A, received no B back beyond dust
    let spent = a0 - bal(env.a, alice());
    assert(spent <= 100 * E18 && spent > 100 * E18 - E18 / 1000, 'spent ~all A');
    let b_back = bal(env.b, alice()) - b0;
    assert(b_back < E18 / 1000, 'only dust back');
    assert(
        bal(env.a, env.router.contract_address) == 0
            && bal(env.b, env.router.contract_address) == 0,
        'router empty',
    );
    // my share holds the ~51.2 A that wasn't swapped plus the matching B: worth 2x that in A at the
    // new pool price (A got cheaper after the zap's own swap of ~48.8 A, so slightly above 100 A)
    let supply = lp.total_supply();
    let (ra, _) = env.router.get_reserves(env.a, env.b);
    let my_a = minted * ra / supply; // A side of my share
    assert(my_a > 51 * E18 && my_a < 52 * E18, 'fair value');
}

#[test]
#[should_panic(expected: 'INSUFFICIENT_LIQUIDITY_MINTED')]
fn zap_in_liquidity_min_enforced() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 2000 * E18);
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    env.router.zap_in(env.a, env.b, 100 * E18, 0, 1000 * E18, alice(), DL);
}

#[test]
fn zap_in_other_direction() {
    let env = setup();
    add(env, env.a, env.b, 1000 * E18, 2000 * E18);
    cheat_caller_address(env.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    let minted = env.router.zap_in(env.b, env.a, 50 * E18, 0, 0, alice(), DL);
    assert(minted > 0, 'minted');
    assert(
        bal(env.a, env.router.contract_address) == 0
            && bal(env.b, env.router.contract_address) == 0,
        'router empty',
    );
}
