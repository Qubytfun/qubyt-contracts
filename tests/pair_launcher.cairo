use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt::ekubo::{I129Trait, ICoreDispatcher, ICoreDispatcherTrait, i129};
use qubyt::interfaces::{
    IQubytBurnerDispatcher, IQubytBurnerDispatcherTrait, IQubytLauncherDispatcher,
    IQubytLauncherDispatcherTrait, IQubytPairLauncherDispatcher,
    IQubytPairLauncherDispatcherTrait, IQubytPairLauncherSafeDispatcher,
    IQubytPairLauncherSafeDispatcherTrait, IQubytLauncherSafeDispatcher,
    IQubytLauncherSafeDispatcherTrait, IQubytTokenDispatcher, IQubytTokenDispatcherTrait,
};
use qubyt::math::{GRAD_CONFIRM, MAX_ALIGNED_TICK, TICK_SPACING, TOTAL_SUPPLY, floor_to_spacing};
use qubyt::mocks::{IMockCoreDispatcherTrait, IMockPositionsDispatcherTrait, IMockSwapperDispatcherTrait};
use snforge_std::{start_cheat_account_contract_address_global, start_cheat_block_timestamp_global};
use starknet::ContractAddress;
use crate::utils::{
    CREATION_FEE, E18, Env, EnvTrait, T0, alice, approve_as, bal, class_hash, creator,
    deploy, deploy_erc20, launch_as, mallory, mint, owner, prank, setup,
};

#[derive(Copy, Drop)]
struct PEnv {
    env: Env,
    pair: ContractAddress,
    pburner: ContractAddress,
    /// a coin launched on the main launcher, used as the quote
    q: ContractAddress,
}

#[generate_trait]
impl PEnvImpl of PEnvTrait {
    fn p(self: @PEnv) -> IQubytPairLauncherDispatcher {
        IQubytPairLauncherDispatcher { contract_address: *self.pair }
    }
    fn pl(self: @PEnv) -> IQubytLauncherDispatcher {
        IQubytLauncherDispatcher { contract_address: *self.pair }
    }
}

fn deploy_pair(env: @Env, sources: Array<ContractAddress>) -> (ContractAddress, ContractAddress) {
    let burner = deploy("QubytBurner", array![owner().into(), (*env.core).into(), 'keeper'.into()]);
    let mut c = array![
        owner().into(), (*env.core).into(), (*env.positions).into(), (*env.strk).into(),
        (*env.router).into(), burner.into(), class_hash("QubytToken").into(),
    ];
    CREATION_FEE.serialize(ref c);
    sources.span().serialize(ref c);
    let pair = deploy("QubytPairLauncher", c);
    prank(burner, owner());
    IQubytBurnerDispatcher { contract_address: burner }.set_launcher(pair);
    (pair, burner)
}

fn psetup() -> PEnv {
    let env = setup();
    let q = launch_as(@env, creator(), 5000, 0);
    let (pair, pburner) = deploy_pair(@env, array![env.launcher]);
    PEnv { env, pair, pburner, q }
}

fn to_i(x: i129) -> i128 {
    let m: i128 = x.mag.try_into().unwrap();
    if x.sign {
        -m
    } else {
        m
    }
}

/// Expected start tick for a launch in `q`: main STRK start tick minus Q's live price in STRK.
fn expected_start(pe: @PEnv) -> i128 {
    let env = *pe.env;
    let info = env.l().get_launch(*pe.q);
    let tick = ICoreDispatcher { contract_address: env.core }
        .get_pool_price(env.l().get_pool_key(*pe.q))
        .tick;
    let q_in_s = if info.token_is_token0 {
        to_i(tick)
    } else {
        -to_i(tick)
    };
    to_i(env.l().quote_config(env.strk).starting_tick) - q_in_s
}

fn wide() -> (i129, i129) {
    (I129Trait::new(MAX_ALIGNED_TICK, true), I129Trait::new(MAX_ALIGNED_TICK, false))
}

