use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt_dex::factory::{IQubytFactoryDispatcher, IQubytFactoryDispatcherTrait};
use qubyt_dex::farm::{IQubytFarmDispatcher, IQubytFarmDispatcherTrait};
use qubyt_dex::locker::{IQubytLpLockerDispatcher, IQubytLpLockerDispatcherTrait, MAX_LOCK_SECONDS};
use qubyt_dex::pair::{IQubytPairDispatcher, IQubytPairDispatcherTrait};
use qubyt_dex::router::{IQubytRouterDispatcher, IQubytRouterDispatcherTrait};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
    start_cheat_block_timestamp_global,
};
use starknet::ContractAddress;

const E18: u256 = 1_000_000_000_000_000_000;
const T0: u64 = 1_700_000_000;
const DAY: u64 = 86400;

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
fn carol() -> ContractAddress {
    addr('carol')
}

fn token(name: ByteArray, holder: ContractAddress) -> ContractAddress {
    let class = declare("QubytTestToken").unwrap().contract_class();
    let mut c = array![];
    name.serialize(ref c);
    name.serialize(ref c);
    holder.serialize(ref c);
    (1_000_000_000 * E18).serialize(ref c);
    (1000 * E18).serialize(ref c);
    let (t, _) = class.deploy(@c).unwrap();
    t
}

fn erc(t: ContractAddress) -> IERC20Dispatcher {
    IERC20Dispatcher { contract_address: t }
}

fn approve(t: ContractAddress, from: ContractAddress, spender: ContractAddress, amount: u256) {
    cheat_caller_address(t, from, CheatSpan::TargetCalls(1));
    erc(t).approve(spender, amount);
}

fn send(t: ContractAddress, from: ContractAddress, to: ContractAddress, amount: u256) {
    cheat_caller_address(t, from, CheatSpan::TargetCalls(1));
    erc(t).transfer(to, amount);
}

#[derive(Drop, Copy)]
struct Dex {
    factory: IQubytFactoryDispatcher,
    router: IQubytRouterDispatcher,
    a: ContractAddress,
    b: ContractAddress,
}

fn dex() -> Dex {
    start_cheat_block_timestamp_global(T0);
    let pair_class = *declare("QubytPair").unwrap().contract_class().class_hash;
    let (factory, _) = declare("QubytFactory")
        .unwrap()
        .contract_class()
        .deploy(@array![owner().into(), pair_class.into(), 0, 2500])
        .unwrap();
    let (router, _) = declare("QubytRouter")
        .unwrap()
        .contract_class()
        .deploy(@array![factory.into()])
        .unwrap();
    let a = token("AAA", alice());
    let b = token("BBB", alice());
    approve(a, alice(), router, 1_000_000_000 * E18);
    approve(b, alice(), router, 1_000_000_000 * E18);
    Dex {
        factory: IQubytFactoryDispatcher { contract_address: factory },
        router: IQubytRouterDispatcher { contract_address: router },
        a,
        b,
    }
}

