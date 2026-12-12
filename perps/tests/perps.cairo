use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt_perps::mocks::{IMockERC20Dispatcher, IMockERC20DispatcherTrait};
use qubyt_perps::oracle::{
    DataType, IPragmaOracleDispatcher, IPragmaOracleDispatcherTrait, IQubytOracleRouterDispatcher,
    IQubytOracleRouterDispatcherTrait, IQubytPriceFeedDispatcher, IQubytPriceFeedDispatcherTrait,
    SOURCE_FEED,
};
use qubyt_perps::perps::{
    E18, IQubytPerpsDispatcher, IQubytPerpsDispatcherTrait, MAX_FUNDING_FACTOR, MarketConfig,
    STATUS_CANCELLED, STATUS_EXECUTED,
};
use qubyt_perps::test_usd::{FAUCET_AMOUNT, ITestUsdDispatcher, ITestUsdDispatcherTrait};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
    start_cheat_block_timestamp_global,
};
use starknet::{ClassHash, ContractAddress};

const T0: u64 = 1_700_000_000;
const BTC: felt252 = 'BTC/USD';
const USDC: u256 = 1_000_000; // 1 USDC in token units
const P8: u128 = 100_000_000; // 1 USD in feed units (8 decimals)

fn addr(x: felt252) -> ContractAddress {
    x.try_into().unwrap()
}
fn owner() -> ContractAddress {
    addr('owner')
}
fn treasury() -> ContractAddress {
    addr('treasury')
}
fn keeper() -> ContractAddress {
    addr('keeper')
}
fn keeper2() -> ContractAddress {
    addr('keeper2')
}
fn keeper3() -> ContractAddress {
    addr('keeper3')
}
fn executor() -> ContractAddress {
    addr('executor')
}
fn lp() -> ContractAddress {
    addr('lp')
}
fn alice() -> ContractAddress {
    addr('alice')
}
fn bob() -> ContractAddress {
    addr('bob')
}

fn prank(target: ContractAddress, who: ContractAddress) {
    cheat_caller_address(target, who, CheatSpan::TargetCalls(1));
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let (a, _) = declare(name).unwrap().contract_class().deploy(@calldata).unwrap();
    a
}

fn class_hash(name: ByteArray) -> ClassHash {
    *declare(name).unwrap().contract_class().class_hash
}

#[derive(Drop, Copy)]
struct Env {
    usdc: ContractAddress,
    feed: IQubytPriceFeedDispatcher,
    perps: IQubytPerpsDispatcher,
}

fn btc_config() -> MarketConfig {
    MarketConfig {
        pair_id: BTC,
        active: true,
        max_leverage: 20,
        maint_margin_bps: 50,
        taker_fee_bps: 5,
        spread_bps: 0,
        max_oi_usd: 1_000_000 * E18,
        // funding is off by default so exact-amount tests are not shifted by the 1 s that
        // passes between making and filling an order; the funding tests switch it on
        funding_factor: 0,
    }
}

/// Feed: 20% per push, 20% per hour, 2 signers within 0.5% and 60 s of each other.
fn deploy_feed() -> IQubytPriceFeedDispatcher {
    let a = deploy("QubytPriceFeed", array![owner().into(), 2000, 2000, 2, 50, 60]);
    let feed = IQubytPriceFeedDispatcher { contract_address: a };
    prank(a, owner());
    feed.set_updater(keeper(), true);
    prank(a, owner());
    feed.set_updater(keeper2(), true);
    feed
}

fn push(feed: IQubytPriceFeedDispatcher, who: ContractAddress, pair: felt252, price: u128) {
    prank(feed.contract_address, who);
    feed.push_prices(array![(pair, price)].span());
}

/// Both signers publish `price` for `pair` now.
fn push_both(feed: IQubytPriceFeedDispatcher, pair: felt252, price: u128) {
    push(feed, keeper(), pair, price);
    push(feed, keeper2(), pair, price);
}

fn now() -> u64 {
    starknet::get_block_timestamp()
}

fn setup() -> Env {
    start_cheat_block_timestamp_global(T0);
    let usdc = deploy("MockUSDC", array![]);
    let feed = deploy_feed();
    let feed_addr = feed.contract_address;
    prank(feed_addr, owner());
    feed.force_price(BTC, 100_000 * P8);

    let perps_addr = deploy(
        "QubytPerps", array![owner().into(), usdc.into(), 6, feed_addr.into(), treasury().into()],
    );
    let perps = IQubytPerpsDispatcher { contract_address: perps_addr };
    prank(perps_addr, owner());
    perps.add_market(btc_config());
    prank(perps_addr, owner());
    perps.set_executor(executor(), true);

    let env = Env { usdc, feed, perps };
    fund(env, lp(), 1_000_000 * USDC);
    deposit(env, lp(), 1_000_000 * USDC);
    env
}

