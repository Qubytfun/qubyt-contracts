use openzeppelin_interfaces::erc20::{
    IERC20Dispatcher, IERC20DispatcherTrait, IERC20SafeDispatcher, IERC20SafeDispatcherTrait,
};
use qubyt::interfaces::{IQubytTokenDispatcher, IQubytTokenDispatcherTrait};
use qubyt_dex::capped_token::{
    ICapExemptDispatcher, ICapExemptDispatcherTrait, ICappedTokenDispatcher,
    ICappedTokenDispatcherTrait,
};
use qubyt_dex::launch_pool::{
    IQubytLaunchPoolDispatcher, IQubytLaunchPoolDispatcherTrait, IQubytLaunchPoolSafeDispatcher,
    IQubytLaunchPoolSafeDispatcherTrait,
};
use qubyt_dex::launcher::{
    IQubytDexLauncherDispatcher, IQubytDexLauncherDispatcherTrait, IQubytDexLauncherSafeDispatcher,
    IQubytDexLauncherSafeDispatcherTrait,
};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
    start_cheat_block_number_global, start_cheat_block_timestamp_global,
};
use starknet::ContractAddress;

const E18: u256 = 1_000_000_000_000_000_000;
const T0: u64 = 1_700_000_000;
const SUPPLY: u256 = 1_000_000_000 * E18;
const CREATION_FEE: u256 = E18;
/// starting market cap (virtual quote) and graduation market cap, in STRK
const START: u256 = 4000 * E18;
const GRAD: u256 = 69000 * E18;
const FEE: u32 = 10000; // 1%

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
fn creator() -> ContractAddress {
    addr('creator')
}
fn fee_router() -> ContractAddress {
    addr('fee_router')
}
fn keeper() -> ContractAddress {
    addr('keeper')
}
/// max-wallet exempt from the launcher's constructor list (stand-ins for an aggregator router and a
/// locker)
fn router() -> ContractAddress {
    addr('router')
}
fn locker() -> ContractAddress {
    addr('locker')
}

#[derive(Drop, Copy)]
struct Env {
    strk: ContractAddress,
    l: IQubytDexLauncherDispatcher,
    ls: IQubytDexLauncherSafeDispatcher,
}

fn as_(target: ContractAddress, who: ContractAddress) {
    cheat_caller_address(target, who, CheatSpan::TargetCalls(1));
}

fn bal(t: ContractAddress, who: ContractAddress) -> u256 {
    IERC20Dispatcher { contract_address: t }.balance_of(who)
}

fn supply_of(t: ContractAddress) -> u256 {
    IERC20Dispatcher { contract_address: t }.total_supply()
}

fn send(t: ContractAddress, from: ContractAddress, to: ContractAddress, amount: u256) {
    as_(t, from);
    IERC20Dispatcher { contract_address: t }.transfer(to, amount);
}

fn approve(t: ContractAddress, from: ContractAddress, spender: ContractAddress, amount: u256) {
    as_(t, from);
    IERC20Dispatcher { contract_address: t }.approve(spender, amount);
}

fn setup() -> Env {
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
        owner().into(), pool_class.into(), token_class.into(), strk.into(), fee_router().into(),
        keeper().into(),
    ];
    CREATION_FEE.serialize(ref lc);
    START.serialize(ref lc);
    GRAD.serialize(ref lc);
    // starting max-wallet exemptions (a locker / router stand-in)
    array![router(), locker()].span().serialize(ref lc);
    let (launcher, _) = declare("QubytDexLauncher").unwrap().contract_class().deploy(@lc).unwrap();
    send(strk, alice(), creator(), 100_000 * E18);
    send(strk, alice(), bob(), 100_000 * E18);
    send(strk, alice(), router(), 100_000 * E18);
    send(strk, alice(), locker(), 100_000 * E18);
    approve(strk, creator(), launcher, 1_000_000 * E18);
    Env {
        strk,
        l: IQubytDexLauncherDispatcher { contract_address: launcher },
        ls: IQubytDexLauncherSafeDispatcher { contract_address: launcher },
    }
}

/// creator 50%, holders 30%, burn 20%
fn launch(e: @Env, dev_buy: u256) -> ContractAddress {
    as_((*e.l).contract_address, creator());
    (*e.l)
        .launch(
            "Coin", "COIN", "ipfs://x", *e.strk, FEE, 5000, 3000, 2000, dev_buy, 0, CREATION_FEE,
        )
}

fn pool_of(e: @Env, token: ContractAddress) -> IQubytLaunchPoolDispatcher {
    IQubytLaunchPoolDispatcher { contract_address: (*e.l).get_launch(token).pool }
}

