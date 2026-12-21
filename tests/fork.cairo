//! Mainnet fork tests against the REAL Ekubo Core + Positions (no Ekubo mocks).
//! Nothing is broadcast; snforge executes locally on top of forked mainnet state.
//! Only `MockSwapper` (a minimal ILocker that plays the role of the Ekubo Router) is ours.

use core::num::traits::Zero;
use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use openzeppelin_interfaces::erc721::{IERC721Dispatcher, IERC721DispatcherTrait};
use qubyt::ekubo::{
    I129Trait, ICoreDispatcher, ICoreDispatcherTrait, IPositionsDispatcher,
    IPositionsDispatcherTrait,
};
use qubyt::interfaces::{
    IQubytBurnerDispatcherTrait, IQubytFeeRouterDispatcher, IQubytFeeRouterDispatcherTrait,
    IQubytLauncherDispatcher, IQubytLauncherDispatcherTrait, IQubytTokenDispatcher,
    IQubytTokenDispatcherTrait,
};
use qubyt::math::{TOTAL_SUPPLY, split_fees3};
use qubyt::mocks::{IMockSwapperDispatcher, IMockSwapperDispatcherTrait};
use snforge_std::{
    get_class_hash, start_cheat_account_contract_address_global, start_cheat_block_timestamp_global,
};
use qubyt::token::QubytToken::SNIPE_WINDOW;
use starknet::{ContractAddress, get_block_timestamp};
const E18U: u128 = 1_000_000_000_000_000_000;
use crate::utils::{
    CREATION_FEE, E18, addr, alice, approve_as, bal, bob, creator, deploy, keeper, mallory, owner,
    prank, start_tick, treasury, wire,
};

fn ekubo_core() -> ContractAddress {
    addr(0x00000005dd3D2F4429AF886cD1a3b08289DBcEa99A294197E9eB43b0e0325b4b)
}
fn positions() -> ContractAddress {
    addr(0x02e0af29598b407c8716b17f6d2795eca1b471413fa03fb145a5e33722184067)
}
fn positions_nft() -> ContractAddress {
    addr(0x07b696af58c967c1b14c9dde0ace001720635a660a8e90c565ea459345318b30)
}
fn strk() -> ContractAddress {
    addr(0x04718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d)
}

/// Fund `to` with STRK by impersonating Ekubo Core (which holds plenty of STRK).
fn usdc() -> ContractAddress {
    addr(0x033068f6539f8e6e6b131e6b2b814e6c34a5224bc66947c47dab9dfee93b35fb)
}

/// Fund `to` with STRK by impersonating Ekubo Core (which holds plenty of STRK).
fn fund(to: ContractAddress, amount: u256) {
    fund_token(strk(), to, amount);
}

/// Fund `to` with any token Ekubo Core holds (STRK, USDC, ...).
fn fund_token(token: ContractAddress, to: ContractAddress, amount: u256) {
    prank(token, ekubo_core());
    IERC20Dispatcher { contract_address: token }.transfer(to, amount);
}

#[derive(Copy, Drop)]
struct F {
    launcher: IQubytLauncherDispatcher,
    router: IQubytFeeRouterDispatcher,
    swapper: ContractAddress,
    burner: qubyt::interfaces::IQubytBurnerDispatcher,
}

fn setup_fork() -> F {
    let (router, launcher, burner) = wire(ekubo_core(), positions(), strk(), start_tick());
    crate::utils::set_big_caps(router, burner, strk());
    let swapper = deploy("MockSwapper", array![ekubo_core().into()]);
    F {
        launcher: IQubytLauncherDispatcher { contract_address: launcher },
        router: IQubytFeeRouterDispatcher { contract_address: router },
        swapper,
        burner: qubyt::interfaces::IQubytBurnerDispatcher { contract_address: burner },
    }
}

fn launch(f: @F, who: ContractAddress, creator_bps: u16, dev_buy: u256) -> ContractAddress {
    launch_full(f, who, strk(), 100, creator_bps, 10000 - creator_bps, 0, dev_buy)
}

/// Launch with any quote / fee tier / split. Creation fee in STRK, dev buy in the quote.
fn launch_full(
    f: @F,
    who: ContractAddress,
    quote: ContractAddress,
    fee_bps: u16,
    creator_bps: u16,
    holder_bps: u16,
    burn_bps: u16,
    dev_buy: u256,
) -> ContractAddress {
    let l = (*f.launcher).contract_address;
    if quote == strk() {
        fund(who, CREATION_FEE + dev_buy);
        approve_as(who, strk(), l, CREATION_FEE + dev_buy);
    } else {
        fund(who, CREATION_FEE);
        approve_as(who, strk(), l, CREATION_FEE);
        if dev_buy > 0 {
            fund_token(quote, who, dev_buy);
            approve_as(who, quote, l, dev_buy);
        }
    }
    prank(l, who);
    (*f.launcher)
        .launch(
            "Fork",
            "FORK",
            "ipfs://fork",
            quote,
            fee_bps,
            creator_bps,
            holder_bps,
            burn_bps,
            dev_buy,
            1,
            CREATION_FEE,
        )
}

