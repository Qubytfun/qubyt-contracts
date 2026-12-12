//! Price oracle interface (Pragma's ABI) and Qubyt's own keeper-pushed price feed.
//!
//! `QubytPerps` reads prices through `IPragmaOracle::get_data_median`, so it works against
//! Pragma where Pragma covers a pair, and against `QubytPriceFeed` (several independent signers,
//! median of the ones that agree, per-push and hourly move limits) where it does not.

use starknet::ContractAddress;

/// Pragma `DataType`. Variant order matters for Serde: it must match Pragma's ABI.
#[derive(Drop, Copy, Serde, PartialEq)]
pub enum DataType {
    SpotEntry: felt252,
    FutureEntry: (felt252, u64),
    GenericEntry: felt252,
}

/// Pragma `PragmaPricesResponse`. Field order matches Pragma's ABI.
#[derive(Drop, Copy, Serde)]
pub struct PragmaPricesResponse {
    pub price: u128,
    pub decimals: u32,
    pub last_updated_timestamp: u64,
    pub num_sources_aggregated: u32,
    pub expiration_timestamp: Option<u64>,
}

#[starknet::interface]
pub trait IPragmaOracle<T> {
    fn get_data_median(self: @T, data_type: DataType) -> PragmaPricesResponse;
}

#[starknet::interface]
pub trait IQubytPriceFeed<T> {
    /// Signer only. Records the caller's price for each pair. A price may move at most
    /// `max_move_bps` from the pair's last submission, and at most `max_hourly_move_bps` from the
    /// pair's price at the start of the current hour, so even stolen signer keys can only walk a
    /// price slowly. The pair must already have a price (owner `force_price`).
    fn push_prices(ref self: T, prices: Span<(felt252, u128)>);
    /// Owner only: sets a price with no move limit (first price of a pair, or recovery). It is
    /// served until `min_signers` signers have submitted again, and resets the hourly anchor.
    fn force_price(ref self: T, pair_id: felt252, price: u128);
    fn set_updater(ref self: T, who: ContractAddress, allowed: bool);
    fn set_max_move_bps(ref self: T, bps: u32);
    fn set_max_hourly_move_bps(ref self: T, bps: u32);
    /// How many signers must agree, how far (bps from the median) each may be, and how close
    /// together in time (seconds) their submissions must be.
    fn set_quorum(ref self: T, min_signers: u32, max_disagree_bps: u32, window: u64);
    fn is_updater(self: @T, who: ContractAddress) -> bool;
    fn updaters(self: @T) -> Array<ContractAddress>;
    fn max_move_bps(self: @T) -> u32;
    fn max_hourly_move_bps(self: @T) -> u32;
    /// (min_signers, max_disagree_bps, window_seconds)
    fn quorum(self: @T) -> (u32, u32, u64);
    /// Latest submission from any signer (or forced price): (price, timestamp).
    fn price_of(self: @T, pair_id: felt252) -> (u128, u64);
    /// One signer's latest submission: (price, timestamp).
    fn submission_of(self: @T, pair_id: felt252, signer: ContractAddress) -> (u128, u64);
    /// Reference for the hourly limit: (price, start of the hour window).
    fn anchor_of(self: @T, pair_id: felt252) -> (u128, u64);
}

/// Feed prices carry 8 decimals, like Pragma's USD pairs.
pub const FEED_DECIMALS: u32 = 8;
pub const MAX_SIGNERS: u32 = 10;
pub const HOUR: u64 = 3600;

#[starknet::contract]
pub mod QubytPriceFeed {
    use openzeppelin_access::ownable::OwnableComponent;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use super::{DataType, FEED_DECIMALS, HOUR, MAX_SIGNERS, PragmaPricesResponse};

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableMixinImpl =
        OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;

    const BPS: u256 = 10000;