fn buy(e: @Env, who: ContractAddress, token: ContractAddress, amount: u256) -> u256 {
    let pool = pool_of(e, token);
    approve(*e.strk, who, pool.contract_address, amount);
    as_(pool.contract_address, who);
    pool.buy(amount, 0, who)
}

fn sell(e: @Env, who: ContractAddress, token: ContractAddress, amount: u256) -> u256 {
    let pool = pool_of(e, token);
    approve(token, who, pool.contract_address, amount);
    as_(pool.contract_address, who);
    pool.sell(amount, 0, who)
}

#[test]
fn launch_costs_only_the_creation_fee() {
    let e = setup();
    let before = bal(e.strk, creator());
    let token = launch(@e, 0);
    let info = e.l.get_launch(token);
    assert(before - bal(e.strk, creator()) == CREATION_FEE, 'paid more than the fee');
    assert(bal(e.strk, fee_router()) == CREATION_FEE, 'creation fee');
    assert(info.creator == creator() && info.fee == FEE, 'info');
    assert(info.virtual_quote == START && info.grad_mcap == GRAD, 'start/grad');
    // 100% of the supply sits in the pool against the virtual starting market cap
    let pool = pool_of(@e, token);
    let (rq, rt, _) = pool.get_reserves();
    assert(rq == START && rt == SUPPLY, 'reserves');
    assert(bal(token, info.pool) == SUPPLY, 'coins in pool');
    assert(pool.real_quote() == 0, 'no real quote');
    assert(bal(token, e.l.contract_address) == 0, 'launcher holds coins');
    assert(
        IQubytTokenDispatcher { contract_address: token }.is_excluded(info.pool), 'pool excluded',
    );
    assert(e.l.launch_count() == 1 && e.l.launch_at(0) == token, 'index');
}

/// The first buyer pays the same price as on an Ekubo launch: START / SUPPLY per coin.
#[test]
fn price_curve_matches_start_market_cap() {
    let e = setup();
    let token = launch(@e, 0);
    start_cheat_block_timestamp_global(T0 + 600);
    // a tiny buy gets ~ amount * SUPPLY / START coins (less 1% fee)
    let got = buy(@e, bob(), token, E18);
    let ideal = E18 * SUPPLY / START; // 250,000 coins for 1 STRK
    assert(got < ideal && got > ideal * 98 / 100, 'start price');
}

#[test]
fn dev_buy_is_first_trade_any_size() {
    let e = setup();
    let pool_quote = 8000 * E18;
    let token = launch(@e, pool_quote);
    let got = bal(token, creator());
    // 8000 STRK into a 4000 STRK virtual pool: ~2/3 of the supply, far above the 3.33% cap
    assert(got > SUPPLY * 6 / 10, 'big dev buy');
    let info = e.l.get_launch(token);
    let pool = pool_of(@e, token);
    let fee = pool_quote / 100;
    assert(pool.real_quote() == pool_quote - fee, 'quote in pool');
    assert(pool.fees_accrued() == fee, 'fee set aside');
    assert(bal(e.strk, info.pool) == pool_quote, 'pool balance');
}

#[test]
#[feature("safe_dispatcher")]
fn five_percent_fee_launch() {
    let e = setup();
    as_(e.l.contract_address, creator());
    let token = e.l.launch("C", "C", "", e.strk, 50000, 10000, 0, 0, 0, 0, CREATION_FEE);
    start_cheat_block_timestamp_global(T0 + 600);
    buy(@e, bob(), token, 100 * E18);
    assert(pool_of(@e, token).fees_accrued() == 5 * E18, '5% fee');
}

#[test]
#[feature("safe_dispatcher")]
fn dev_buy_slippage_guard() {
    let e = setup();
    as_(e.l.contract_address, creator());
    let r = e
        .ls
        .launch("Coin", "COIN", "", e.strk, FEE, 10000, 0, 0, 100 * E18, SUPPLY, CREATION_FEE);
    assert(r.is_err(), 'no slippage guard');
}

