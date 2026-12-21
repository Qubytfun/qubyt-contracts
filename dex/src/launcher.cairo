//! QubytDexLauncher: launches a coin straight onto Qubyt DEX instead of Ekubo.
//!
//! One transaction (`launch`), nothing to do afterwards, and like an Ekubo launch the creator
//! pays only the STRK creation fee (plus an optional dev buy):
//! 1. the creation fee goes to the fee router;
//! 2. the coin is deployed (QubytCappedToken: 1B supply, 3.33% max wallet forever, holder rewards
//! paid in the quote);
//! 3. a QubytLaunchPool is deployed with the creator's fee (1% .. 5%, whole percents) and 100% of
//! the supply. Its
//!    quote side starts with a virtual amount equal to the starting market cap (~$4k, same as an
//!    Ekubo launch), so the price curve is the same as Ekubo's single-sided launch position;
//! 4. the pool has no withdraw function: liquidity is locked from the launch transaction on;
//! 5. optional dev buy, any size, as the pool's very first trade (nobody can trade before it: the
//!    coin's address only exists once this transaction runs).
//! Max wallet is the token's own (QubytCappedToken): no buy may take a wallet above 3.33%, forever;
//! the creator's dev buy is exempt once, wallet-to-wallet transfers aren't capped, and this
//! launcher can list exempt receivers (is_cap_exempt; owner, takes effect at once).
//!
//! Fees are taken in the quote on every trade and set aside in the pool. `collect_fees` (anyone)
//! takes them and splits them:
//!   Qubyt's share: `protocol_bps` (40%), frozen per launch;
//!   the rest is the creator side. After graduation `grad_lp_bps` of the creator side (10%) is
//!   added to the pool's liquidity for good, so the pool keeps getting deeper. With the defaults
//!   that is 40% Qubyt / 6% liquidity / 54% creator side.
//! The creator side is split the way the creator chose: creator / holders (streamed in the quote)
//! / buyback & burn of the coin (bucket spent by the keeper with a minimum output, so a
//! permissionless call can't be sandwiched).
//!
//! Keeper gas (v3.1): the keeper's own fee collections and creator burns can pay back its gas out
//! of the coin's own fees (`collect_fees_paid` / `buyback_and_burn_paid`), never more than
//! `gas_refund_bps` of the amount handled and never more than the owner's per-quote maximum (0 =
//! no refund in that quote). Anyone can still call the free `collect_fees`.
//!
//! Settings instead of fixed numbers (v3), so a change never needs a new launcher address:
//!   `grad_lp_bps`      owner, 0 .. MAX_GRAD_LP_BPS; applies to every coin launched here, also the
//!                      ones already live (it only moves fees between a coin's own pool and its
//!                      own creator side, never to Qubyt);
//!   fee range          owner, the pool fees a creator may pick (future launches);
//!   coin / pool class  owner, the code future launches deploy (live coins and pools never change);
//!   quote setters      addresses the owner lets set start / graduation prices (peggers, pair
//!                      helpers), so the owner wallet can hold the launcher directly;
//!   fee recipient      owner, optional per quote: where Qubyt's share and the creation fee go for
//!                      launches in that quote (default: the fee router).
//!
//! Graduation (milestone, no migration): market cap at/above `grad_mcap` (in the quote, frozen per
//! launch; ~$69k, 17.25x the start, like Ekubo launches) held for 10 minutes.
//!
//! Upgradeable by the owner (v3): `upgrade` swaps in new launcher code at once and emits
//! `Upgraded`. This keeps one launcher address for wallets, aggregators and trackers when the rules
//! change. What an upgrade can never do: take liquidity out of a pool. Every coin's liquidity sits
//! in its own QubytLaunchPool, which is not upgradeable and has no withdraw function. An upgrade
//! can change how FUTURE fees are split, unclaimed creator fees and burn buckets held here, and who
//! administers the coins, so the owner key must be kept safe.

use starknet::{ClassHash, ContractAddress};

#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct DexLaunchInfo {
    pub token: ContractAddress,
    pub creator: ContractAddress,
    /// quote of the pool; holder rewards and quote-side fees are paid in it
    pub quote_token: ContractAddress,
    /// the coin's QubytLaunchPool
    pub pool: ContractAddress,
    /// pool fee in pips (millionths): 10000 = 1%
    pub fee: u32,
    /// Qubyt's share of the fees
    pub protocol_bps: u16,
    /// split of the creator side (sums to 10000)
    pub creator_bps: u16,
    pub holder_bps: u16,
    pub burn_bps: u16,
    /// virtual quote the pool started with (= starting market cap in the quote)
    pub virtual_quote: u256,
    /// graduation market cap, in the quote
    pub grad_mcap: u256,
    pub created_at: u64,
    pub launch_index: u64,
}

#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct DexGradState {
    /// first time the market cap was seen at/above grad_mcap (0 = not currently above)
    pub seen_at: u64,
    /// 0 until graduated; then the graduation timestamp (sticky forever)
    pub graduated_at: u64,
    /// quote added to the pool's liquidity from fees since graduation
    pub liquidity_added: u256,
}

/// Allowlisted quote. `virtual_quote` = starting market cap, `grad_mcap` = graduation market cap
/// (both in the quote's base units, for the whole 1B supply).
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct DexQuoteConfig {
    pub enabled: bool,
    pub virtual_quote: u256,
    pub grad_mcap: u256,
}

#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct DexLauncherConfig {
    pub pool_class_hash: ClassHash,
    pub strk: ContractAddress,
    pub fee_router: ContractAddress,
    pub keeper: ContractAddress,
    pub token_class_hash: ClassHash,
    pub creation_fee: u256,
    pub protocol_bps: u16,
    pub grad_lp_bps: u16,
    pub paused: bool,
    pub total_supply: u256,
    pub min_fee: u32,
    pub max_fee: u32,
}

