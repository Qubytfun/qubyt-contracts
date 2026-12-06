//! QubytFeeRouter: platform revenue. Receives creation fees (STRK) and the protocol share of pool
//! fees (in each launch's quote token + launched tokens). `distribute` splits newly arrived balance
//! 50/50 between the treasury (sent as-is, in whatever token) and a per-token buyback bucket (for
//! $QBYT itself the bucket half is burned directly). The keeper swaps buckets into $QBYT through
//! Ekubo (`buyback_and_burn`) and burns it. Routes (all inside one Ekubo lock):
//!   STRK                         : STRK -> QBYT
//!   quote Q != STRK              : Q -(conversion pool)-> STRK -> QBYT
//!   launched token, STRK quote   : token -> STRK -> QBYT
//!   launched token, quote Q      : token -> Q -(conversion pool)-> STRK -> QBYT
//! Conversion pools are owner-set Ekubo Q/STRK pools (normally extension 0, i.e. plain pools with
//! no hooks). Creator burn buckets live in QubytBurner, never here.
//! Non-upgradeable, Ownable.

#[starknet::contract]
pub mod QubytFeeRouter {
    use core::num::traits::Zero;
    use openzeppelin_access::ownable::OwnableComponent;
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use crate::ekubo::{
        Delta, I129Trait, ICoreDispatcher, ICoreDispatcherTrait, ILocker, MAX_SQRT_RATIO,
        MIN_SQRT_RATIO, PoolKey, SwapParameters, i129,
    };
    use crate::interfaces::{
        CapProposal, IQubytFeeRouter, IQubytLauncherDispatcher, IQubytLauncherDispatcherTrait,
        IQubytTokenDispatcher, IQubytTokenDispatcherTrait, KeeperProposal,
    };
    use crate::math;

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
        strk: ContractAddress,
        launcher: ContractAddress,
        treasury: ContractAddress,
        keeper: ContractAddress,
        native_token: ContractAddress,
        reserve: Map<ContractAddress, u256>,
        to_treasury: Map<ContractAddress, u256>,
        qbyt_burned: u256,
        buyback_spent: Map<ContractAddress, u256>,
        in_lock: bool,
        entered: bool,
        max_per_call: Map<ContractAddress, u256>,
        cap_ceiling: Map<ContractAddress, u256>,
        cap_proposal: Map<ContractAddress, CapProposal>,
        keeper_proposal: KeeperProposal,
        conversion: Map<ContractAddress, PoolKey>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        Distributed: Distributed,
        BuybackAndBurn: BuybackAndBurn,
        TokenRewardsClaimed: TokenRewardsClaimed,
        TreasurySet: TreasurySet,
        KeeperSet: KeeperSet,
        NativeTokenSet: NativeTokenSet,
        LauncherSet: LauncherSet,
        MaxBuybackPerCallSet: MaxBuybackPerCallSet,
        MaxBuybackPerCallProposed: MaxBuybackPerCallProposed,
        MaxBuybackPerCallCancelled: MaxBuybackPerCallCancelled,
        CapCeilingSet: CapCeilingSet,
        KeeperProposed: KeeperProposed,
        KeeperProposalCancelled: KeeperProposalCancelled,
        Swept: Swept,
        ConversionPoolSet: ConversionPoolSet,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Distributed {
        #[key]
        pub token: ContractAddress,
        pub amount: u256,
        pub to_treasury: u256,
        pub to_buyback: u256,
        pub burned: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct BuybackAndBurn {
        #[key]
        pub token_in: ContractAddress,
        pub amount_in: u256,
        pub qbyt_burned: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct TokenRewardsClaimed {
        #[key]
        pub token: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct TreasurySet {
        pub treasury: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct KeeperSet {
        pub keeper: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct NativeTokenSet {
        pub token: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct MaxBuybackPerCallSet {
        #[key]
        pub token: ContractAddress,
        pub max_amount: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct MaxBuybackPerCallProposed {
        #[key]
        pub token: ContractAddress,
        pub max_amount: u256,
        pub ready_at: u64,
        pub expires_at: u64,
    }
    #[derive(Drop, starknet::Event)]
    pub struct MaxBuybackPerCallCancelled {
        #[key]
        pub token: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct CapCeilingSet {
        #[key]
        pub token: ContractAddress,
        pub ceiling: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct KeeperProposed {
        pub keeper: ContractAddress,
        pub ready_at: u64,
        pub expires_at: u64,
    }
    #[derive(Drop, starknet::Event)]
    pub struct KeeperProposalCancelled {
        pub keeper: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct Swept {
        #[key]
        pub token: ContractAddress,
        pub to: ContractAddress,
        pub amount: u256,
        pub reserve_cleared: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct ConversionPoolSet {
        #[key]
        pub quote: ContractAddress,
        pub pool_key: PoolKey,
    }
    #[derive(Drop, starknet::Event)]
    pub struct LauncherSet {
        pub launcher: ContractAddress,
    }

    /// One swap of a buyback route. `cap` bounds this leg's input (0 = none).
    #[derive(Copy, Drop, Serde)]
    struct Leg {
        key: PoolKey,
        token_in: ContractAddress,
        cap: u128,
    }

    #[derive(Drop, Serde)]
    struct BuybackData {
        amount_in: u128,
        legs: Array<Leg>,
        final_token: ContractAddress,
    }

    #[derive(Drop, Serde)]
    struct BuybackResult {
        spent_in: u128,
        /// intermediate tokens a later leg did not fully consume (go back to their buckets)
        leftovers: Array<(ContractAddress, u128)>,
        qbyt_out: u128,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        core: ContractAddress,
        strk: ContractAddress,
        treasury: ContractAddress,
        keeper: ContractAddress,
    ) {
        assert(core.is_non_zero(), 'ZERO_CORE');
        assert(strk.is_non_zero(), 'ZERO_STRK');
        assert(treasury.is_non_zero(), 'ZERO_TREASURY');
        assert(keeper.is_non_zero(), 'ZERO_KEEPER');
        self.ownable.initializer(owner);
        self.core.write(core);
        self.strk.write(strk);
        self.treasury.write(treasury);
        self.keeper.write(keeper);
    }

    #[abi(embed_v0)]
    impl FeeRouterImpl of IQubytFeeRouter<ContractState> {
        /// Permissionless. Splits the balance that arrived since the last call.
        /// Returns (to_treasury, to_buyback_or_burned).
        fn distribute(ref self: ContractState, token: ContractAddress) -> (u256, u256) {
            self._enter();
            let erc20 = IERC20Dispatcher { contract_address: token };
            let balance = erc20.balance_of(get_contract_address());
            let reserved = self.reserve.read(token);
            assert(balance >= reserved, 'RESERVE_INVARIANT');
            let amount = balance - reserved;
            if amount == 0 {
                self._exit();
                return (0, 0);
            }
            let (t, b) = math::split_half(amount);
            if t > 0 {
                assert(erc20.transfer(self.treasury.read(), t), 'TRANSFER_FAILED');
                self.to_treasury.write(token, self.to_treasury.read(token) + t);
            }
            let mut burned = 0;
            let native = self.native_token.read();
            if b > 0 {
                if native.is_non_zero() && token == native {
                    IQubytTokenDispatcher { contract_address: token }.burn(b);
                    self.qbyt_burned.write(self.qbyt_burned.read() + b);
                    burned = b;
                } else {
                    self.reserve.write(token, reserved + b);
                }
            }
            self
                .emit(
                    Distributed {
                        token,
                        amount,
                        to_treasury: t,
                        to_buyback: if burned > 0 {
                            0
                        } else {
                            b
                        },
                        burned,
                    },
                );
            self._exit();
            (t, b)
        }

        /// Keeper only. Swaps `amount_in` of the `token_in` bucket into $QBYT and burns it (see
        /// the module doc for routes). `min_qbyt_out` is the end-to-end slippage protection; each
        /// STRK / quote leg's input is capped by max_buyback_per_call of that token (mandatory:
        /// NO_CAP when unset); a launched-token bucket is bounded by its quote and STRK legs.
        fn buyback_and_burn(
            ref self: ContractState, token_in: ContractAddress, amount_in: u256, min_qbyt_out: u256,
        ) -> u256 {
            self._enter();
            assert(get_caller_address() == self.keeper.read(), 'ONLY_KEEPER');
            let native = self.native_token.read();
            assert(native.is_non_zero(), 'NATIVE_NOT_SET');
            assert(amount_in > 0, 'ZERO_AMOUNT');
            // Bounds the sandwich loss of a single call. STRK and quote buckets need a non-zero cap
            // (audit round 3 M-1: 0 no longer means unlimited). A launched-token bucket is bounded
            // by the caps on the quote/STRK legs it is routed through (enforced in the lock).
            if token_in != native && self._is_capped_asset(token_in) {
                let cap = self.max_per_call.read(token_in);
                assert(cap != 0, 'NO_CAP');
                assert(amount_in <= cap, 'EXCEEDS_MAX_PER_CALL');
            }
            let reserved = self.reserve.read(token_in);
            assert(amount_in <= reserved, 'EXCEEDS_RESERVE');
            self.reserve.write(token_in, reserved - amount_in);

            let mut spent: u256 = amount_in;
            let qbyt_out: u256 = if token_in == native {
                // QBYT bucket (only if it was reserved before native_token was set): burn as is
                amount_in
            } else {
                let data = BuybackData {
                    amount_in: amount_in.try_into().expect('AMOUNT_TOO_LARGE'),
                    legs: self._route(token_in, native),
                    final_token: native,
                };
                let mut buf: Array<felt252> = array![];
                data.serialize(ref buf);
                self.in_lock.write(true);
                let mut out = ICoreDispatcher { contract_address: self.core.read() }
                    .lock(buf.span());
                self.in_lock.write(false);
                let r: BuybackResult = Serde::deserialize(ref out).expect('BAD_RESULT');
                // unspent input and any unswapped intermediate tokens go back to their buckets
                let unspent = amount_in - r.spent_in.into();
                if unspent > 0 {
                    self.reserve.write(token_in, self.reserve.read(token_in) + unspent);
                }
                for (t, a) in r.leftovers.span() {
                    self.reserve.write(*t, self.reserve.read(*t) + (*a).into());
                }
                spent = r.spent_in.into();
                r.qbyt_out.into()
            };
            assert(qbyt_out >= min_qbyt_out, 'MIN_QBYT_OUT');
            if qbyt_out > 0 {
                IQubytTokenDispatcher { contract_address: native }.burn(qbyt_out);
            }
            self.qbyt_burned.write(self.qbyt_burned.read() + qbyt_out);
            self.buyback_spent.write(token_in, self.buyback_spent.read(token_in) + spent);
            self.emit(BuybackAndBurn { token_in, amount_in: spent, qbyt_burned: qbyt_out });
            self._exit();
            qbyt_out
        }

        /// Permissionless. Claims holder rewards this router may have accrued in `token` (only
        /// possible if it was not excluded, e.g. after a fee router change). The STRK becomes
        /// distributable via `distribute(STRK)`.
        fn claim_token_rewards(ref self: ContractState, token: ContractAddress) -> u256 {
            self._enter();
            let amount = IQubytTokenDispatcher { contract_address: token }.claim_rewards();
            self.emit(TokenRewardsClaimed { token, amount });
            self._exit();
            amount
        }

        fn native_token(self: @ContractState) -> ContractAddress {
            self.native_token.read()
        }
        fn treasury(self: @ContractState) -> ContractAddress {
            self.treasury.read()
        }
        fn keeper(self: @ContractState) -> ContractAddress {
            self.keeper.read()
        }
        fn launcher(self: @ContractState) -> ContractAddress {
            self.launcher.read()
        }
        fn buyback_reserve(self: @ContractState, token: ContractAddress) -> u256 {
            self.reserve.read(token)
        }
        fn total_to_treasury(self: @ContractState, token: ContractAddress) -> u256 {
            self.to_treasury.read(token)
        }
        fn total_qbyt_burned(self: @ContractState) -> u256 {
            self.qbyt_burned.read()
        }
        fn total_buyback_spent(self: @ContractState, token: ContractAddress) -> u256 {
            self.buyback_spent.read(token)
        }

        fn set_treasury(ref self: ContractState, treasury: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(treasury.is_non_zero(), 'ZERO_TREASURY');
            self.treasury.write(treasury);
            self.emit(TreasurySet { treasury });
        }

        fn propose_keeper(ref self: ContractState, keeper: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(keeper.is_non_zero(), 'ZERO_KEEPER');
            let ready_at = get_block_timestamp() + math::ADMIN_DELAY;
            let expires_at = ready_at + math::ADMIN_EXPIRY;
            self.keeper_proposal.write(KeeperProposal { keeper, ready_at, expires_at });
            self.emit(KeeperProposed { keeper, ready_at, expires_at });
        }

        fn execute_keeper(ref self: ContractState) {
            let p = self.keeper_proposal.read();
            assert(p.ready_at != 0, 'NO_PROPOSAL');
            let now = get_block_timestamp();
            assert(now >= p.ready_at, 'TIMELOCK_NOT_PASSED');
            assert(now <= p.expires_at, 'PROPOSAL_EXPIRED');
            self
                .keeper_proposal
                .write(KeeperProposal { keeper: Zero::zero(), ready_at: 0, expires_at: 0 });
            self.keeper.write(p.keeper);
            self.emit(KeeperSet { keeper: p.keeper });
        }

        fn cancel_keeper(ref self: ContractState) {
            self.ownable.assert_only_owner();
            let p = self.keeper_proposal.read();
            assert(p.ready_at != 0, 'NO_PROPOSAL');
            self
                .keeper_proposal
                .write(KeeperProposal { keeper: Zero::zero(), ready_at: 0, expires_at: 0 });
            self.emit(KeeperProposalCancelled { keeper: p.keeper });
        }

        fn pending_keeper(self: @ContractState) -> KeeperProposal {
            self.keeper_proposal.read()
        }

        /// One-time. The native token must have been launched through the launcher.
        fn set_native_token(ref self: ContractState, token: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(self.native_token.read().is_zero(), 'NATIVE_ALREADY_SET');
            let launcher = self.launcher.read();
            assert(launcher.is_non_zero(), 'LAUNCHER_NOT_SET');
            let info = IQubytLauncherDispatcher { contract_address: launcher }.get_launch(token);
            assert(token.is_non_zero() && info.token == token, 'NOT_LAUNCHED');
            // every route ends with STRK -> QBYT on the native pool
            assert(info.quote_token == self.strk.read(), 'NATIVE_QUOTE_NOT_STRK');
            self.native_token.write(token);
            self.emit(NativeTokenSet { token });
        }

        /// One-time wiring (breaks the Launcher <-> FeeRouter constructor cycle).
        fn set_launcher(ref self: ContractState, launcher: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(self.launcher.read().is_zero(), 'LAUNCHER_ALREADY_SET');
            assert(launcher.is_non_zero(), 'ZERO_LAUNCHER');
            self.launcher.write(launcher);
            self.emit(LauncherSet { launcher });
        }

        /// Lowering (or the first set) applies now; raising becomes a 48h proposal.
        fn set_max_buyback_per_call(
            ref self: ContractState, token: ContractAddress, max_amount: u256,
        ) {
            self.ownable.assert_only_owner();
            assert(max_amount != 0, 'ZERO_CAP');
            let ceiling = self.cap_ceiling.read(token);
            assert(ceiling != 0, 'NO_CEILING');
            assert(max_amount <= ceiling, 'ABOVE_CEILING');
            let current = self.max_per_call.read(token);
            if current == 0 || max_amount <= current {
                self.max_per_call.write(token, max_amount);
                self.emit(MaxBuybackPerCallSet { token, max_amount });
            } else {
                let ready_at = get_block_timestamp() + math::ADMIN_DELAY;
                let expires_at = ready_at + math::ADMIN_EXPIRY;
                self
                    .cap_proposal
                    .write(token, CapProposal { amount: max_amount, ready_at, expires_at });
                self.emit(MaxBuybackPerCallProposed { token, max_amount, ready_at, expires_at });
            }
        }

        fn execute_max_buyback_per_call(ref self: ContractState, token: ContractAddress) {
            let p = self.cap_proposal.read(token);
            assert(p.ready_at != 0, 'NO_PROPOSAL');
            let now = get_block_timestamp();
            assert(now >= p.ready_at, 'TIMELOCK_NOT_PASSED');
            assert(now <= p.expires_at, 'PROPOSAL_EXPIRED');
            assert(p.amount <= self.cap_ceiling.read(token), 'ABOVE_CEILING');
            self.cap_proposal.write(token, CapProposal { amount: 0, ready_at: 0, expires_at: 0 });
            self.max_per_call.write(token, p.amount);
            self.emit(MaxBuybackPerCallSet { token, max_amount: p.amount });
        }

        fn cancel_max_buyback_per_call(ref self: ContractState, token: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(self.cap_proposal.read(token).ready_at != 0, 'NO_PROPOSAL');
            self.cap_proposal.write(token, CapProposal { amount: 0, ready_at: 0, expires_at: 0 });
            self.emit(MaxBuybackPerCallCancelled { token });
        }

        fn pending_max_buyback_per_call(
            self: @ContractState, token: ContractAddress,
        ) -> CapProposal {
            self.cap_proposal.read(token)
        }

        fn max_buyback_per_call(self: @ContractState, token: ContractAddress) -> u256 {
            self.max_per_call.read(token)
        }

        /// Write-once ceiling for STRK or an allowlisted quote.
        fn set_cap_ceiling(ref self: ContractState, token: ContractAddress, ceiling: u256) {
            self.ownable.assert_only_owner();
            assert(ceiling != 0, 'ZERO_CAP');
            assert(self.cap_ceiling.read(token) == 0, 'CEILING_ALREADY_SET');
            assert(self._is_capped_asset(token), 'NOT_A_QUOTE');
            self.cap_ceiling.write(token, ceiling);
            self.emit(CapCeilingSet { token, ceiling });
        }

        fn cap_ceiling(self: @ContractState, token: ContractAddress) -> u256 {
            self.cap_ceiling.read(token)
        }

        /// Owner only. `pool_key` must be an Ekubo pool of exactly {quote, STRK}. Normally a deep
        /// plain pool (extension 0: Core calls no hooks for it).
        fn set_conversion_pool(ref self: ContractState, quote: ContractAddress, pool_key: PoolKey) {
            self.ownable.assert_only_owner();
            let strk = self.strk.read();
            assert(quote.is_non_zero() && quote != strk, 'BAD_QUOTE');
            let launcher = self.launcher.read();
            assert(launcher.is_non_zero(), 'LAUNCHER_NOT_SET');
            assert(
                IQubytLauncherDispatcher { contract_address: launcher }.is_quote_token(quote),
                'NOT_A_QUOTE',
            );
            let qf: felt252 = quote.into();
            let sf: felt252 = strk.into();
            let qu: u256 = qf.into();
            let su: u256 = sf.into();
            let (t0, t1) = if qu < su {
                (quote, strk)
            } else {
                (strk, quote)
            };
            assert(pool_key.token0 == t0 && pool_key.token1 == t1, 'BAD_POOL_KEY');
            assert(pool_key.tick_spacing != 0, 'BAD_POOL_KEY');
            self.conversion.write(quote, pool_key);
            self.emit(ConversionPoolSet { quote, pool_key });
        }

        fn conversion_pool(self: @ContractState, quote: ContractAddress) -> PoolKey {
            self.conversion.read(quote)
        }

        /// Owner only. Recovers a token that is NOT part of platform revenue: never STRK, never an
        /// allowlisted quote, never the native token, never a token launched through the launcher
        /// (so the buyback buckets can't be swept). Clears that token's (meaningless) reserve.
        fn sweep(ref self: ContractState, token: ContractAddress, to: ContractAddress) -> u256 {
            self.ownable.assert_only_owner();
            self._enter();
            assert(token.is_non_zero() && to.is_non_zero(), 'ZERO_ADDRESS');
            assert(token != self.strk.read(), 'CANNOT_SWEEP');
            let native = self.native_token.read();
            assert(native.is_zero() || token != native, 'CANNOT_SWEEP');
            let launcher = self.launcher.read();
            assert(launcher.is_non_zero(), 'LAUNCHER_NOT_SET');
            let l = IQubytLauncherDispatcher { contract_address: launcher };
            assert(l.get_launch(token).token.is_zero(), 'CANNOT_SWEEP');
            assert(!l.is_quote_token(token), 'CANNOT_SWEEP');
            let reserve_cleared = self.reserve.read(token);
            self.reserve.write(token, 0);
            let erc20 = IERC20Dispatcher { contract_address: token };
            let amount = erc20.balance_of(get_contract_address());
            if amount > 0 {
                assert(erc20.transfer(to, amount), 'TRANSFER_FAILED');
            }
            self.emit(Swept { token, to, amount, reserve_cleared });
            self._exit();
            amount
        }
    }

    #[abi(embed_v0)]
    impl LockerImpl of ILocker<ContractState> {
        /// Runs the route's legs in order with flash accounting: leg i's output is leg i+1's
        /// input. Only the first token is paid in, only the final token (QBYT) and any unconsumed
        /// intermediate amounts are withdrawn.
        fn locked(ref self: ContractState, id: u32, data: Span<felt252>) -> Span<felt252> {
            let core_addr = self.core.read();
            assert(get_caller_address() == core_addr, 'ONLY_CORE');
            assert(self.in_lock.read(), 'NOT_IN_LOCK');
            let core = ICoreDispatcher { contract_address: core_addr };
            let mut data = data;
            let d: BuybackData = Serde::deserialize(ref data).expect('BAD_LOCK_DATA');
            let this = get_contract_address();

            let mut amount: u128 = d.amount_in;
            let mut spent_in: u128 = 0;
            let mut leftovers: Array<(ContractAddress, u128)> = array![];
            let mut i: u32 = 0;
            let n = d.legs.len();
            while i < n && amount > 0 {
                let leg = *d.legs.at(i);
                if leg.cap != 0 {
                    assert(amount <= leg.cap, 'EXCEEDS_MAX_PER_CALL');
                }
                let delta = swap_exact_in(core, leg.key, leg.token_in, amount);
                let (in_d, out_d) = side(leg.key, leg.token_in, delta);
                assert(!in_d.is_negative(), 'BAD_DELTA_IN');
                assert(out_d.is_negative() || out_d.mag == 0, 'BAD_DELTA_OUT');
                let used = in_d.mag;
                assert(used <= amount, 'OVERSPENT');
                if i == 0 {
                    spent_in = used;
                    if used > 0 {
                        pay(core, leg.token_in, used);
                    }
                } else {
                    // core owes us `amount` of this token from the previous leg and we owe `used`
                    let left = amount - used;
                    if left > 0 {
                        core.withdraw(leg.token_in, this, left);
                        leftovers.append((leg.token_in, left));
                    }
                }
                amount = out_d.mag;
                i += 1;
            }
            let qbyt_out = if i == n {
                amount
            } else {
                0
            };
            if qbyt_out > 0 {
                core.withdraw(d.final_token, this, qbyt_out);
            }
            let mut out: Array<felt252> = array![];
            BuybackResult { spent_in, leftovers, qbyt_out }.serialize(ref out);
            out.span()
        }
    }

    fn swap_exact_in(
        core: ICoreDispatcher, key: PoolKey, token_in: ContractAddress, amount: u128,
    ) -> Delta {
        let is_token1 = key.token1 == token_in;
        assert(is_token1 || key.token0 == token_in, 'TOKEN_NOT_IN_POOL');
        core
            .swap(
                key,
                SwapParameters {
                    amount: I129Trait::new(amount, false),
                    is_token1,
                    // exact input => price increases iff is_token1 (math/swap.cairo)
                    sqrt_ratio_limit: if is_token1 {
                        MAX_SQRT_RATIO
                    } else {
                        MIN_SQRT_RATIO
                    },
                    skip_ahead: 0,
                },
            )
    }

    /// Returns (delta of token_in, delta of the other token).
    fn side(key: PoolKey, token_in: ContractAddress, delta: Delta) -> (i129, i129) {
        if key.token0 == token_in {
            (delta.amount0, delta.amount1)
        } else {
            (delta.amount1, delta.amount0)
        }
    }

    fn pay(core: ICoreDispatcher, token: ContractAddress, amount: u128) {
        IERC20Dispatcher { contract_address: token }.approve(core.contract_address, amount.into());
        core.pay(token);
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        /// Buyback route for `token_in` ending in `native` (see module doc).
        fn _route(
            self: @ContractState, token_in: ContractAddress, native: ContractAddress,
        ) -> Array<Leg> {
            let strk = self.strk.read();
            let launcher = IQubytLauncherDispatcher { contract_address: self.launcher.read() };
            let native_key = launcher.get_pool_key(native);
            let strk_cap = self._leg_cap(strk);
            let mut legs: Array<Leg> = array![];
            if token_in == strk {
                legs.append(Leg { key: native_key, token_in: strk, cap: 0 });
            } else if launcher.is_quote_token(token_in) {
                legs.append(Leg { key: self._conversion(token_in), token_in, cap: 0 });
                legs.append(Leg { key: native_key, token_in: strk, cap: strk_cap });
            } else {
                let info = launcher.get_launch(token_in);
                assert(info.token.is_non_zero(), 'UNKNOWN_TOKEN');
                let q = info.quote_token;
                legs.append(Leg { key: launcher.get_pool_key(token_in), token_in, cap: 0 });
                if q != strk {
                    let q_cap = self._leg_cap(q);
                    legs.append(Leg { key: self._conversion(q), token_in: q, cap: q_cap });
                }
                legs.append(Leg { key: native_key, token_in: strk, cap: strk_cap });
            }
            legs
        }

        fn _conversion(self: @ContractState, quote: ContractAddress) -> PoolKey {
            let k = self.conversion.read(quote);
            assert(k.token0.is_non_zero(), 'NO_CONVERSION_POOL');
            k
        }

        /// STRK and allowlisted quotes carry per-call caps.
        fn _is_capped_asset(self: @ContractState, token: ContractAddress) -> bool {
            if token == self.strk.read() {
                return true;
            }
            let launcher = self.launcher.read();
            launcher.is_non_zero()
                && IQubytLauncherDispatcher { contract_address: launcher }.is_quote_token(token)
        }

        /// Non-zero cap for an intermediate leg's input (STRK or a quote); reverts if unset.
        fn _leg_cap(self: @ContractState, token: ContractAddress) -> u128 {
            let cap = self.max_per_call.read(token);
            assert(cap != 0, 'NO_CAP');
            cap.try_into().unwrap_or(0xffffffffffffffffffffffffffffffff)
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