#[test]
#[feature("safe_dispatcher")]
fn max_wallet_holds_forever() {
    let e = setup();
    let token = launch(@e, 0);
    let pool = pool_of(@e, token);
    let safe = IQubytLaunchPoolSafeDispatcher { contract_address: pool.contract_address };
    let cap = SUPPLY * 333 / 10000;
    assert(ICappedTokenDispatcher { contract_address: token }.max_wallet() == cap, 'cap view');
    // 400 STRK buys ~9% of the supply: blocked at launch ...
    approve(e.strk, bob(), pool.contract_address, 400 * E18);
    as_(pool.contract_address, bob());
    assert(safe.buy(400 * E18, 0, bob()).is_err(), 'sniper got through');
    // ... and still blocked a year later
    start_cheat_block_timestamp_global(T0 + 365 * 86400);
    approve(e.strk, bob(), pool.contract_address, 400 * E18);
    as_(pool.contract_address, bob());
    assert(safe.buy(400 * E18, 0, bob()).is_err(), 'cap expired');
    // small buys are fine, up to the cap
    buy(@e, bob(), token, 40 * E18);
    let held = bal(token, bob());
    assert(held > 0 && held <= cap, 'small buy');
    // a second buy that would pass the cap: blocked
    approve(e.strk, bob(), pool.contract_address, 100 * E18);
    as_(pool.contract_address, bob());
    assert(safe.buy(100 * E18, 0, bob()).is_err(), 'second buy over cap');
    // exempt receivers (constructor list) can buy more
    buy(@e, router(), token, 400 * E18);
    assert(bal(token, router()) > cap, 'exempt receiver');
    // wallet-to-wallet transfers are never capped (lock vaults, CEX deposits, multisigs)
    send(token, router(), bob(), cap);
    assert(bal(token, bob()) > cap, 'transfer capped');
    // ... but a wallet above the cap can't BUY more
    approve(e.strk, bob(), pool.contract_address, E18);
    as_(pool.contract_address, bob());
    assert(safe.buy(E18, 0, bob()).is_err(), 'buy above cap');
    // and can always sell and send
    sell(@e, bob(), token, cap / 4);
    send(token, bob(), alice(), cap / 2);
}

/// The creator's dev buy may exceed the cap (once, in the launch tx); after that the creator is
/// capped too.
#[test]
#[feature("safe_dispatcher")]
fn dev_buy_exempt_once_then_creator_capped() {
    let e = setup();
    let token = launch(@e, 400 * E18);
    let cap = SUPPLY * 333 / 10000;
    let dev = bal(token, creator());
    assert(dev > cap, 'dev buy over cap');
    assert(ICappedTokenDispatcher { contract_address: token }.dev_buy_done(), 'dev buy flag');
    let pool = pool_of(@e, token);
    let safe = IQubytLaunchPoolSafeDispatcher { contract_address: pool.contract_address };
    // same block, a second receipt: capped
    approve(e.strk, creator(), pool.contract_address, E18);
    as_(pool.contract_address, creator());
    assert(safe.buy(E18, 0, creator()).is_err(), 'second creator buy');
    // the creator can always sell, and move tokens wallet to wallet (into a lock vault and back out)
    sell(@e, creator(), token, dev / 4);
    send(token, creator(), bob(), dev / 2);
    send(token, bob(), creator(), dev / 2);
    assert(bal(token, bob()) == 0, 'round trip');
    // a launch with no dev buy: the creator is capped like anyone
    start_cheat_block_number_global(1000);
    let t2 = launch(@e, 0);
    start_cheat_block_number_global(1001);
    let p2 = pool_of(@e, t2);
    approve(e.strk, creator(), p2.contract_address, 400 * E18);
    as_(p2.contract_address, creator());
    let s2 = IQubytLaunchPoolSafeDispatcher { contract_address: p2.contract_address };
    assert(s2.buy(400 * E18, 0, creator()).is_err(), 'creator later over cap');
}

/// Adding a max-wallet exemption waits 48h; removing one is immediate.
#[test]
#[feature("safe_dispatcher")]
fn cap_exemptions_are_timelocked() {
    let e = setup();
    let ce = ICapExemptDispatcher { contract_address: e.l.contract_address };
    assert(ce.is_cap_exempt(router()) && ce.is_cap_exempt(locker()), 'constructor list');
    assert(!ce.is_cap_exempt(bob()), 'bob');
    as_(e.ls.contract_address, bob());
    assert(e.ls.propose_cap_exempt(bob(), true).is_err(), 'stranger proposed');
    as_(e.l.contract_address, owner());
    e.l.propose_cap_exempt(bob(), true);
    assert(e.ls.execute_cap_exempt(bob()).is_err(), 'no wait');
    start_cheat_block_timestamp_global(T0 + 2 * 86400);
    e.l.execute_cap_exempt(bob());
    assert(ce.is_cap_exempt(bob()), 'exempt after 48h');
    // removal: immediate
    as_(e.l.contract_address, owner());
    e.l.propose_cap_exempt(router(), false);
    assert(!ce.is_cap_exempt(router()), 'removed');
    // expired proposals can't run
    as_(e.l.contract_address, owner());
    e.l.propose_cap_exempt(alice(), true);
    start_cheat_block_timestamp_global(T0 + 12 * 86400);
    assert(e.ls.execute_cap_exempt(alice()).is_err(), 'expired');
}