/// alice adds liquidity; returns (pair, alice's LP)
fn pool(d: Dex) -> (ContractAddress, u256) {
    cheat_caller_address(d.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    let (_, _, liq) = d
        .router
        .add_liquidity(d.a, d.b, 1000 * E18, 1000 * E18, 0, 0, alice(), T0 + 600);
    (d.factory.get_pair(d.a, d.b), liq)
}

fn locker_for(factory: ContractAddress) -> IQubytLpLockerDispatcher {
    let (l, _) = declare("QubytLpLocker")
        .unwrap()
        .contract_class()
        .deploy(@array![factory.into()])
        .unwrap();
    IQubytLpLockerDispatcher { contract_address: l }
}

fn lock_lp(
    l: IQubytLpLockerDispatcher,
    lp: ContractAddress,
    who: ContractAddress,
    amount: u256,
    until: u64,
) -> u64 {
    approve(lp, who, l.contract_address, amount);
    cheat_caller_address(l.contract_address, who, CheatSpan::TargetCalls(1));
    l.lock(lp, amount, until, true)
}

// ---------- create pool with a chosen fee ----------

#[test]
fn create_pool_with_chosen_fee() {
    let d = dex();
    let p = d.factory.create_pair_with_fee(d.a, d.b, 500);
    assert(IQubytPairDispatcher { contract_address: p }.fee() == 500, 'fee');
    cheat_caller_address(d.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    d.router.add_liquidity(d.a, d.b, 1000 * E18, 1000 * E18, 0, 0, alice(), T0 + 600);
    assert(IQubytPairDispatcher { contract_address: p }.fee() == 500, 'kept after deposit');
}

#[test]
#[should_panic(expected: 'INVALID_FEE')]
fn create_pool_fee_over_cap_fails() {
    let d = dex();
    d.factory.create_pair_with_fee(d.a, d.b, 10_001);
}

#[test]
#[should_panic(expected: 'PAIR_EXISTS')]
fn create_pool_twice_fails() {
    let d = dex();
    d.factory.create_pair_with_fee(d.a, d.b, 500);
    d.factory.create_pair_with_fee(d.b, d.a, 100);
}

// ---------- locker ----------

#[test]
fn lock_and_withdraw_after_unlock() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + 30 * DAY);
    assert(id == 0 && l.lock_count() == 1, 'id');
    let lk = l.get_lock(id);
    assert(
        lk.owner == alice() && lk.amount == liq && lk.unlock_at == T0 + 30 * DAY && lk.token == lp,
        'lock',
    );
    assert(l.total_locked(lp) == liq, 'total');
    assert(erc(lp).balance_of(alice()) == 0, 'moved');
    assert(l.token_lock_count(lp) == 1 && l.token_lock_at(lp, 0) == id, 'token index');
    assert(l.owner_lock_count(alice()) == 1 && l.owner_lock_at(alice(), 0) == id, 'owner index');
    start_cheat_block_timestamp_global(T0 + 30 * DAY);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.withdraw(id, liq / 4);
    assert(erc(lp).balance_of(alice()) == liq / 4, 'partial');
    assert(l.get_lock(id).amount == liq - liq / 4, 'remaining');
    assert(l.total_locked(lp) == liq - liq / 4, 'total after');
}

#[test]
#[should_panic(expected: 'STILL_LOCKED')]
fn cannot_withdraw_early() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + 30 * DAY);
    start_cheat_block_timestamp_global(T0 + 30 * DAY - 1);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.withdraw(id, 1);
}

#[test]
#[should_panic(expected: 'NOT_LOCK_OWNER')]
fn only_owner_withdraws() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + DAY);
    start_cheat_block_timestamp_global(T0 + 2 * DAY);
    cheat_caller_address(l.contract_address, bob(), CheatSpan::TargetCalls(1));
    l.withdraw(id, 1);
}

#[test]
fn extend_increase_transfer() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq / 2, T0 + DAY);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.extend(id, T0 + 90 * DAY);
    approve(lp, alice(), l.contract_address, liq / 2);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.increase(id, liq / 2);
    assert(l.get_lock(id).amount == liq / 2 + liq / 2, 'increased');
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.transfer_lock(id, bob());
    assert(l.get_lock(id).owner == bob(), 'new owner');
    assert(l.owner_lock_count(bob()) == 1, 'bob index');
    start_cheat_block_timestamp_global(T0 + 90 * DAY);
    let amt = l.get_lock(id).amount;
    cheat_caller_address(l.contract_address, bob(), CheatSpan::TargetCalls(1));
    l.withdraw(id, amt);
    assert(erc(lp).balance_of(bob()) == amt, 'bob withdrew');
}

#[test]
#[should_panic(expected: 'ONLY_LATER')]
fn extend_never_shortens() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + 30 * DAY);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.extend(id, T0 + 10 * DAY);
}

#[test]
#[should_panic(expected: 'UNLOCK_IN_PAST')]
fn lock_in_past_fails() {
    let d = dex();
    let (lp, liq) = pool(d);
    lock_lp(locker_for(d.factory.contract_address), lp, alice(), liq, T0);
}

#[test]
#[should_panic(expected: 'LOCK_TOO_LONG')]
fn lock_too_long_fails() {
    let d = dex();
    let (lp, liq) = pool(d);
    lock_lp(locker_for(d.factory.contract_address), lp, alice(), liq, T0 + MAX_LOCK_SECONDS + 1);
}