fn swap(
    f: @F, token: ContractAddress, who: ContractAddress, token_in: ContractAddress, amount: u128,
) -> u128 {
    let key = (*f.launcher).get_pool_key(token);
    approve_as(who, token_in, *f.swapper, amount.into());
    start_cheat_account_contract_address_global(who);
    prank(*f.swapper, who);
    IMockSwapperDispatcher { contract_address: *f.swapper }.swap(key, token_in, amount)
}

#[test]
#[fork("MAINNET")]
fn fork_sanity_real_ekubo() {
    // the addresses in SPEC are live contracts
    assert(get_class_hash(ekubo_core()).is_non_zero(), 'core');
    assert(get_class_hash(positions()).is_non_zero(), 'positions');
    assert(
        IPositionsDispatcher { contract_address: positions() }.get_nft_address() == positions_nft(),
        'nft address',
    );
    assert(bal(strk(), ekubo_core()) > 1_000_000 * E18, 'core holds strk');
}

#[test]
#[fork("MAINNET")]
#[feature("safe_dispatcher")]
fn fork_full_flow_launch_buy_sell_collect_buyback() {
    let f = setup_fork();
    // ---- launch with a 100 STRK dev buy --------------------------------------------------
    let token = launch(@f, creator(), 5000, 100 * E18);
    let info = f.launcher.get_launch(token);
    let key = f.launcher.get_pool_key(token);
    // plain Ekubo pool: no extension, so every router/aggregator can route it
    assert(key.extension.is_zero(), 'extension 0');
    let t = IERC20Dispatcher { contract_address: token };
    let q = IQubytTokenDispatcher { contract_address: token };

    // position NFT is owned by the launcher (locked forever: no withdraw fn exists)
    let nft_owner = IERC721Dispatcher { contract_address: positions_nft() }
        .owner_of(info.position_id.into());
    assert(nft_owner == f.launcher.contract_address, 'nft owner');

    // ~100 STRK at ~2.997e-5 STRK/token minus 1% fee ~= 3.30M tokens. This checks the tick
    // orientation logic against real Ekubo math (a wrong sign would be off by orders of magnitude).
    let dev = bal(token, creator());
    assert(dev > 3_200_000 * E18 && dev < 3_400_000 * E18, 'dev buy amount');
    // nearly all supply sits in Core; launcher holds nothing; dust was burned
    assert(t.balance_of(f.launcher.contract_address) == 0, 'launcher empty');
    assert(t.balance_of(positions()) == 0, 'positions empty');
    assert(bal(strk(), f.launcher.contract_address) == 0, 'launcher no strk');
    assert(t.balance_of(ekubo_core()) + dev == t.total_supply(), 'all in core');
    assert(TOTAL_SUPPLY - t.total_supply() < 1000, 'tiny dust only');
    assert(q.eligible_supply() == dev, 'eligible');
    assert(bal(strk(), f.router.contract_address) == CREATION_FEE, 'creation fee');

    // ---- public buy: no caps, any size from the start --------------------------------------
    fund(alice(), 1000 * E18);
    let got = swap(@f, token, alice(), strk(), 100 * E18U);
    assert(got > 3_000_000 * E18U, 'alice bought');
    let whale = swap(@f, token, alice(), strk(), 300 * E18U); // > 1% of supply in one go
    assert(whale > 9_000_000 * E18U, 'no cap');
    let _ = key;

    // ---- sell back -----------------------------------------------------------------------
    let strk_back = swap(@f, token, alice(), token, whale);
    assert(strk_back > 280 * E18U && strk_back < 300 * E18U, 'sell proceeds');

    // ---- collect fees (permissionless) -------------------------------------------------------
    let router_strk = bal(strk(), f.router.contract_address);
    let creator_strk = bal(strk(), creator());
    let supply_before = t.total_supply();
    prank(f.launcher.contract_address, bob());
    let (s_tot, t_tot) = f.launcher.collect_fees(token);
    // buys paid 1% in STRK (500 STRK in => ~5 STRK fees, minus Positions' 20% protocol fee)
    assert(s_tot > 3 * E18 && s_tot < 5 * E18, 'strk fees');
    assert(t_tot > 0, 'token fees');
    let (sp, sc, sh, _) = split_fees3(s_tot, 5000, 5000, 5000, 0);
    let (tp, tc, th, _) = split_fees3(t_tot, 5000, 5000, 5000, 0);
    assert(bal(strk(), f.router.contract_address) - router_strk == sp, 'router strk');
    f.launcher.claim_creator_fees(token, creator());
    assert(bal(strk(), creator()) - creator_strk == sc, 'creator strk');
    assert(bal(strk(), token) == sh, 'holder rewards');
    assert(t.balance_of(f.router.contract_address) == tp, 'router tokens');
    assert(supply_before - t.total_supply() == th, 'burned');
    let _ = tc;
    // holder rewards stream over 24h: nothing in this block, everything after a day
    assert(q.claimable(alice()) + q.claimable(creator()) == 0, 'streamed');
    let now = get_block_timestamp();
    start_cheat_block_timestamp_global(now + 86400);
    let claimable = q.claimable(alice()) + q.claimable(creator());
    assert(claimable <= sh && claimable + 86400 >= sh, 'claimable');
    prank(token, alice());
    let claimed = q.claim_rewards();
    assert(claimed > 0, 'claimed');

    // ---- native $QBYT + buybacks through real pools -----------------------------------------
    let qbyt = launch(@f, owner(), 10000, 0);
    prank(f.launcher.contract_address, owner());
    f.launcher.set_creator(qbyt, f.router.contract_address);
    prank(f.router.contract_address, owner());
    f.router.set_native_token(qbyt);

    f.router.distribute(strk());
    f.router.distribute(token);
    let strk_reserve = f.router.buyback_reserve(strk());
    let tok_reserve = f.router.buyback_reserve(token);
    assert(strk_reserve > 10 * E18 && tok_reserve > 0, 'reserves');
    assert(bal(strk(), treasury()) > 10 * E18, 'treasury');

    let qsupply = IERC20Dispatcher { contract_address: qbyt }.total_supply();
    start_cheat_account_contract_address_global(keeper());
    prank(f.router.contract_address, keeper());
    let out1 = f.router.buyback_and_burn(strk(), strk_reserve, 1);
    assert(out1 > 0, 'strk buyback');
    prank(f.router.contract_address, keeper());
    let out2 = f.router.buyback_and_burn(token, tok_reserve, 1);
    assert(out2 > 0, 'token buyback');
    assert(
        qsupply - IERC20Dispatcher { contract_address: qbyt }.total_supply() == out1 + out2,
        'qbyt burned',
    );
    assert(f.router.total_qbyt_burned() == out1 + out2, 'total burned');
    assert(bal(qbyt, f.router.contract_address) == 0, 'no qbyt left');
    assert(t.balance_of(f.router.contract_address) == 0, 'no token left');
    assert(
        bal(strk(), f.router.contract_address) == f.router.buyback_reserve(strk()),
        'strk invariant',
    );
}