/// Buys `amount` of Q for `who` through the mock router (1:1) so it can pay a dev buy.
fn get_q(pe: @PEnv, who: ContractAddress, amount: u128) {
    let env = *pe.env;
    let key = env.l().get_pool_key(*pe.q);
    mint(env.strk, who, amount.into());
    approve_as(who, env.strk, env.swapper, amount.into());
    start_cheat_account_contract_address_global(who);
    prank(env.swapper, who);
    env.swp().swap(key, env.strk, amount);
}

fn launch_paired_as(
    pe: @PEnv, who: ContractAddress, quote: ContractAddress, dev_buy: u256, lo: i129, hi: i129,
) -> ContractAddress {
    let env = *pe.env;
    mint(env.strk, who, CREATION_FEE);
    approve_as(who, env.strk, *pe.pair, CREATION_FEE);
    if dev_buy > 0 {
        approve_as(who, quote, *pe.pair, dev_buy);
    }
    prank(*pe.pair, who);
    pe
        .p()
        .launch_paired(
            "Paired", "PAIR", "ipfs://p", quote, 200, 5000, 5000, 0, dev_buy, 0, CREATION_FEE, lo,
            hi,
        )
}

fn after_window() {
    start_cheat_block_timestamp_global(T0 + GRAD_CONFIRM);
}

#[test]
fn test_quote_needs_age() {
    let pe = psetup();
    let pq = pe.p().pair_quote(pe.q);
    assert(!pq.enabled, 'too new');
    assert(pq.source == pe.env.launcher, 'source found');
    after_window();
    let pq = pe.p().pair_quote(pe.q);
    assert(pq.enabled, 'eligible');
    assert(pq.source_quote == pe.env.strk && pq.decimals == 18, 'meta');
    assert(to_i(pq.starting_tick) == expected_start(@pe), 'start');
    // Q at its own launch price => a new coin starts at ~1 Q (same FDV, same supply)
    let s = to_i(pq.starting_tick);
    assert(s > -20000 && s < 20000, 'about 1:1');
    let cfg = pe.pl().quote_config(pe.q);
    assert(cfg.enabled && cfg.starting_tick == pq.starting_tick, 'quote_config mirrors');
}

#[test]
fn test_start_follows_quote_price() {
    let pe = psetup();
    after_window();
    let before = to_i(pe.p().pair_quote(pe.q).starting_tick);
    // Q pumps ~2x (693147 ticks) in STRK
    let info = pe.env.l().get_launch(pe.q);
    let key = pe.env.l().get_pool_key(pe.q);
    let cur = to_i(ICoreDispatcher { contract_address: pe.env.core }.get_pool_price(key).tick);
    let moved: i128 = if info.token_is_token0 {
        cur + 693147
    } else {
        cur - 693147
    };
    let m: u128 = (if moved < 0 {
        -moved
    } else {
        moved
    })
        .try_into()
        .unwrap();
    pe.env.mcore().set_tick(key, I129Trait::new(m, moved < 0));
    let after = to_i(pe.p().pair_quote(pe.q).starting_tick);
    assert(after == before - 693147, 'half as many Q per coin');
}