#[test]
#[should_panic(expected: 'NOT_LOCK_OWNER')]
fn old_owner_loses_control_after_transfer() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + DAY);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.transfer_lock(id, bob());
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.extend(id, T0 + 5 * DAY);
}

#[test]
fn locked_lp_still_earns_swap_fees() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + DAY);
    // trading volume through the pool
    let path = array![d.a, d.b].span();
    let rev = array![d.b, d.a].span();
    for _ in 0..5_u32 {
        cheat_caller_address(d.router.contract_address, alice(), CheatSpan::TargetCalls(1));
        let out = d.router.swap_exact_tokens_for_tokens(100 * E18, 0, path, alice(), T0 + 600);
        cheat_caller_address(d.router.contract_address, alice(), CheatSpan::TargetCalls(1));
        d.router.swap_exact_tokens_for_tokens(*out.at(1), 0, rev, alice(), T0 + 600);
    }
    start_cheat_block_timestamp_global(T0 + DAY);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.withdraw(id, liq);
    approve(lp, alice(), d.router.contract_address, liq);
    cheat_caller_address(d.router.contract_address, alice(), CheatSpan::TargetCalls(1));
    let (out_a, out_b) = d.router.remove_liquidity(d.a, d.b, liq, 0, 0, carol(), T0 + DAY + 600);
    // deposited 1000 + 1000 (minus the 1000-wei minimum): fees make it worth more now
    assert(out_a + out_b > 2000 * E18, 'earned fees while locked');
}

// ---------- farm ----------

fn farm(staking: ContractAddress, reward: ContractAddress) -> IQubytFarmDispatcher {
    let (f, _) = declare("QubytFarm")
        .unwrap()
        .contract_class()
        .deploy(@array![owner().into(), staking.into(), reward.into(), (7 * DAY).into()])
        .unwrap();
    IQubytFarmDispatcher { contract_address: f }
}

fn fund(f: IQubytFarmDispatcher, reward_token: ContractAddress, amount: u256) {
    send(reward_token, alice(), owner(), amount);
    approve(reward_token, owner(), f.contract_address, amount);
    cheat_caller_address(f.contract_address, owner(), CheatSpan::TargetCalls(1));
    f.notify_reward_amount(amount);
}

fn stake(f: IQubytFarmDispatcher, lp: ContractAddress, who: ContractAddress, amount: u256) {
    approve(lp, who, f.contract_address, amount);
    cheat_caller_address(f.contract_address, who, CheatSpan::TargetCalls(1));
    f.stake(amount);
}

#[test]
fn farm_pays_rewards_pro_rata() {
    let d = dex();
    let (lp, liq) = pool(d);
    let rw = token("RWD", alice());
    let f = farm(lp, rw);
    // bob gets a quarter of alice's LP
    send(lp, alice(), bob(), liq / 4);
    fund(f, rw, 7000 * E18); // 1000 / day for 7 days
    stake(f, lp, alice(), liq / 4 * 3);
    stake(f, lp, bob(), liq / 4);
    start_cheat_block_timestamp_global(T0 + DAY);
    let ea = f.earned(alice());
    let eb = f.earned(bob());
    assert(ea + eb <= 1000 * E18 && ea + eb > 999 * E18, 'one day of rewards');
    assert(ea > eb * 29 / 10 && ea < eb * 31 / 10, '3:1 split');
    cheat_caller_address(f.contract_address, bob(), CheatSpan::TargetCalls(1));
    f.get_reward();
    assert(erc(rw).balance_of(bob()) == eb, 'bob paid');
    assert(f.earned(bob()) == 0, 'reset');
}

#[test]
fn farm_rewards_stop_at_period_end_and_exit_returns_lp() {
    let d = dex();
    let (lp, liq) = pool(d);
    let rw = token("RWD", alice());
    let f = farm(lp, rw);
    fund(f, rw, 7000 * E18);
    stake(f, lp, alice(), liq);
    start_cheat_block_timestamp_global(T0 + 30 * DAY);
    let total = f.earned(alice());
    assert(total <= 7000 * E18 && total > 6999 * E18, 'all rewards, no more');
    let rw_before = erc(rw).balance_of(alice());
    cheat_caller_address(f.contract_address, alice(), CheatSpan::TargetCalls(1));
    f.exit();
    assert(erc(lp).balance_of(alice()) == liq, 'lp back');
    assert(erc(rw).balance_of(alice()) - rw_before == total, 'rewards paid');
    assert(f.total_staked() == 0, 'empty');
}