/// Sellers can only ever take out real quote that buyers put in.
#[test]
#[feature("safe_dispatcher")]
fn pool_stays_solvent_and_has_no_withdraw() {
    let e = setup();
    let token = launch(@e, 0);
    start_cheat_block_timestamp_global(T0 + 600);
    let pool = pool_of(@e, token);
    // big volume goes through max-wallet exempt accounts (router / locker stand-ins)
    let a = buy(@e, router(), token, 3000 * E18);
    let b = buy(@e, locker(), token, 2000 * E18);
    // everyone sells everything back
    sell(@e, router(), token, a);
    sell(@e, locker(), token, b);
    let (rq, rt, _) = pool.get_reserves();
    assert(rq >= START, 'below virtual');
    assert(rt == SUPPLY, 'coins back');
    // the pool still holds every real quote it owes plus the fees
    assert(bal(e.strk, pool.contract_address) == pool.real_quote() + pool.fees_accrued(), 'books');
    // only the launcher can take fees or add liquidity
    let safe = IQubytLaunchPoolSafeDispatcher { contract_address: pool.contract_address };
    as_(pool.contract_address, creator());
    assert(safe.collect().is_err(), 'creator collected');
    // selling more coins than exist in circulation is impossible (nobody holds them)
    as_(pool.contract_address, bob());
    assert(safe.sell(1, 0, bob()).is_err(), 'sold nothing');
}

#[test]
#[feature("safe_dispatcher")]
fn launch_rejects_bad_params() {
    let e = setup();
    let ls = e.ls;
    as_(ls.contract_address, creator());
    assert(
        ls.launch("C", "C", "", e.strk, 9999, 10000, 0, 0, 0, 0, CREATION_FEE).is_err(), 'fee low',
    );
    as_(ls.contract_address, creator());
    assert(
        ls.launch("C", "C", "", e.strk, 60000, 10000, 0, 0, 0, 0, CREATION_FEE).is_err(),
        'fee high',
    );
    as_(ls.contract_address, creator());
    assert(
        ls.launch("C", "C", "", e.strk, 15000, 10000, 0, 0, 0, 0, CREATION_FEE).is_err(),
        'fee whole %',
    );
    as_(ls.contract_address, creator());
    assert(ls.launch("C", "C", "", e.strk, FEE, 5000, 0, 0, 0, 0, CREATION_FEE).is_err(), 'split');
    as_(ls.contract_address, creator());
    assert(
        ls.launch("C", "C", "", addr('nope'), FEE, 10000, 0, 0, 0, 0, CREATION_FEE).is_err(),
        'quote',
    );
    as_(ls.contract_address, creator());
    assert(
        ls.launch("C", "C", "", e.strk, FEE, 10000, 0, 0, 0, 0, 0).is_err(), 'creation fee bound',
    );
    as_(ls.contract_address, creator());
    assert(ls.set_protocol_bps(0).is_err(), 'admin');
    as_(ls.contract_address, owner());
    assert(ls.set_protocol_bps(5001).is_err(), 'protocol cap');
    as_(ls.contract_address, owner());
    assert(ls.set_quote(e.strk, true, GRAD, GRAD).is_err(), 'grad above start');
    as_(ls.contract_address, owner());
    ls.set_paused(true).unwrap();
    as_(ls.contract_address, creator());
    assert(
        ls.launch("C", "C", "", e.strk, FEE, 10000, 0, 0, 0, 0, CREATION_FEE).is_err(), 'paused',
    );
}

