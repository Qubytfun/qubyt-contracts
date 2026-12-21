//! QubytPairLauncher: launch a coin paired with ANY coin already launched on Qubyt.
//!
//! Same launch mechanics as QubytLauncher (TOKEN/QUOTE Ekubo pool without extension, 100% of supply
//! locked single-sided in a launcher-owned position, no withdraw path, graduation milestone with
//! fee-to-liquidity), but the quote is not an owner allowlist:
//! - any token launched by one of the owner-registered SOURCE launchers (the main launcher, the
//!   QBYT-pair launcher, stock-pair launchers) can be the quote, once it is GRAD_CONFIRM old;
//! - coins launched HERE can never be quotes here (QUOTE_IS_LAUNCH), as in QubytLauncher;
//! - the owner can block a quote for new launches (`set_quote(q, false, ..)`), never existing
//! pools;
//! - the starting price is computed at launch time from the quote's live pool price, so a launch
//!   starts at the same value a fresh launch on the quote's source launcher would:
//!       start(N in Q) = source.start(N in S) - price(Q in S)     (all in Ekubo ticks)
//!   where S is the quote the coin Q was itself launched against. Because a spot price can be
//!   pushed inside one transaction, `launch_paired` takes creator-chosen bounds on the start tick.
//! Non-upgradeable. Fees, splits and graduation are identical to QubytLauncher.

#[starknet::contract]
pub mod QubytPairLauncher {
    use core::num::traits::Zero;
    use core::poseidon::poseidon_hash_span;
    use openzeppelin_access::ownable::OwnableComponent;
    use openzeppelin_interfaces::erc20::{
        IERC20Dispatcher, IERC20DispatcherTrait, IERC20MetadataDispatcher,
        IERC20MetadataDispatcherTrait,
    };
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::syscalls::deploy_syscall;
    use starknet::{
        ClassHash, ContractAddress, SyscallResultTrait, get_block_timestamp, get_caller_address,
        get_contract_address, get_tx_info,
    };
    use crate::ekubo::{
        Bounds, I129Trait, IClearDispatcher, IClearDispatcherTrait, ICoreDispatcher,
        ICoreDispatcherTrait, ILocker, IPositionsDispatcher, IPositionsDispatcherTrait,
        MAX_SQRT_RATIO, MIN_SQRT_RATIO, PoolKey, SwapParameters, i129,
    };
    use crate::interfaces::{
        ExclusionProposal, GradState, IQubytBurnerDispatcher, IQubytBurnerDispatcherTrait,
        IQubytLauncher, IQubytLauncherDispatcher, IQubytLauncherDispatcherTrait, IQubytPairLauncher,
        IQubytTokenDispatcher, IQubytTokenDispatcherTrait, LaunchInfo, LauncherConfig, PairQuote,
        QuoteConfig,
    };
    use crate::math;