#[test]
fn farm_late_staker_only_earns_after_joining() {
    let d = dex();
    let (lp, liq) = pool(d);
    let rw = token("RWD", alice());
    let f = farm(lp, rw);
    fund(f, rw, 7000 * E18);
    stake(f, lp, alice(), liq / 2);
    start_cheat_block_timestamp_global(T0 + DAY);
    send(lp, alice(), bob(), liq / 2);
    stake(f, lp, bob(), liq / 2);
    start_cheat_block_timestamp_global(T0 + 2 * DAY);
    let ea = f.earned(alice());
    let eb = f.earned(bob());
    // day 1: alice alone (1000); day 2: split 500/500
    assert(ea > 1499 * E18 && ea <= 1500 * E18, 'alice');
    assert(eb > 499 * E18 && eb <= 500 * E18, 'bob');
}

#[test]
#[should_panic(expected: 'Caller is not the owner')]
fn farm_only_owner_funds() {
    let d = dex();
    let (lp, _) = pool(d);
    let rw = token("RWD", alice());
    let f = farm(lp, rw);
    approve(rw, alice(), f.contract_address, E18);
    cheat_caller_address(f.contract_address, alice(), CheatSpan::TargetCalls(1));
    f.notify_reward_amount(E18);
}

#[test]
#[should_panic(expected: 'PROTECTED_TOKEN')]
fn farm_owner_cannot_take_staked_lp() {
    let d = dex();
    let (lp, liq) = pool(d);
    let rw = token("RWD", alice());
    let f = farm(lp, rw);
    stake(f, lp, alice(), liq);
    cheat_caller_address(f.contract_address, owner(), CheatSpan::TargetCalls(1));
    f.recover_erc20(lp, liq);
}

#[test]
#[should_panic(expected: 'PROTECTED_TOKEN')]
fn farm_owner_cannot_take_rewards() {
    let d = dex();
    let (lp, _) = pool(d);
    let rw = token("RWD", alice());
    let f = farm(lp, rw);
    fund(f, rw, 7000 * E18);
    cheat_caller_address(f.contract_address, owner(), CheatSpan::TargetCalls(1));
    f.recover_erc20(rw, E18);
}

#[test]
#[should_panic(expected: 'MORE_THAN_STAKED')]
fn farm_cannot_withdraw_more_than_staked() {
    let d = dex();
    let (lp, liq) = pool(d);
    let rw = token("RWD", alice());
    let f = farm(lp, rw);
    stake(f, lp, alice(), liq / 2);
    cheat_caller_address(f.contract_address, alice(), CheatSpan::TargetCalls(1));
    f.withdraw(liq);
}

#[test]
fn farm_top_up_rolls_leftover_into_new_period() {
    let d = dex();
    let (lp, liq) = pool(d);
    let rw = token("RWD", alice());
    let f = farm(lp, rw);
    fund(f, rw, 7000 * E18);
    stake(f, lp, alice(), liq);
    start_cheat_block_timestamp_global(T0 + 3 * DAY + DAY / 2);
    fund(f, rw, 3500 * E18); // leftover 3500 + 3500 new over a fresh 7 days
    assert(f.period_finish() == T0 + 3 * DAY + DAY / 2 + 7 * DAY, 'new finish');
    start_cheat_block_timestamp_global(T0 + 30 * DAY);
    let total = f.earned(alice());
    assert(total > 10499 * E18 && total <= 10500 * E18, 'all 10500 paid over time');
}

// ---------- locker: split + fees while locked ----------

fn churn(d: Dex, rounds: u32) {
    let path = array![d.a, d.b].span();
    let rev = array![d.b, d.a].span();
    for _ in 0..rounds {
        cheat_caller_address(d.router.contract_address, alice(), CheatSpan::TargetCalls(1));
        let out = d.router.swap_exact_tokens_for_tokens(100 * E18, 0, path, alice(), T0 + 600);
        cheat_caller_address(d.router.contract_address, alice(), CheatSpan::TargetCalls(1));
        d.router.swap_exact_tokens_for_tokens(*out.at(1), 0, rev, alice(), T0 + 600);
    }
}