/// One second later, both signers re-publish the current BTC price, then the executor fills.
fn fill(env: Env, order_id: u64) {
    advance(1);
    let (p, _) = env.feed.price_of(BTC);
    push_both(env.feed, BTC, p);
    prank(env.perps.contract_address, executor());
    env.perps.execute_order(order_id);
}

fn deposit(env: Env, who: ContractAddress, amount: u256) -> u256 {
    let before = env.perps.shares_of(who);
    prank(env.perps.contract_address, who);
    let id = env.perps.create_deposit_order(amount, 0);
    fill(env, id);
    env.perps.shares_of(who) - before
}

fn withdraw(env: Env, who: ContractAddress, shares: u256) -> u256 {
    let before = bal(env, who);
    prank(env.perps.contract_address, who);
    let id = env.perps.create_withdraw_order(shares, 0);
    fill(env, id);
    bal(env, who) - before
}

fn decrease(env: Env, who: ContractAddress, size: u256, collateral_out: u256) {
    prank(env.perps.contract_address, who);
    let id = env.perps.create_decrease_order(0, size, collateral_out, 0);
    fill(env, id);
}

fn enable_funding(env: Env) {
    let mut cfg = btc_config();
    cfg.funding_factor = MAX_FUNDING_FACTOR;
    prank(env.perps.contract_address, owner());
    env.perps.set_market(0, cfg);
}

fn fund(env: Env, who: ContractAddress, amount: u256) {
    IMockERC20Dispatcher { contract_address: env.usdc }.mint(who, amount);
    prank(env.usdc, who);
    IERC20Dispatcher { contract_address: env.usdc }.approve(env.perps.contract_address, amount);
}

fn bal(env: Env, who: ContractAddress) -> u256 {
    IERC20Dispatcher { contract_address: env.usdc }.balance_of(who)
}

fn set_price(env: Env, usd: u128) {
    push_both(env.feed, BTC, usd * P8);
}

fn advance(dt: u64) {
    start_cheat_block_timestamp_global(now() + dt);
}

/// 0.1 BTC in size units.
fn tenth() -> u256 {
    E18 / 10
}

fn open(env: Env, who: ContractAddress, is_long: bool, collateral: u256, size: u256) {
    let acceptable = if is_long {
        1_000_000_000 * E18
    } else {
        0
    };
    prank(env.perps.contract_address, who);
    let id = env.perps.create_increase_order(0, is_long, collateral, size, acceptable);
    fill(env, id);
}

fn close(env: Env, who: ContractAddress) {
    let p = env.perps.get_position(who, 0);
    let acceptable = if p.is_long {
        0
    } else {
        1_000_000_000 * E18
    };
    prank(env.perps.contract_address, who);
    let id = env.perps.create_decrease_order(0, p.size, 0, acceptable);
    fill(env, id);
}

// ------------------------------------------------------------------ oracle feed

#[test]
fn feed_serves_pragma_abi() {
    let env = setup();
    let r = IPragmaOracleDispatcher { contract_address: env.feed.contract_address }
        .get_data_median(DataType::SpotEntry(BTC));
    assert_eq!(r.price, 100_000 * P8);
    assert_eq!(r.decimals, 8);
    // setup() re-published the price one second in, to fill the LP deposit
    assert_eq!(r.last_updated_timestamp, T0 + 1);
    assert_eq!(env.perps.oracle_price(0), 100_000 * E18);
}

#[test]
#[should_panic(expected: 'MOVE_TOO_BIG')]
fn feed_limits_moves() {
    let env = setup();
    set_price(env, 79_000);
}

#[test]
#[should_panic(expected: 'NOT_UPDATER')]
fn feed_rejects_strangers() {
    let env = setup();
    push(env.feed, alice(), BTC, 100_001 * P8);
}

#[test]
#[should_panic(expected: 'PAIR_NOT_SET')]
fn feed_needs_owner_for_first_price() {
    let env = setup();
    push(env.feed, keeper(), 'ETH/USD', 3_000 * P8);
}

fn feed_price(feed: IQubytPriceFeedDispatcher, pair: felt252) -> (u128, u64, u32) {
    let r = IPragmaOracleDispatcher { contract_address: feed.contract_address }
        .get_data_median(DataType::SpotEntry(pair));
    (r.price, r.last_updated_timestamp, r.num_sources_aggregated)
}

fn feed_env() -> IQubytPriceFeedDispatcher {
    start_cheat_block_timestamp_global(T0);
    let feed = deploy_feed();
    prank(feed.contract_address, owner());
    feed.force_price(BTC, 100_000 * P8);
    feed
}

