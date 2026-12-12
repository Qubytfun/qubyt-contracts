//! QubytPerps: oracle-priced perpetual futures with a single USDC liquidity pool.
//!
//! - Traders open long/short positions on synthetic markets (BTC/USD, ETH/USD, STRK/USD, ...)
//!   with USDC margin. One position per (trader, market); isolated margin.
//! - Two-step orders: every trade and every LP deposit/withdrawal is first an ORDER (funds are
//!   escrowed), then an executor (keeper) fills it with a price published AFTER the order was
//!   made. Nobody can trade at a price they already know is old, which is what lets an
//!   oracle-priced pool survive slow price updates.
//! - Markets that follow real-world trading hours (stocks, gold, FX) can be marked closed; while
//!   closed nothing trades or liquidates there and the pool values them at their last price.
//! - The liquidity pool (QLP shares) is the counterparty to every trade: it pays winners and
//!   keeps what losers lose.
//! - Prices come from an oracle with Pragma's ABI (Pragma or `QubytPriceFeed`).
//! - Funding: the bigger side (by open interest) pays the pool every second, up to
//!   `funding_factor` per second when one side holds all the open interest.
//! - Post-quantum gate: with `pq_only` on, only accounts whose class hash is allowlisted
//!   (e.g. Falcon-512 accounts) can open positions or add liquidity. Exits are always open.
//!
//! Units: USD values and prices are 1e18-scaled. Sizes are 1e18-scaled units of the base asset.
//! Collateral token amounts are converted with `collateral_scale` = 10^(18 - decimals).
//!
//! Prototype: testnet first.

use starknet::{ClassHash, ContractAddress};

#[derive(Drop, Copy, Serde, starknet::Store, PartialEq, Debug)]
pub struct MarketConfig {
    /// Oracle pair id, e.g. 'BTC/USD'.
    pub pair_id: felt252,
    /// New exposure (increase) is allowed only while active. Exits always work.
    pub active: bool,
    /// Whole-number max leverage, 1..=100.
    pub max_leverage: u32,
    /// Maintenance margin as bps of notional. Must be below the initial margin (1/max_leverage).
    pub maint_margin_bps: u32,
    /// Trading fee on notional, open and close, in bps.
    pub taker_fee_bps: u32,
    /// Execution spread around the oracle price, in bps.
    pub spread_bps: u32,
    /// Max open interest per side, 1e18 USD.
    pub max_oi_usd: u256,
    /// Funding per second at full imbalance, 1e18 = 100%.
    pub funding_factor: u256,
}

#[derive(Drop, Copy, Serde, starknet::Store, Default, PartialEq, Debug)]
pub struct SideState {
    /// Sum of position sizes.
    pub size: u256,
    /// Sum of floor(size * entry_price / 1e18).
    pub entry_notional: u256,
    /// Cumulative funding paid by this side, USD (1e18) per 1e18 of size.
    pub funding_idx: u256,
    /// Sum of floor(size * funding_idx_at_entry / 1e18).
    pub idx_weight: u256,
}

#[derive(Drop, Copy, Serde, starknet::Store, Default, PartialEq, Debug)]
pub struct Position {
    pub size: u256,
    pub is_long: bool,
    /// Average entry price, 1e18 USD.
    pub entry_price: u256,
    /// Margin, 1e18 USD.
    pub collateral: u256,
    /// Side funding index at the last settlement.
    pub funding_idx: u256,
    pub last_change: u64,
}

pub const ORDER_INCREASE: u8 = 1;
pub const ORDER_DECREASE: u8 = 2;
pub const ORDER_DEPOSIT: u8 = 3;
pub const ORDER_WITHDRAW: u8 = 4;

pub const STATUS_PENDING: u8 = 1;
pub const STATUS_EXECUTED: u8 = 2;
pub const STATUS_CANCELLED: u8 = 3;

#[derive(Drop, Copy, Serde, starknet::Store, PartialEq, Debug)]
pub struct Order {
    /// ORDER_INCREASE / ORDER_DECREASE / ORDER_DEPOSIT / ORDER_WITHDRAW
    pub kind: u8,
    /// STATUS_PENDING / STATUS_EXECUTED / STATUS_CANCELLED
    pub status: u8,
    pub account: ContractAddress,
    pub market_id: u32,
    pub is_long: bool,
    /// increase: collateral (tokens, escrowed); decrease: collateral_out (tokens);
    /// deposit: tokens (escrowed); withdraw: shares (escrowed)
    pub amount: u256,
    /// increase / decrease: size delta (1e18 base units)
    pub size_delta: u256,
    /// increase / decrease: acceptable price (1e18); deposit: min shares; withdraw: min tokens
    pub limit: u256,
    /// tokens paid to the executor that fills it (refunded if the account cancels)
    pub execution_fee: u256,
    pub created_at: u64,
}

#[derive(Drop, Copy, Serde, Default, PartialEq, Debug)]
pub struct PositionStatus {
    pub mark_price: u256,
    pub notional: u256,
    pub pnl: u256,
    pub pnl_negative: bool,
    pub funding_owed: u256,
    pub close_fee: u256,
    pub equity: u256,
    pub equity_negative: bool,
    pub maintenance: u256,
    pub liquidatable: bool,
}

#[starknet::interface]
pub trait IQubytPerps<T> {
    // ---- orders: made by the account, filled later by an executor at a newer price ----
    /// Order to open or grow a position. Escrows `collateral_amount` + the execution fee (tokens).
    /// `acceptable_price` (1e18): longs fill at or below it, shorts at or above it.
    fn create_increase_order(
        ref self: T,
        market_id: u32,
        is_long: bool,
        collateral_amount: u256,
        size_delta: u256,
        acceptable_price: u256,
    ) -> u64;
    /// Order to shrink or close a position (size_delta == size closes it and pays everything out)
    /// and/or withdraw `collateral_out` (tokens) from what stays open. Escrows the execution fee.
    /// `acceptable_price`: longs fill at or above it, shorts at or below it.
    fn create_decrease_order(
        ref self: T, market_id: u32, size_delta: u256, collateral_out: u256, acceptable_price: u256,
    ) -> u64;
    /// LP deposit order. Escrows `amount` + the execution fee (tokens).
    fn create_deposit_order(ref self: T, amount: u256, min_shares: u256) -> u64;
    /// LP withdrawal order. Escrows `shares` (and the execution fee in tokens).
    fn create_withdraw_order(ref self: T, shares: u256, min_amount: u256) -> u64;
    /// Executor only. Fills a pending order with prices published after it was made (and no
    /// older than `max_exec_age`). Reverts if it cannot be filled; the executor then cancels it.
    fn execute_order(ref self: T, order_id: u64);
    /// The account may cancel its own order after `cancel_delay` (everything refunded); an
    /// executor may cancel any pending order (the execution fee goes to the executor).
    fn cancel_order(ref self: T, order_id: u64);

    // ---- instant actions that cannot be gamed with an old price ----
    fn add_collateral(ref self: T, market_id: u32, amount: u256);
    /// Permissionless. Closes an under-margined position; the caller earns `liquidation_fee`.
    fn liquidate(ref self: T, trader: ContractAddress, market_id: u32);
    /// Permissionless: sends the protocol's fee share to `fee_recipient`.
    fn claim_protocol_fees(ref self: T) -> u256;