fn lp_value(d: Dex, lp: ContractAddress, liq: u256) -> u256 {
    // value in "sqrt(k) units": liq * sqrt(r0 r1) / supply
    let (r0, r1, _) = IQubytPairDispatcher { contract_address: lp }.get_reserves();
    let root: u256 = core::num::traits::Sqrt::sqrt(r0 * r1).into();
    liq * root / erc(lp).total_supply()
}

#[test]
fn split_lock() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + 30 * DAY);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    let id2 = l.split(id, liq / 3);
    assert(l.get_lock(id).amount == liq - liq / 3, 'old');
    let n = l.get_lock(id2);
    assert(
        n.amount == liq / 3 && n.owner == alice() && n.unlock_at == T0 + 30 * DAY && n.token == lp,
        'new',
    );
    assert(l.total_locked(lp) == liq, 'total unchanged');
    assert(l.token_lock_count(lp) == 2 && l.owner_lock_count(alice()) == 2, 'indexed');
}

#[test]
fn claim_fees_while_locked_keeps_principal() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + 365 * DAY);
    let locked_value = lp_value(d, lp, liq);
    assert(l.claimable_fees(id) == 0, 'nothing yet');
    churn(d, 10);
    let claimable = l.claimable_fees(id);
    assert(claimable > 0, 'fees accrued');
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    let got = l.claim_fees(id);
    assert(got == claimable, 'paid what was shown');
    assert(erc(lp).balance_of(alice()) == got, 'alice got fee LP');
    let left = l.get_lock(id).amount;
    assert(left == liq - got, 'principal stays');
    // the LP left in the lock is still worth at least what was locked (rounding favours the lock,
    // by dust)
    let v = lp_value(d, lp, left);
    assert(
        v >= locked_value - 1 && v <= locked_value + locked_value / 1_000_000_000_000_000,
        'principal value kept',
    );
    // claiming again right away: nothing
    assert(l.claimable_fees(id) == 0, 'settled');
}

#[test]
#[should_panic(expected: 'NO_FEES')]
fn claim_fees_without_trades_fails() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + DAY);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.claim_fees(id);
}

#[test]
#[should_panic(expected: 'NOT_LOCK_OWNER')]
fn only_owner_claims_fees() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq, T0 + DAY);
    churn(d, 3);
    cheat_caller_address(l.contract_address, bob(), CheatSpan::TargetCalls(1));
    l.claim_fees(id);
}

#[test]
fn plain_token_lock_has_no_fee_tracking() {
    let d = dex();
    let l = locker_for(d.factory.contract_address);
    approve(d.a, alice(), l.contract_address, 50 * E18);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    let id = l.lock(d.a, 50 * E18, T0 + DAY, false);
    assert(l.get_lock(id).value_per_lp == 0, 'no tracking');
    assert(l.claimable_fees(id) == 0, 'no fees');
}

#[test]
#[should_panic(expected: 'NOT_QUBYT_LP')]
fn foreign_pair_rejected_as_qubyt_lp() {
    let d = dex();
    let (lp, liq) = pool(d);
    // a locker wired to a different factory doesn't recognise this pair
    let other = dex();
    let l = locker_for(other.factory.contract_address);
    lock_lp(l, lp, alice(), liq, T0 + DAY);
}

#[test]
fn increase_keeps_earned_fees_claimable() {
    let d = dex();
    let (lp, liq) = pool(d);
    let l = locker_for(d.factory.contract_address);
    let id = lock_lp(l, lp, alice(), liq / 2, T0 + DAY);
    churn(d, 10);
    let before = l.claimable_fees(id);
    approve(lp, alice(), l.contract_address, liq / 2);
    cheat_caller_address(l.contract_address, alice(), CheatSpan::TargetCalls(1));
    l.increase(id, liq / 2);
    let after = l.claimable_fees(id);
    // the added half brings no fees of its own; the earned ones stay (within rounding)
    let dust = before / 1_000_000_000 + 1000;
    assert(after + dust >= before && after <= before + dust, 'fees kept');
}