#[test]
fn feed_one_signer_is_not_enough() {
    let feed = feed_env();
    advance(10);
    push(feed, keeper(), BTC, 101_000 * P8);
    // one of two signers: the forced price is still what is served
    let (p, t, _) = feed_price(feed, BTC);
    assert_eq!(p, 100_000 * P8);
    assert_eq!(t, T0);
    advance(5);
    push(feed, keeper2(), BTC, 101_200 * P8);
    // both signed within the window: median of the two, stamped with the OLDER submission
    let (p, t, n) = feed_price(feed, BTC);
    assert_eq!(p, 101_100 * P8);
    assert_eq!(t, T0 + 10);
    assert_eq!(n, 2);
}

#[test]
fn feed_signers_must_be_close_in_time() {
    let feed = feed_env();
    advance(10);
    push(feed, keeper(), BTC, 101_000 * P8);
    advance(61);
    push(feed, keeper2(), BTC, 101_000 * P8);
    // 61 s apart > 60 s window: not a quorum, forced price served
    let (p, _, _) = feed_price(feed, BTC);
    assert_eq!(p, 100_000 * P8);
}

#[test]
#[should_panic(expected: 'FEED_DISAGREE')]
fn feed_disagreeing_signers_halt_the_pair() {
    let feed = feed_env();
    push(feed, keeper(), BTC, 100_000 * P8);
    push(feed, keeper2(), BTC, 102_000 * P8); // 2% apart, limit 0.5% from the median
    feed_price(feed, BTC);
}

#[test]
fn feed_median_drops_an_outlier() {
    let feed = feed_env();
    prank(feed.contract_address, owner());
    feed.set_updater(keeper3(), true);
    push(feed, keeper(), BTC, 100_000 * P8);
    push(feed, keeper2(), BTC, 100_100 * P8);
    push(feed, keeper3(), BTC, 110_000 * P8); // bad or compromised signer
    let (p, _, n) = feed_price(feed, BTC);
    assert_eq!(p, 100_050 * P8);
    assert_eq!(n, 2);
}

#[test]
fn feed_removed_signer_is_ignored() {
    let feed = feed_env();
    prank(feed.contract_address, owner());
    feed.set_updater(keeper2(), false);
    advance(1);
    push(feed, keeper(), BTC, 101_000 * P8);
    // keeper2 is gone, only one signer left: forced price served
    let (p, _, _) = feed_price(feed, BTC);
    assert_eq!(p, 100_000 * P8);
    assert_eq!(feed.updaters().len(), 1);
}

#[test]
#[should_panic(expected: 'HOURLY_MOVE_TOO_BIG')]
fn feed_hourly_cap_stops_a_slow_walk() {
    let feed = feed_env();
    prank(feed.contract_address, owner());
    feed.set_max_hourly_move_bps(500);
    // stolen keys walk the price up 4% at a time: the second step breaks the 5%/hour cap
    advance(60);
    push_both(feed, BTC, 104_000 * P8);
    advance(60);
    push_both(feed, BTC, 108_160 * P8);
}

#[test]
fn feed_hourly_cap_resets_each_hour() {
    let feed = feed_env();
    prank(feed.contract_address, owner());
    feed.set_max_hourly_move_bps(500);
    advance(60);
    push_both(feed, BTC, 104_000 * P8);
    advance(3600);
    push_both(feed, BTC, 108_160 * P8);
    let (p, _, _) = feed_price(feed, BTC);
    assert_eq!(p, 108_160 * P8);
    // the new hour started from the last price before this push
    let (anchor, since) = feed.anchor_of(BTC);
    assert_eq!(anchor, 104_000 * P8);
    assert_eq!(since, now());
}

// ------------------------------------------------------------------ trading

#[test]
fn long_profit_round_trip() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());

    let p = env.perps.get_position(alice(), 0);
    assert_eq!(p.size, tenth());
    assert_eq!(p.entry_price, 100_000 * E18);
    assert_eq!(p.collateral, 995 * E18); // 5 USD open fee on 10k notional

    set_price(env, 110_000);
    let st = env.perps.position_status(alice(), 0);
    assert_eq!(st.pnl, 1_000 * E18);
    assert!(!st.pnl_negative);

    close(env, alice());
    // 995 + 1000 pnl - 5.5 close fee
    assert_eq!(bal(env, alice()), 1_989_500_000);
    assert_eq!(env.perps.get_position(alice(), 0).size, 0);
    // fees: 10.5 total, 30% protocol = 3.15
    assert_eq!(env.perps.protocol_fees(), 3_150_000_000_000_000_000);
    // pool: 1M + 7.35 LP fee share - 1000 paid to alice
    assert_eq!(env.perps.pool_amount(), 999_007_350_000_000_000_000_000);
    let side = env.perps.get_side(0, true);
    assert_eq!(side.size, 0);
    assert_eq!(side.entry_notional, 0);

    assert_eq!(env.perps.claim_protocol_fees(), 3_150_000);
    assert_eq!(bal(env, treasury()), 3_150_000);
}

#[test]
fn short_loss_round_trip() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), false, 1_000 * USDC, tenth());
    set_price(env, 105_000);
    close(env, alice());
    // 995 - 500 loss - 5.25 close fee
    assert_eq!(bal(env, alice()), 489_750_000);
}