/// Before graduation: 40% Qubyt, 60% creator side (creator 50 / holders 30 / burn 20 of it).
#[test]
fn collect_fees_40_us_60_creator_side() {
    let e = setup();
    let token = launch(@e, 0);
    start_cheat_block_timestamp_global(T0 + 600);
    let got = buy(@e, router(), token, 3000 * E18); // ~40% of the supply: exempt account
    sell(@e, router(), token, got / 2);
    let pool = pool_of(@e, token);
    let pending = e.l.pending_fees(token);
    assert(pending > 0 && pending == pool.fees_accrued(), 'pending');
    let real_before = pool.real_quote();
    let total = e.l.collect_fees(token);
    assert(total == pending, 'total');
    assert(pool.fees_accrued() == 0, 'not taken');
    assert(pool.real_quote() == real_before, 'liquidity touched');
    let us = bal(e.strk, fee_router()) - CREATION_FEE;
    assert(us == total * 4000 / 10000, 'qubyt 40%');
    let side = total - us;
    let (owed, owed_t) = e.l.creator_fees_owed(token, creator());
    assert(owed == side * 5000 / 10000 && owed_t == 0, 'creator');
    assert(e.l.burn_bucket(token) == side * 2000 / 10000, 'burn bucket');
    assert(bal(e.strk, token) == side - owed - e.l.burn_bucket(token), 'holders');
    // creator pulls
    let cb = bal(e.strk, creator());
    e.l.claim_creator_fees(token, creator());
    assert(bal(e.strk, creator()) - cb == owed, 'claim');
    // nothing new: no-op
    assert(e.l.collect_fees(token) == 0, 'double collect');
}

/// After graduation: 40% Qubyt, 20% into the pool's liquidity, 40% creator side.
#[test]
fn graduation_adds_20_percent_to_liquidity() {
    let e = setup();
    let token = launch(@e, 0);
    start_cheat_block_timestamp_global(T0 + 600);
    // market cap 69k from a 4k start: price x17.25 => quote reserve x ~4.15
    let got = buy(@e, router(), token, 13000 * E18); // exempt account
    assert(!e.l.poke_graduation(token), 'graduated at once');
    start_cheat_block_timestamp_global(T0 + 1199);
    assert(!e.l.poke_graduation(token), 'too early');
    start_cheat_block_timestamp_global(T0 + 1200);
    assert(e.l.poke_graduation(token), 'not graduated');
    sell(@e, router(), token, got / 3);
    let pool = pool_of(@e, token);
    let real_before = pool.real_quote();
    let router_before = bal(e.strk, fee_router());
    let total = e.l.collect_fees(token);
    let to_liq = total * 2000 / 10000;
    assert(pool.real_quote() == real_before + to_liq, 'liquidity added');
    assert(e.l.graduation(token).liquidity_added == to_liq, 'grad state');
    assert(bal(e.strk, fee_router()) - router_before == total * 4000 / 10000, 'qubyt 40%');
    let (owed, _) = e.l.creator_fees_owed(token, creator());
    let side = total - total * 4000 / 10000 - to_liq;
    assert(owed == side * 5000 / 10000, 'creator side 40%');
    // graduation is sticky
    sell(@e, router(), token, bal(token, router()));
    assert(e.l.is_graduated(token), 'lost graduation');
}

#[test]
#[feature("safe_dispatcher")]
fn keeper_burns_the_burn_bucket() {
    let e = setup();
    let token = launch(@e, 0);
    start_cheat_block_timestamp_global(T0 + 600);
    let got = buy(@e, router(), token, 3000 * E18); // ~40% of the supply: exempt account
    sell(@e, router(), token, got / 2);
    e.l.collect_fees(token);
    let bb = e.l.burn_bucket(token);
    assert(bb > 0, 'bucket');
    as_(e.ls.contract_address, bob());
    assert(e.ls.buyback_and_burn(token, bb, 0).is_err(), 'not keeper');
    let expect = pool_of(@e, token).quote_buy(bb);
    as_(e.ls.contract_address, keeper());
    assert(e.ls.buyback_and_burn(token, bb, expect + 1).is_err(), 'min out');
    let s = supply_of(token);
    as_(e.l.contract_address, keeper());
    let out = e.l.buyback_and_burn(token, bb, expect);
    assert(out == expect, 'bought');
    assert(s - supply_of(token) == out, 'burned');
    assert(e.l.total_burned(token) == out && e.l.burn_bucket(token) == 0, 'counts');
}

#[test]
#[feature("safe_dispatcher")]
fn creator_handover_and_protected_exclusions() {
    let e = setup();
    let token = launch(@e, 0);
    as_(e.ls.contract_address, bob());
    assert(e.ls.set_creator(token, bob()).is_err(), 'stranger');
    as_(e.l.contract_address, creator());
    e.l.set_creator(token, bob());
    assert(e.l.get_launch(token).creator == bob(), 'creator');
    assert(IQubytTokenDispatcher { contract_address: token }.creator() == bob(), 'token creator');
    let pool = e.l.get_launch(token).pool;
    as_(e.ls.contract_address, owner());
    assert(e.ls.propose_reward_exclusion(token, pool, false).is_err(), 'pool protected');
}