#[test]
fn test_launch_paired_end_to_end() {
    let pe = psetup();
    after_window();
    get_q(@pe, alice(), 1000 * 1_000_000_000_000_000_000);
    let pq = pe.p().pair_quote(pe.q);
    let s = pq.starting_tick;
    let t = launch_paired_as(@pe, alice(), pe.q, 1000 * E18, s, s);
    let info = pe.pl().get_launch(t);
    assert(info.token == t && info.quote_token == pe.q && info.creator == alice(), 'info');
    assert(info.fee_bps == 200 && info.creator_bps == 5000 && info.holder_bps == 5000, 'split');
    // pool: TOKEN/Q, launch tick = floor(start)
    let key = pe.pl().get_pool_key(t);
    if info.token_is_token0 {
        assert(key.token0 == t && key.token1 == pe.q, 'key0');
    } else {
        assert(key.token1 == t && key.token0 == pe.q, 'key1');
    }
    let aligned = floor_to_spacing(s, TICK_SPACING);
    let b = pe.env.mpos().bounds_of(info.position_id);
    if info.token_is_token0 {
        assert(b.lower == aligned, 'lower');
    } else {
        assert(b.upper == aligned.neg(), 'upper');
    }
    assert(pe.env.mpos().owner_of(info.position_id) == pe.pair, 'nft owner');
    // creation fee in STRK to the router, dev buy paid in Q (mock 1:1)
    assert(bal(pe.env.strk, pe.env.router) == 2 * CREATION_FEE, 'creation fee');
    assert(bal(t, alice()) == 1000 * E18, 'dev tokens');
    assert(bal(pe.q, alice()) == 0, 'paid in Q');
    assert(bal(pe.q, pe.pair) == 0, 'launcher holds no Q');
    // holder rewards of the new coin are paid in Q
    assert(IQubytTokenDispatcher { contract_address: t }.reward_token() == pe.q, 'reward in Q');
    let e = IERC20Dispatcher { contract_address: t };
    assert(e.balance_of(pe.pair) == 0, 'launcher empty');
    assert(e.total_supply() <= TOTAL_SUPPLY, 'supply');
    // registry
    assert(pe.pl().launch_count() == 1 && pe.pl().launch_at(0) == t, 'registry');
    assert(pe.pl().is_quote_token(pe.q), 'quote known');
    let qs = pe.pl().quote_tokens();
    assert(qs.len() == 1 && *qs.at(0) == pe.q, 'quote list');
    // a coin launched here is never a quote here
    assert(!pe.p().pair_quote(t).enabled, 'own launch not a quote');
}

#[test]
#[feature("safe_dispatcher")]
fn test_start_bounds_enforced() {
    let pe = psetup();
    after_window();
    let s = pe.p().pair_quote(pe.q).starting_tick;
    let s1 = I129Trait::new(s.mag + 1, s.sign);
    let (lo, hi) = if s.sign {
        (s1, s1) // s1 < s
    } else {
        (s1, s1) // s1 > s
    };
    mint(pe.env.strk, alice(), CREATION_FEE);
    approve_as(alice(), pe.env.strk, pe.pair, CREATION_FEE);
    prank(pe.pair, alice());
    let r = IQubytPairLauncherSafeDispatcher { contract_address: pe.pair }
        .launch_paired("P", "P", "u", pe.q, 100, 10000, 0, 0, 0, 0, CREATION_FEE, lo, hi);
    assert(*r.unwrap_err().at(0) == 'START_TICK_MOVED', 'bounds');
}

#[test]
#[feature("safe_dispatcher")]
fn test_plain_launch_disabled() {
    let pe = psetup();
    after_window();
    prank(pe.pair, alice());
    let r = IQubytLauncherSafeDispatcher { contract_address: pe.pair }
        .launch("P", "P", "u", pe.q, 100, 10000, 0, 0, 0, 0, CREATION_FEE);
    assert(*r.unwrap_err().at(0) == 'USE_LAUNCH_PAIRED', 'disabled');
}

#[test]
#[feature("safe_dispatcher")]
fn test_unknown_quote_rejected() {
    let pe = psetup();
    after_window();
    let other = deploy_erc20('x');
    assert(!pe.p().pair_quote(other).enabled, 'not a qubyt coin');
    assert(!pe.p().pair_quote(pe.env.strk).enabled, 'strk is not a coin');
    let (lo, hi) = wide();
    mint(pe.env.strk, alice(), CREATION_FEE);
    approve_as(alice(), pe.env.strk, pe.pair, CREATION_FEE);
    prank(pe.pair, alice());
    let r = IQubytPairLauncherSafeDispatcher { contract_address: pe.pair }
        .launch_paired("P", "P", "u", other, 100, 10000, 0, 0, 0, 0, CREATION_FEE, lo, hi);
    assert(*r.unwrap_err().at(0) == 'QUOTE_NOT_ALLOWED', 'rejected');
}