#[test]
fn partial_close_and_collateral_withdraw() {
    let env = setup();
    fund(env, alice(), 2_000 * USDC);
    open(env, alice(), true, 2_000 * USDC, 2 * tenth());
    assert_eq!(env.perps.get_position(alice(), 0).collateral, 1_990 * E18);

    set_price(env, 110_000);
    decrease(env, alice(), tenth(), 0);
    let p = env.perps.get_position(alice(), 0);
    assert_eq!(p.size, tenth());
    assert_eq!(p.entry_price, 100_000 * E18);
    assert_eq!(p.collateral, 2_984_500_000_000_000_000_000); // 1990 + 1000 - 5.5

    decrease(env, alice(), 0, 2_000 * USDC);
    assert_eq!(bal(env, alice()), 2_000 * USDC);
    assert_eq!(env.perps.get_position(alice(), 0).collateral, 984_500_000_000_000_000_000);
}

#[test]
fn spread_moves_execution_against_trader() {
    let env = setup();
    let mut cfg = btc_config();
    cfg.spread_bps = 10;
    prank(env.perps.contract_address, owner());
    env.perps.set_market(0, cfg);
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    assert_eq!(env.perps.get_position(alice(), 0).entry_price, 100_100 * E18);
}

#[test]
#[should_panic(expected: 'SLIPPAGE')]
fn slippage_guard() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    prank(env.perps.contract_address, alice());
    let id = env.perps.create_increase_order(0, true, 1_000 * USDC, tenth(), 99_000 * E18);
    fill(env, id);
}

#[test]
#[should_panic(expected: 'MAX_LEVERAGE')]
fn leverage_cap() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, 3 * tenth()); // ~30x
}

#[test]
#[should_panic(expected: 'OPPOSITE_SIDE')]
fn one_side_per_market() {
    let env = setup();
    fund(env, alice(), 2_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    open(env, alice(), false, 1_000 * USDC, tenth());
}

#[test]
#[should_panic(expected: 'POOL_CAP')]
fn pool_utilization_cap() {
    let env = setup();
    fund(env, alice(), 100_000 * USDC);
    open(env, alice(), true, 100_000 * USDC, 9 * E18); // 900k > 80% of 1M
}

#[test]
#[should_panic(expected: 'STALE_PRICE')]
fn stale_oracle_blocks_liquidation_views() {
    let env = setup();
    advance(121);
    env.perps.oracle_price(0);
}

#[test]
#[should_panic(expected: 'MARKET_INACTIVE')]
fn inactive_market_blocks_new_exposure() {
    let env = setup();
    let mut cfg = btc_config();
    cfg.active = false;
    prank(env.perps.contract_address, owner());
    env.perps.set_market(0, cfg);
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
}

#[test]
fn inactive_market_still_allows_exit() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    let mut cfg = btc_config();
    cfg.active = false;
    prank(env.perps.contract_address, owner());
    env.perps.set_market(0, cfg);
    close(env, alice());
    assert_eq!(bal(env, alice()), 990 * USDC);
}

// ------------------------------------------------------------------ liquidation

#[test]
fn liquidation_pays_liquidator() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    set_price(env, 90_500);
    assert!(env.perps.position_status(alice(), 0).liquidatable);
    let pool_before = env.perps.pool_amount();

    prank(env.perps.contract_address, bob());
    env.perps.liquidate(alice(), 0);
    assert_eq!(bal(env, bob()), 1 * USDC);
    assert_eq!(env.perps.get_position(alice(), 0).size, 0);
    // pool gets the 950 loss + 70% of the 4.525 close fee + the 39.475 remainder
    assert_eq!(env.perps.pool_amount() - pool_before, 992_642_500_000_000_000_000);
}

#[test]
#[should_panic(expected: 'NOT_LIQUIDATABLE')]
fn healthy_position_cannot_be_liquidated() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    set_price(env, 91_000);
    prank(env.perps.contract_address, bob());
    env.perps.liquidate(alice(), 0);
}

// ------------------------------------------------------------------ funding

#[test]
fn crowded_side_pays_funding_to_pool() {
    let env = setup();
    enable_funding(env);
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    let (rate, longs_pay) = env.perps.funding_rate(0);
    assert_eq!(rate, MAX_FUNDING_FACTOR);
    assert!(longs_pay);

    advance(3600);
    set_price(env, 100_000);
    let owed = env.perps.position_status(alice(), 0).funding_owed;
    // 0.1% per hour on 10k notional = ~10 USD
    assert!(owed > 9_999 * E18 / 1000 && owed <= 10 * E18, "funding {}", owed);

    let before = env.perps.pool_amount();
    close(env, alice());
    // plus one more second of funding while the close order waits for its fill, and
    // sub-micro-USDC payout dust, which also goes to the pool
    let gained = env.perps.pool_amount() - before;
    let expected = owed + 3_500_000_000_000_000_000;
    assert!(gained >= expected && gained - expected < 10_000_000_000_000_000, "gained {}", gained);
}