    // ---- views ----
    fn market_count(self: @T) -> u32;
    fn get_market(self: @T, market_id: u32) -> MarketConfig;
    fn get_side(self: @T, market_id: u32, is_long: bool) -> SideState;
    fn get_position(self: @T, trader: ContractAddress, market_id: u32) -> Position;
    fn position_status(self: @T, trader: ContractAddress, market_id: u32) -> PositionStatus;
    /// Current funding rate per second (1e18 = 100%) and whether longs pay.
    fn funding_rate(self: @T, market_id: u32) -> (u256, bool);
    fn oracle_price(self: @T, market_id: u32) -> u256;
    /// Pool cash available to LPs, 1e18 USD.
    fn pool_amount(self: @T) -> u256;
    /// Pool value marked to the oracle (cash - trader unrealized pnl + pending funding).
    fn pool_value(self: @T) -> u256;
    fn total_shares(self: @T) -> u256;
    fn shares_of(self: @T, lp: ContractAddress) -> u256;
    fn lp_unlock_at(self: @T, lp: ContractAddress) -> u64;
    fn protocol_fees(self: @T) -> u256;
    fn collateral_token(self: @T) -> ContractAddress;
    fn is_pq_only(self: @T) -> bool;
    fn is_allowed_class(self: @T, class_hash: ClassHash) -> bool;
    /// (oracle, max_age_seconds, min_sources)
    fn oracle_config(self: @T) -> (ContractAddress, u64, u32);
    /// (fee_recipient, protocol_fee_bps, lp_cooldown, max_util_bps, liquidation_fee,
    /// min_collateral, paused)
    fn params(self: @T) -> (ContractAddress, u32, u64, u32, u256, u256, bool);
    fn order_count(self: @T) -> u64;
    fn get_order(self: @T, order_id: u64) -> Order;
    /// Pending orders among ids [start, start + limit).
    fn pending_orders(self: @T, start: u64, limit: u32) -> Array<(u64, Order)>;
    /// (execution_fee tokens, cancel_delay seconds, max_exec_age seconds)
    fn order_config(self: @T) -> (u256, u64, u64);
    fn is_executor(self: @T, who: ContractAddress) -> bool;
    fn is_market_closed(self: @T, market_id: u32) -> bool;
    /// Tokens held for pending orders (not part of the pool).
    fn escrowed(self: @T) -> u256;

    // ---- owner ----
    fn add_market(ref self: T, config: MarketConfig) -> u32;
    fn set_market(ref self: T, market_id: u32, config: MarketConfig);
    fn set_oracle(ref self: T, oracle: ContractAddress, max_age: u64, min_sources: u32);
    fn set_paused(ref self: T, paused: bool);
    fn set_pq_only(ref self: T, pq_only: bool);
    fn set_allowed_class(ref self: T, class_hash: ClassHash, allowed: bool);
    fn set_fee_recipient(ref self: T, recipient: ContractAddress);
    fn set_protocol_fee_bps(ref self: T, bps: u32);
    fn set_lp_cooldown(ref self: T, seconds: u64);
    fn set_max_util_bps(ref self: T, bps: u32);
    fn set_liquidation_fee(ref self: T, usd: u256);
    fn set_min_collateral(ref self: T, usd: u256);
    fn set_executor(ref self: T, who: ContractAddress, allowed: bool);
    fn set_order_config(ref self: T, execution_fee: u256, cancel_delay: u64, max_exec_age: u64);
    /// Owner or executor: open/close markets for trading hours.
    fn set_markets_closed(ref self: T, markets: Span<(u32, bool)>);
}

pub const E18: u256 = 1_000_000_000_000_000_000;
pub const BPS: u256 = 10000;
/// Funding cap: 0.1% per hour at full imbalance.
pub const MAX_FUNDING_FACTOR: u256 = 277_777_777_777; // 1e18 * 0.001 / 3600, floored
pub const MAX_LIQ_FEE: u256 = 50_000_000_000_000_000_000; // 50 USD