/// The token/STRK ordering depends on the deployed token address. Launch until both orderings
/// have been exercised against real Ekubo math and check the dev-buy price in each.
#[test]
#[fork("MAINNET")]
fn fork_both_orientations_price_correct() {
    let f = setup_fork();
    let mut seen0 = false;
    let mut seen1 = false;
    let mut i: u32 = 0;
    while i < 10 && !(seen0 && seen1) {
        let who: ContractAddress = addr('dev' + i.into());
        let token = launch(@f, who, 0, 100 * E18);
        let dev = bal(token, who);
        assert(dev > 3_200_000 * E18 && dev < 3_400_000 * E18, 'dev buy amount');
        // pool tick after the buy moved in the "token gets more expensive" direction
        let info = f.launcher.get_launch(token);
        let price = ICoreDispatcher { contract_address: ekubo_core() }
            .get_pool_price(f.launcher.get_pool_key(token));
        if info.token_is_token0 {
            seen0 = true;
            assert(info.lower.lt(price.tick), 'tick up (t0)');
        } else {
            seen1 = true;
            assert(price.tick.lt(info.upper), 'tick down (t1)');
        }
        i += 1;
    }
    assert(seen0 && seen1, 'both orientations');
}

/// Audit HIGH-1 regression against real Ekubo: the JIT round trip (buy -> collect_fees -> claim
/// -> sell in one tx) is now a LOSS of ~2% (1% pool fee each way) with zero rewards, while the
/// long-term holder receives the streamed rewards over the next 24h.
#[test]
#[fork("MAINNET")]
fn fork_audit_jit_reward_capture_is_unprofitable() {
    let f = setup_fork();
    let token = launch(@f, creator(), 0, 0); // creator_bps 0 => all of the creator side to holders
    let now = get_block_timestamp();
    start_cheat_block_timestamp_global(now + 1000); // after the anti-snipe window

    // alice: long-term holder, 100 STRK
    fund(alice(), 100 * E18);
    swap(@f, token, alice(), strk(), 100 * E18U);
    // organic volume by bob: 4 x (buy 5000 STRK, sell back)
    fund(bob(), 5000 * E18);
    let mut i = 0;
    while i < 4_u32 {
        let b: u128 = bal(strk(), bob()).try_into().unwrap();
        let t = swap(@f, token, bob(), strk(), b);
        swap(@f, token, bob(), token, t);
        i += 1;
    }

    // mallory: buy -> collect_fees -> claim -> sell, same block
    let start_bal: u256 = 1000 * E18;
    fund(mallory(), start_bal);
    let got = swap(@f, token, mallory(), strk(), 1000 * E18U);
    prank(f.launcher.contract_address, mallory());
    let (s_tot, _) = f.launcher.collect_fees(token);
    assert(s_tot > 100 * E18, 'fees collected');
    let q = IQubytTokenDispatcher { contract_address: token };
    prank(token, mallory());
    let reward = q.claim_rewards();
    swap(@f, token, mallory(), token, got);
    let end_bal = bal(strk(), mallory());
    assert(reward == 0, 'no jit reward');
    assert(end_bal < start_bal, 'jit is a loss');
    // ~2% round-trip cost (1% fee each way + small price impact)
    let loss = start_bal - end_bal;
    assert(loss > 15 * E18 && loss < 30 * E18, 'loss ~2%');

    // the holder share streams to alice (mallory has exited) over the next day
    let (_, _, holders, _) = split_fees3(s_tot, 5000, 0, 10000, 0);
    start_cheat_block_timestamp_global(now + 1000 + 86400);
    let a = q.claimable(alice());
    assert(a <= holders && a + 86400 * 2 >= holders, 'alice gets the stream');
    assert(q.claimable(mallory()) == 0, 'mallory gets nothing');
}