#[test]
fn balanced_book_pays_no_funding() {
    let env = setup();
    enable_funding(env);
    fund(env, alice(), 1_000 * USDC);
    fund(env, bob(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    open(env, bob(), false, 1_000 * USDC, tenth());
    let (rate, _) = env.perps.funding_rate(0);
    assert_eq!(rate, 0);
    // alice was alone for the one second before bob's order filled; nothing accrues after that
    let alice_owed = env.perps.position_status(alice(), 0).funding_owed;
    assert!(alice_owed < E18 / 100, "owed {}", alice_owed);
    advance(3600);
    set_price(env, 100_000);
    assert_eq!(env.perps.position_status(alice(), 0).funding_owed, alice_owed);
    assert_eq!(env.perps.position_status(bob(), 0).funding_owed, 0);
}

// ------------------------------------------------------------------ liquidity

#[test]
#[should_panic(expected: 'COOLDOWN')]
fn lp_cooldown() {
    let env = setup();
    prank(env.perps.contract_address, lp());
    env.perps.create_withdraw_order(E18, 0);
}

#[test]
fn lp_bears_trader_pnl() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    set_price(env, 110_000);
    // pool value marks alice's open 1000 USD profit against the LPs
    assert_eq!(env.perps.pool_value(), 1_000_003_500_000_000_000_000_000 - 1_000 * E18);
    close(env, alice());

    advance(3600);
    let shares = env.perps.shares_of(lp());
    let out = withdraw(env, lp(), shares);
    assert_eq!(out, 999_007_350_000);
    assert_eq!(env.perps.total_shares(), 0);
}

#[test]
fn second_lp_gets_fair_shares() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    set_price(env, 90_000 + 20_000); // trader up 1000 -> pool worth less
    fund(env, bob(), 1_000 * USDC);
    let shares = deposit(env, bob(), 1_000 * USDC);
    let value = env.perps.pool_value();
    let supply = env.perps.total_shares();
    // bob's slice of the pool is worth what he paid (within rounding)
    let worth = shares * value / supply;
    assert!(worth <= 1_000 * E18 && worth > 1_000 * E18 - 1_000_000, "worth {}", worth);
}

#[test]
fn donations_do_not_move_share_price() {
    let env = setup();
    let value = env.perps.pool_value();
    IMockERC20Dispatcher { contract_address: env.usdc }
        .mint(env.perps.contract_address, 500_000 * USDC);
    assert_eq!(env.perps.pool_value(), value);
}

// ------------------------------------------------------------------ post-quantum gate

fn pq_env() -> (Env, ContractAddress, ContractAddress) {
    let env = setup();
    let pq_class = class_hash("MockPqAccount");
    let pq_acct = deploy("MockPqAccount", array![]);
    let ecdsa_acct = deploy("MockEcdsaAccount", array![]);
    prank(env.perps.contract_address, owner());
    env.perps.set_allowed_class(pq_class, true);
    fund(env, pq_acct, 1_000 * USDC);
    fund(env, ecdsa_acct, 1_000 * USDC);
    (env, pq_acct, ecdsa_acct)
}

#[test]
fn pq_account_can_trade_when_pq_only() {
    let (env, pq_acct, _) = pq_env();
    prank(env.perps.contract_address, owner());
    env.perps.set_pq_only(true);
    open(env, pq_acct, true, 1_000 * USDC, tenth());
    assert_eq!(env.perps.get_position(pq_acct, 0).size, tenth());
}

#[test]
#[should_panic(expected: 'PQ_ACCOUNT_REQUIRED')]
fn ecdsa_account_blocked_when_pq_only() {
    let (env, _, ecdsa_acct) = pq_env();
    prank(env.perps.contract_address, owner());
    env.perps.set_pq_only(true);
    open(env, ecdsa_acct, true, 1_000 * USDC, tenth());
}

#[test]
#[should_panic(expected: 'PQ_ACCOUNT_REQUIRED')]
fn ecdsa_lp_blocked_when_pq_only() {
    let (env, _, ecdsa_acct) = pq_env();
    prank(env.perps.contract_address, owner());
    env.perps.set_pq_only(true);
    prank(env.perps.contract_address, ecdsa_acct);
    env.perps.create_deposit_order(1_000 * USDC, 0);
}

#[test]
fn exits_stay_open_after_pq_switch() {
    let (env, _, ecdsa_acct) = pq_env();
    open(env, ecdsa_acct, true, 1_000 * USDC, tenth());
    prank(env.perps.contract_address, owner());
    env.perps.set_pq_only(true);
    close(env, ecdsa_acct);
    assert_eq!(bal(env, ecdsa_acct), 990 * USDC);
}

// ------------------------------------------------------------------ admin