#[starknet::interface]
pub trait IQubytDexLauncher<T> {
    /// Approve the creation fee (STRK) + dev buy (quote) to this contract first.
    fn launch(
        ref self: T,
        name: ByteArray,
        symbol: ByteArray,
        metadata_uri: ByteArray,
        quote_token: ContractAddress,
        fee: u32,
        creator_bps: u16,
        holder_bps: u16,
        burn_bps: u16,
        dev_buy_amount: u256,
        dev_buy_min_tokens: u256,
        max_creation_fee: u256,
    ) -> ContractAddress;
    /// Permissionless. Takes the pool's set-aside fees and splits them. Returns the quote amount.
    fn collect_fees(ref self: T, token: ContractAddress) -> u256;
    /// Quote fees collect_fees would split right now.
    fn pending_fees(self: @T, token: ContractAddress) -> u256;
    fn poke_graduation(ref self: T, token: ContractAddress) -> bool;
    fn graduation(self: @T, token: ContractAddress) -> DexGradState;
    fn is_graduated(self: @T, token: ContractAddress) -> bool;
    fn set_creator(ref self: T, token: ContractAddress, new_creator: ContractAddress);
    fn get_launch(self: @T, token: ContractAddress) -> DexLaunchInfo;
    fn launch_count(self: @T) -> u64;
    fn launch_at(self: @T, index: u64) -> ContractAddress;
    fn creation_fee(self: @T) -> u256;
    fn protocol_bps(self: @T) -> u16;
    fn config(self: @T) -> DexLauncherConfig;
    fn quote_tokens(self: @T) -> Array<ContractAddress>;
    fn quote_config(self: @T, quote: ContractAddress) -> DexQuoteConfig;
    fn creator_fees_owed(
        self: @T, token: ContractAddress, account: ContractAddress,
    ) -> (u256, u256);
    fn claim_creator_fees(
        ref self: T, token: ContractAddress, account: ContractAddress,
    ) -> (u256, u256);
    /// Creator-side burn bucket (quote), waiting for the keeper to buy the coin and burn it.
    fn burn_bucket(self: @T, token: ContractAddress) -> u256;
    fn total_burned(self: @T, token: ContractAddress) -> u256;
    /// Keeper only: buys the coin with `amount_in` of its burn bucket and burns it.
    fn buyback_and_burn(
        ref self: T, token: ContractAddress, amount_in: u256, min_tokens_out: u256,
    ) -> u256;
    /// Keeper only: collect_fees, and the keeper takes back up to `gas` (in the coin's quote) for
    /// the transaction, capped by gas_refund (see the top of the file). Returns the quote
    /// collected.
    fn collect_fees_paid(ref self: T, token: ContractAddress, gas: u256) -> u256;
    /// Keeper only: buyback_and_burn of `amount_in`, plus up to `gas` from the same burn bucket
    /// paid to the keeper for the transaction, capped by gas_refund.
    fn buyback_and_burn_paid(
        ref self: T, token: ContractAddress, amount_in: u256, min_tokens_out: u256, gas: u256,
    ) -> u256;
    /// (most of an amount the keeper may take, bps; most per call in `quote`, 0 = none)
    fn gas_refund(self: @T, quote: ContractAddress) -> (u16, u256);
    // owner
    fn set_gas_refund_bps(ref self: T, bps: u16);
    fn set_gas_refund_max(ref self: T, quote: ContractAddress, max: u256);
    fn set_creation_fee(ref self: T, fee: u256);
    fn set_protocol_bps(ref self: T, bps: u16);
    fn set_fee_router(ref self: T, fee_router: ContractAddress);
    fn set_keeper(ref self: T, keeper: ContractAddress);
    fn set_quote(
        ref self: T, quote: ContractAddress, enabled: bool, virtual_quote: u256, grad_mcap: u256,
    );
    fn set_paused(ref self: T, paused: bool);
    /// Share of the creator side added to the pool after graduation. Applies to every coin here.
    fn set_grad_lp_bps(ref self: T, bps: u16);
    fn grad_lp_bps(self: @T) -> u16;
    /// Pool fees (pips, whole percents) a creator may pick from now on.
    fn set_fee_range(ref self: T, min_fee: u32, max_fee: u32);
    /// Code used by future launches only.
    fn set_token_class_hash(ref self: T, class_hash: ClassHash);
    fn set_pool_class_hash(ref self: T, class_hash: ClassHash);
    /// Lets `account` call set_quote (start / graduation prices) without owning the launcher.
    fn set_quote_setter(ref self: T, account: ContractAddress, allowed: bool);
    fn is_quote_setter(self: @T, account: ContractAddress) -> bool;
    /// Where Qubyt's share and the creation fee go for launches in `quote`; zero = the fee router.
    fn set_quote_fee_recipient(ref self: T, quote: ContractAddress, recipient: ContractAddress);
    fn fee_recipient(self: @T, quote: ContractAddress) -> ContractAddress;
    /// New launcher code at the same address, at once (see the top of the file).
    fn upgrade(ref self: T, class_hash: ClassHash);
    /// Owner, at once: take `account` out of (or back into) a coin's holder rewards. System
    /// accounts (pool, launcher, fee routers, the coin, zero, dead) can never be put back in.
    fn set_reward_exclusion(
        ref self: T, token: ContractAddress, account: ContractAddress, excluded: bool,
    );
    fn is_protected_exclusion(self: @T, token: ContractAddress, account: ContractAddress) -> bool;
    /// Owner, at once: let `account` buy above the max wallet of every coin launched here
    /// (QubytCappedToken asks is_cap_exempt), or take that away.
    fn set_cap_exempt(ref self: T, account: ContractAddress, exempt: bool);
}

/// Qubyt's share of every pool fee (owner can lower it for future launches, never above 50%).
pub const DEFAULT_PROTOCOL_BPS: u16 = 4000;
pub const MAX_PROTOCOL_BPS: u16 = 5000;
/// After graduation this share of the CREATOR SIDE is added to the pool's liquidity. Starting
/// value; the owner can change it (set_grad_lp_bps) up to MAX_GRAD_LP_BPS.
pub const DEFAULT_GRAD_LP_BPS: u16 = 1000;
pub const MAX_GRAD_LP_BPS: u16 = 5000;
/// Pool fee a creator can pick, in pips, same choices as an Ekubo launch: 1%, 2%, 3%, 4% or 5%.
/// Starting range; the owner can change it (set_fee_range) up to FEE_RANGE_CAP (10%).
pub const MIN_LAUNCH_FEE: u32 = 10000;
pub const MAX_LAUNCH_FEE: u32 = 50000;
pub const FEE_RANGE_CAP: u32 = 100000;
/// Sanity cap on the creation fee: 10,000 STRK.
pub const MAX_CREATION_FEE: u256 = 10_000_000_000_000_000_000_000;
/// Graduation market cap must fit 128 bits (keeps grad_mcap * reserve inside a u256).
pub const MAX_GRAD_MCAP: u256 = 0xffffffffffffffffffffffffffffffff;
pub const GRAD_CONFIRM: u64 = 600;
pub const BPS: u256 = 10000;
/// Keeper gas refunds: at most this share of the amount handled (owner setting up to the cap).
pub const DEFAULT_GAS_REFUND_BPS: u16 = 500;
pub const MAX_GAS_REFUND_BPS: u16 = 2000;