// ---------------------------------------------------------------------------------------------
// Keeper assumptions, checked against real Ekubo (keeper/src/chain.mjs + math.mjs)
// ---------------------------------------------------------------------------------------------

/// upstream src/interfaces/positions.cairo GetTokenInfoResult / get_token_info
#[derive(Copy, Drop, Serde, Debug)]
struct GetTokenInfoResult {
    pool_price: qubyt::ekubo::PoolPrice,
    liquidity: u128,
    amount0: u128,
    amount1: u128,
    fees0: u128,
    fees1: u128,
}

#[starknet::interface]
trait IPositionsInfo<T> {
    fn get_token_info(
        self: @T, id: u64, pool_key: qubyt::ekubo::PoolKey, bounds: qubyt::ekubo::Bounds,
    ) -> GetTokenInfoResult;
}

#[starknet::interface]
trait ICoreLiquidity<T> {
    fn get_pool_liquidity(self: @T, pool_key: qubyt::ekubo::PoolKey) -> u128;
}

/// Positions keeps ceil(x * 20%) (PROTOCOL_FEE in 0.128 fixed point, upstream positions.cairo).
fn after_positions_fee(x: u128) -> u128 {
    let fee: u256 = 68056473384187692692674921486353642291;
    let two128: u256 = 0x100000000000000000000000000000000;
    let x256: u256 = x.into();
    let f = (x256 * fee + two128 - 1) / two128;
    (x256 - f).try_into().unwrap()
}

#[test]
#[fork("MAINNET")]
fn fork_keeper_views_match_real_ekubo() {
    let f = setup_fork();
    let token = launch(@f, creator(), 5000, 0);
    let now = get_block_timestamp();
    start_cheat_block_timestamp_global(now + 1000);
    let info = f.launcher.get_launch(token);
    let key = f.launcher.get_pool_key(token);
    let bounds = qubyt::ekubo::Bounds { lower: info.lower, upper: info.upper };
    let core = ICoreDispatcher { contract_address: ekubo_core() };

    // --- quote inputs exactly as the keeper reads them, then a real swap -------------------
    let p0 = core.get_pool_price(key);
    let l0 = ICoreLiquidityDispatcher { contract_address: ekubo_core() }.get_pool_liquidity(key);
    fund(alice(), 1000 * E18);
    let out = swap(@f, token, alice(), strk(), 1000 * E18U);
    let p1 = core.get_pool_price(key);
    // recorded into keeper/test/fixtures (fork_quote_*) and checked by keeper/test/math.test.mjs
    println!(
        "KEEPER_FIXTURE token_is_token0={} sqrt_before={} liquidity={} strk_in={} tokens_out={} sqrt_after={}",
        info.token_is_token0,
        p0.sqrt_ratio,
        l0,
        1000 * E18,
        out,
        p1.sqrt_ratio,
    );
    // a sell too, so fees accrue on both sides
    swap(@f, token, alice(), token, out / 2);

    // --- get_token_info fees == what collect_fees actually pays (minus Positions' 20%) -----
    let ti = IPositionsInfoDispatcher { contract_address: positions() }
        .get_token_info(info.position_id, key, bounds);
    assert(ti.fees0 > 0 && ti.fees1 > 0, 'fees on both sides');
    assert(ti.liquidity > 0, 'position liquidity');
    // the keeper's pool price read and Positions' view agree
    let p2 = core.get_pool_price(key);
    assert(ti.pool_price.sqrt_ratio == p2.sqrt_ratio, 'same price');
    let (strk_fees, tok_fees) = if info.token_is_token0 {
        (ti.fees1, ti.fees0)
    } else {
        (ti.fees0, ti.fees1)
    };
    prank(f.launcher.contract_address, bob());
    let (s_tot, t_tot) = f.launcher.collect_fees(token);
    let exp_s: u256 = after_positions_fee(strk_fees).into();
    let exp_t: u256 = after_positions_fee(tok_fees).into();
    // Ekubo rounds fees down per collect; allow 1 wei
    assert(s_tot <= exp_s && s_tot + 1 >= exp_s, 'strk fee estimate');
    assert(t_tot <= exp_t && t_tot + 1 >= exp_t, 'token fee estimate');
    // ~1% of 1000 STRK in, minus 20% => ~8 STRK collected
    assert(s_tot > 7 * E18 && s_tot < 9 * E18, 'strk fees ~8');
    println!(
        "KEEPER_FEES strk_fees_view={} collected={} token_fees_view={} collected={}",
        strk_fees,
        s_tot,
        tok_fees,
        t_tot
    );
}

// ---------------------------------------------------------------------------------------------
// Multi-quote (USDC, 6 decimals), creator fee tiers, 3-way split, creator burn, conversion pool
// ---------------------------------------------------------------------------------------------