#[starknet::contract]
pub mod QubytPerps {
    use core::num::traits::{WideMul, Zero};
    use openzeppelin_access::ownable::OwnableComponent;
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::syscalls::get_class_hash_at_syscall;
    use starknet::{
        ClassHash, ContractAddress, SyscallResultTrait, get_block_timestamp, get_caller_address,
        get_contract_address,
    };
    use crate::oracle::{DataType, IPragmaOracleDispatcher, IPragmaOracleDispatcherTrait};
    use super::{
        BPS, E18, MAX_FUNDING_FACTOR, MAX_LIQ_FEE, MarketConfig, ORDER_DECREASE, ORDER_DEPOSIT,
        ORDER_INCREASE, ORDER_WITHDRAW, Order, Position, PositionStatus, STATUS_CANCELLED,
        STATUS_EXECUTED, STATUS_PENDING, SideState,
    };

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableMixinImpl =
        OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        collateral: ContractAddress,
        collateral_scale: u256,
        oracle: ContractAddress,
        max_oracle_age: u64,
        min_oracle_sources: u32,
        fee_recipient: ContractAddress,
        protocol_fee_bps: u32,
        lp_cooldown: u64,
        max_util_bps: u32,
        liquidation_fee: u256,
        min_collateral: u256,
        paused: bool,
        pq_only: bool,
        allowed_class: Map<ClassHash, bool>,
        market_count: u32,
        markets: Map<u32, MarketConfig>,
        last_funding: Map<u32, u64>,
        sides: Map<(u32, bool), SideState>,
        positions: Map<(ContractAddress, u32), Position>,
        pool_amount: u256,
        protocol_fees: u256,
        total_shares: u256,
        shares: Map<ContractAddress, u256>,
        lp_unlock: Map<ContractAddress, u64>,
        executors: Map<ContractAddress, bool>,
        orders: Map<u64, Order>,
        order_count: u64,
        execution_fee: u256,
        cancel_delay: u64,
        max_exec_age: u64,
        market_closed: Map<u32, bool>,
        escrowed: u256,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        PositionIncreased: PositionIncreased,
        PositionDecreased: PositionDecreased,
        CollateralAdded: CollateralAdded,
        Liquidated: Liquidated,
        LiquidityAdded: LiquidityAdded,
        LiquidityRemoved: LiquidityRemoved,
        MarketSet: MarketSet,
        ProtocolFeesClaimed: ProtocolFeesClaimed,
        ConfigChanged: ConfigChanged,
        OrderCreated: OrderCreated,
        OrderExecuted: OrderExecuted,
        OrderCancelled: OrderCancelled,
        MarketClosed: MarketClosed,
    }

    #[derive(Drop, starknet::Event)]
    pub struct OrderCreated {
        #[key]
        pub order_id: u64,
        #[key]
        pub account: ContractAddress,
        pub order: Order,
    }

    #[derive(Drop, starknet::Event)]
    pub struct OrderExecuted {
        #[key]
        pub order_id: u64,
        #[key]
        pub account: ContractAddress,
        pub executor: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct OrderCancelled {
        #[key]
        pub order_id: u64,
        #[key]
        pub account: ContractAddress,
        pub by: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct MarketClosed {
        #[key]
        pub market_id: u32,
        pub closed: bool,
    }

    #[derive(Drop, starknet::Event)]
    pub struct PositionIncreased {
        #[key]
        pub trader: ContractAddress,
        #[key]
        pub market_id: u32,
        pub is_long: bool,
        pub size_delta: u256,
        pub price: u256,
        pub fee: u256,
        pub size: u256,
        pub collateral: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct PositionDecreased {
        #[key]
        pub trader: ContractAddress,
        #[key]
        pub market_id: u32,
        pub is_long: bool,
        pub size_delta: u256,
        pub price: u256,
        pub pnl: u256,
        pub pnl_negative: bool,
        pub fee: u256,
        pub funding: u256,
        pub payout: u256,
        pub size: u256,
        pub collateral: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CollateralAdded {
        #[key]
        pub trader: ContractAddress,
        #[key]
        pub market_id: u32,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Liquidated {
        #[key]
        pub trader: ContractAddress,
        #[key]
        pub market_id: u32,
        pub liquidator: ContractAddress,
        pub is_long: bool,
        pub size: u256,
        pub price: u256,
        pub reward: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct LiquidityAdded {
        #[key]
        pub lp: ContractAddress,
        pub amount: u256,
        pub shares: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct LiquidityRemoved {
        #[key]
        pub lp: ContractAddress,
        pub amount: u256,
        pub shares: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct MarketSet {
        #[key]
        pub market_id: u32,
        pub config: MarketConfig,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ProtocolFeesClaimed {
        pub recipient: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ConfigChanged {
        #[key]
        pub what: felt252,
        pub value: felt252,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        collateral: ContractAddress,
        collateral_decimals: u8,
        oracle: ContractAddress,
        fee_recipient: ContractAddress,
    ) {
        self.ownable.initializer(owner);
        assert(collateral.is_non_zero() && oracle.is_non_zero(), 'ZERO_ADDR');
        assert(fee_recipient.is_non_zero(), 'ZERO_ADDR');
        assert(collateral_decimals <= 18, 'DECIMALS');
        self.collateral.write(collateral);
        self.collateral_scale.write(pow10(18 - collateral_decimals.into()));
        self.oracle.write(oracle);
        self.max_oracle_age.write(120);
        self.min_oracle_sources.write(1);
        self.fee_recipient.write(fee_recipient);
        self.protocol_fee_bps.write(3000);
        self.lp_cooldown.write(3600);
        self.max_util_bps.write(8000);
        self.liquidation_fee.write(E18); // 1 USD
        self.min_collateral.write(5 * E18); // 5 USD
        self.cancel_delay.write(120);
        self.max_exec_age.write(60);
    }

    // ------------------------------------------------------------------ math

    fn pow10(n: u32) -> u256 {
        let mut r: u256 = 1;
        for _ in 0..n {
            r *= 10;
        }
        r
    }

    /// floor(a * b / c) with a 512-bit intermediate.
    pub fn mul_div(a: u256, b: u256, c: u256) -> u256 {
        let c_nz: NonZero<u256> = c.try_into().expect('MUL_DIV_ZERO');
        let prod = WideMul::wide_mul(a, b);
        let (q, _r) = core::integer::u512_safe_div_rem_by_u256(prod, c_nz);
        assert(q.limb2 == 0 && q.limb3 == 0, 'MUL_DIV_OVERFLOW');
        u256 { low: q.limb0, high: q.limb1 }
    }

    fn min(a: u256, b: u256) -> u256 {
        if a < b {
            a
        } else {
            b
        }
    }

    fn sat_sub(a: u256, b: u256) -> u256 {
        if a > b {
            a - b
        } else {
            0
        }
    }

    fn notional(size: u256, price: u256) -> u256 {
        mul_div(size, price, E18)
    }

    /// Price moved against the trader by the spread: longs buy higher / sell lower.
    fn exec_price(price: u256, spread_bps: u32, is_long: bool, increase: bool) -> u256 {
        if is_long == increase {
            mul_div(price, BPS + spread_bps.into(), BPS)
        } else {
            mul_div(price, BPS - spread_bps.into(), BPS)
        }
    }

    /// (|pnl|, negative) of `size` opened at `entry`, marked at `price`.
    fn pnl_of(size: u256, entry: u256, price: u256, is_long: bool) -> (u256, bool) {
        let now_n = notional(size, price);
        let entry_n = notional(size, entry);
        let (diff, up) = if now_n >= entry_n {
            (now_n - entry_n, true)
        } else {
            (entry_n - now_n, false)
        };
        // longs gain when the price went up, shorts when it went down
        (diff, diff > 0 && is_long != up)
    }

    fn validate_market(c: @MarketConfig) {
        let c = *c;
        assert(c.pair_id != 0, 'PAIR');
        assert(c.max_leverage >= 1 && c.max_leverage <= 100, 'LEVERAGE');
        assert(c.maint_margin_bps >= 10, 'MAINT');
        // initial margin (BPS / max_leverage) must exceed maintenance margin
        assert(c.maint_margin_bps * c.max_leverage < 10000, 'MAINT');
        assert(c.taker_fee_bps <= 100, 'FEE');
        assert(c.spread_bps <= 100, 'SPREAD');
        assert(c.max_oi_usd > 0, 'MAX_OI');
        assert(c.funding_factor <= MAX_FUNDING_FACTOR, 'FUNDING');
    }

    // ------------------------------------------------------------------ internals

    #[generate_trait]
    impl Internal of InternalTrait {
        fn assert_live(self: @ContractState) {
            assert(!self.paused.read(), 'PAUSED');
        }

        /// New exposure only: with pq_only on, the caller must be an allowlisted account class.
        fn assert_pq(self: @ContractState, who: ContractAddress) {
            if !self.pq_only.read() {
                return;
            }
            let class_hash = get_class_hash_at_syscall(who).unwrap_syscall();
            assert(self.allowed_class.read(class_hash), 'PQ_ACCOUNT_REQUIRED');
        }

        fn market(self: @ContractState, market_id: u32) -> MarketConfig {
            assert(market_id < self.market_count.read(), 'NO_MARKET');
            self.markets.read(market_id)
        }

        /// (price 1e18, timestamp) with no age check. Reverts on thin or zero prices.
        fn read_raw(self: @ContractState, pair_id: felt252) -> (u256, u64) {
            let r = IPragmaOracleDispatcher { contract_address: self.oracle.read() }
                .get_data_median(DataType::SpotEntry(pair_id));
            assert(r.price > 0, 'BAD_PRICE');
            assert(r.num_sources_aggregated >= self.min_oracle_sources.read(), 'ORACLE_SOURCES');
            assert(r.decimals <= 18, 'DECIMALS');
            let p: u256 = r.price.into();
            (p * pow10(18 - r.decimals), r.last_updated_timestamp)
        }

        /// Price no older than `max_age` and, when `after` > 0, published strictly after `after`.
        fn price_with(self: @ContractState, pair_id: felt252, max_age: u64, after: u64) -> u256 {
            let (p, ts) = self.read_raw(pair_id);
            assert(ts + max_age >= get_block_timestamp(), 'STALE_PRICE');
            assert(after == 0 || ts > after, 'PRICE_NOT_NEWER');
            p
        }

        /// Price for views and liquidations: fresh within `max_oracle_age`.
        fn read_price(self: @ContractState, pair_id: felt252) -> u256 {
            self.price_with(pair_id, self.max_oracle_age.read(), 0)
        }

        /// Price to fill an order made at `created_at`: newer than the order, within
        /// `max_exec_age`.
        fn exec_price_for(self: @ContractState, pair_id: felt252, created_at: u64) -> u256 {
            self.price_with(pair_id, self.max_exec_age.read(), created_at)
        }

        /// Price used to value open interest: closed markets use their last price whatever its
        /// age; open ones must be fresh (and newer than `after` when `after` > 0).
        fn mark_price(self: @ContractState, market_id: u32, after: u64) -> u256 {
            let pair_id = self.markets.read(market_id).pair_id;
            if self.market_closed.read(market_id) {
                let (p, _) = self.read_raw(pair_id);
                return p;
            }
            self.price_with(pair_id, self.max_oracle_age.read(), after)
        }

        fn assert_open(self: @ContractState, market_id: u32) {
            assert(!self.market_closed.read(market_id), 'MARKET_CLOSED');
        }

        fn assert_executor(self: @ContractState) {
            assert(self.executors.read(get_caller_address()), 'NOT_EXECUTOR');
        }

        /// Pulls `tokens` from `from` into escrow.
        fn escrow_in(ref self: ContractState, from: ContractAddress, tokens: u256) {
            if tokens == 0 {
                return;
            }
            let ok = IERC20Dispatcher { contract_address: self.collateral.read() }
                .transfer_from(from, get_contract_address(), tokens);
            assert(ok, 'TRANSFER_FROM');
            self.escrowed.write(self.escrowed.read() + tokens);
        }

        /// Releases `tokens` from escrow, sending them to `to` (or keeping them, to = zero).
        fn escrow_out(ref self: ContractState, to: ContractAddress, tokens: u256) {
            if tokens == 0 {
                return;
            }
            self.escrowed.write(self.escrowed.read() - tokens);
            if to.is_non_zero() {
                let ok = IERC20Dispatcher { contract_address: self.collateral.read() }
                    .transfer(to, tokens);
                assert(ok, 'TRANSFER');
            }
        }

        fn new_order(ref self: ContractState, order: Order) -> u64 {
            let id = self.order_count.read();
            self.orders.write(id, order);
            self.order_count.write(id + 1);
            self.emit(OrderCreated { order_id: id, account: order.account, order });
            id
        }

        /// Side funding indexes (long, short) as of now, without writing.
        fn funding_after(self: @ContractState, market_id: u32, price: u256) -> (u256, u256) {
            let long = self.sides.read((market_id, true));
            let short = self.sides.read((market_id, false));
            let last = self.last_funding.read(market_id);
            let now = get_block_timestamp();
            if now <= last {
                return (long.funding_idx, short.funding_idx);
            }
            let (rate, longs_pay) = self.rate_of(market_id, long.size, short.size);
            if rate == 0 {
                return (long.funding_idx, short.funding_idx);
            }
            let dt: u256 = (now - last).into();
            let delta = mul_div(rate * dt, price, E18);
            if longs_pay {
                (long.funding_idx + delta, short.funding_idx)
            } else {
                (long.funding_idx, short.funding_idx + delta)
            }
        }

        fn rate_of(
            self: @ContractState, market_id: u32, long_size: u256, short_size: u256,
        ) -> (u256, bool) {
            let total = long_size + short_size;
            if total == 0 {
                return (0, true);
            }
            let factor = self.markets.read(market_id).funding_factor;
            if long_size >= short_size {
                (mul_div(factor, long_size - short_size, total), true)
            } else {
                (mul_div(factor, short_size - long_size, total), false)
            }
        }

        fn accrue_funding(ref self: ContractState, market_id: u32, price: u256) {
            let (li, si) = self.funding_after(market_id, price);
            let mut long = self.sides.read((market_id, true));
            let mut short = self.sides.read((market_id, false));
            long.funding_idx = li;
            short.funding_idx = si;
            self.sides.write((market_id, true), long);
            self.sides.write((market_id, false), short);
            self.last_funding.write(market_id, get_block_timestamp());
        }

        fn side_add(ref self: ContractState, market_id: u32, p: @Position) {
            let p = *p;
            let key = (market_id, p.is_long);
            let mut s = self.sides.read(key);
            s.size += p.size;
            s.entry_notional += notional(p.size, p.entry_price);
            s.idx_weight += mul_div(p.size, p.funding_idx, E18);
            self.sides.write(key, s);
        }

        fn side_remove(ref self: ContractState, market_id: u32, p: @Position) {
            let p = *p;
            let key = (market_id, p.is_long);
            let mut s = self.sides.read(key);
            s.size -= p.size;
            s.entry_notional = sat_sub(s.entry_notional, notional(p.size, p.entry_price));
            s.idx_weight = sat_sub(s.idx_weight, mul_div(p.size, p.funding_idx, E18));
            self.sides.write(key, s);
        }

        fn status_of(
            self: @ContractState, p: @Position, cfg: @MarketConfig, price: u256, side_idx: u256,
        ) -> PositionStatus {
            let p = *p;
            if p.size == 0 {
                return Default::default();
            }
            let (pnl, pnl_negative) = pnl_of(p.size, p.entry_price, price, p.is_long);
            let funding_owed = mul_div(p.size, sat_sub(side_idx, p.funding_idx), E18);
            let n = notional(p.size, price);
            let close_fee = mul_div(n, (*cfg.taker_fee_bps).into(), BPS);
            let plus = p.collateral + if pnl_negative {
                0
            } else {
                pnl
            };
            let minus = funding_owed + close_fee + if pnl_negative {
                pnl
            } else {
                0
            };
            let (equity, equity_negative) = if plus >= minus {
                (plus - minus, false)
            } else {
                (minus - plus, true)
            };
            let maintenance = mul_div(n, (*cfg.maint_margin_bps).into(), BPS);
            PositionStatus {
                mark_price: price,
                notional: n,
                pnl,
                pnl_negative,
                funding_owed,
                close_fee,
                equity,
                equity_negative,
                maintenance,
                liquidatable: equity_negative || equity < maintenance,
            }
        }

        fn side_idx(self: @ContractState, market_id: u32, is_long: bool) -> u256 {
            self.sides.read((market_id, is_long)).funding_idx
        }

        /// Fee split: protocol share accrues to `protocol_fees`, the rest to the pool.
        fn take_fee(ref self: ContractState, fee: u256) {
            if fee == 0 {
                return;
            }
            let protocol = mul_div(fee, self.protocol_fee_bps.read().into(), BPS);
            self.protocol_fees.write(self.protocol_fees.read() + protocol);
            self.pool_amount.write(self.pool_amount.read() + fee - protocol);
        }

        fn pool_add(ref self: ContractState, usd: u256) {
            self.pool_amount.write(self.pool_amount.read() + usd);
        }

        /// Pays up to `usd` from the pool; returns what was paid.
        fn pool_pay(ref self: ContractState, usd: u256) -> u256 {
            let pool = self.pool_amount.read();
            let paid = min(pool, usd);
            self.pool_amount.write(pool - paid);
            paid
        }

        fn pull(ref self: ContractState, from: ContractAddress, amount: u256) -> u256 {
            if amount == 0 {
                return 0;
            }
            let ok = IERC20Dispatcher { contract_address: self.collateral.read() }
                .transfer_from(from, get_contract_address(), amount);
            assert(ok, 'TRANSFER_FROM');
            amount * self.collateral_scale.read()
        }

        /// Sends floor(usd / scale) tokens; the sub-unit dust goes to the pool. Returns tokens.
        fn push_usd(ref self: ContractState, to: ContractAddress, usd: u256) -> u256 {
            let scale = self.collateral_scale.read();
            let tokens = usd / scale;
            let dust = usd - tokens * scale;
            if dust > 0 {
                self.pool_add(dust);
            }
            if tokens > 0 {
                let ok = IERC20Dispatcher { contract_address: self.collateral.read() }
                    .transfer(to, tokens);
                assert(ok, 'TRANSFER');
            }
            tokens
        }

        /// (pool value, largest single-side OI notional across markets). Prices every market
        /// that has open interest (see `mark_price`).
        fn valuation(self: @ContractState, after: u64) -> (u256, u256) {
            let mut plus = self.pool_amount.read();
            let mut minus: u256 = 0;
            let mut max_side: u256 = 0;
            let count = self.market_count.read();
            for id in 0..count {
                let long = self.sides.read((id, true));
                let short = self.sides.read((id, false));
                if long.size + short.size == 0 {
                    continue;
                }
                let price = self.mark_price(id, after);
                let (li, si) = self.funding_after(id, price);
                let ln = notional(long.size, price);
                let sn = notional(short.size, price);
                // traders' unrealized pnl is the pool's mirror image
                if ln >= long.entry_notional {
                    minus += ln - long.entry_notional;
                } else {
                    plus += long.entry_notional - ln;
                }
                if short.entry_notional >= sn {
                    minus += short.entry_notional - sn;
                } else {
                    plus += sn - short.entry_notional;
                }
                // funding accrued but not yet settled is owed to the pool
                plus += sat_sub(mul_div(long.size, li, E18), long.idx_weight);
                plus += sat_sub(mul_div(short.size, si, E18), short.idx_weight);
                let side_max = if ln > sn {
                    ln
                } else {
                    sn
                };
                if side_max > max_side {
                    max_side = side_max;
                }
            }
            (sat_sub(plus, minus), max_side)
        }
    }

    // ------------------------------------------------------------------ order execution

    #[generate_trait]
    impl Exec of ExecTrait {
        fn do_increase(ref self: ContractState, o: @Order) {
            let o = *o;
            let trader = o.account;
            let market_id = o.market_id;
            let is_long = o.is_long;
            let size_delta = o.size_delta;
            let acceptable_price = o.limit;
            let cfg = self.market(market_id);
            assert(cfg.active, 'MARKET_INACTIVE');
            self.assert_open(market_id);
            let price = self.exec_price_for(cfg.pair_id, o.created_at);
            self.accrue_funding(market_id, price);
            let side_idx = self.side_idx(market_id, is_long);

            let mut p = self.positions.read((trader, market_id));
            if p.size > 0 {
                assert(p.is_long == is_long, 'OPPOSITE_SIDE');
                self.side_remove(market_id, @p);
                // settle funding owed so far
                let owed = mul_div(p.size, sat_sub(side_idx, p.funding_idx), E18);
                assert(p.collateral >= owed, 'LIQUIDATABLE');
                p.collateral -= owed;
                self.pool_add(owed);
            } else {
                p = Position { is_long, ..Default::default() };
            }
            // the escrowed collateral joins the position
            self.escrow_out(Zero::zero(), o.amount);
            p.collateral += o.amount * self.collateral_scale.read();

            let exec = exec_price(price, cfg.spread_bps, is_long, true);
            if is_long {
                assert(exec <= acceptable_price, 'SLIPPAGE');
            } else {
                assert(exec >= acceptable_price, 'SLIPPAGE');
            }
            let delta_n = notional(size_delta, exec);
            let fee = mul_div(delta_n, cfg.taker_fee_bps.into(), BPS);
            assert(p.collateral >= fee, 'NO_COLLATERAL');
            p.collateral -= fee;
            self.take_fee(fee);

            let old_n = notional(p.size, p.entry_price);
            p.size += size_delta;
            p.entry_price = mul_div(old_n + delta_n, E18, p.size);
            p.funding_idx = side_idx;
            p.last_change = get_block_timestamp();

            assert(p.collateral >= self.min_collateral.read(), 'MIN_COLLATERAL');
            assert(
                notional(p.size, price) <= p.collateral * cfg.max_leverage.into(), 'MAX_LEVERAGE',
            );
            let st = self.status_of(@p, @cfg, price, side_idx);
            assert(!st.liquidatable, 'LIQUIDATABLE');

            self.positions.write((trader, market_id), p);
            self.side_add(market_id, @p);

            let side = self.sides.read((market_id, is_long));
            let side_n = notional(side.size, price);
            assert(side_n <= cfg.max_oi_usd, 'MAX_OI');
            assert(
                side_n * BPS <= self.pool_amount.read() * self.max_util_bps.read().into(),
                'POOL_CAP',
            );

            self
                .emit(
                    PositionIncreased {
                        trader,
                        market_id,
                        is_long,
                        size_delta,
                        price: exec,
                        fee,
                        size: p.size,
                        collateral: p.collateral,
                    },
                );
        }

        fn do_decrease(ref self: ContractState, o: @Order) {
            let o = *o;
            let trader = o.account;
            let market_id = o.market_id;
            let size_delta = o.size_delta;
            let collateral_out = o.amount;
            let acceptable_price = o.limit;
            let cfg = self.market(market_id);
            self.assert_open(market_id);
            let mut p = self.positions.read((trader, market_id));
            assert(p.size > 0, 'NO_POSITION');
            assert(p.is_long == o.is_long, 'SIDE_CHANGED');
            assert(size_delta <= p.size, 'SIZE');
            let price = self.exec_price_for(cfg.pair_id, o.created_at);
            self.accrue_funding(market_id, price);
            let side_idx = self.side_idx(market_id, p.is_long);
            self.side_remove(market_id, @p);
            let full = size_delta == p.size;

            let mut c = p.collateral;
            // 1. funding owed
            let owed = mul_div(p.size, sat_sub(side_idx, p.funding_idx), E18);
            let paid = min(c, owed);
            c -= paid;
            self.pool_add(paid);
            assert(full || paid == owed, 'LIQUIDATABLE');

            // 2. realize pnl and fee on the closed part
            let exec = exec_price(price, cfg.spread_bps, p.is_long, false);
            let mut pnl: u256 = 0;
            let mut pnl_negative = false;
            let mut fee: u256 = 0;
            if size_delta > 0 {
                if p.is_long {
                    assert(exec >= acceptable_price, 'SLIPPAGE');
                } else {
                    assert(exec <= acceptable_price, 'SLIPPAGE');
                }
                let (m, neg) = pnl_of(size_delta, p.entry_price, exec, p.is_long);
                pnl = m;
                pnl_negative = neg;
                let fee_due = mul_div(notional(size_delta, exec), cfg.taker_fee_bps.into(), BPS);
                if pnl_negative {
                    let take = min(c, pnl);
                    c -= take;
                    self.pool_add(take);
                    assert(full || take == pnl, 'LIQUIDATABLE');
                } else {
                    c += self.pool_pay(pnl);
                }
                fee = min(c, fee_due);
                assert(full || fee == fee_due, 'LIQUIDATABLE');
                c -= fee;
                self.take_fee(fee);
                p.size -= size_delta;
            }

            // 3. pay out
            let mut payout_usd: u256 = 0;
            if full {
                payout_usd = c;
                self.positions.write((trader, market_id), Default::default());
            } else {
                let out = collateral_out * self.collateral_scale.read();
                assert(out <= c, 'NO_COLLATERAL');
                c -= out;
                payout_usd = out;
                p.collateral = c;
                p.funding_idx = side_idx;
                p.last_change = get_block_timestamp();
                assert(c >= self.min_collateral.read(), 'MIN_COLLATERAL');
                assert(notional(p.size, price) <= c * cfg.max_leverage.into(), 'MAX_LEVERAGE');
                let st = self.status_of(@p, @cfg, price, side_idx);
                assert(!st.liquidatable, 'LIQUIDATABLE');
                self.positions.write((trader, market_id), p);
                self.side_add(market_id, @p);
            }
            let tokens = self.push_usd(trader, payout_usd);

            self
                .emit(
                    PositionDecreased {
                        trader,
                        market_id,
                        is_long: p.is_long,
                        size_delta,
                        price: exec,
                        pnl,
                        pnl_negative,
                        fee,
                        funding: paid,
                        payout: tokens,
                        size: p.size,
                        collateral: if full {
                            0
                        } else {
                            c
                        },
                    },
                );
        }

        fn do_deposit(ref self: ContractState, o: @Order) {
            let o = *o;
            let lp = o.account;
            let amount = o.amount;
            let (value, _) = self.valuation(o.created_at);
            let supply = self.total_shares.read();
            let usd = amount * self.collateral_scale.read();
            let shares = if supply == 0 {
                usd
            } else {
                assert(value > 0, 'POOL_INSOLVENT');
                mul_div(usd, supply, value)
            };
            assert(shares > 0 && shares >= o.limit, 'SLIPPAGE');
            self.escrow_out(Zero::zero(), amount);
            self.pool_add(usd);
            self.total_shares.write(supply + shares);
            self.shares.write(lp, self.shares.read(lp) + shares);
            self.lp_unlock.write(lp, get_block_timestamp() + self.lp_cooldown.read());
            self.emit(LiquidityAdded { lp, amount, shares });
        }

        /// The shares were taken from the LP when the order was made.
        fn do_withdraw(ref self: ContractState, o: @Order) {
            let o = *o;
            let lp = o.account;
            let shares = o.amount;
            let (value, max_side) = self.valuation(o.created_at);
            let supply = self.total_shares.read();
            let usd = mul_div(shares, value, supply);
            let pool = self.pool_amount.read();
            assert(usd <= pool, 'POOL_CAP');
            assert(max_side * BPS <= (pool - usd) * self.max_util_bps.read().into(), 'POOL_CAP');
            self.total_shares.write(supply - shares);
            self.pool_amount.write(pool - usd);
            let tokens = self.push_usd(lp, usd);
            assert(tokens >= o.limit, 'SLIPPAGE');
            self.emit(LiquidityRemoved { lp, amount: tokens, shares });
        }
    }

    // ------------------------------------------------------------------ external

    #[abi(embed_v0)]
    impl PerpsImpl of super::IQubytPerps<ContractState> {
        fn create_increase_order(
            ref self: ContractState,
            market_id: u32,
            is_long: bool,
            collateral_amount: u256,
            size_delta: u256,
            acceptable_price: u256,
        ) -> u64 {
            self.assert_live();
            let account = get_caller_address();
            self.assert_pq(account);
            assert(size_delta > 0, 'ZERO_SIZE');
            let cfg = self.market(market_id);
            assert(cfg.active, 'MARKET_INACTIVE');
            self.assert_open(market_id);
            let p = self.positions.read((account, market_id));
            assert(p.size == 0 || p.is_long == is_long, 'OPPOSITE_SIDE');
            let fee = self.execution_fee.read();
            self.escrow_in(account, collateral_amount + fee);
            self
                .new_order(
                    Order {
                        kind: ORDER_INCREASE,
                        status: STATUS_PENDING,
                        account,
                        market_id,
                        is_long,
                        amount: collateral_amount,
                        size_delta,
                        limit: acceptable_price,
                        execution_fee: fee,
                        created_at: get_block_timestamp(),
                    },
                )
        }

        fn create_decrease_order(
            ref self: ContractState,
            market_id: u32,
            size_delta: u256,
            collateral_out: u256,
            acceptable_price: u256,
        ) -> u64 {
            self.assert_live();
            let account = get_caller_address();
            let _cfg = self.market(market_id);
            self.assert_open(market_id);
            let p = self.positions.read((account, market_id));
            assert(p.size > 0, 'NO_POSITION');
            assert(size_delta <= p.size, 'SIZE');
            assert(size_delta > 0 || collateral_out > 0, 'NOTHING');
            let fee = self.execution_fee.read();
            self.escrow_in(account, fee);
            self
                .new_order(
                    Order {
                        kind: ORDER_DECREASE,
                        status: STATUS_PENDING,
                        account,
                        market_id,
                        is_long: p.is_long,
                        amount: collateral_out,
                        size_delta,
                        limit: acceptable_price,
                        execution_fee: fee,
                        created_at: get_block_timestamp(),
                    },
                )
        }

        fn create_deposit_order(ref self: ContractState, amount: u256, min_shares: u256) -> u64 {
            self.assert_live();
            let account = get_caller_address();
            self.assert_pq(account);
            assert(amount > 0, 'ZERO_AMOUNT');
            let fee = self.execution_fee.read();
            self.escrow_in(account, amount + fee);
            self
                .new_order(
                    Order {
                        kind: ORDER_DEPOSIT,
                        status: STATUS_PENDING,
                        account,
                        market_id: 0,
                        is_long: false,
                        amount,
                        size_delta: 0,
                        limit: min_shares,
                        execution_fee: fee,
                        created_at: get_block_timestamp(),
                    },
                )
        }

        fn create_withdraw_order(ref self: ContractState, shares: u256, min_amount: u256) -> u64 {
            self.assert_live();
            let account = get_caller_address();
            assert(shares > 0, 'ZERO_AMOUNT');
            let held = self.shares.read(account);
            assert(shares <= held, 'SHARES');
            assert(get_block_timestamp() >= self.lp_unlock.read(account), 'COOLDOWN');
            self.shares.write(account, held - shares);
            let fee = self.execution_fee.read();
            self.escrow_in(account, fee);
            self
                .new_order(
                    Order {
                        kind: ORDER_WITHDRAW,
                        status: STATUS_PENDING,
                        account,
                        market_id: 0,
                        is_long: false,
                        amount: shares,
                        size_delta: 0,
                        limit: min_amount,
                        execution_fee: fee,
                        created_at: get_block_timestamp(),
                    },
                )
        }

        fn execute_order(ref self: ContractState, order_id: u64) {
            self.assert_live();
            self.assert_executor();
            let o = self.orders.read(order_id);
            assert(o.status == STATUS_PENDING, 'NOT_PENDING');
            // mark first: the fill below makes external token calls
            let filled = Order { status: STATUS_EXECUTED, ..o };
            self.orders.write(order_id, filled);
            if o.kind == ORDER_INCREASE {
                self.do_increase(@o);
            } else if o.kind == ORDER_DECREASE {
                self.do_decrease(@o);
            } else if o.kind == ORDER_DEPOSIT {
                self.do_deposit(@o);
            } else {
                self.do_withdraw(@o);
            }
            let executor = get_caller_address();
            self.escrow_out(executor, o.execution_fee);
            self.emit(OrderExecuted { order_id, account: o.account, executor });
        }

        fn cancel_order(ref self: ContractState, order_id: u64) {
            let o = self.orders.read(order_id);
            assert(o.status == STATUS_PENDING, 'NOT_PENDING');
            let by = get_caller_address();
            let by_executor = self.executors.read(by);
            if !by_executor {
                assert(by == o.account, 'NOT_YOUR_ORDER');
                assert(
                    get_block_timestamp() >= o.created_at + self.cancel_delay.read(), 'TOO_EARLY',
                );
            }
            self.orders.write(order_id, Order { status: STATUS_CANCELLED, ..o });
            if o.kind == ORDER_INCREASE || o.kind == ORDER_DEPOSIT {
                self.escrow_out(o.account, o.amount);
            } else if o.kind == ORDER_WITHDRAW {
                self.shares.write(o.account, self.shares.read(o.account) + o.amount);
            }
            let fee_to = if by_executor {
                by
            } else {
                o.account
            };
            self.escrow_out(fee_to, o.execution_fee);
            self.emit(OrderCancelled { order_id, account: o.account, by });
        }

        fn add_collateral(ref self: ContractState, market_id: u32, amount: u256) {
            self.assert_live();
            let trader = get_caller_address();
            assert(amount > 0, 'ZERO_AMOUNT');
            let _cfg = self.market(market_id);
            let mut p = self.positions.read((trader, market_id));
            assert(p.size > 0, 'NO_POSITION');
            // collateral is not part of any side aggregate, so no side update is needed
            p.collateral += self.pull(trader, amount);
            self.positions.write((trader, market_id), p);
            self.emit(CollateralAdded { trader, market_id, amount });
        }

        fn liquidate(ref self: ContractState, trader: ContractAddress, market_id: u32) {
            self.assert_live();
            let cfg = self.market(market_id);
            self.assert_open(market_id);
            let p = self.positions.read((trader, market_id));
            assert(p.size > 0, 'NO_POSITION');
            let price = self.read_price(cfg.pair_id);
            self.accrue_funding(market_id, price);
            let side_idx = self.side_idx(market_id, p.is_long);
            let st = self.status_of(@p, @cfg, price, side_idx);
            assert(st.liquidatable, 'NOT_LIQUIDATABLE');
            self.side_remove(market_id, @p);

            let mut c = p.collateral;
            let paid = min(c, st.funding_owed);
            c -= paid;
            self.pool_add(paid);
            if st.pnl_negative {
                let take = min(c, st.pnl);
                c -= take;
                self.pool_add(take);
            } else {
                c += self.pool_pay(st.pnl);
            }
            let fee = min(c, st.close_fee);
            c -= fee;
            self.take_fee(fee);
            let reward = min(c, self.liquidation_fee.read());
            c -= reward;
            self.pool_add(c);
            self.positions.write((trader, market_id), Default::default());

            let liquidator = get_caller_address();
            let tokens = self.push_usd(liquidator, reward);
            self
                .emit(
                    Liquidated {
                        trader,
                        market_id,
                        liquidator,
                        is_long: p.is_long,
                        size: p.size,
                        price,
                        reward: tokens,
                    },
                );
        }

        fn claim_protocol_fees(ref self: ContractState) -> u256 {
            let usd = self.protocol_fees.read();
            self.protocol_fees.write(0);
            let recipient = self.fee_recipient.read();
            let tokens = self.push_usd(recipient, usd);
            self.emit(ProtocolFeesClaimed { recipient, amount: tokens });
            tokens
        }

        // ---- views

        fn market_count(self: @ContractState) -> u32 {
            self.market_count.read()
        }

        fn get_market(self: @ContractState, market_id: u32) -> MarketConfig {
            self.market(market_id)
        }

        fn get_side(self: @ContractState, market_id: u32, is_long: bool) -> SideState {
            self.sides.read((market_id, is_long))
        }

        fn get_position(self: @ContractState, trader: ContractAddress, market_id: u32) -> Position {
            self.positions.read((trader, market_id))
        }

        fn position_status(
            self: @ContractState, trader: ContractAddress, market_id: u32,
        ) -> PositionStatus {
            let cfg = self.market(market_id);
            let p = self.positions.read((trader, market_id));
            if p.size == 0 {
                return Default::default();
            }
            let price = self.mark_price(market_id, 0);
            let (li, si) = self.funding_after(market_id, price);
            let idx = if p.is_long {
                li
            } else {
                si
            };
            self.status_of(@p, @cfg, price, idx)
        }

        fn funding_rate(self: @ContractState, market_id: u32) -> (u256, bool) {
            let _cfg = self.market(market_id);
            let long = self.sides.read((market_id, true));
            let short = self.sides.read((market_id, false));
            self.rate_of(market_id, long.size, short.size)
        }

        fn oracle_price(self: @ContractState, market_id: u32) -> u256 {
            self.read_price(self.market(market_id).pair_id)
        }

        fn pool_amount(self: @ContractState) -> u256 {
            self.pool_amount.read()
        }

        fn pool_value(self: @ContractState) -> u256 {
            let (v, _) = self.valuation(0);
            v
        }

        fn total_shares(self: @ContractState) -> u256 {
            self.total_shares.read()
        }

        fn shares_of(self: @ContractState, lp: ContractAddress) -> u256 {
            self.shares.read(lp)
        }

        fn lp_unlock_at(self: @ContractState, lp: ContractAddress) -> u64 {
            self.lp_unlock.read(lp)
        }

        fn protocol_fees(self: @ContractState) -> u256 {
            self.protocol_fees.read()
        }

        fn collateral_token(self: @ContractState) -> ContractAddress {
            self.collateral.read()
        }

        fn is_pq_only(self: @ContractState) -> bool {
            self.pq_only.read()
        }

        fn is_allowed_class(self: @ContractState, class_hash: ClassHash) -> bool {
            self.allowed_class.read(class_hash)
        }

        fn oracle_config(self: @ContractState) -> (ContractAddress, u64, u32) {
            (self.oracle.read(), self.max_oracle_age.read(), self.min_oracle_sources.read())
        }

        fn params(self: @ContractState) -> (ContractAddress, u32, u64, u32, u256, u256, bool) {
            (
                self.fee_recipient.read(),
                self.protocol_fee_bps.read(),
                self.lp_cooldown.read(),
                self.max_util_bps.read(),
                self.liquidation_fee.read(),
                self.min_collateral.read(),
                self.paused.read(),
            )
        }

        fn order_count(self: @ContractState) -> u64 {
            self.order_count.read()
        }

        fn get_order(self: @ContractState, order_id: u64) -> Order {
            self.orders.read(order_id)
        }

        fn pending_orders(self: @ContractState, start: u64, limit: u32) -> Array<(u64, Order)> {
            let mut out = array![];
            let count = self.order_count.read();
            let mut id = start;
            let end = start + limit.into();
            while id < end && id < count {
                let o = self.orders.read(id);
                if o.status == STATUS_PENDING {
                    out.append((id, o));
                }
                id += 1;
            }
            out
        }

        fn order_config(self: @ContractState) -> (u256, u64, u64) {
            (self.execution_fee.read(), self.cancel_delay.read(), self.max_exec_age.read())
        }

        fn is_executor(self: @ContractState, who: ContractAddress) -> bool {
            self.executors.read(who)
        }

        fn is_market_closed(self: @ContractState, market_id: u32) -> bool {
            self.market_closed.read(market_id)
        }

        fn escrowed(self: @ContractState) -> u256 {
            self.escrowed.read()
        }

        // ---- owner

        fn add_market(ref self: ContractState, config: MarketConfig) -> u32 {
            self.ownable.assert_only_owner();
            validate_market(@config);
            let id = self.market_count.read();
            self.markets.write(id, config);
            self.last_funding.write(id, get_block_timestamp());
            self.market_count.write(id + 1);
            self.emit(MarketSet { market_id: id, config });
            id
        }

        fn set_market(ref self: ContractState, market_id: u32, config: MarketConfig) {
            self.ownable.assert_only_owner();
            let old = self.market(market_id);
            validate_market(@config);
            assert(config.pair_id == old.pair_id, 'PAIR_FIXED');
            // settle funding at the old factor before changing it (skip if the oracle is down)
            let long = self.sides.read((market_id, true));
            let short = self.sides.read((market_id, false));
            if long.size + short.size > 0 {
                let price = self.mark_price(market_id, 0);
                self.accrue_funding(market_id, price);
            } else {
                self.last_funding.write(market_id, get_block_timestamp());
            }
            self.markets.write(market_id, config);
            self.emit(MarketSet { market_id, config });
        }

        fn set_oracle(
            ref self: ContractState, oracle: ContractAddress, max_age: u64, min_sources: u32,
        ) {
            self.ownable.assert_only_owner();
            assert(oracle.is_non_zero(), 'ZERO_ADDR');
            assert(max_age >= 10 && max_age <= 3600, 'MAX_AGE');
            assert(self.max_exec_age.read() <= max_age, 'MAX_AGE');
            assert(min_sources >= 1, 'SOURCES');
            self.oracle.write(oracle);
            self.max_oracle_age.write(max_age);
            self.min_oracle_sources.write(min_sources);
            self.emit(ConfigChanged { what: 'oracle', value: oracle.into() });
        }

        fn set_paused(ref self: ContractState, paused: bool) {
            self.ownable.assert_only_owner();
            self.paused.write(paused);
            self.emit(ConfigChanged { what: 'paused', value: paused.into() });
        }

        fn set_pq_only(ref self: ContractState, pq_only: bool) {
            self.ownable.assert_only_owner();
            self.pq_only.write(pq_only);
            self.emit(ConfigChanged { what: 'pq_only', value: pq_only.into() });
        }

        fn set_allowed_class(ref self: ContractState, class_hash: ClassHash, allowed: bool) {
            self.ownable.assert_only_owner();
            self.allowed_class.write(class_hash, allowed);
            self.emit(ConfigChanged { what: 'allowed_class', value: class_hash.into() });
        }

        fn set_fee_recipient(ref self: ContractState, recipient: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(recipient.is_non_zero(), 'ZERO_ADDR');
            self.fee_recipient.write(recipient);
            self.emit(ConfigChanged { what: 'fee_recipient', value: recipient.into() });
        }

        fn set_protocol_fee_bps(ref self: ContractState, bps: u32) {
            self.ownable.assert_only_owner();
            assert(bps <= 5000, 'BPS');
            self.protocol_fee_bps.write(bps);
            self.emit(ConfigChanged { what: 'protocol_fee_bps', value: bps.into() });
        }

        fn set_lp_cooldown(ref self: ContractState, seconds: u64) {
            self.ownable.assert_only_owner();
            assert(seconds <= 7 * 86400, 'COOLDOWN');
            self.lp_cooldown.write(seconds);
            self.emit(ConfigChanged { what: 'lp_cooldown', value: seconds.into() });
        }

        fn set_max_util_bps(ref self: ContractState, bps: u32) {
            self.ownable.assert_only_owner();
            assert(bps > 0 && bps <= 10000, 'BPS');
            self.max_util_bps.write(bps);
            self.emit(ConfigChanged { what: 'max_util_bps', value: bps.into() });
        }

        fn set_liquidation_fee(ref self: ContractState, usd: u256) {
            self.ownable.assert_only_owner();
            assert(usd <= MAX_LIQ_FEE, 'LIQ_FEE');
            self.liquidation_fee.write(usd);
            self.emit(ConfigChanged { what: 'liquidation_fee', value: usd.try_into().unwrap() });
        }

        fn set_min_collateral(ref self: ContractState, usd: u256) {
            self.ownable.assert_only_owner();
            assert(usd >= E18 && usd <= 1000 * E18, 'MIN_COLLATERAL');
            self.min_collateral.write(usd);
            self.emit(ConfigChanged { what: 'min_collateral', value: usd.try_into().unwrap() });
        }

        fn set_executor(ref self: ContractState, who: ContractAddress, allowed: bool) {
            self.ownable.assert_only_owner();
            self.executors.write(who, allowed);
            self.emit(ConfigChanged { what: 'executor', value: who.into() });
        }

        fn set_order_config(
            ref self: ContractState, execution_fee: u256, cancel_delay: u64, max_exec_age: u64,
        ) {
            self.ownable.assert_only_owner();
            // at most 5 tokens of a 6-decimal stablecoin (or the same USD at other decimals)
            assert(execution_fee * self.collateral_scale.read() <= 5 * E18, 'EXEC_FEE');
            assert(cancel_delay >= 30 && cancel_delay <= 3600, 'CANCEL_DELAY');
            assert(max_exec_age >= 5 && max_exec_age <= self.max_oracle_age.read(), 'MAX_AGE');
            self.execution_fee.write(execution_fee);
            self.cancel_delay.write(cancel_delay);
            self.max_exec_age.write(max_exec_age);
            self.emit(ConfigChanged { what: 'order_config', value: max_exec_age.into() });
        }

        fn set_markets_closed(ref self: ContractState, markets: Span<(u32, bool)>) {
            let who = get_caller_address();
            assert(self.executors.read(who) || who == self.ownable.owner(), 'NOT_EXECUTOR');
            for item in markets {
                let (market_id, closed) = *item;
                let _cfg = self.market(market_id);
                if self.market_closed.read(market_id) == closed {
                    continue;
                }
                // settle funding up to now at the market's mark price before switching
                let long = self.sides.read((market_id, true));
                let short = self.sides.read((market_id, false));
                if long.size + short.size > 0 {
                    let (price, _) = self.read_raw(self.markets.read(market_id).pair_id);
                    self.accrue_funding(market_id, price);
                }
                self.market_closed.write(market_id, closed);
                self.emit(MarketClosed { market_id, closed });
            }
        }
    }
}