#[starknet::contract]
pub mod QubytDexLauncher {
    use core::num::traits::Zero;
    use core::poseidon::poseidon_hash_span;
    use openzeppelin_access::ownable::OwnableComponent;
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use qubyt::interfaces::{IQubytTokenDispatcher, IQubytTokenDispatcherTrait};
    use qubyt::math::{TOTAL_SUPPLY, mul_div};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::syscalls::{deploy_syscall, replace_class_syscall};
    use starknet::{
        ClassHash, ContractAddress, SyscallResultTrait, get_block_timestamp, get_caller_address,
        get_contract_address, get_tx_info,
    };
    use crate::capped_token::ICapExempt;
    use crate::launch_pool::{IQubytLaunchPoolDispatcher, IQubytLaunchPoolDispatcherTrait};
    use super::{
        BPS, DEFAULT_GAS_REFUND_BPS, DEFAULT_GRAD_LP_BPS, DEFAULT_PROTOCOL_BPS, DexGradState,
        DexLaunchInfo, DexLauncherConfig, DexQuoteConfig, FEE_RANGE_CAP, GRAD_CONFIRM,
        IQubytDexLauncher, MAX_CREATION_FEE, MAX_GAS_REFUND_BPS, MAX_GRAD_LP_BPS, MAX_GRAD_MCAP,
        MAX_LAUNCH_FEE, MAX_PROTOCOL_BPS, MIN_LAUNCH_FEE,
    };