/// Ekubo mainnet USDC/STRK pool (0.05%, tick spacing 1000, no extension): the deepest USDC/STRK
/// pool per Ekubo's API (prod-api.ekubo.org/pair/.../pools); liquidity is checked on the fork.
fn usdc_strk_pool() -> qubyt::ekubo::PoolKey {
    qubyt::ekubo::PoolKey {
        token0: usdc(),
        token1: strk(),
        fee: 170141183460469235273462165868118016,
        tick_spacing: 1000,
        extension: 0.try_into().unwrap(),
    }
}

/// ~$30k FDV in USDC: tick = ln(30000 * 1e6 / (1e9 * 1e18)) / ln(1.000001)
fn allow_usdc(f: @F) {
    prank((*f.launcher).contract_address, owner());
    (*f.launcher).set_quote(usdc(), true, 6, I129Trait::new(38045353, true));
    crate::utils::set_big_caps((*f.router).contract_address, (*f.burner).contract_address, usdc());
}

const E6: u256 = 1_000_000;

#[test]
#[fork("MAINNET")]
fn fork_usdc_quote_full_flow() {
    let f = setup_fork();
    allow_usdc(@f);
    let core = ICoreDispatcher { contract_address: ekubo_core() };
    // ---- launch: USDC quote, 3% fee, creator 20% / holders 30% / burn 50%, 100 USDC dev buy
    let token = launch_full(@f, creator(), usdc(), 300, 2000, 3000, 5000, 100 * E6);
    let info = f.launcher.get_launch(token);
    assert(info.quote_token == usdc() && info.fee_bps == 300, 'stored');
    let dev = bal(token, creator());
    // 100 USDC at ~3e-5 USDC/token minus 3% fee ~= 3.24M tokens
    assert(dev > 3_150_000 * E18 && dev < 3_330_000 * E18, 'dev buy in USDC');
    let q = IQubytTokenDispatcher { contract_address: token };
    assert(q.reward_token() == usdc(), 'rewards in USDC');

    // ---- trading (after the max-wallet window: this buy is ~6% of supply) ----
    let now = get_block_timestamp();
    start_cheat_block_timestamp_global(now + SNIPE_WINDOW);
    fund_token(usdc(), alice(), 5000 * E6);
    let got = swap(@f, token, alice(), usdc(), (2000 * E6).try_into().unwrap());
    swap(@f, token, alice(), token, got / 2);

    // ---- collect: exact split in USDC ----
    let creator_usdc = bal(usdc(), creator());
    let router_usdc = bal(usdc(), f.router.contract_address);
    let supply0 = IERC20Dispatcher { contract_address: token }.total_supply();
    prank(f.launcher.contract_address, bob());
    let (q_tot, t_tot) = f.launcher.collect_fees(token);
    // 3% of (100 dev buy + 2000) USDC = 63 USDC, minus Ekubo's 20% => 50.4 USDC
    assert(q_tot > 50 * E6 && q_tot <= 51 * E6, 'usdc fees');
    let (qp, qc, qh, qb) = split_fees3(q_tot, 5000, 2000, 3000, 5000);
    let (tp, tc, th, tb) = split_fees3(t_tot, 5000, 2000, 3000, 5000);
    assert(bal(usdc(), f.router.contract_address) - router_usdc == qp, 'protocol usdc');
    f.launcher.claim_creator_fees(token, creator());
    assert(bal(usdc(), creator()) - creator_usdc == qc, 'creator usdc');
    assert(bal(usdc(), token) == qh, 'holders usdc');
    assert(f.burner.burn_bucket(token) == qb, 'burn bucket usdc');
    assert(bal(token, f.router.contract_address) == tp, 'protocol tokens');
    assert(
        supply0 - IERC20Dispatcher { contract_address: token }.total_supply() == th + tb, 'burned',
    );
    let _ = tc;

    // ---- holder rewards stream in USDC ----
    start_cheat_block_timestamp_global(now + SNIPE_WINDOW + 10 + 86400);
    let claimable = q.claimable(alice()) + q.claimable(creator());
    // integer stream remainder (< 86400 base units = 0.0864 USDC) is carried, not lost
    assert(claimable <= qh && claimable + 86400 >= qh, 'usdc rewards');
    prank(token, alice());
    let claimed = q.claim_rewards();
    assert(claimed > 0 && bal(usdc(), alice()) >= claimed, 'claimed usdc');

    // ---- creator burn: keeper buys the token with the USDC bucket and burns it ----
    let supply1 = IERC20Dispatcher { contract_address: token }.total_supply();
    start_cheat_account_contract_address_global(keeper());
    prank(f.burner.contract_address, keeper());
    let burned = f.burner.buyback_and_burn(token, qb, 1);
    assert(burned > 0, 'creator burn');
    assert(
        supply1 - IERC20Dispatcher { contract_address: token }.total_supply() == burned, 'supply',
    );
    assert(f.burner.burn_bucket(token) == 0, 'bucket spent');
    assert(f.burner.total_burned_via_buyback(token) == burned, 'total');

    // ---- protocol: USDC -> STRK (conversion pool) -> QBYT, and token -> USDC -> STRK -> QBYT
    let conv = usdc_strk_pool();
    let liq = ICoreLiquidityDispatcher { contract_address: ekubo_core() }.get_pool_liquidity(conv);
    assert(liq > 0, 'conversion pool live');
    assert(core.get_pool_price(conv).sqrt_ratio > 0, 'conversion pool init');
    let qbyt = launch(@f, owner(), 10000, 0);
    prank(f.launcher.contract_address, owner());
    f.launcher.set_creator(qbyt, f.router.contract_address);
    prank(f.router.contract_address, owner());
    f.router.set_native_token(qbyt);
    prank(f.router.contract_address, owner());
    f.router.set_conversion_pool(usdc(), conv);
    f.router.distribute(usdc());
    f.router.distribute(token);
    assert(bal(usdc(), treasury()) > 0, 'treasury paid in USDC');
    let usdc_res = f.router.buyback_reserve(usdc());
    let tok_res = f.router.buyback_reserve(token);
    assert(usdc_res > 10 * E6 && tok_res > 0, 'reserves');
    let qs0 = IERC20Dispatcher { contract_address: qbyt }.total_supply();
    prank(f.router.contract_address, keeper());
    let o1 = f.router.buyback_and_burn(usdc(), usdc_res, 1);
    prank(f.router.contract_address, keeper());
    let o2 = f.router.buyback_and_burn(token, tok_res, 1);
    assert(o1 > 0 && o2 > 0, 'qbyt bought');
    assert(
        qs0 - IERC20Dispatcher { contract_address: qbyt }.total_supply() == o1 + o2, 'qbyt burned',
    );
    // no stray balances: everything not swapped went back to its bucket
    assert(bal(usdc(), f.router.contract_address) == f.router.buyback_reserve(usdc()), 'usdc inv');
    assert(bal(qbyt, f.router.contract_address) == 0, 'no qbyt left');
}