    #[derive(Drop, Copy, Serde, starknet::Store, Default)]
    struct Entry {
        price: u128,
        updated_at: u64,
    }

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        /// (pair, signer) -> that signer's latest price
        subs: Map<(felt252, ContractAddress), Entry>,
        /// latest submission of any signer (or forced price): reference for the per-push limit
        last: Map<felt252, Entry>,
        /// price at the start of the current hour window: reference for the hourly limit
        anchors: Map<felt252, Entry>,
        forced: Map<felt252, Entry>,
        updaters: Map<ContractAddress, bool>,
        listed: Map<ContractAddress, bool>,
        updater_list: Map<u32, ContractAddress>,
        updater_len: u32,
        max_move_bps: u32,
        max_hourly_move_bps: u32,
        min_signers: u32,
        max_disagree_bps: u32,
        window: u64,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        PriceUpdated: PriceUpdated,
        UpdaterSet: UpdaterSet,
        ConfigChanged: ConfigChanged,
    }

    #[derive(Drop, starknet::Event)]
    struct PriceUpdated {
        #[key]
        pair_id: felt252,
        signer: ContractAddress,
        price: u128,
        forced: bool,
    }

    #[derive(Drop, starknet::Event)]
    struct UpdaterSet {
        who: ContractAddress,
        allowed: bool,
    }

    #[derive(Drop, starknet::Event)]
    struct ConfigChanged {
        #[key]
        what: felt252,
        value: felt252,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        max_move_bps: u32,
        max_hourly_move_bps: u32,
        min_signers: u32,
        max_disagree_bps: u32,
        window: u64,
    ) {
        self.ownable.initializer(owner);
        check_move(max_move_bps);
        check_move(max_hourly_move_bps);
        check_quorum(min_signers, max_disagree_bps, window);
        self.max_move_bps.write(max_move_bps);
        self.max_hourly_move_bps.write(max_hourly_move_bps);
        self.min_signers.write(min_signers);
        self.max_disagree_bps.write(max_disagree_bps);
        self.window.write(window);
    }

    fn check_move(bps: u32) {
        assert(bps > 0 && bps <= 5000, 'MOVE_BPS');
    }

    fn check_quorum(min_signers: u32, max_disagree_bps: u32, window: u64) {
        assert(min_signers >= 1 && min_signers <= MAX_SIGNERS, 'MIN_SIGNERS');
        assert(max_disagree_bps > 0 && max_disagree_bps <= 1000, 'DISAGREE_BPS');
        assert(window >= 1 && window <= HOUR, 'WINDOW');
    }

    fn abs_diff(a: u128, b: u128) -> u256 {
        let (a, b): (u256, u256) = (a.into(), b.into());
        if a > b {
            a - b
        } else {
            b - a
        }
    }

    /// `price` within `bps` of `reference`.
    fn within(price: u128, reference: u128, bps: u32) -> bool {
        abs_diff(price, reference) * BPS <= reference.into() * bps.into()
    }

    /// Ascending copy (insertion sort; at most MAX_SIGNERS items).
    fn sorted(xs: Span<u128>) -> Array<u128> {
        let mut out: Array<u128> = array![];
        for x in xs {
            let x = *x;
            let mut next: Array<u128> = array![];
            let mut placed = false;
            for y in out.span() {
                let y = *y;
                if !placed && x < y {
                    next.append(x);
                    placed = true;
                }
                next.append(y);
            }
            if !placed {
                next.append(x);
            }
            out = next;
        }
        out
    }

    fn median(xs: Span<u128>) -> u128 {
        let s = sorted(xs);
        let n = s.len();
        if n % 2 == 1 {
            *s.at(n / 2)
        } else {
            let a: u256 = (*s.at(n / 2 - 1)).into();
            let b: u256 = (*s.at(n / 2)).into();
            ((a + b) / 2).try_into().unwrap()
        }
    }

    #[abi(embed_v0)]
    impl PragmaImpl of super::IPragmaOracle<ContractState> {
        /// Median of the signers that agree, once at least `min_signers` of them submitted within
        /// `window` seconds of each other (and after the last forced price). The timestamp is the
        /// OLDEST submission used, so "newer than X" checks hold for every signer. With too few
        /// signers the forced price is served (price 0 if there is none); if enough signers
        /// submitted but too few agree, it reverts.
        fn get_data_median(self: @ContractState, data_type: DataType) -> PragmaPricesResponse {
            let pair_id = match data_type {
                DataType::SpotEntry(p) => p,
                _ => panic!("UNSUPPORTED"),
            };
            let forced = self.forced.read(pair_id);
            let window = self.window.read();
            let min_signers = self.min_signers.read();

            let mut prices: Array<u128> = array![];
            let mut times: Array<u64> = array![];
            let mut newest: u64 = 0;
            for i in 0..self.updater_len.read() {
                let who = self.updater_list.read(i);
                if !self.updaters.read(who) {
                    continue;
                }
                let s = self.subs.read((pair_id, who));
                if s.price == 0 || s.updated_at < forced.updated_at {
                    continue;
                }
                prices.append(s.price);
                times.append(s.updated_at);
                if s.updated_at > newest {
                    newest = s.updated_at;
                }
            }
            // keep submissions close in time to the newest one
            let mut recent: Array<u128> = array![];
            let mut recent_t: Array<u64> = array![];
            for i in 0..prices.len() {
                if *times.at(i) + window >= newest {
                    recent.append(*prices.at(i));
                    recent_t.append(*times.at(i));
                }
            }
            if recent.len() < min_signers {
                return PragmaPricesResponse {
                    price: forced.price,
                    decimals: FEED_DECIMALS,
                    last_updated_timestamp: forced.updated_at,
                    num_sources_aggregated: 1,
                    expiration_timestamp: Option::None,
                };
            }
            // drop outliers far from the median
            let mid = median(recent.span());
            let max_dis = self.max_disagree_bps.read();
            let mut good: Array<u128> = array![];
            let mut oldest: u64 = newest;
            for i in 0..recent.len() {
                let p = *recent.at(i);
                if within(p, mid, max_dis) {
                    good.append(p);
                    let t = *recent_t.at(i);
                    if t < oldest {
                        oldest = t;
                    }
                }
            }
            assert(good.len() >= min_signers, 'FEED_DISAGREE');
            PragmaPricesResponse {
                price: median(good.span()),
                decimals: FEED_DECIMALS,
                last_updated_timestamp: oldest,
                num_sources_aggregated: good.len(),
                expiration_timestamp: Option::None,
            }
        }
    }

    #[abi(embed_v0)]
    impl FeedImpl of super::IQubytPriceFeed<ContractState> {
        fn push_prices(ref self: ContractState, prices: Span<(felt252, u128)>) {
            let signer = get_caller_address();
            assert(self.updaters.read(signer), 'NOT_UPDATER');
            let max_move = self.max_move_bps.read();
            let max_hourly = self.max_hourly_move_bps.read();
            let now = get_block_timestamp();
            for item in prices {
                let (pair_id, price) = *item;
                assert(price > 0, 'ZERO_PRICE');
                let old = self.last.read(pair_id);
                assert(old.price > 0, 'PAIR_NOT_SET');
                assert(within(price, old.price, max_move), 'MOVE_TOO_BIG');
                let mut anchor = self.anchors.read(pair_id);
                if anchor.price == 0 || now >= anchor.updated_at + HOUR {
                    anchor = Entry { price: old.price, updated_at: now };
                    self.anchors.write(pair_id, anchor);
                }
                assert(within(price, anchor.price, max_hourly), 'HOURLY_MOVE_TOO_BIG');
                let e = Entry { price, updated_at: now };
                self.subs.write((pair_id, signer), e);
                self.last.write(pair_id, e);
                self.emit(PriceUpdated { pair_id, signer, price, forced: false });
            }
        }

        fn force_price(ref self: ContractState, pair_id: felt252, price: u128) {
            self.ownable.assert_only_owner();
            assert(pair_id != 0 && price > 0, 'ZERO_PRICE');
            let e = Entry { price, updated_at: get_block_timestamp() };
            self.forced.write(pair_id, e);
            self.last.write(pair_id, e);
            self.anchors.write(pair_id, e);
            self.emit(PriceUpdated { pair_id, signer: get_caller_address(), price, forced: true });
        }

        fn set_updater(ref self: ContractState, who: ContractAddress, allowed: bool) {
            self.ownable.assert_only_owner();
            if allowed && !self.listed.read(who) {
                let n = self.updater_len.read();
                assert(n < MAX_SIGNERS, 'TOO_MANY_SIGNERS');
                self.updater_list.write(n, who);
                self.updater_len.write(n + 1);
                self.listed.write(who, true);
            }
            self.updaters.write(who, allowed);
            self.emit(UpdaterSet { who, allowed });
        }

        fn set_max_move_bps(ref self: ContractState, bps: u32) {
            self.ownable.assert_only_owner();
            check_move(bps);
            self.max_move_bps.write(bps);
            self.emit(ConfigChanged { what: 'max_move_bps', value: bps.into() });
        }

        fn set_max_hourly_move_bps(ref self: ContractState, bps: u32) {
            self.ownable.assert_only_owner();
            check_move(bps);
            self.max_hourly_move_bps.write(bps);
            self.emit(ConfigChanged { what: 'max_hourly_move_bps', value: bps.into() });
        }

        fn set_quorum(
            ref self: ContractState, min_signers: u32, max_disagree_bps: u32, window: u64,
        ) {
            self.ownable.assert_only_owner();
            check_quorum(min_signers, max_disagree_bps, window);
            self.min_signers.write(min_signers);
            self.max_disagree_bps.write(max_disagree_bps);
            self.window.write(window);
            self.emit(ConfigChanged { what: 'min_signers', value: min_signers.into() });
        }

        fn is_updater(self: @ContractState, who: ContractAddress) -> bool {
            self.updaters.read(who)
        }

        fn updaters(self: @ContractState) -> Array<ContractAddress> {
            let mut out = array![];
            for i in 0..self.updater_len.read() {
                let who = self.updater_list.read(i);
                if self.updaters.read(who) {
                    out.append(who);
                }
            }
            out
        }

        fn max_move_bps(self: @ContractState) -> u32 {
            self.max_move_bps.read()
        }

        fn max_hourly_move_bps(self: @ContractState) -> u32 {
            self.max_hourly_move_bps.read()
        }

        fn quorum(self: @ContractState) -> (u32, u32, u64) {
            (self.min_signers.read(), self.max_disagree_bps.read(), self.window.read())
        }

        fn price_of(self: @ContractState, pair_id: felt252) -> (u128, u64) {
            let e = self.last.read(pair_id);
            (e.price, e.updated_at)
        }

        fn submission_of(
            self: @ContractState, pair_id: felt252, signer: ContractAddress,
        ) -> (u128, u64) {
            let e = self.subs.read((pair_id, signer));
            (e.price, e.updated_at)
        }

        fn anchor_of(self: @ContractState, pair_id: felt252) -> (u128, u64) {
            let e = self.anchors.read(pair_id);
            (e.price, e.updated_at)
        }
    }
}