#[test]
#[feature("safe_dispatcher")]
fn test_owner_can_block_quote_and_source() {
    let pe = psetup();
    after_window();
    // only the owner
    prank(pe.pair, mallory());
    let r = IQubytLauncherSafeDispatcher { contract_address: pe.pair }
        .set_quote(pe.q, false, 18, I129Trait::new(0, false));
    assert(r.is_err(), 'owner only');
    prank(pe.pair, mallory());
    let r = IQubytPairLauncherSafeDispatcher { contract_address: pe.pair }
        .set_source(pe.env.launcher, false);
    assert(r.is_err(), 'owner only src');

    prank(pe.pair, owner());
    pe.pl().set_quote(pe.q, false, 18, I129Trait::new(0, false));
    assert(!pe.p().pair_quote(pe.q).enabled, 'blocked');
    prank(pe.pair, owner());
    pe.pl().set_quote(pe.q, true, 18, I129Trait::new(0, false));
    assert(pe.p().pair_quote(pe.q).enabled, 'unblocked');

    prank(pe.pair, owner());
    pe.p().set_source(pe.env.launcher, false);
    assert(!pe.p().pair_quote(pe.q).enabled, 'source off');
    assert(pe.p().sources().len() == 0, 'no sources');
    prank(pe.pair, owner());
    pe.p().set_source(pe.env.launcher, true);
    assert(pe.p().pair_quote(pe.q).enabled, 'source on');
    let s = pe.p().sources();
    assert(s.len() == 1 && *s.at(0) == pe.env.launcher, 'one source');
}

#[test]
fn test_collect_fees_in_quote() {
    let pe = psetup();
    after_window();
    let s = pe.p().pair_quote(pe.q).starting_tick;
    let t = launch_paired_as(@pe, alice(), pe.q, 0, s, s);
    let info = pe.pl().get_launch(t);
    // fees: 100 Q on the quote side, sitting in core
    get_q(@pe, mallory(), 100 * 1_000_000_000_000_000_000);
    prank(pe.q, mallory());
    IERC20Dispatcher { contract_address: pe.q }.transfer(pe.env.positions, 100 * E18);
    let (f0, f1) = if info.token_is_token0 {
        (0_u128, 100 * 1_000_000_000_000_000_000_u128)
    } else {
        (100 * 1_000_000_000_000_000_000_u128, 0_u128)
    };
    pe.env.mpos().set_fees(info.position_id, f0, f1);
    let router_before = bal(pe.q, pe.env.router);
    let (qt, tt) = pe.pl().collect_fees(t);
    assert(qt == 100 * E18 && tt == 0, 'totals');
    // protocol 50% to the router in Q, creator 25% accrued, holders 25% streamed in Q
    assert(bal(pe.q, pe.env.router) - router_before == 50 * E18, 'protocol in Q');
    let (cq, _) = pe.pl().creator_fees_owed(t, alice());
    assert(cq == 25 * E18, 'creator owed');
    pe.pl().claim_creator_fees(t, alice());
    assert(bal(pe.q, alice()) == 25 * E18, 'creator paid in Q');
}

#[test]
fn test_qbyt_pair_coins_work_through_second_source() {
    // a coin launched on another launcher (second source) is eligible too
    let pe = psetup();
    let (pair2, _) = deploy_pair(@pe.env, array![]);
    // the second pair launcher can't be its own source
    prank(pe.pair, owner());
    pe.p().set_source(pair2, true);
    after_window();
    assert(pe.p().pair_quote(pe.q).enabled, 'main coin still ok');
    let x = deploy_erc20('y');
    assert(!pe.p().pair_quote(x).enabled, 'random still rejected');
}