#[test]
#[should_panic(expected: 'Caller is not the owner')]
fn only_owner_adds_markets() {
    let env = setup();
    prank(env.perps.contract_address, alice());
    env.perps.add_market(btc_config());
}

#[test]
#[should_panic(expected: 'MAINT')]
fn maintenance_must_be_below_initial_margin() {
    let env = setup();
    let mut cfg = btc_config();
    cfg.maint_margin_bps = 500; // 5% * 20x = 100%
    prank(env.perps.contract_address, owner());
    env.perps.add_market(cfg);
}

#[test]
#[should_panic(expected: 'PAUSED')]
fn pause_blocks_trading() {
    let env = setup();
    prank(env.perps.contract_address, owner());
    env.perps.set_paused(true);
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
}

// ------------------------------------------------------------------ test faucet token

#[test]
fn test_usd_faucet_once_a_day() {
    start_cheat_block_timestamp_global(T0);
    let t = deploy("TestUsd", array![bob().into(), 5, 0]);
    let d = ITestUsdDispatcher { contract_address: t };
    prank(t, alice());
    d.faucet();
    assert_eq!(IERC20Dispatcher { contract_address: t }.balance_of(alice()), FAUCET_AMOUNT);
    assert_eq!(d.next_claim_at(alice()), T0 + 86400);
    advance(86400);
    prank(t, alice());
    d.faucet();
    assert_eq!(IERC20Dispatcher { contract_address: t }.balance_of(alice()), 2 * FAUCET_AMOUNT);
}

#[test]
#[should_panic(expected: 'FAUCET_COOLDOWN')]
fn test_usd_faucet_cooldown() {
    start_cheat_block_timestamp_global(T0);
    let t = deploy("TestUsd", array![bob().into(), 5, 0]);
    prank(t, alice());
    ITestUsdDispatcher { contract_address: t }.faucet();
    prank(t, alice());
    ITestUsdDispatcher { contract_address: t }.faucet();
}

// ------------------------------------------------------------------ oracle router

fn router_env() -> (
    IPragmaOracleDispatcher, IQubytPriceFeedDispatcher, IQubytPriceFeedDispatcher, ContractAddress,
) {
    start_cheat_block_timestamp_global(T0);
    // two feeds stand in for Pragma and for our keeper feed (both speak the Pragma ABI)
    let pragma = deploy_feed();
    let feed = deploy_feed();
    let pragma_addr = pragma.contract_address;
    let feed_addr = feed.contract_address;
    prank(pragma_addr, owner());
    pragma.force_price(BTC, 100_000 * P8);
    prank(feed_addr, owner());
    feed.force_price('AAPL/USD', 200 * P8);
    let router = deploy(
        "QubytOracleRouter", array![owner().into(), pragma_addr.into(), feed_addr.into(), 1],
    );
    (IPragmaOracleDispatcher { contract_address: router }, pragma, feed, router)
}

#[test]
fn router_sends_each_pair_to_its_source() {
    let (r, _, _, router) = router_env();
    prank(router, owner());
    IQubytOracleRouterDispatcher { contract_address: router }
        .set_sources(array![('AAPL/USD', SOURCE_FEED)].span());
    assert_eq!(r.get_data_median(DataType::SpotEntry(BTC)).price, 100_000 * P8);
    assert_eq!(r.get_data_median(DataType::SpotEntry('AAPL/USD')).price, 200 * P8);
}

#[test]
fn router_defaults_to_pragma() {
    let (r, _, _, _) = router_env();
    // AAPL is only in the feed; unrouted it reads Pragma, which has no price for it
    assert_eq!(r.get_data_median(DataType::SpotEntry('AAPL/USD')).price, 0);
}

#[test]
#[should_panic(expected: 'ORACLE_SOURCES')]
fn router_enforces_pragma_source_count() {
    let (r, _, _, router) = router_env();
    prank(router, owner());
    IQubytOracleRouterDispatcher { contract_address: router }.set_min_pragma_sources(3);
    r.get_data_median(DataType::SpotEntry(BTC));
}

#[test]
#[should_panic(expected: 'Caller is not the owner')]
fn router_only_owner_routes() {
    let (_, _, _, router) = router_env();
    prank(router, alice());
    IQubytOracleRouterDispatcher { contract_address: router }
        .set_sources(array![(BTC, SOURCE_FEED)].span());
}