/// Fee tiers 1% / 3% / 5% for STRK and USDC quotes, in both pool orientations: the dev-buy fill
/// matches the fee-adjusted price, and Ekubo's cut on collect is 20% at every tier.
#[test]
#[fork("MAINNET")]
fn fork_fee_tiers_both_orientations() {
    let f = setup_fork();
    allow_usdc(@f);
    let tiers: Array<u16> = array![100, 300, 500];
    let quotes: Array<(ContractAddress, u256)> = array![(strk(), E18), (usdc(), E6)];
    let mut i: u32 = 0;
    for qd in quotes.span() {
        let (quote, unit) = *qd;
        let mut seen0 = false;
        let mut seen1 = false;
        let mut n: u32 = 0;
        while n < 10 && (n < 3 || !(seen0 && seen1)) {
            let fee = *tiers.at(n % 3);
            let who: ContractAddress = addr('tier' + i.into());
            i += 1;
            let token = launch_full(@f, who, quote, fee, 10000, 0, 0, 100 * unit);
            let info = f.launcher.get_launch(token);
            if info.token_is_token0 {
                seen0 = true;
            } else {
                seen1 = true;
            }
            // 100 quote at ~3e-5 per token: 3.3367M tokens before fee
            let expected: u256 = 3_336_700 * E18 * (10000 - fee.into()) / 10000;
            let dev = bal(token, who);
            assert(dev > expected * 98 / 100 && dev < expected * 102 / 100, 'fee-adjusted fill');
            // Ekubo's 20% is fee-tier independent: collect pays view * 80%
            let key = f.launcher.get_pool_key(token);
            let ti = IPositionsInfoDispatcher { contract_address: positions() }
                .get_token_info(
                    info.position_id,
                    key,
                    qubyt::ekubo::Bounds { lower: info.lower, upper: info.upper },
                );
            let qfees = if info.token_is_token0 {
                ti.fees1
            } else {
                ti.fees0
            };
            prank(f.launcher.contract_address, bob());
            let (q_tot, _) = f.launcher.collect_fees(token);
            let exp: u256 = after_positions_fee(qfees).into();
            assert(q_tot <= exp && q_tot + 1 >= exp, 'ekubo 20% at every tier');
            // fee = fee_bps% of the 100-unit dev buy
            let pool_fee_paid: u256 = 100 * unit * fee.into() / 10000;
            assert(
                qfees.into() + 2 >= pool_fee_paid && qfees.into() <= pool_fee_paid + 2, 'fee tier',
            );
            n += 1;
        }
        assert(seen0 && seen1, 'both orientations');
    }
}

#[derive(Copy, Drop, Serde, PartialEq)]
pub struct SavedBalanceKey {
    pub owner: ContractAddress,
    pub token: ContractAddress,
    pub salt: felt252,
}

/// The subset of the real Ekubo ICore used by the PoC (selectors match upstream).
#[starknet::interface]
pub trait ICoreFull<T> {
    fn lock(ref self: T, data: Span<felt252>) -> Span<felt252>;
    fn withdraw(
        ref self: T, token_address: ContractAddress, recipient: ContractAddress, amount: u128,
    );
    fn pay(ref self: T, token_address: ContractAddress);
    fn save(ref self: T, key: SavedBalanceKey, amount: u128) -> u128;
    fn load(ref self: T, token: ContractAddress, salt: felt252, amount: u128) -> u128;
    fn get_saved_balance(self: @T, key: SavedBalanceKey) -> u128;
    fn swap(
        ref self: T, pool_key: qubyt::ekubo::PoolKey, params: qubyt::ekubo::SwapParameters,
    ) -> qubyt::ekubo::Delta;
}