#[starknet::interface]
pub trait IQubytOracleRouter<T> {
    /// Owner: where a pair's price comes from. 0 = Pragma (default), 1 = QubytPriceFeed.
    fn set_sources(ref self: T, sources: Span<(felt252, u8)>);
    fn set_min_pragma_sources(ref self: T, min_sources: u32);
    fn source_of(self: @T, pair_id: felt252) -> u8;
    /// (pragma, feed, min_pragma_sources)
    fn config(self: @T) -> (ContractAddress, ContractAddress, u32);
}

pub const SOURCE_PRAGMA: u8 = 0;
pub const SOURCE_FEED: u8 = 1;

/// Lets one perps contract price markets from two oracles with the same (Pragma) ABI:
/// Pragma for the pairs it covers, QubytPriceFeed (keeper-pushed) for the rest.
/// Pragma answers must come from at least `min_pragma_sources` sources; the feed enforces its own
/// signer quorum and move limits instead.
#[starknet::contract]
pub mod QubytOracleRouter {
    use openzeppelin_access::ownable::OwnableComponent;
    use starknet::ContractAddress;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use super::{
        DataType, IPragmaOracleDispatcher, IPragmaOracleDispatcherTrait, PragmaPricesResponse,
        SOURCE_FEED, SOURCE_PRAGMA,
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
        pragma: ContractAddress,
        feed: ContractAddress,
        min_pragma_sources: u32,
        sources: Map<felt252, u8>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        SourceSet: SourceSet,
    }