#[test]
fn perps_trade_a_stock_through_the_router() {
    let (_, _, feed, router) = router_env();
    prank(router, owner());
    IQubytOracleRouterDispatcher { contract_address: router }
        .set_sources(array![('AAPL/USD', SOURCE_FEED)].span());
    let env = setup();
    prank(env.perps.contract_address, owner());
    env.perps.set_oracle(router, 900, 1);
    let mut cfg = btc_config();
    cfg.pair_id = 'AAPL/USD';
    cfg.max_leverage = 10;
    cfg.maint_margin_bps = 100;
    prank(env.perps.contract_address, owner());
    let id = env.perps.add_market(cfg);
    assert_eq!(env.perps.oracle_price(id), 200 * E18);
    fund(env, alice(), 1_000 * USDC);
    prank(env.perps.contract_address, alice());
    let oid = env.perps.create_increase_order(id, true, 1_000 * USDC, 10 * E18, 1_000 * E18);
    advance(1);
    push_both(feed, 'AAPL/USD', 201 * P8);
    prank(env.perps.contract_address, executor());
    env.perps.execute_order(oid); // 10 AAPL, ~2x
    assert_eq!(env.perps.get_position(alice(), id).size, 10 * E18);
    assert_eq!(env.perps.get_position(alice(), id).entry_price, 201 * E18);
}

// ------------------------------------------------------------------ two-step orders

fn order_long(env: Env, who: ContractAddress) -> u64 {
    fund(env, who, 1_000 * USDC);
    prank(env.perps.contract_address, who);
    env.perps.create_increase_order(0, true, 1_000 * USDC, tenth(), 1_000_000 * E18)
}

#[test]
#[should_panic(expected: 'PRICE_NOT_NEWER')]
fn fill_needs_a_price_newer_than_the_order() {
    let env = setup();
    let id = order_long(env, alice());
    advance(5);
    // nobody published a price since the order: the executor cannot fill it
    prank(env.perps.contract_address, executor());
    env.perps.execute_order(id);
}

#[test]
#[should_panic(expected: 'PRICE_NOT_NEWER')]
fn price_from_the_same_second_is_not_newer() {
    let env = setup();
    let id = order_long(env, alice());
    set_price(env, 100_000); // same block time as the order
    prank(env.perps.contract_address, executor());
    env.perps.execute_order(id);
}

#[test]
#[should_panic(expected: 'STALE_PRICE')]
fn fill_needs_a_recent_price() {
    let env = setup();
    let id = order_long(env, alice());
    advance(1);
    set_price(env, 100_000);
    advance(61); // max_exec_age is 60 s
    prank(env.perps.contract_address, executor());
    env.perps.execute_order(id);
}

#[test]
fn trader_cannot_buy_at_the_old_price() {
    // The attack this design stops: the real price jumps while the on-chain one is still old.
    // The trader orders at once, but the fill uses the next published price, not the old one.
    let env = setup();
    let id = order_long(env, alice());
    advance(1);
    set_price(env, 105_000);
    prank(env.perps.contract_address, executor());
    env.perps.execute_order(id);
    assert_eq!(env.perps.get_position(alice(), 0).entry_price, 105_000 * E18);
}

#[test]
#[should_panic(expected: 'NOT_EXECUTOR')]
fn only_executors_fill() {
    let env = setup();
    let id = order_long(env, alice());
    advance(1);
    set_price(env, 100_000);
    prank(env.perps.contract_address, alice());
    env.perps.execute_order(id);
}

#[test]
#[should_panic(expected: 'NOT_PENDING')]
fn an_order_fills_once() {
    let env = setup();
    let id = order_long(env, alice());
    fill(env, id);
    assert_eq!(env.perps.get_order(id).status, STATUS_EXECUTED);
    fill(env, id);
}

#[test]
fn execution_fee_goes_to_the_executor() {
    let env = setup();
    prank(env.perps.contract_address, owner());
    env.perps.set_order_config(200_000, 120, 60); // 0.20 USDC
    fund(env, alice(), 1_000 * USDC + 200_000);
    prank(env.perps.contract_address, alice());
    let id = env.perps.create_increase_order(0, true, 1_000 * USDC, tenth(), 1_000_000 * E18);
    assert_eq!(env.perps.escrowed(), 1_000 * USDC + 200_000);
    assert_eq!(env.perps.pending_orders(0, 10).len(), 1);
    fill(env, id);
    assert_eq!(bal(env, executor()), 200_000);
    assert_eq!(env.perps.escrowed(), 0);
    assert_eq!(env.perps.get_position(alice(), 0).collateral, 995 * E18);
    assert_eq!(env.perps.pending_orders(0, 10).len(), 0);
}

#[test]
#[should_panic(expected: 'TOO_EARLY')]
fn account_cannot_cancel_right_away() {
    let env = setup();
    let id = order_long(env, alice());
    advance(119);
    prank(env.perps.contract_address, alice());
    env.perps.cancel_order(id);
}

#[test]
fn account_cancel_after_delay_refunds_everything() {
    let env = setup();
    prank(env.perps.contract_address, owner());
    env.perps.set_order_config(200_000, 120, 60);
    fund(env, alice(), 1_000 * USDC + 200_000);
    prank(env.perps.contract_address, alice());
    let id = env.perps.create_increase_order(0, true, 1_000 * USDC, tenth(), 1_000_000 * E18);
    assert_eq!(bal(env, alice()), 0);
    advance(120);
    prank(env.perps.contract_address, alice());
    env.perps.cancel_order(id);
    assert_eq!(bal(env, alice()), 1_000 * USDC + 200_000);
    assert_eq!(env.perps.get_order(id).status, STATUS_CANCELLED);
    assert_eq!(env.perps.escrowed(), 0);
}