#[starknet::interface]
pub trait ISaveSniper<T> {
    /// buy `token` with `amount` of `quote` and keep the output as a Core saved balance
    fn buy_and_save(
        ref self: T, pool_key: qubyt::ekubo::PoolKey, quote: ContractAddress, amount: u128,
    ) -> u128;
    /// sell `amount` of the saved token balance for quote, withdrawn to the caller
    fn sell_saved(
        ref self: T, pool_key: qubyt::ekubo::PoolKey, token: ContractAddress, amount: u128,
    ) -> u128;
    /// load the saved balance and withdraw it as real tokens
    fn redeem(ref self: T, token: ContractAddress, amount: u128, to: ContractAddress);
}

/// Attacker contract: a plain Ekubo locker that never moves the launched token in or out of Core.
#[starknet::contract]
pub mod SaveSniper {
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use qubyt::ekubo::{I129Trait, MAX_SQRT_RATIO, MIN_SQRT_RATIO, PoolKey, SwapParameters};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_caller_address, get_contract_address};
    use super::{ICoreFullDispatcher, ICoreFullDispatcherTrait, SavedBalanceKey};

    #[storage]
    struct Storage {
        core: ContractAddress,
    }

    #[derive(Copy, Drop, Serde)]
    struct Data {
        mode: u8,
        pool_key: PoolKey,
        a: ContractAddress, // token_in (quote for buy, token for sell / redeem)
        amount: u128,
        who: ContractAddress,
    }

    #[constructor]
    fn constructor(ref self: ContractState, core: ContractAddress) {
        self.core.write(core);
    }

    fn run(self: @ContractState, d: Data) -> u128 {
        let mut buf = array![];
        d.serialize(ref buf);
        let mut out = ICoreFullDispatcher { contract_address: self.core.read() }.lock(buf.span());
        Serde::deserialize(ref out).unwrap()
    }

    #[abi(embed_v0)]
    impl Impl of super::ISaveSniper<ContractState> {
        fn buy_and_save(
            ref self: ContractState, pool_key: PoolKey, quote: ContractAddress, amount: u128,
        ) -> u128 {
            run(@self, Data { mode: 0, pool_key, a: quote, amount, who: get_caller_address() })
        }
        fn sell_saved(
            ref self: ContractState, pool_key: PoolKey, token: ContractAddress, amount: u128,
        ) -> u128 {
            run(@self, Data { mode: 1, pool_key, a: token, amount, who: get_caller_address() })
        }
        fn redeem(
            ref self: ContractState, token: ContractAddress, amount: u128, to: ContractAddress,
        ) {
            let pool_key = PoolKey {
                token0: token,
                token1: token,
                fee: 0,
                tick_spacing: 0,
                extension: 0.try_into().unwrap(),
            };
            run(@self, Data { mode: 2, pool_key, a: token, amount, who: to });
        }
    }

    #[abi(embed_v0)]
    impl LockerImpl of qubyt::ekubo::ILocker<ContractState> {
        fn locked(ref self: ContractState, id: u32, data: Span<felt252>) -> Span<felt252> {
            let mut data = data;
            let d: Data = Serde::deserialize(ref data).unwrap();
            let core = ICoreFullDispatcher { contract_address: self.core.read() };
            let this = get_contract_address();
            let mut result: u128 = 0;
            if d.mode == 2 {
                core.load(d.a, 0, d.amount);
                core.withdraw(d.a, d.who, d.amount);
                result = d.amount;
            } else {
                let token_in = d.a;
                if d.mode == 1 {
                    // the launched token comes out of our SAVED balance: no ERC20 transfer
                    core.load(token_in, 0, d.amount);
                }
                let is_token1 = d.pool_key.token1 == token_in;
                let delta = core
                    .swap(
                        d.pool_key,
                        SwapParameters {
                            amount: I129Trait::new(d.amount, false),
                            is_token1,
                            sqrt_ratio_limit: if is_token1 {
                                MAX_SQRT_RATIO
                            } else {
                                MIN_SQRT_RATIO
                            },
                            skip_ahead: 0,
                        },
                    );
                let (din, dout, token_out) = if is_token1 {
                    (delta.amount1, delta.amount0, d.pool_key.token0)
                } else {
                    (delta.amount0, delta.amount1, d.pool_key.token1)
                };
                if d.mode == 0 {
                    // pay the QUOTE (not gated) ...
                    let tin = IERC20Dispatcher { contract_address: token_in };
                    tin.transfer_from(d.who, this, din.mag.into());
                    tin.approve(core.contract_address, din.mag.into());
                    core.pay(token_in);
                    // ... and keep the launched token inside Core as a saved balance
                    core
                        .save(SavedBalanceKey { owner: this, token: token_out, salt: 0 }, dout.mag);
                } else {
                    // unused loaded tokens are re-saved; the quote proceeds are withdrawn
                    let left = d.amount - din.mag;
                    if left > 0 {
                        core.save(SavedBalanceKey { owner: this, token: token_in, salt: 0 }, left);
                    }
                    core.withdraw(token_out, d.who, dout.mag);
                }
                result = dout.mag;
            }
            let mut out = array![];
            result.serialize(ref out);
            out.span()
        }
    }
}