    #[derive(Drop, starknet::Event)]
    struct SourceSet {
        #[key]
        pair_id: felt252,
        source: u8,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        pragma: ContractAddress,
        feed: ContractAddress,
        min_pragma_sources: u32,
    ) {
        self.ownable.initializer(owner);
        self.pragma.write(pragma);
        self.feed.write(feed);
        assert(min_pragma_sources >= 1, 'SOURCES');
        self.min_pragma_sources.write(min_pragma_sources);
    }

    #[abi(embed_v0)]
    impl PragmaImpl of super::IPragmaOracle<ContractState> {
        fn get_data_median(self: @ContractState, data_type: DataType) -> PragmaPricesResponse {
            let pair_id = match data_type {
                DataType::SpotEntry(p) => p,
                _ => panic!("UNSUPPORTED"),
            };
            if self.sources.read(pair_id) == SOURCE_FEED {
                return IPragmaOracleDispatcher { contract_address: self.feed.read() }
                    .get_data_median(data_type);
            }
            let r = IPragmaOracleDispatcher { contract_address: self.pragma.read() }
                .get_data_median(data_type);
            assert(r.num_sources_aggregated >= self.min_pragma_sources.read(), 'ORACLE_SOURCES');
            r
        }
    }

    #[abi(embed_v0)]
    impl RouterImpl of super::IQubytOracleRouter<ContractState> {
        fn set_sources(ref self: ContractState, sources: Span<(felt252, u8)>) {
            self.ownable.assert_only_owner();
            for item in sources {
                let (pair_id, source) = *item;
                assert(source == SOURCE_PRAGMA || source == SOURCE_FEED, 'SOURCE');
                self.sources.write(pair_id, source);
                self.emit(SourceSet { pair_id, source });
            }
        }

        fn set_min_pragma_sources(ref self: ContractState, min_sources: u32) {
            self.ownable.assert_only_owner();
            assert(min_sources >= 1, 'SOURCES');
            self.min_pragma_sources.write(min_sources);
        }

        fn source_of(self: @ContractState, pair_id: felt252) -> u8 {
            self.sources.read(pair_id)
        }

        fn config(self: @ContractState) -> (ContractAddress, ContractAddress, u32) {
            (self.pragma.read(), self.feed.read(), self.min_pragma_sources.read())
        }
    }
}