    const DEAD_ADDRESS: felt252 = 0xdead;

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);

    #[abi(embed_v0)]
    impl OwnableMixinImpl =
        OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        pool_class_hash: ClassHash,
        strk: ContractAddress,
        fee_router: ContractAddress,
        keeper: ContractAddress,
        token_class_hash: ClassHash,
        creation_fee: u256,
        protocol_bps: u16,
        paused: bool,
        launches: Map<ContractAddress, DexLaunchInfo>,
        index: Map<u64, ContractAddress>,
        count: u64,
        entered: bool,
        was_fee_router: Map<ContractAddress, bool>,
        quote_cfg: Map<ContractAddress, DexQuoteConfig>,
        quote_known: Map<ContractAddress, bool>,
        quote_list: Map<u32, ContractAddress>,
        quote_count: u32,
        /// (token, account, asset) -> creator fees accrued, pulled with claim_creator_fees
        creator_owed: Map<(ContractAddress, ContractAddress, ContractAddress), u256>,
        burn_bucket: Map<ContractAddress, u256>,
        burned: Map<ContractAddress, u256>,
        grad: Map<ContractAddress, DexGradState>,
        /// receivers allowed to buy above every coin's max wallet, see
        /// set_cap_exempt
        cap_exempt: Map<ContractAddress, bool>,
        /// share of the creator side added to the pool after graduation (all coins here)
        grad_lp_bps: u16,
        /// pool fees a creator may pick (pips)
        min_fee: u32,
        max_fee: u32,
        /// may call set_quote besides the owner
        quote_setters: Map<ContractAddress, bool>,
        /// quote -> where Qubyt's share goes for launches in it (zero = fee_router)
        quote_fee_to: Map<ContractAddress, ContractAddress>,
        /// keeper gas refunds (v3.1): set flag, share cap (bps) and per-quote maximum per call
        gas_refund_set: bool,
        gas_refund_bps: u16,
        gas_refund_max: Map<ContractAddress, u256>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        Launched: Launched,
        FeesCollected: FeesCollected,
        Graduated: Graduated,
        BuybackBurned: BuybackBurned,
        CreatorFeesClaimed: CreatorFeesClaimed,
        CreatorChanged: CreatorChanged,
        CreationFeeSet: CreationFeeSet,
        ProtocolBpsSet: ProtocolBpsSet,
        FeeRouterSet: FeeRouterSet,
        KeeperSet: KeeperSet,
        QuoteSet: QuoteSet,
        PausedSet: PausedSet,
        GradLpBpsSet: GradLpBpsSet,
        FeeRangeSet: FeeRangeSet,
        TokenClassHashSet: TokenClassHashSet,
        PoolClassHashSet: PoolClassHashSet,
        QuoteSetterSet: QuoteSetterSet,
        QuoteFeeRecipientSet: QuoteFeeRecipientSet,
        Upgraded: Upgraded,
        KeeperGasPaid: KeeperGasPaid,
        GasRefundSet: GasRefundSet,
        RewardExclusionSet: RewardExclusionSet,
        CapExemptSet: CapExemptSet,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CapExemptSet {
        #[key]
        pub account: ContractAddress,
        pub exempt: bool,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Launched {
        #[key]
        pub token: ContractAddress,
        #[key]
        pub creator: ContractAddress,
        pub launch_index: u64,
        pub quote_token: ContractAddress,
        pub pool: ContractAddress,
        pub name: ByteArray,
        pub symbol: ByteArray,
        pub metadata_uri: ByteArray,
        pub fee: u32,
        pub virtual_quote: u256,
        pub grad_mcap: u256,
        pub protocol_bps: u16,
        pub creator_bps: u16,
        pub holder_bps: u16,
        pub burn_bps: u16,
        pub creation_fee: u256,
        pub dev_buy_amount: u256,
        pub dev_buy_tokens: u256,
    }

    /// All amounts in the launch's quote. `to_liquidity` went into the pool (after graduation).
    #[derive(Drop, starknet::Event)]
    pub struct FeesCollected {
        #[key]
        pub token: ContractAddress,
        pub total: u256,
        pub protocol: u256,
        pub to_liquidity: u256,
        pub creator: u256,
        pub holders: u256,
        pub burn: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Graduated {
        #[key]
        pub token: ContractAddress,
        pub graduated_at: u64,
        pub quote_reserve: u256,
        pub token_reserve: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct BuybackBurned {
        #[key]
        pub token: ContractAddress,
        pub quote_in: u256,
        pub tokens_burned: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CreatorFeesClaimed {
        #[key]
        pub token: ContractAddress,
        #[key]
        pub account: ContractAddress,
        pub quote_amount: u256,
        pub token_amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CreatorChanged {
        #[key]
        pub token: ContractAddress,
        pub old_creator: ContractAddress,
        pub new_creator: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CreationFeeSet {
        pub fee: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct ProtocolBpsSet {
        pub bps: u16,
    }
    #[derive(Drop, starknet::Event)]
    pub struct FeeRouterSet {
        pub fee_router: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct KeeperSet {
        pub keeper: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct QuoteSet {
        #[key]
        pub quote: ContractAddress,
        pub enabled: bool,
        pub virtual_quote: u256,
        pub grad_mcap: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct PausedSet {
        pub paused: bool,
    }
    #[derive(Drop, starknet::Event)]
    pub struct GradLpBpsSet {
        pub bps: u16,
    }
    #[derive(Drop, starknet::Event)]
    pub struct FeeRangeSet {
        pub min_fee: u32,
        pub max_fee: u32,
    }
    #[derive(Drop, starknet::Event)]
    pub struct TokenClassHashSet {
        pub class_hash: ClassHash,
    }
    #[derive(Drop, starknet::Event)]
    pub struct PoolClassHashSet {
        pub class_hash: ClassHash,
    }
    #[derive(Drop, starknet::Event)]
    pub struct QuoteSetterSet {
        #[key]
        pub account: ContractAddress,
        pub allowed: bool,
    }
    #[derive(Drop, starknet::Event)]
    pub struct KeeperGasPaid {
        #[key]
        pub token: ContractAddress,
        pub keeper: ContractAddress,
        /// in the coin's quote
        pub amount: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct GasRefundSet {
        #[key]
        pub quote: ContractAddress,
        pub bps: u16,
        pub max: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct Upgraded {
        pub class_hash: ClassHash,
    }
    #[derive(Drop, starknet::Event)]
    pub struct QuoteFeeRecipientSet {
        #[key]
        pub quote: ContractAddress,
        pub recipient: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct RewardExclusionSet {
        #[key]
        pub token: ContractAddress,
        #[key]
        pub account: ContractAddress,
        pub excluded: bool,
    }

    /// Quote `strk` is allowlisted at construction with `strk_virtual_quote` / `strk_grad_mcap`.
    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        pool_class_hash: ClassHash,
        token_class_hash: ClassHash,
        strk: ContractAddress,
        fee_router: ContractAddress,
        keeper: ContractAddress,
        creation_fee: u256,
        strk_virtual_quote: u256,
        strk_grad_mcap: u256,
        cap_exempt: Span<ContractAddress>,
    ) {
        assert(pool_class_hash.is_non_zero(), 'ZERO_CLASS_HASH');
        assert(token_class_hash.is_non_zero(), 'ZERO_CLASS_HASH');
        assert(strk.is_non_zero(), 'ZERO_STRK');
        assert(fee_router.is_non_zero(), 'ZERO_FEE_ROUTER');
        self.ownable.initializer(owner);
        self.pool_class_hash.write(pool_class_hash);
        self.token_class_hash.write(token_class_hash);
        self.strk.write(strk);
        self.fee_router.write(fee_router);
        self.was_fee_router.write(fee_router, true);
        self.keeper.write(keeper);
        self.protocol_bps.write(DEFAULT_PROTOCOL_BPS);
        self.grad_lp_bps.write(DEFAULT_GRAD_LP_BPS);
        self.min_fee.write(MIN_LAUNCH_FEE);
        self.max_fee.write(MAX_LAUNCH_FEE);
        self._set_creation_fee(creation_fee);
        self._set_quote(strk, true, strk_virtual_quote, strk_grad_mcap);
        // starting max-wallet exemptions, public in the deploy tx; later ones
        // wait 48h
        for account in cap_exempt {
            self._set_cap_exempt(*account, true);
        }
    }

    #[abi(embed_v0)]
    impl CapExemptImpl of ICapExempt<ContractState> {
        fn is_cap_exempt(self: @ContractState, account: ContractAddress) -> bool {
            self.cap_exempt.read(account)
        }
    }

    #[abi(embed_v0)]
    impl LauncherImpl of IQubytDexLauncher<ContractState> {
        fn launch(
            ref self: ContractState,
            name: ByteArray,
            symbol: ByteArray,
            metadata_uri: ByteArray,
            quote_token: ContractAddress,
            fee: u32,
            creator_bps: u16,
            holder_bps: u16,
            burn_bps: u16,
            dev_buy_amount: u256,
            dev_buy_min_tokens: u256,
            max_creation_fee: u256,
        ) -> ContractAddress {
            self._enter();
            assert(!self.paused.read(), 'PAUSED');
            let qcfg = self.quote_cfg.read(quote_token);
            assert(qcfg.enabled, 'QUOTE_NOT_ALLOWED');
            assert(
                fee >= self.min_fee.read() && fee <= self.max_fee.read() && fee % 10000 == 0, 'FEE',
            );
            assert(
                Into::<u16, u256>::into(creator_bps) + holder_bps.into() + burn_bps.into() == BPS,
                'SPLIT_BPS',
            );
            let creator = get_caller_address();
            let now = get_block_timestamp();

            // 1. creation fee (STRK) -> fee router (or this quote's recipient), bounded by the
            //    caller
            let fee_to = self._fee_recipient(quote_token);
            let creation_fee = self.creation_fee.read();
            assert(creation_fee <= max_creation_fee, 'FEE_TOO_HIGH');
            if creation_fee > 0 {
                assert(
                    IERC20Dispatcher { contract_address: self.strk.read() }
                        .transfer_from(creator, fee_to, creation_fee),
                    'FEE_TRANSFER_FAILED',
                );
            }

            // 2. coin, whole supply minted to this contract. Its address depends on this tx's
            //    hash, so nobody can know (or trade) its pool before this transaction.
            let launch_index = self.count.read();
            let token_addr = self
                ._deploy_token(@name, @symbol, @metadata_uri, creator, quote_token, launch_index);

            // 3. pool: 100% of the supply against the virtual starting market cap
            let token_felt: felt252 = token_addr.into();
            let (pool_addr, _) = deploy_syscall(
                self.pool_class_hash.read(),
                token_felt,
                array![
                    token_felt, quote_token.into(), fee.into(), qcfg.virtual_quote.low.into(),
                    qcfg.virtual_quote.high.into(), TOTAL_SUPPLY.low.into(),
                    TOTAL_SUPPLY.high.into(),
                ]
                    .span(),
                false,
            )
                .unwrap_syscall();
            let qtoken = IQubytTokenDispatcher { contract_address: token_addr };
            // the pool holds the supply: excluded from rewards and from the anti-snipe cap
            qtoken.set_excluded(pool_addr, true);
            qtoken.set_excluded(self.fee_router.read(), true);
            if fee_to != self.fee_router.read() {
                qtoken.set_excluded(fee_to, true);
            }
            assert(
                IERC20Dispatcher { contract_address: token_addr }.transfer(pool_addr, TOTAL_SUPPLY),
                'TRANSFER_FAILED',
            );

            // 4. optional dev buy: first trade, any size (the token lets the creator's first
            // receipt in the launch
            //    block through the max wallet once)
            let pool = IQubytLaunchPoolDispatcher { contract_address: pool_addr };
            let mut dev_buy_tokens: u256 = 0;
            if dev_buy_amount > 0 {
                let quote = IERC20Dispatcher { contract_address: quote_token };
                assert(
                    quote.transfer_from(creator, get_contract_address(), dev_buy_amount),
                    'DEV_BUY_TRANSFER_FAILED',
                );
                assert(quote.approve(pool_addr, dev_buy_amount), 'APPROVE_FAILED');
                dev_buy_tokens = pool.buy(dev_buy_amount, dev_buy_min_tokens, creator);
            }

            let protocol_bps = self.protocol_bps.read();
            let info = DexLaunchInfo {
                token: token_addr,
                creator,
                quote_token,
                pool: pool_addr,
                fee,
                protocol_bps,
                creator_bps,
                holder_bps,
                burn_bps,
                virtual_quote: qcfg.virtual_quote,
                grad_mcap: qcfg.grad_mcap,
                created_at: now,
                launch_index,
            };
            self.launches.write(token_addr, info);
            self.index.write(launch_index, token_addr);
            self.count.write(launch_index + 1);
            self
                .emit(
                    Launched {
                        token: token_addr,
                        creator,
                        launch_index,
                        quote_token,
                        pool: pool_addr,
                        name,
                        symbol,
                        metadata_uri,
                        fee,
                        virtual_quote: qcfg.virtual_quote,
                        grad_mcap: qcfg.grad_mcap,
                        protocol_bps,
                        creator_bps,
                        holder_bps,
                        burn_bps,
                        creation_fee,
                        dev_buy_amount,
                        dev_buy_tokens,
                    },
                );
            self._exit();
            token_addr
        }

        fn collect_fees(ref self: ContractState, token: ContractAddress) -> u256 {
            self._collect(token, 0)
        }

        fn collect_fees_paid(ref self: ContractState, token: ContractAddress, gas: u256) -> u256 {
            assert(get_caller_address() == self.keeper.read(), 'ONLY_KEEPER');
            self._collect(token, gas)
        }

        fn pending_fees(self: @ContractState, token: ContractAddress) -> u256 {
            let info = self._info(token);
            IQubytLaunchPoolDispatcher { contract_address: info.pool }.fees_accrued()
        }

        fn poke_graduation(ref self: ContractState, token: ContractAddress) -> bool {
            self._enter();
            let info = self._info(token);
            let g = self._check_graduation(token, @info);
            self._exit();
            g
        }

        fn graduation(self: @ContractState, token: ContractAddress) -> DexGradState {
            self.grad.read(token)
        }

        fn is_graduated(self: @ContractState, token: ContractAddress) -> bool {
            self.grad.read(token).graduated_at != 0
        }

        fn set_creator(
            ref self: ContractState, token: ContractAddress, new_creator: ContractAddress,
        ) {
            let mut info = self._info(token);
            assert(get_caller_address() == info.creator, 'ONLY_CREATOR');
            assert(new_creator.is_non_zero(), 'ZERO_CREATOR');
            let old_creator = info.creator;
            info.creator = new_creator;
            self.launches.write(token, info);
            IQubytTokenDispatcher { contract_address: token }.set_creator(new_creator);
            self.emit(CreatorChanged { token, old_creator, new_creator });
        }

        fn get_launch(self: @ContractState, token: ContractAddress) -> DexLaunchInfo {
            self.launches.read(token)
        }

        fn launch_count(self: @ContractState) -> u64 {
            self.count.read()
        }

        fn launch_at(self: @ContractState, index: u64) -> ContractAddress {
            assert(index < self.count.read(), 'INDEX_OOB');
            self.index.read(index)
        }

        fn creation_fee(self: @ContractState) -> u256 {
            self.creation_fee.read()
        }

        fn protocol_bps(self: @ContractState) -> u16 {
            self.protocol_bps.read()
        }

        fn config(self: @ContractState) -> DexLauncherConfig {
            DexLauncherConfig {
                pool_class_hash: self.pool_class_hash.read(),
                strk: self.strk.read(),
                fee_router: self.fee_router.read(),
                keeper: self.keeper.read(),
                token_class_hash: self.token_class_hash.read(),
                creation_fee: self.creation_fee.read(),
                protocol_bps: self.protocol_bps.read(),
                grad_lp_bps: self.grad_lp_bps.read(),
                paused: self.paused.read(),
                total_supply: TOTAL_SUPPLY,
                min_fee: self.min_fee.read(),
                max_fee: self.max_fee.read(),
            }
        }

        fn quote_tokens(self: @ContractState) -> Array<ContractAddress> {
            let mut out = array![];
            let n = self.quote_count.read();
            let mut i = 0;
            while i < n {
                out.append(self.quote_list.read(i));
                i += 1;
            }
            out
        }

        fn quote_config(self: @ContractState, quote: ContractAddress) -> DexQuoteConfig {
            self.quote_cfg.read(quote)
        }

        fn creator_fees_owed(
            self: @ContractState, token: ContractAddress, account: ContractAddress,
        ) -> (u256, u256) {
            let quote = self.launches.read(token).quote_token;
            (
                self.creator_owed.read((token, account, quote)),
                self.creator_owed.read((token, account, token)),
            )
        }

        /// Permissionless trigger; always pays `account` (whoever was creator when the fees were
        /// collected), never the caller. Returns (quote, coin); the coin side is always 0 here (all
        /// fees are in the quote) and is kept for the shared launcher interface.
        fn claim_creator_fees(
            ref self: ContractState, token: ContractAddress, account: ContractAddress,
        ) -> (u256, u256) {
            self._enter();
            let info = self._info(token);
            let qkey = (token, account, info.quote_token);
            let q = self.creator_owed.read(qkey);
            if q > 0 {
                self.creator_owed.write(qkey, 0);
                assert(
                    IERC20Dispatcher { contract_address: info.quote_token }.transfer(account, q),
                    'TRANSFER_FAILED',
                );
                self.emit(CreatorFeesClaimed { token, account, quote_amount: q, token_amount: 0 });
            }
            self._exit();
            (q, 0)
        }

        fn burn_bucket(self: @ContractState, token: ContractAddress) -> u256 {
            self.burn_bucket.read(token)
        }

        fn total_burned(self: @ContractState, token: ContractAddress) -> u256 {
            self.burned.read(token)
        }

        fn buyback_and_burn(
            ref self: ContractState, token: ContractAddress, amount_in: u256, min_tokens_out: u256,
        ) -> u256 {
            self._buyback(token, amount_in, min_tokens_out, 0)
        }

        fn buyback_and_burn_paid(
            ref self: ContractState,
            token: ContractAddress,
            amount_in: u256,
            min_tokens_out: u256,
            gas: u256,
        ) -> u256 {
            self._buyback(token, amount_in, min_tokens_out, gas)
        }

        fn gas_refund(self: @ContractState, quote: ContractAddress) -> (u16, u256) {
            (self._gas_refund_bps(), self.gas_refund_max.read(quote))
        }

        fn set_gas_refund_bps(ref self: ContractState, bps: u16) {
            self.ownable.assert_only_owner();
            assert(bps <= MAX_GAS_REFUND_BPS, 'GAS_REFUND_BPS_CAP');
            self.gas_refund_bps.write(bps);
            self.gas_refund_set.write(true);
            self.emit(GasRefundSet { quote: 0.try_into().unwrap(), bps, max: 0 });
        }

        fn set_gas_refund_max(ref self: ContractState, quote: ContractAddress, max: u256) {
            self.ownable.assert_only_owner();
            assert(quote.is_non_zero(), 'ZERO_QUOTE');
            self.gas_refund_max.write(quote, max);
            self.emit(GasRefundSet { quote, bps: self._gas_refund_bps(), max });
        }

        fn set_creation_fee(ref self: ContractState, fee: u256) {
            self.ownable.assert_only_owner();
            self._set_creation_fee(fee);
        }

        fn set_protocol_bps(ref self: ContractState, bps: u16) {
            self.ownable.assert_only_owner();
            assert(bps <= MAX_PROTOCOL_BPS, 'PROTOCOL_BPS_CAP');
            self.protocol_bps.write(bps);
            self.emit(ProtocolBpsSet { bps });
        }

        fn set_fee_router(ref self: ContractState, fee_router: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(fee_router.is_non_zero(), 'ZERO_FEE_ROUTER');
            self.fee_router.write(fee_router);
            self.was_fee_router.write(fee_router, true);
            self.emit(FeeRouterSet { fee_router });
        }

        fn set_keeper(ref self: ContractState, keeper: ContractAddress) {
            self.ownable.assert_only_owner();
            self.keeper.write(keeper);
            self.emit(KeeperSet { keeper });
        }

        fn set_quote(
            ref self: ContractState,
            quote: ContractAddress,
            enabled: bool,
            virtual_quote: u256,
            grad_mcap: u256,
        ) {
            let caller = get_caller_address();
            assert(
                caller == self.ownable.owner() || self.quote_setters.read(caller),
                'ONLY_QUOTE_SETTER',
            );
            self._set_quote(quote, enabled, virtual_quote, grad_mcap);
        }

        fn set_paused(ref self: ContractState, paused: bool) {
            self.ownable.assert_only_owner();
            self.paused.write(paused);
            self.emit(PausedSet { paused });
        }

        fn set_grad_lp_bps(ref self: ContractState, bps: u16) {
            self.ownable.assert_only_owner();
            assert(bps <= MAX_GRAD_LP_BPS, 'GRAD_LP_BPS_CAP');
            self.grad_lp_bps.write(bps);
            self.emit(GradLpBpsSet { bps });
        }

        fn grad_lp_bps(self: @ContractState) -> u16 {
            self.grad_lp_bps.read()
        }

        fn set_fee_range(ref self: ContractState, min_fee: u32, max_fee: u32) {
            self.ownable.assert_only_owner();
            assert(
                min_fee >= 10000
                    && min_fee <= max_fee
                    && max_fee <= FEE_RANGE_CAP
                    && min_fee % 10000 == 0
                    && max_fee % 10000 == 0,
                'FEE_RANGE',
            );
            self.min_fee.write(min_fee);
            self.max_fee.write(max_fee);
            self.emit(FeeRangeSet { min_fee, max_fee });
        }

        fn set_token_class_hash(ref self: ContractState, class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            assert(class_hash.is_non_zero(), 'ZERO_CLASS_HASH');
            self.token_class_hash.write(class_hash);
            self.emit(TokenClassHashSet { class_hash });
        }

        fn set_pool_class_hash(ref self: ContractState, class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            assert(class_hash.is_non_zero(), 'ZERO_CLASS_HASH');
            self.pool_class_hash.write(class_hash);
            self.emit(PoolClassHashSet { class_hash });
        }

        fn set_quote_setter(ref self: ContractState, account: ContractAddress, allowed: bool) {
            self.ownable.assert_only_owner();
            assert(account.is_non_zero(), 'ZERO_ADDRESS');
            self.quote_setters.write(account, allowed);
            self.emit(QuoteSetterSet { account, allowed });
        }

        fn is_quote_setter(self: @ContractState, account: ContractAddress) -> bool {
            self.quote_setters.read(account)
        }

        fn set_quote_fee_recipient(
            ref self: ContractState, quote: ContractAddress, recipient: ContractAddress,
        ) {
            self.ownable.assert_only_owner();
            assert(quote.is_non_zero(), 'ZERO_QUOTE');
            self.quote_fee_to.write(quote, recipient);
            if recipient.is_non_zero() {
                // like a fee router: stays out of holder rewards on every coin, for good
                self.was_fee_router.write(recipient, true);
            }
            self.emit(QuoteFeeRecipientSet { quote, recipient });
        }

        fn fee_recipient(self: @ContractState, quote: ContractAddress) -> ContractAddress {
            self._fee_recipient(quote)
        }

        fn upgrade(ref self: ContractState, class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            assert(class_hash.is_non_zero(), 'ZERO_CLASS_HASH');
            replace_class_syscall(class_hash).unwrap_syscall();
            self.emit(Upgraded { class_hash });
        }

        fn set_reward_exclusion(
            ref self: ContractState,
            token: ContractAddress,
            account: ContractAddress,
            excluded: bool,
        ) {
            self.ownable.assert_only_owner();
            self._info(token);
            assert(account.is_non_zero(), 'ZERO_ADDRESS');
            if !excluded {
                assert(!self.is_protected_exclusion(token, account), 'PROTECTED_EXCLUSION');
            }
            IQubytTokenDispatcher { contract_address: token }.set_excluded(account, excluded);
            self.emit(RewardExclusionSet { token, account, excluded });
        }

        fn set_cap_exempt(ref self: ContractState, account: ContractAddress, exempt: bool) {
            self.ownable.assert_only_owner();
            self._set_cap_exempt(account, exempt);
        }

        /// Accounts that must stay excluded forever: the coin's pool, this launcher, any current or
        /// past fee router, the coin itself, zero and dead.
        fn is_protected_exclusion(
            self: @ContractState, token: ContractAddress, account: ContractAddress,
        ) -> bool {
            account.is_zero()
                || account == self.launches.read(token).pool
                || account == get_contract_address()
                || self.was_fee_router.read(account)
                || account == token
                || account == DEAD_ADDRESS.try_into().unwrap()
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn _info(self: @ContractState, token: ContractAddress) -> DexLaunchInfo {
            let info = self.launches.read(token);
            assert(info.token.is_non_zero(), 'UNKNOWN_TOKEN');
            info
        }

        fn _collect(ref self: ContractState, token: ContractAddress, gas: u256) -> u256 {
            self._enter();
            let info = self._info(token);
            let graduated = self._check_graduation(token, @info);
            let pool = IQubytLaunchPoolDispatcher { contract_address: info.pool };
            let collected = pool.collect();
            if collected == 0 {
                self._exit();
                return 0;
            }
            let quote = IERC20Dispatcher { contract_address: info.quote_token };
            // the keeper's gas comes off the top, capped (see the top of the file)
            let gas_paid = self._pay_keeper_gas(token, info.quote_token, collected, gas);
            let total = collected - gas_paid;

            // Qubyt first; the rest is the creator side, and after graduation a share of that
            // side goes into the pool's liquidity
            let protocol = mul_div(total, info.protocol_bps.into(), BPS);
            let creator_side = total - protocol;
            let to_liquidity = if graduated {
                mul_div(creator_side, self.grad_lp_bps.read().into(), BPS)
            } else {
                0
            };
            let rest = creator_side - to_liquidity;
            let creator = mul_div(rest, info.creator_bps.into(), BPS);
            let burn = mul_div(rest, info.burn_bps.into(), BPS);
            let holders = rest - creator - burn;

            if protocol > 0 {
                assert(
                    quote.transfer(self._fee_recipient(info.quote_token), protocol),
                    'TRANSFER_FAILED',
                );
            }
            if to_liquidity > 0 {
                assert(quote.approve(info.pool, to_liquidity), 'APPROVE_FAILED');
                pool.add_liquidity(to_liquidity);
                let mut gs = self.grad.read(token);
                gs.liquidity_added += to_liquidity;
                self.grad.write(token, gs);
            }
            if creator > 0 {
                self._accrue_creator(token, info.creator, info.quote_token, creator);
            }
            if holders > 0 {
                assert(quote.approve(token, holders), 'APPROVE_FAILED');
                IQubytTokenDispatcher { contract_address: token }.deposit_rewards(holders);
            }
            if burn > 0 {
                self.burn_bucket.write(token, self.burn_bucket.read(token) + burn);
            }
            self
                .emit(
                    FeesCollected { token, total, protocol, to_liquidity, creator, holders, burn },
                );
            self._exit();
            collected
        }

        fn _buyback(
            ref self: ContractState,
            token: ContractAddress,
            amount_in: u256,
            min_tokens_out: u256,
            gas: u256,
        ) -> u256 {
            self._enter();
            assert(get_caller_address() == self.keeper.read(), 'ONLY_KEEPER');
            let info = self._info(token);
            let have = self.burn_bucket.read(token);
            assert(amount_in > 0 && amount_in <= have, 'EXCEEDS_BUCKET');
            // the keeper's gas comes out of the same bucket, on top of amount_in, capped
            let mut gas_req = gas;
            if gas_req > have - amount_in {
                gas_req = have - amount_in;
            }
            let gas_paid = self._pay_keeper_gas(token, info.quote_token, amount_in, gas_req);
            self.burn_bucket.write(token, have - amount_in - gas_paid);
            assert(
                IERC20Dispatcher { contract_address: info.quote_token }
                    .approve(info.pool, amount_in),
                'APPROVE_FAILED',
            );
            let out = IQubytLaunchPoolDispatcher { contract_address: info.pool }
                .buy(amount_in, min_tokens_out, get_contract_address());
            IQubytTokenDispatcher { contract_address: token }.burn(out);
            self.burned.write(token, self.burned.read(token) + out);
            self.emit(BuybackBurned { token, quote_in: amount_in, tokens_burned: out });
            self._exit();
            out
        }

        fn _gas_refund_bps(self: @ContractState) -> u16 {
            if self.gas_refund_set.read() {
                self.gas_refund_bps.read()
            } else {
                DEFAULT_GAS_REFUND_BPS
            }
        }

        /// Pays the keeper (the caller) min(requested, amount * gas_refund_bps, per-quote max) in
        /// `quote`. Returns what was paid (0 when no refund is set up for that quote).
        fn _pay_keeper_gas(
            ref self: ContractState,
            token: ContractAddress,
            quote: ContractAddress,
            amount: u256,
            requested: u256,
        ) -> u256 {
            if requested == 0 {
                return 0;
            }
            let mut pay = requested;
            let by_share = mul_div(amount, self._gas_refund_bps().into(), BPS);
            if pay > by_share {
                pay = by_share;
            }
            let max = self.gas_refund_max.read(quote);
            if pay > max {
                pay = max;
            }
            if pay == 0 {
                return 0;
            }
            let keeper = get_caller_address();
            assert(
                IERC20Dispatcher { contract_address: quote }.transfer(keeper, pay),
                'TRANSFER_FAILED',
            );
            self.emit(KeeperGasPaid { token, keeper, amount: pay });
            pay
        }

        fn _fee_recipient(self: @ContractState, quote: ContractAddress) -> ContractAddress {
            let to = self.quote_fee_to.read(quote);
            if to.is_non_zero() {
                to
            } else {
                self.fee_router.read()
            }
        }

        fn _deploy_token(
            ref self: ContractState,
            name: @ByteArray,
            symbol: @ByteArray,
            metadata_uri: @ByteArray,
            creator: ContractAddress,
            quote: ContractAddress,
            launch_index: u64,
        ) -> ContractAddress {
            let this = get_contract_address();
            let mut calldata: Array<felt252> = array![];
            name.serialize(ref calldata);
            symbol.serialize(ref calldata);
            metadata_uri.serialize(ref calldata);
            creator.serialize(ref calldata);
            this.serialize(ref calldata); // launcher
            quote.serialize(ref calldata); // reward token
            this.serialize(ref calldata); // recipient of the supply
            TOTAL_SUPPLY.serialize(ref calldata);
            let tx_hash = get_tx_info().unbox().transaction_hash;
            let salt = poseidon_hash_span(
                array![creator.into(), launch_index.into(), tx_hash].span(),
            );
            let (token_addr, _) = deploy_syscall(
                self.token_class_hash.read(), salt, calldata.span(), false,
            )
                .unwrap_syscall();
            assert(
                IERC20Dispatcher { contract_address: token_addr }.balance_of(this) == TOTAL_SUPPLY,
                'MINT_MISMATCH',
            );
            token_addr
        }

        /// Sticky graduation check against the pool's reserves: market cap (price * 1B) at/above
        /// grad_mcap across two observations GRAD_CONFIRM seconds apart (no one-block pushes).
        fn _check_graduation(
            ref self: ContractState, token: ContractAddress, info: @DexLaunchInfo,
        ) -> bool {
            let mut gs = self.grad.read(token);
            if gs.graduated_at != 0 {
                return true;
            }
            let (r_quote, r_token, _) = IQubytLaunchPoolDispatcher { contract_address: *info.pool }
                .get_reserves();
            let reached = r_quote * TOTAL_SUPPLY >= *info.grad_mcap * r_token;
            if !reached {
                if gs.seen_at != 0 {
                    gs.seen_at = 0;
                    self.grad.write(token, gs);
                }
                return false;
            }
            let now = get_block_timestamp();
            if gs.seen_at == 0 {
                gs.seen_at = now;
                self.grad.write(token, gs);
                return false;
            }
            if now - gs.seen_at < GRAD_CONFIRM {
                return false;
            }
            gs.graduated_at = now;
            self.grad.write(token, gs);
            self
                .emit(
                    Graduated {
                        token, graduated_at: now, quote_reserve: r_quote, token_reserve: r_token,
                    },
                );
            true
        }

        fn _set_quote(
            ref self: ContractState,
            quote: ContractAddress,
            enabled: bool,
            virtual_quote: u256,
            grad_mcap: u256,
        ) {
            assert(quote.is_non_zero(), 'ZERO_QUOTE');
            assert(virtual_quote > 0, 'VIRTUAL_QUOTE');
            assert(grad_mcap > virtual_quote && grad_mcap <= MAX_GRAD_MCAP, 'GRAD_MCAP');
            // a coin launched here can never become a quote here
            assert(self.launches.read(quote).token.is_zero(), 'QUOTE_IS_LAUNCH');
            if !self.quote_known.read(quote) {
                let n = self.quote_count.read();
                self.quote_list.write(n, quote);
                self.quote_count.write(n + 1);
                self.quote_known.write(quote, true);
            }
            self.quote_cfg.write(quote, DexQuoteConfig { enabled, virtual_quote, grad_mcap });
            self.emit(QuoteSet { quote, enabled, virtual_quote, grad_mcap });
        }

        fn _accrue_creator(
            ref self: ContractState,
            token: ContractAddress,
            account: ContractAddress,
            asset: ContractAddress,
            amount: u256,
        ) {
            let key = (token, account, asset);
            self.creator_owed.write(key, self.creator_owed.read(key) + amount);
        }

        fn _set_creation_fee(ref self: ContractState, fee: u256) {
            assert(fee <= MAX_CREATION_FEE, 'CREATION_FEE_CAP');
            self.creation_fee.write(fee);
            self.emit(CreationFeeSet { fee });
        }

        fn _set_cap_exempt(ref self: ContractState, account: ContractAddress, exempt: bool) {
            assert(account.is_non_zero(), 'ZERO_ADDRESS');
            self.cap_exempt.write(account, exempt);
            self.emit(CapExemptSet { account, exempt });
        }

        fn _enter(ref self: ContractState) {
            assert(!self.entered.read(), 'REENTRANT');
            self.entered.write(true);
        }

        fn _exit(ref self: ContractState) {
            self.entered.write(false);
        }
    }
}
