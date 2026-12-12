//! Price oracle interface (Pragma's ABI) and Qubyt's own keeper-pushed price feed.
//!
//! `QubytPerps` reads prices through `IPragmaOracle::get_data_median`, so it works against
//! Pragma where Pragma is deployed (Starknet mainnet / Sepolia), and against `QubytPriceFeed`
//! where it is not (e.g. the post-quantum testnet on day one).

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
    /// Updater only. Each price may move at most `max_move_bps` from the stored one, so a
    /// leaked updater key cannot jump a price in one step. The pair must already have a price.
    fn push_prices(ref self: T, prices: Span<(felt252, u128)>);
    /// Owner only: sets a price with no move limit (first price of a pair, or recovery).
    fn force_price(ref self: T, pair_id: felt252, price: u128);
    fn set_updater(ref self: T, who: ContractAddress, allowed: bool);
    fn set_max_move_bps(ref self: T, bps: u32);
    fn is_updater(self: @T, who: ContractAddress) -> bool;
    fn max_move_bps(self: @T) -> u32;
    fn price_of(self: @T, pair_id: felt252) -> (u128, u64);
}

/// Feed prices carry 8 decimals, like Pragma's USD pairs.
pub const FEED_DECIMALS: u32 = 8;

#[starknet::contract]
pub mod QubytPriceFeed {
    use openzeppelin_access::ownable::OwnableComponent;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use super::{DataType, FEED_DECIMALS, PragmaPricesResponse};

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableMixinImpl = OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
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
        entries: Map<felt252, Entry>,
        updaters: Map<ContractAddress, bool>,
        max_move_bps: u32,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        PriceUpdated: PriceUpdated,
        UpdaterSet: UpdaterSet,
    }

    #[derive(Drop, starknet::Event)]
    struct PriceUpdated {
        #[key]
        pair_id: felt252,
        price: u128,
        forced: bool,
    }

    #[derive(Drop, starknet::Event)]
    struct UpdaterSet {
        who: ContractAddress,
        allowed: bool,
    }

    #[constructor]
    fn constructor(ref self: ContractState, owner: ContractAddress, max_move_bps: u32) {
        self.ownable.initializer(owner);
        assert(max_move_bps > 0 && max_move_bps <= 5000, 'MOVE_BPS');
        self.max_move_bps.write(max_move_bps);
    }

    #[abi(embed_v0)]
    impl PragmaImpl of super::IPragmaOracle<ContractState> {
        fn get_data_median(self: @ContractState, data_type: DataType) -> PragmaPricesResponse {
            let pair_id = match data_type {
                DataType::SpotEntry(p) => p,
                _ => panic!("UNSUPPORTED"),
            };
            let e = self.entries.read(pair_id);
            PragmaPricesResponse {
                price: e.price,
                decimals: FEED_DECIMALS,
                last_updated_timestamp: e.updated_at,
                num_sources_aggregated: 1,
                expiration_timestamp: Option::None,
            }
        }
    }

    #[abi(embed_v0)]
    impl FeedImpl of super::IQubytPriceFeed<ContractState> {
        fn push_prices(ref self: ContractState, prices: Span<(felt252, u128)>) {
            assert(self.updaters.read(get_caller_address()), 'NOT_UPDATER');
            let max_move: u256 = self.max_move_bps.read().into();
            let now = get_block_timestamp();
            for item in prices {
                let (pair_id, price) = *item;
                assert(price > 0, 'ZERO_PRICE');
                let old = self.entries.read(pair_id);
                assert(old.price > 0, 'PAIR_NOT_SET');
                let (a, b): (u256, u256) = (price.into(), old.price.into());
                let diff = if a > b {
                    a - b
                } else {
                    b - a
                };
                assert(diff * BPS <= b * max_move, 'MOVE_TOO_BIG');
                self.entries.write(pair_id, Entry { price, updated_at: now });
                self.emit(PriceUpdated { pair_id, price, forced: false });
            }
        }

        fn force_price(ref self: ContractState, pair_id: felt252, price: u128) {
            self.ownable.assert_only_owner();
            assert(pair_id != 0 && price > 0, 'ZERO_PRICE');
            self.entries.write(pair_id, Entry { price, updated_at: get_block_timestamp() });
            self.emit(PriceUpdated { pair_id, price, forced: true });
        }

        fn set_updater(ref self: ContractState, who: ContractAddress, allowed: bool) {
            self.ownable.assert_only_owner();
            self.updaters.write(who, allowed);
            self.emit(UpdaterSet { who, allowed });
        }

        fn set_max_move_bps(ref self: ContractState, bps: u32) {
            self.ownable.assert_only_owner();
            assert(bps > 0 && bps <= 5000, 'MOVE_BPS');
            self.max_move_bps.write(bps);
        }

        fn is_updater(self: @ContractState, who: ContractAddress) -> bool {
            self.updaters.read(who)
        }

        fn max_move_bps(self: @ContractState) -> u32 {
            self.max_move_bps.read()
        }

        fn price_of(self: @ContractState, pair_id: felt252) -> (u128, u64) {
            let e = self.entries.read(pair_id);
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
/// Pragma answers must come from at least `min_pragma_sources` sources; the feed reports 1 source
/// and is protected by its own per-update move limit instead.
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
    impl OwnableMixinImpl = OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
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