// ---------------------------------------------------------------------------------------------
// Audit round 3 H-1 regression: no scheduled starts, so no pre-trading window to exploit
// ---------------------------------------------------------------------------------------------

/// The PoC bought before `trading_start` through Core saved balances. Scheduled starts are gone:
/// launch() creates the pool, deposits the liquidity and runs the dev buy in ONE transaction, so
/// there is no window in which anyone but the creator's dev buy trades first. A saved-balance
/// locker right after the launch is just an ordinary trade at the post-dev-buy price.
#[test]
#[fork("MAINNET")]
fn fork_audit3_no_pre_trading_window() {
    let f = setup_fork();
    let token = launch(@f, creator(), 5000, 100 * E18); // live immediately, dev buy first
    let key = f.launcher.get_pool_key(token);
    let dev = bal(token, creator());
    assert(dev > 3_200_000 * E18, 'dev buy is the first trade');

    let sniper = deploy("SaveSniper", array![ekubo_core().into()]);
    let s = ISaveSniperDispatcher { contract_address: sniper };
    fund(mallory(), 100 * E18);
    approve_as(mallory(), strk(), sniper, 100 * E18);
    prank(sniper, mallory());
    let got: u256 = s.buy_and_save(key, strk(), 100 * E18U).into();
    // same STRK in, but after the dev buy: strictly fewer tokens than the creator got first
    assert(got > 0 && got < dev, 'trades after the dev buy');
    // saved balances are just Ekubo accounting; redeeming works because trading is simply live
    prank(sniper, mallory());
    s.redeem(token, got.try_into().unwrap(), mallory());
    assert(bal(token, mallory()) == got, 'redeemed');
}

/// Graduation on REAL Ekubo: push the price 17.25x, hold GRAD_CONFIRM, then fees are split with
/// 10% of the creator side deposited into a launcher-owned full-range position (real Positions
/// `mint` + `deposit_amounts` + `clear`).
#[test]
#[fork("MAINNET")]
fn fork_graduation_fees_into_locked_lp() {
    let f = setup_fork();
    let token = launch(@f, creator(), 5000, 0);
    let l = f.launcher.contract_address;
    let t = IERC20Dispatcher { contract_address: token };
    // past the anti-snipe window
    let now = get_block_timestamp();
    start_cheat_block_timestamp_global(now + SNIPE_WINDOW + 20);
    // ~3.15 x launch FDV of quote moves a single-sided range 17.25x (sqrt(17.25) - 1); buy a bit more
    fund(alice(), 4_000_000 * E18);
    swap(@f, token, alice(), strk(), 4_000_000 * E18U);
    assert(!f.launcher.poke_graduation(token), 'first sighting');
    assert(f.launcher.graduation(token).seen_at == now + SNIPE_WINDOW + 20, 'seen');
    start_cheat_block_timestamp_global(now + SNIPE_WINDOW + 20 + qubyt::math::GRAD_CONFIRM);
    assert(f.launcher.poke_graduation(token), 'graduated');

    // two-way trading so both fee sides exist
    fund(bob(), 20_000 * E18);
    let got = swap(@f, token, bob(), strk(), 20_000 * E18U);
    swap(@f, token, bob(), token, got / 2);

    prank(l, mallory());
    let (s_tot, t_tot) = f.launcher.collect_fees(token);
    assert(s_tot > 0 && t_tot > 0, 'fees both sides');
    let g = f.launcher.graduation(token);
    assert(g.lp_position_id != 0, 'lp minted');
    let nft_owner = IERC721Dispatcher { contract_address: positions_nft() }
        .owner_of(g.lp_position_id.into());
    assert(nft_owner == l, 'launcher owns lp nft');
    assert(g.lp_liquidity > 0, 'liquidity added');
    assert(g.lp_quote_added > 0 && g.lp_token_added > 0, 'both sides added');
    // what didn't fit the pool ratio is pending, and the launcher holds exactly owed + pending
    let (oq, ot) = f.launcher.creator_fees_owed(token, creator());
    assert(bal(strk(), l) == oq + g.pending_quote, 'launcher strk accounted');
    assert(t.balance_of(l) == ot + g.pending_token, 'launcher tokens accounted');
    assert(t.balance_of(positions()) == 0, 'nothing left in positions');
    // the LP portion is 10% of the creator side = 5% of the quote fees (Qubyt's 50% is whole)
    let lp_q = g.lp_quote_added + g.pending_quote;
    assert(lp_q * 20 >= s_tot - 100 && lp_q * 20 <= s_tot + 100, '5% of quote fees');

    // the graduation position earns fees too and they are collected
    swap(@f, token, bob(), strk(), 5_000 * E18U);
    prank(l, mallory());
    let (s2, _) = f.launcher.collect_fees(token);
    assert(s2 > 0, 'second collect');
}