    /// Platform share of what the launcher receives after Ekubo Positions' cut (50% => ~40% of
    /// the total pool fee with Ekubo's 20%).
    pub const DEFAULT_PROTOCOL_BPS: u16 = 5000;
    pub const MAX_PROTOCOL_BPS: u16 = 5000;
    /// After graduation this share of the creator side (creator + holders + burn buckets) is
    /// added to the locked full-range liquidity. Starting value; the owner can change it
    /// (set_grad_lp_bps) up to MAX_GRAD_LP_BPS. Qubyt's share is not touched.
    pub const DEFAULT_GRAD_LP_BPS: u16 = 1000;
    pub const MAX_GRAD_LP_BPS: u16 = 5000;
    /// Sanity cap on the creation fee: 10,000 STRK.
    pub const MAX_CREATION_FEE: u256 = 10_000_000_000_000_000_000_000;
    pub const MAX_QUOTE_DECIMALS: u8 = 36;
    pub const DEAD_ADDRESS: felt252 = 0xdead;
    /// Reward-exclusion timelock (audit round 2, M-1) and how long a ready proposal stays valid.
    pub const EXCLUSION_DELAY: u64 = 2 * 86400;
    pub const EXCLUSION_EXPIRY: u64 = 7 * 86400;

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);

    #[abi(embed_v0)]
    impl OwnableMixinImpl =
        OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        core: ContractAddress,
        positions: ContractAddress,
        strk: ContractAddress,
        fee_router: ContractAddress,
        burner: ContractAddress,
        token_class_hash: ClassHash,
        creation_fee: u256,
        protocol_bps: u16,
        paused: bool,
        launches: Map<ContractAddress, LaunchInfo>,
        index: Map<u64, ContractAddress>,
        count: u64,
        in_dev_buy: bool,
        entered: bool,
        /// every address that has ever been the fee router (never re-includable in rewards)
        was_fee_router: Map<ContractAddress, bool>,
        exclusion_proposals: Map<(ContractAddress, ContractAddress), ExclusionProposal>,
        // source launchers whose coins may be quotes here (append-only list, owner toggles)
        source_list: Map<u32, ContractAddress>,
        source_count: u32,
        source_enabled: Map<ContractAddress, bool>,
        source_known: Map<ContractAddress, bool>,
        // quotes that have been used by at least one launch here (for burner caps / listings)
        quote_known: Map<ContractAddress, bool>,
        quote_list: Map<u32, ContractAddress>,
        quote_count: u32,
        /// owner block list for NEW launches against a quote
        quote_blocked: Map<ContractAddress, bool>,
        burned_via_fees: Map<ContractAddress, u256>,
        /// creator fees accrued but not yet claimed: (token, account, asset) -> amount.
        /// Keyed by the account that was creator when the fees were collected (audit round 3 L-1).
        creator_owed: Map<(ContractAddress, ContractAddress, ContractAddress), u256>,
        /// graduation milestone + fee-to-liquidity state per token
        grad: Map<ContractAddress, GradState>,
        /// share of the creator side added to the locked liquidity after graduation
        grad_lp_bps: u16,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        Launched: Launched,
        FeesCollected: FeesCollected,
        CreatorChanged: CreatorChanged,
        CreationFeeSet: CreationFeeSet,
        ProtocolBpsSet: ProtocolBpsSet,
        FeeRouterSet: FeeRouterSet,
        QuoteSet: QuoteSet,
        SourceSet: SourceSet,
        PausedSet: PausedSet,
        GradLpBpsSet: GradLpBpsSet,
        TokenClassHashSet: TokenClassHashSet,
        CreatorFeesClaimed: CreatorFeesClaimed,
        RewardExclusionProposed: RewardExclusionProposed,
        RewardExclusionExecuted: RewardExclusionExecuted,
        RewardExclusionCancelled: RewardExclusionCancelled,
        Graduated: Graduated,
        LiquidityAdded: LiquidityAdded,
    }

    /// The token's price held at/above the graduation price for GRAD_CONFIRM seconds.
    #[derive(Drop, starknet::Event)]
    pub struct Graduated {
        #[key]
        pub token: ContractAddress,
        pub tick: i129,
        pub graduated_at: u64,
    }

    /// Fee-to-liquidity after graduation. `*_to_lp` = this collect's carve-out (grad_lp_bps of the
    /// creator side of every fee bucket); `*_added` = what actually went into the locked full-range
    /// position now;
    /// `pending_*` = what waits for the other side.
    #[derive(Drop, starknet::Event)]
    pub struct LiquidityAdded {
        #[key]
        pub token: ContractAddress,
        pub quote_to_lp: u256,
        pub token_to_lp: u256,
        pub quote_added: u256,
        pub token_added: u256,
        pub liquidity: u128,
        pub pending_quote: u256,
        pub pending_token: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Launched {
        #[key]
        pub token: ContractAddress,
        #[key]
        pub creator: ContractAddress,
        pub launch_index: u64,
        pub quote_token: ContractAddress,
        pub name: ByteArray,
        pub symbol: ByteArray,
        pub metadata_uri: ByteArray,
        pub position_id: u64,
        pub liquidity: u128,
        pub token_is_token0: bool,
        pub initial_tick: i129,
        pub lower: i129,
        pub upper: i129,
        pub fee_bps: u16,
        pub protocol_bps: u16,
        pub creator_bps: u16,
        pub holder_bps: u16,
        pub burn_bps: u16,
        pub creation_fee: u256,
        pub dev_buy_amount: u256,
        pub dev_buy_tokens: u256,
    }

    /// All `quote_*` amounts are in the launch's quote token.
    #[derive(Drop, starknet::Event)]
    pub struct FeesCollected {
        #[key]
        pub token: ContractAddress,
        pub quote_total: u256,
        pub token_total: u256,
        pub quote_protocol: u256,
        pub quote_creator: u256,
        pub quote_holders: u256,
        pub quote_burn: u256,
        pub token_protocol: u256,
        pub token_creator: u256,
        pub token_burned: u256,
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
    pub struct QuoteSet {
        #[key]
        pub quote: ContractAddress,
        pub enabled: bool,
        pub decimals: u8,
        pub starting_tick: i129,
    }
    #[derive(Drop, starknet::Event)]
    pub struct SourceSet {
        #[key]
        pub launcher: ContractAddress,
        pub enabled: bool,
    }
    #[derive(Drop, starknet::Event)]
    pub struct RewardExclusionProposed {
        #[key]
        pub token: ContractAddress,
        #[key]
        pub account: ContractAddress,
        pub excluded: bool,
        pub ready_at: u64,
        pub expires_at: u64,
    }
    #[derive(Drop, starknet::Event)]
    pub struct RewardExclusionExecuted {
        #[key]
        pub token: ContractAddress,
        #[key]
        pub account: ContractAddress,
        pub excluded: bool,
    }
    #[derive(Drop, starknet::Event)]
    pub struct RewardExclusionCancelled {
        #[key]
        pub token: ContractAddress,
        #[key]
        pub account: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct GradLpBpsSet {
        pub bps: u16,
    }
    #[derive(Drop, starknet::Event)]
    pub struct TokenClassHashSet {
        pub class_hash: ClassHash,
    }
    #[derive(Drop, starknet::Event)]
    pub struct PausedSet {
        pub paused: bool,
    }

    #[derive(Copy, Drop, Serde)]
    struct DevBuyData {
        pool_key: PoolKey,
        token: ContractAddress,
        quote: ContractAddress,
        token_is_token0: bool,
        amount: u128,
        recipient: ContractAddress,
    }

    #[derive(Drop)]
    struct LaunchParams {
        quote: ContractAddress,
        fee_bps: u16,
        creator_bps: u16,
        holder_bps: u16,
        burn_bps: u16,
    }

    /// `sources`: launchers whose coins can be quotes here (more can be added by the owner).
    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        core: ContractAddress,
        positions: ContractAddress,
        strk: ContractAddress,
        fee_router: ContractAddress,
        burner: ContractAddress,
        token_class_hash: ClassHash,
        creation_fee: u256,
        sources: Span<ContractAddress>,
    ) {
        assert(core.is_non_zero(), 'ZERO_CORE');
        assert(positions.is_non_zero(), 'ZERO_POSITIONS');
        assert(strk.is_non_zero(), 'ZERO_STRK');
        assert(fee_router.is_non_zero(), 'ZERO_FEE_ROUTER');
        assert(burner.is_non_zero(), 'ZERO_BURNER');
        assert(token_class_hash.is_non_zero(), 'ZERO_CLASS_HASH');
        self.ownable.initializer(owner);
        self.core.write(core);
        self.positions.write(positions);
        self.strk.write(strk);
        self.fee_router.write(fee_router);
        self.was_fee_router.write(fee_router, true);
        self.burner.write(burner);
        self.token_class_hash.write(token_class_hash);
        self.protocol_bps.write(DEFAULT_PROTOCOL_BPS);
        self.grad_lp_bps.write(DEFAULT_GRAD_LP_BPS);
        self._set_creation_fee(creation_fee);
        for s in sources {
            self._set_source(*s, true);
        }
    }

    #[abi(embed_v0)]
    impl PairLauncherImpl of IQubytPairLauncher<ContractState> {
        /// Like QubytLauncher.launch, plus bounds on the computed (unaligned) start tick of the
        /// token in `quote_token` (see `pair_quote`). Reverts START_TICK_MOVED outside them.
        fn launch_paired(
            ref self: ContractState,
            name: ByteArray,
            symbol: ByteArray,
            metadata_uri: ByteArray,
            quote_token: ContractAddress,
            fee_bps: u16,
            creator_bps: u16,
            holder_bps: u16,
            burn_bps: u16,
            dev_buy_amount: u256,
            dev_buy_min_tokens: u256,
            max_creation_fee: u256,
            min_start_tick: i129,
            max_start_tick: i129,
        ) -> ContractAddress {
            self._enter();
            assert(!self.paused.read(), 'PAUSED');
            let pq = self._pair_quote(quote_token);
            assert(pq.enabled, 'QUOTE_NOT_ALLOWED');
            let t = math::i129_to_i128(pq.starting_tick);
            assert(
                t >= math::i129_to_i128(min_start_tick) && t <= math::i129_to_i128(max_start_tick),
                'START_TICK_MOVED',
            );
            if !self.quote_known.read(quote_token) {
                let n = self.quote_count.read();
                self.quote_list.write(n, quote_token);
                self.quote_count.write(n + 1);
                self.quote_known.write(quote_token, true);
            }
            let qcfg = QuoteConfig {
                enabled: true, decimals: pq.decimals, starting_tick: pq.starting_tick,
            };
            let token = self
                ._launch(
                    name,
                    symbol,
                    metadata_uri,
                    quote_token,
                    fee_bps,
                    creator_bps,
                    holder_bps,
                    burn_bps,
                    dev_buy_amount,
                    dev_buy_min_tokens,
                    max_creation_fee,
                    qcfg,
                );
            self._exit();
            token
        }

        fn pair_quote(self: @ContractState, quote: ContractAddress) -> PairQuote {
            self._pair_quote(quote)
        }

        fn set_source(ref self: ContractState, launcher: ContractAddress, enabled: bool) {
            self.ownable.assert_only_owner();
            self._set_source(launcher, enabled);
        }

        fn sources(self: @ContractState) -> Array<ContractAddress> {
            let mut out = array![];
            let n = self.source_count.read();
            let mut i = 0;
            while i < n {
                let s = self.source_list.read(i);
                if self.source_enabled.read(s) {
                    out.append(s);
                }
                i += 1;
            }
            out
        }
    }

    #[abi(embed_v0)]
    impl LauncherImpl of IQubytLauncher<ContractState> {
        /// Disabled here: the start price is computed live, so use `launch_paired` with bounds.
        fn launch(
            ref self: ContractState,
            name: ByteArray,
            symbol: ByteArray,
            metadata_uri: ByteArray,
            quote_token: ContractAddress,
            fee_bps: u16,
            creator_bps: u16,
            holder_bps: u16,
            burn_bps: u16,
            dev_buy_amount: u256,
            dev_buy_min_tokens: u256,
            max_creation_fee: u256,
        ) -> ContractAddress {
            core::panic_with_felt252('USE_LAUNCH_PAIRED')
        }

        /// Permissionless. Pulls fees from the locked position and splits them per the launch's
        /// frozen settings. Never blocked by `paused`.
        fn collect_fees(ref self: ContractState, token: ContractAddress) -> (u256, u256) {
            self._enter();
            let info = self.launches.read(token);
            assert(info.token.is_non_zero(), 'UNKNOWN_TOKEN');
            let pool_key = self._pool_key(@info);
            let positions = IPositionsDispatcher { contract_address: self.positions.read() };
            let (a0, a1) = positions
                .collect_fees(
                    info.position_id, pool_key, Bounds { lower: info.lower, upper: info.upper },
                );
            let mut f0: u256 = a0.into();
            let mut f1: u256 = a1.into();
            // fees earned by the graduation liquidity are split like any other fees
            let gs0 = self.grad.read(token);
            if gs0.lp_position_id != 0 {
                let (b0, b1) = positions
                    .collect_fees(gs0.lp_position_id, pool_key, math::full_range_bounds());
                f0 += b0.into();
                f1 += b1.into();
            }
            let (token_total, quote_total): (u256, u256) = if info.token_is_token0 {
                (f0, f1)
            } else {
                (f1, f0)
            };
            let graduated = self._check_graduation(token, @info, pool_key);
            let fee_router = self.fee_router.read();
            let quote = IERC20Dispatcher { contract_address: info.quote_token };
            let token_erc20 = IERC20Dispatcher { contract_address: token };
            let qtoken = IQubytTokenDispatcher { contract_address: token };

            // quote side: protocol / creator / holders (streamed) / burn bucket
            let (qp, mut qc, mut qh, mut qb) = math::split_fees3(
                quote_total, info.protocol_bps, info.creator_bps, info.holder_bps, info.burn_bps,
            );
            // after graduation a share of the creator side (creator / holders / burn buckets)
            // goes to the locked LP; Qubyt's share is not touched
            let lp_bps: u256 = if graduated {
                self.grad_lp_bps.read().into()
            } else {
                0
            };
            let mut quote_lp: u256 = 0;
            if lp_bps > 0 {
                let (c, h, b) = (
                    math::mul_div(qc, lp_bps, math::BPS),
                    math::mul_div(qh, lp_bps, math::BPS),
                    math::mul_div(qb, lp_bps, math::BPS),
                );
                quote_lp = c + h + b;
                qc -= c;
                qh -= h;
                qb -= b;
            }
            if qp > 0 {
                assert(quote.transfer(fee_router, qp), 'TRANSFER_FAILED');
            }
            // creator share is PULLED (claim_creator_fees): a creator that can't receive (e.g. a
            // blocklisted address) can never block collect_fees
            if qc > 0 {
                self._accrue_creator(token, info.creator, info.quote_token, qc);
            }
            if qh > 0 {
                quote.approve(token, qh);
                qtoken.deposit_rewards(qh);
            }
            if qb > 0 {
                let burner = self.burner.read();
                quote.approve(burner, qb);
                IQubytBurnerDispatcher { contract_address: burner }.deposit(token, qb);
            }

            // token side: protocol / creator / (holders + burn) burned
            let (tp, mut tc, mut th, mut tb) = math::split_fees3(
                token_total, info.protocol_bps, info.creator_bps, info.holder_bps, info.burn_bps,
            );
            let mut token_lp: u256 = 0;
            if lp_bps > 0 {
                let (c, h, b) = (
                    math::mul_div(tc, lp_bps, math::BPS),
                    math::mul_div(th, lp_bps, math::BPS),
                    math::mul_div(tb, lp_bps, math::BPS),
                );
                token_lp = c + h + b;
                tc -= c;
                th -= h;
                tb -= b;
            }
            if tp > 0 {
                assert(token_erc20.transfer(fee_router, tp), 'TRANSFER_FAILED');
            }
            if tc > 0 {
                self._accrue_creator(token, info.creator, token, tc);
            }
            let burned = th + tb;
            if burned > 0 {
                qtoken.burn(burned);
                self.burned_via_fees.write(token, self.burned_via_fees.read(token) + burned);
            }

            self
                .emit(
                    FeesCollected {
                        token,
                        quote_total,
                        token_total,
                        quote_protocol: qp,
                        quote_creator: qc,
                        quote_holders: qh,
                        quote_burn: qb,
                        token_protocol: tp,
                        token_creator: tc,
                        token_burned: burned,
                    },
                );
            if graduated {
                self._add_liquidity(token, @info, pool_key, token_lp, quote_lp);
            }
            self._exit();
            (quote_total, token_total)
        }

        fn poke_graduation(ref self: ContractState, token: ContractAddress) -> bool {
            self._enter();
            let info = self.launches.read(token);
            assert(info.token.is_non_zero(), 'UNKNOWN_TOKEN');
            let pool_key = self._pool_key(@info);
            let g = self._check_graduation(token, @info, pool_key);
            self._exit();
            g
        }

        fn graduation(self: @ContractState, token: ContractAddress) -> GradState {
            self.grad.read(token)
        }

        fn is_graduated(self: @ContractState, token: ContractAddress) -> bool {
            self.grad.read(token).graduated_at != 0
        }

        fn set_creator(
            ref self: ContractState, token: ContractAddress, new_creator: ContractAddress,
        ) {
            let mut info = self.launches.read(token);
            assert(info.token.is_non_zero(), 'UNKNOWN_TOKEN');
            assert(get_caller_address() == info.creator, 'ONLY_CREATOR');
            assert(new_creator.is_non_zero(), 'ZERO_CREATOR');
            let old_creator = info.creator;
            info.creator = new_creator;
            self.launches.write(token, info);
            IQubytTokenDispatcher { contract_address: token }.set_creator(new_creator);
            self.emit(CreatorChanged { token, old_creator, new_creator });
        }

        fn get_launch(self: @ContractState, token: ContractAddress) -> LaunchInfo {
            self.launches.read(token)
        }

        fn get_pool_key(self: @ContractState, token: ContractAddress) -> PoolKey {
            let info = self.launches.read(token);
            assert(info.token.is_non_zero(), 'UNKNOWN_TOKEN');
            self._pool_key(@info)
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

        fn config(self: @ContractState) -> LauncherConfig {
            LauncherConfig {
                core: self.core.read(),
                positions: self.positions.read(),
                strk: self.strk.read(),
                fee_router: self.fee_router.read(),
                burner: self.burner.read(),
                token_class_hash: self.token_class_hash.read(),
                creation_fee: self.creation_fee.read(),
                protocol_bps: self.protocol_bps.read(),
                paused: self.paused.read(),
                tick_spacing: math::TICK_SPACING,
                total_supply: math::TOTAL_SUPPLY,
                min_fee_bps: math::MIN_FEE_BPS,
                max_fee_bps: math::MAX_FEE_BPS,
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

        /// Live: `starting_tick` is what a launch in `quote` would get right now.
        fn quote_config(self: @ContractState, quote: ContractAddress) -> QuoteConfig {
            let pq = self._pair_quote(quote);
            QuoteConfig {
                enabled: pq.enabled, decimals: pq.decimals, starting_tick: pq.starting_tick,
            }
        }

        fn is_quote_token(self: @ContractState, token: ContractAddress) -> bool {
            self.quote_known.read(token)
        }

        fn total_burned_via_fees(self: @ContractState, token: ContractAddress) -> u256 {
            self.burned_via_fees.read(token)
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
        /// collected), never the caller. Returns (quote_amount, token_amount).
        fn claim_creator_fees(
            ref self: ContractState, token: ContractAddress, account: ContractAddress,
        ) -> (u256, u256) {
            self._enter();
            let info = self.launches.read(token);
            assert(info.token.is_non_zero(), 'UNKNOWN_TOKEN');
            let qkey = (token, account, info.quote_token);
            let tkey = (token, account, token);
            let q = self.creator_owed.read(qkey);
            let t = self.creator_owed.read(tkey);
            if q > 0 {
                self.creator_owed.write(qkey, 0);
                assert(
                    IERC20Dispatcher { contract_address: info.quote_token }.transfer(account, q),
                    'TRANSFER_FAILED',
                );
            }
            if t > 0 {
                self.creator_owed.write(tkey, 0);
                assert(
                    IERC20Dispatcher { contract_address: token }.transfer(account, t),
                    'TRANSFER_FAILED',
                );
            }
            if q > 0 || t > 0 {
                self.emit(CreatorFeesClaimed { token, account, quote_amount: q, token_amount: t });
            }
            self._exit();
            (q, t)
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

        /// Here this only blocks (`enabled` false) or unblocks a quote for NEW launches; the start
        /// price is always computed live, so `decimals` and `starting_tick` are ignored.
        fn set_quote(
            ref self: ContractState,
            quote: ContractAddress,
            enabled: bool,
            decimals: u8,
            starting_tick: i129,
        ) {
            self.ownable.assert_only_owner();
            assert(quote.is_non_zero(), 'ZERO_QUOTE');
            self.quote_blocked.write(quote, !enabled);
            let pq = self._pair_quote(quote);
            self
                .emit(
                    QuoteSet {
                        quote, enabled, decimals: pq.decimals, starting_tick: pq.starting_tick,
                    },
                );
        }

        fn set_paused(ref self: ContractState, paused: bool) {
            self.ownable.assert_only_owner();
            self.paused.write(paused);
            self.emit(PausedSet { paused });
        }

        fn propose_reward_exclusion(
            ref self: ContractState,
            token: ContractAddress,
            account: ContractAddress,
            excluded: bool,
        ) {
            self.ownable.assert_only_owner();
            assert(self.launches.read(token).token.is_non_zero(), 'UNKNOWN_TOKEN');
            if !excluded {
                assert(!self.is_protected_exclusion(token, account), 'PROTECTED_EXCLUSION');
            }
            assert(account.is_non_zero(), 'ZERO_ADDRESS');
            let ready_at = get_block_timestamp() + EXCLUSION_DELAY;
            let expires_at = ready_at + EXCLUSION_EXPIRY;
            // re-proposing replaces the previous proposal and restarts the timer
            self
                .exclusion_proposals
                .write((token, account), ExclusionProposal { excluded, ready_at, expires_at });
            self.emit(RewardExclusionProposed { token, account, excluded, ready_at, expires_at });
        }

        /// Permissionless once the timelock has passed (and before expiry).
        fn execute_reward_exclusion(
            ref self: ContractState, token: ContractAddress, account: ContractAddress,
        ) {
            let p = self.exclusion_proposals.read((token, account));
            assert(p.ready_at != 0, 'NO_PROPOSAL');
            let now = get_block_timestamp();
            assert(now >= p.ready_at, 'TIMELOCK_NOT_PASSED');
            assert(now <= p.expires_at, 'PROPOSAL_EXPIRED');
            if !p.excluded {
                // the protected set only grows (fee routers), re-check at execution
                assert(!self.is_protected_exclusion(token, account), 'PROTECTED_EXCLUSION');
            }
            self
                .exclusion_proposals
                .write(
                    (token, account),
                    ExclusionProposal { excluded: false, ready_at: 0, expires_at: 0 },
                );
            // the token settles accrued rewards (they stay claimable) before toggling
            IQubytTokenDispatcher { contract_address: token }.set_excluded(account, p.excluded);
            self.emit(RewardExclusionExecuted { token, account, excluded: p.excluded });
        }

        fn cancel_reward_exclusion(
            ref self: ContractState, token: ContractAddress, account: ContractAddress,
        ) {
            self.ownable.assert_only_owner();
            assert(self.exclusion_proposals.read((token, account)).ready_at != 0, 'NO_PROPOSAL');
            self
                .exclusion_proposals
                .write(
                    (token, account),
                    ExclusionProposal { excluded: false, ready_at: 0, expires_at: 0 },
                );
            self.emit(RewardExclusionCancelled { token, account });
        }

        fn get_reward_exclusion_proposal(
            self: @ContractState, token: ContractAddress, account: ContractAddress,
        ) -> ExclusionProposal {
            self.exclusion_proposals.read((token, account))
        }

        /// Accounts that must stay excluded forever: Ekubo Core/Positions, this launcher, the
        /// burner, any current or past fee router, the token itself, zero and dead.
        fn is_protected_exclusion(
            self: @ContractState, token: ContractAddress, account: ContractAddress,
        ) -> bool {
            account.is_zero()
                || account == self.core.read()
                || account == self.positions.read()
                || account == get_contract_address()
                || account == self.burner.read()
                || self.was_fee_router.read(account)
                || account == token
                || account == DEAD_ADDRESS.try_into().unwrap()
        }
    }

    /// Ekubo lock callback, only used for the dev buy inside `launch`.
    #[abi(embed_v0)]
    impl SettingsImpl of crate::interfaces::IQubytLauncherSettings<ContractState> {
        fn set_grad_lp_bps(ref self: ContractState, bps: u16) {
            self.ownable.assert_only_owner();
            assert(bps <= MAX_GRAD_LP_BPS, 'GRAD_LP_BPS_CAP');
            self.grad_lp_bps.write(bps);
            self.emit(GradLpBpsSet { bps });
        }

        fn grad_lp_bps(self: @ContractState) -> u16 {
            self.grad_lp_bps.read()
        }

        fn set_token_class_hash(ref self: ContractState, class_hash: ClassHash) {
            self.ownable.assert_only_owner();
            assert(class_hash.is_non_zero(), 'ZERO_CLASS_HASH');
            self.token_class_hash.write(class_hash);
            self.emit(TokenClassHashSet { class_hash });
        }
    }

    #[abi(embed_v0)]
    impl LockerImpl of ILocker<ContractState> {
        fn locked(ref self: ContractState, id: u32, data: Span<felt252>) -> Span<felt252> {
            let core_addr = self.core.read();
            assert(get_caller_address() == core_addr, 'ONLY_CORE');
            assert(self.in_dev_buy.read(), 'NOT_IN_DEV_BUY');
            let mut data = data;
            let d: DevBuyData = Serde::deserialize(ref data).expect('BAD_LOCK_DATA');
            let core = ICoreDispatcher { contract_address: core_addr };

            // Exact-input quote. The quote is token1 iff the launched token is token0.
            // Price (token1/token0) increases iff exact_output XOR is_token1 (upstream
            // math/swap.cairo is_price_increasing) => limit MAX when is_token1, MIN otherwise.
            let is_token1 = d.token_is_token0;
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
            let (token_delta, quote_delta) = if d.token_is_token0 {
                (delta.amount0, delta.amount1)
            } else {
                (delta.amount1, delta.amount0)
            };
            assert(!quote_delta.is_negative(), 'BAD_QUOTE_DELTA');
            assert(token_delta.is_negative() || token_delta.mag == 0, 'BAD_TOKEN_DELTA');
            assert(quote_delta.mag <= d.amount, 'OVERSPENT');

            // settle (upstream components/util.cairo handle_delta)
            if quote_delta.mag > 0 {
                IERC20Dispatcher { contract_address: d.quote }
                    .approve(core_addr, quote_delta.mag.into());
                core.pay(d.quote);
            }
            if token_delta.mag > 0 {
                core.withdraw(d.token, d.recipient, token_delta.mag);
            }
            let mut out: Array<felt252> = array![];
            (quote_delta.mag, token_delta.mag).serialize(ref out);
            out.span()
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        /// The creation fee is charged in STRK (approve STRK); the dev buy in `quote_token`
        /// (approve the quote). Caller holds the reentrancy guard and checked the quote.
        fn _launch(
            ref self: ContractState,
            name: ByteArray,
            symbol: ByteArray,
            metadata_uri: ByteArray,
            quote_token: ContractAddress,
            fee_bps: u16,
            creator_bps: u16,
            holder_bps: u16,
            burn_bps: u16,
            dev_buy_amount: u256,
            dev_buy_min_tokens: u256,
            max_creation_fee: u256,
            qcfg: QuoteConfig,
        ) -> ContractAddress {
            assert(math::is_valid_fee_bps(fee_bps), 'FEE_BPS');
            assert(
                Into::<u16, u256>::into(creator_bps)
                    + holder_bps.into()
                    + burn_bps.into() == math::BPS,
                'SPLIT_BPS',
            );
            let now = get_block_timestamp();
            let p = LaunchParams { quote: quote_token, fee_bps, creator_bps, holder_bps, burn_bps };
            let creator = get_caller_address();

            // 1. creation fee (STRK) -> fee router. Caller-chosen bound: an owner fee change
            //    landing first can never overcharge.
            let creation_fee = self.creation_fee.read();
            assert(creation_fee <= max_creation_fee, 'FEE_TOO_HIGH');
            if creation_fee > 0 {
                assert(
                    IERC20Dispatcher { contract_address: self.strk.read() }
                        .transfer_from(creator, self.fee_router.read(), creation_fee),
                    'FEE_TRANSFER_FAILED',
                );
            }

            // 2-6. token + pool + locked liquidity
            let launch_index = self.count.read();
            let (token_addr, token_is_token0, initial_tick, bounds, position_id, liquidity) = self
                ._create(@name, @symbol, @metadata_uri, creator, launch_index, @p, qcfg);

            // 7. optional dev buy in the quote token (still inside the launch phase, so exempt from
            //    the start-time gate; no cap; always the first trade)
            let dev_buy_tokens = self
                ._dev_buy(
                    token_addr, token_is_token0, @p, creator, dev_buy_amount, dev_buy_min_tokens,
                );

            // 8. record
            let protocol_bps = self.protocol_bps.read();
            let info = LaunchInfo {
                token: token_addr,
                creator,
                quote_token,
                position_id,
                token_is_token0,
                lower: bounds.lower,
                upper: bounds.upper,
                fee_bps,
                protocol_bps,
                creator_bps,
                holder_bps,
                burn_bps,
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
                        name,
                        symbol,
                        metadata_uri,
                        position_id,
                        liquidity,
                        token_is_token0,
                        initial_tick,
                        lower: bounds.lower,
                        upper: bounds.upper,
                        fee_bps,
                        protocol_bps,
                        creator_bps,
                        holder_bps,
                        burn_bps,
                        creation_fee,
                        dev_buy_amount,
                        dev_buy_tokens,
                    },
                );
            token_addr
        }

        fn _pool_key(self: @ContractState, info: @LaunchInfo) -> PoolKey {
            let (token0, token1) = if *info.token_is_token0 {
                (*info.token, *info.quote_token)
            } else {
                (*info.quote_token, *info.token)
            };
            PoolKey {
                token0,
                token1,
                fee: math::pool_fee_from_bps(*info.fee_bps),
                tick_spacing: math::TICK_SPACING,
                extension: Zero::zero(),
            }
        }

        /// Deploys the token, registers it, creates the pool and locks the whole supply.
        /// Returns (token, token_is_token0, initial_tick, bounds, position_id, liquidity).
        fn _create(
            ref self: ContractState,
            name: @ByteArray,
            symbol: @ByteArray,
            metadata_uri: @ByteArray,
            creator: ContractAddress,
            launch_index: u64,
            p: @LaunchParams,
            qcfg: QuoteConfig,
        ) -> (ContractAddress, bool, i129, Bounds, u64, u128) {
            let this = get_contract_address();
            let quote = *p.quote;
            let core_addr = self.core.read();
            let positions_addr = self.positions.read();

            // deploy token, whole supply minted to this contract, rewards paid in the quote
            let mut calldata: Array<felt252> = array![];
            name.serialize(ref calldata);
            symbol.serialize(ref calldata);
            metadata_uri.serialize(ref calldata);
            creator.serialize(ref calldata);
            this.serialize(ref calldata);
            quote.serialize(ref calldata);
            this.serialize(ref calldata);
            math::TOTAL_SUPPLY.serialize(ref calldata);
            // The tx hash makes the token address (and so its pool keys) unknowable before the
            // launch tx exists: nobody can pre-initialize our extension-less pool at a bad price.
            let tx_hash = get_tx_info().unbox().transaction_hash;
            let salt = poseidon_hash_span(
                array![creator.into(), launch_index.into(), tx_hash].span(),
            );
            let (token_addr, _) = deploy_syscall(
                self.token_class_hash.read(), salt, calldata.span(), false,
            )
                .unwrap_syscall();
            let token = IQubytTokenDispatcher { contract_address: token_addr };
            let token_erc20 = IERC20Dispatcher { contract_address: token_addr };
            assert(token_erc20.balance_of(this) == math::TOTAL_SUPPLY, 'MINT_MISMATCH');

            // reward exclusions (launcher, token itself, dead, zero handled in constructor)
            token.set_excluded(core_addr, true);
            token.set_excluded(positions_addr, true);
            token.set_excluded(self.fee_router.read(), true);
            token.set_excluded(self.burner.read(), true);

            // pool: sort the token against its quote
            let token_felt: felt252 = token_addr.into();
            let quote_felt: felt252 = quote.into();
            let token_u: u256 = token_felt.into();
            let quote_u: u256 = quote_felt.into();
            let token_is_token0 = token_u < quote_u;
            let (token0, token1) = if token_is_token0 {
                (token_addr, quote)
            } else {
                (quote, token_addr)
            };
            let pool_key = PoolKey {
                token0,
                token1,
                fee: math::pool_fee_from_bps(*p.fee_bps),
                tick_spacing: math::TICK_SPACING,
                extension: Zero::zero(),
            };
            let (initial_tick, bounds) = math::launch_ticks(qcfg.starting_tick, token_is_token0);
            ICoreDispatcher { contract_address: core_addr }.initialize_pool(pool_key, initial_tick);

            // liquidity: Positions deposits its whole token balance; recover + burn dust
            assert(token_erc20.transfer(positions_addr, math::TOTAL_SUPPLY), 'TRANSFER_FAILED');
            let (position_id, liquidity) = IPositionsDispatcher { contract_address: positions_addr }
                .mint_and_deposit(pool_key, bounds, 1);
            assert(liquidity > 0, 'NO_LIQUIDITY');
            IClearDispatcher { contract_address: positions_addr }.clear(token_addr);
            let leftover = token_erc20.balance_of(this);
            if leftover > 0 {
                token.burn(leftover);
            }
            (token_addr, token_is_token0, initial_tick, bounds, position_id, liquidity)
        }

        /// Optional dev buy paid in the quote token. Returns tokens bought.
        fn _dev_buy(
            ref self: ContractState,
            token: ContractAddress,
            token_is_token0: bool,
            p: @LaunchParams,
            creator: ContractAddress,
            amount: u256,
            min_tokens: u256,
        ) -> u256 {
            if amount == 0 {
                return 0;
            }
            let this = get_contract_address();
            let quote = IERC20Dispatcher { contract_address: *p.quote };
            let amount128: u128 = amount.try_into().expect('DEV_BUY_TOO_LARGE');
            assert(quote.transfer_from(creator, this, amount), 'DEV_BUY_TRANSFER_FAILED');
            let (token0, token1) = if token_is_token0 {
                (token, *p.quote)
            } else {
                (*p.quote, token)
            };
            let pool_key = PoolKey {
                token0,
                token1,
                fee: math::pool_fee_from_bps(*p.fee_bps),
                tick_spacing: math::TICK_SPACING,
                extension: Zero::zero(),
            };
            let mut buf: Array<felt252> = array![];
            DevBuyData {
                pool_key,
                token,
                quote: *p.quote,
                token_is_token0,
                amount: amount128,
                recipient: creator,
            }
                .serialize(ref buf);
            self.in_dev_buy.write(true);
            let mut out = ICoreDispatcher { contract_address: self.core.read() }.lock(buf.span());
            self.in_dev_buy.write(false);
            let (spent, bought): (u128, u128) = Serde::deserialize(ref out)
                .expect('DEV_BUY_RESULT');
            let tokens: u256 = bought.into();
            assert(tokens >= min_tokens, 'DEV_BUY_SLIPPAGE');
            let refund = amount - spent.into();
            if refund > 0 {
                assert(quote.transfer(creator, refund), 'REFUND_FAILED');
            }
            tokens
        }

        fn _set_source(ref self: ContractState, launcher: ContractAddress, enabled: bool) {
            assert(launcher.is_non_zero(), 'ZERO_SOURCE');
            assert(launcher != get_contract_address(), 'SELF_SOURCE');
            if !self.source_known.read(launcher) {
                let n = self.source_count.read();
                self.source_list.write(n, launcher);
                self.source_count.write(n + 1);
                self.source_known.write(launcher, true);
            }
            self.source_enabled.write(launcher, enabled);
            self.emit(SourceSet { launcher, enabled });
        }

        /// Where `quote` was launched and the start tick a launch against it would get now.
        /// Never reverts for an unknown/ineligible quote: returns enabled = false instead.
        fn _pair_quote(self: @ContractState, quote: ContractAddress) -> PairQuote {
            let mut pq = PairQuote {
                enabled: false,
                source: Zero::zero(),
                source_quote: Zero::zero(),
                decimals: 0,
                starting_tick: I129Trait::new(0, false),
                quote_tick: I129Trait::new(0, false),
                source_start_tick: I129Trait::new(0, false),
            };
            // coins launched here are never quotes here
            if quote.is_zero() || self.launches.read(quote).token.is_non_zero() {
                return pq;
            }
            let n = self.source_count.read();
            let mut i = 0;
            let mut found: Option<(ContractAddress, LaunchInfo)> = Option::None;
            while i < n {
                let s = self.source_list.read(i);
                if self.source_enabled.read(s) {
                    let info = IQubytLauncherDispatcher { contract_address: s }.get_launch(quote);
                    if info.token == quote {
                        found = Option::Some((s, info));
                        break;
                    }
                }
                i += 1;
            }
            let (src, info) = match found {
                Option::Some(x) => x,
                Option::None => { return pq; },
            };
            let src_l = IQubytLauncherDispatcher { contract_address: src };
            let src_start = src_l.quote_config(info.quote_token).starting_tick;
            let price = ICoreDispatcher { contract_address: self.core.read() }
                .get_pool_price(src_l.get_pool_key(quote));
            // pool tick = log(token1/token0): Q priced in its source quote S
            let q_in_s = if info.token_is_token0 {
                math::i129_to_i128(price.tick)
            } else {
                -math::i129_to_i128(price.tick)
            };
            let start = math::i129_to_i128(src_start) - q_in_s;
            pq.source = src;
            pq.source_quote = info.quote_token;
            pq.decimals = IERC20MetadataDispatcher { contract_address: quote }.decimals();
            pq.quote_tick = math::i128_to_i129(q_in_s);
            pq.source_start_tick = src_start;
            pq.starting_tick = math::i128_to_i129(start);
            let aligned = math::floor_to_spacing(pq.starting_tick, math::TICK_SPACING);
            pq.enabled = price.sqrt_ratio != 0
                && !self.quote_blocked.read(quote)
                && pq.decimals <= MAX_QUOTE_DECIMALS
                && math::is_valid_aligned_start(aligned)
                && get_block_timestamp() >= info.created_at
                + math::GRAD_CONFIRM;
            pq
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

        /// Sticky graduation check against the live pool tick. The price has to stay at/above the
        /// graduation price across two observations GRAD_CONFIRM seconds apart, so a one-block
        /// (flash) price push can't graduate a token.
        fn _check_graduation(
            ref self: ContractState, token: ContractAddress, info: @LaunchInfo, pool_key: PoolKey,
        ) -> bool {
            let mut gs = self.grad.read(token);
            if gs.graduated_at != 0 {
                return true;
            }
            let tick = ICoreDispatcher { contract_address: self.core.read() }
                .get_pool_price(pool_key)
                .tick;
            let launch_tick = if *info.token_is_token0 {
                *info.lower
            } else {
                *info.upper
            };
            if !math::graduation_reached(tick, launch_tick, *info.token_is_token0) {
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
            if now - gs.seen_at < math::GRAD_CONFIRM {
                return false;
            }
            gs.graduated_at = now;
            self.grad.write(token, gs);
            self.emit(Graduated { token, tick, graduated_at: now });
            true
        }

        /// Adds (pending + new) fee amounts to the launcher-owned full-range position. Like the
        /// launch position it can never be withdrawn. A full-range deposit at an interior price
        /// needs both tokens, so whatever doesn't fit waits in `pending_*` for the next collect.
        fn _add_liquidity(
            ref self: ContractState,
            token: ContractAddress,
            info: @LaunchInfo,
            pool_key: PoolKey,
            token_in: u256,
            quote_in: u256,
        ) {
            let mut gs = self.grad.read(token);
            let t_amt = gs.pending_token + token_in;
            let q_amt = gs.pending_quote + quote_in;
            let mut t_added: u256 = 0;
            let mut q_added: u256 = 0;
            let mut liq: u128 = 0;
            let mut t_left = t_amt;
            let mut q_left = q_amt;
            if t_amt > 0 && q_amt > 0 {
                let positions_addr = self.positions.read();
                let positions = IPositionsDispatcher { contract_address: positions_addr };
                let clear = IClearDispatcher { contract_address: positions_addr };
                let quote = *info.quote_token;
                let bounds = math::full_range_bounds();
                if gs.lp_position_id == 0 {
                    gs.lp_position_id = positions.mint(pool_key, bounds);
                }
                assert(
                    IERC20Dispatcher { contract_address: token }.transfer(positions_addr, t_amt),
                    'TRANSFER_FAILED',
                );
                assert(
                    IERC20Dispatcher { contract_address: quote }.transfer(positions_addr, q_amt),
                    'TRANSFER_FAILED',
                );
                let t128: u128 = t_amt.try_into().expect('AMOUNT_TOO_LARGE');
                let q128: u128 = q_amt.try_into().expect('AMOUNT_TOO_LARGE');
                let (amount0, amount1) = if *info.token_is_token0 {
                    (t128, q128)
                } else {
                    (q128, t128)
                };
                liq = positions
                    .deposit_amounts(gs.lp_position_id, pool_key, bounds, amount0, amount1, 0);
                // unused amounts come back; Positions may hold others' dust, never count above
                // what we sent as "left" (any surplus is simply extra liquidity next time)
                let t_back = clear.clear(token);
                let q_back = clear.clear(quote);
                t_left = if t_back > t_amt {
                    t_amt
                } else {
                    t_back
                };
                q_left = if q_back > q_amt {
                    q_amt
                } else {
                    q_back
                };
                t_added = t_amt - t_left;
                q_added = q_amt - q_left;
                gs.lp_token_added += t_added;
                gs.lp_quote_added += q_added;
                gs.lp_liquidity += liq;
            }
            gs.pending_token = t_left;
            gs.pending_quote = q_left;
            self.grad.write(token, gs);
            self
                .emit(
                    LiquidityAdded {
                        token,
                        quote_to_lp: quote_in,
                        token_to_lp: token_in,
                        quote_added: q_added,
                        token_added: t_added,
                        liquidity: liq,
                        pending_quote: q_left,
                        pending_token: t_left,
                    },
                );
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