#[test]
#[should_panic(expected: 'NOT_YOUR_ORDER')]
fn others_cannot_cancel_your_order() {
    let env = setup();
    let id = order_long(env, alice());
    advance(200);
    prank(env.perps.contract_address, bob());
    env.perps.cancel_order(id);
}

#[test]
fn executor_cancels_an_unfillable_order_and_keeps_the_fee() {
    let env = setup();
    prank(env.perps.contract_address, owner());
    env.perps.set_order_config(200_000, 120, 60);
    fund(env, alice(), 1_000 * USDC + 200_000);
    prank(env.perps.contract_address, alice());
    // acceptable price below market: the fill would revert with SLIPPAGE
    let id = env.perps.create_increase_order(0, true, 1_000 * USDC, tenth(), 99_000 * E18);
    prank(env.perps.contract_address, executor());
    env.perps.cancel_order(id);
    assert_eq!(bal(env, alice()), 1_000 * USDC);
    assert_eq!(bal(env, executor()), 200_000);
}

#[test]
fn withdraw_order_escrows_shares_and_cancel_returns_them() {
    let env = setup();
    advance(3600);
    let shares = env.perps.shares_of(lp());
    prank(env.perps.contract_address, lp());
    let id = env.perps.create_withdraw_order(shares, 0);
    assert_eq!(env.perps.shares_of(lp()), 0);
    advance(120);
    prank(env.perps.contract_address, lp());
    env.perps.cancel_order(id);
    assert_eq!(env.perps.shares_of(lp()), shares);
}

#[test]
#[should_panic(expected: 'PRICE_NOT_NEWER')]
fn lp_withdrawal_needs_fresh_prices_when_traders_are_open() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    advance(3600);
    set_price(env, 100_000);
    let shares = env.perps.shares_of(lp());
    prank(env.perps.contract_address, lp());
    let id = env.perps.create_withdraw_order(shares / 2, 0);
    // no price after the order: the pool cannot be valued for it yet
    prank(env.perps.contract_address, executor());
    env.perps.execute_order(id);
}

#[test]
#[should_panic(expected: 'OPPOSITE_SIDE')]
fn opposite_order_rejected_up_front() {
    let env = setup();
    fund(env, alice(), 2_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    prank(env.perps.contract_address, alice());
    env.perps.create_increase_order(0, false, 1_000 * USDC, tenth(), 0);
}

// ------------------------------------------------------------------ market hours

fn close_btc(env: Env, closed: bool) {
    prank(env.perps.contract_address, executor());
    env.perps.set_markets_closed(array![(0, closed)].span());
}

#[test]
#[should_panic(expected: 'MARKET_CLOSED')]
fn closed_market_takes_no_orders() {
    let env = setup();
    close_btc(env, true);
    order_long(env, alice());
}

#[test]
#[should_panic(expected: 'MARKET_CLOSED')]
fn closed_market_does_not_fill_waiting_orders() {
    let env = setup();
    let id = order_long(env, alice());
    close_btc(env, true);
    fill(env, id);
}

#[test]
#[should_panic(expected: 'MARKET_CLOSED')]
fn closed_market_cannot_be_liquidated() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    set_price(env, 90_500);
    close_btc(env, true);
    prank(env.perps.contract_address, bob());
    env.perps.liquidate(alice(), 0);
}

#[test]
fn closed_market_is_valued_at_its_last_price() {
    let env = setup();
    fund(env, alice(), 1_000 * USDC);
    open(env, alice(), true, 1_000 * USDC, tenth());
    set_price(env, 110_000);
    close_btc(env, true);
    // the weekend: no BTC price for two days, yet the pool can still be valued and LPs served
    advance(2 * 86400);
    assert_eq!(env.perps.pool_value(), 1_000_003_500_000_000_000_000_000 - 1_000 * E18);
    fund(env, bob(), 1_000 * USDC);
    prank(env.perps.contract_address, bob());
    let id = env.perps.create_deposit_order(1_000 * USDC, 0);
    advance(1);
    prank(env.perps.contract_address, executor());
    env.perps.execute_order(id);
    assert!(env.perps.shares_of(bob()) > 0);
    // reopening: trading resumes once fresh prices arrive
    close_btc(env, false);
    close(env, alice());
    assert_eq!(env.perps.get_position(alice(), 0).size, 0);
}

#[test]
#[should_panic(expected: 'NOT_EXECUTOR')]
fn strangers_cannot_close_markets() {
    let env = setup();
    prank(env.perps.contract_address, alice());
    env.perps.set_markets_closed(array![(0, true)].span());
}
