//! QubytBurner: holds the creator-chosen "buyback & burn" share of each launch's quote-side fees
//! and lets the keeper spend it buying that launch's token through its own pool and burning it.
//!
//! Kept separate from QubytFeeRouter on purpose: protocol revenue and creator burn buckets can
//! never be mixed, and this contract has NO sweep or admin withdrawal path. Quote tokens can only
//! leave it by being swapped (in the token's own pool) for the token that is then burned.

#[starknet::contract]
pub mod QubytBurner {
    use core::num::traits::Zero;
    use openzeppelin_access::ownable::OwnableComponent;
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use crate::ekubo::{
        I129Trait, ICoreDispatcher, ICoreDispatcherTrait, ILocker, MAX_SQRT_RATIO, MIN_SQRT_RATIO,
        PoolKey, SwapParameters,
    };
    use crate::interfaces::{
        CapProposal, IQubytBurner, IQubytLauncherDispatcher, IQubytLauncherDispatcherTrait,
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
        launcher: ContractAddress,
        keeper: ContractAddress,
        bucket: Map<ContractAddress, u256>,
        burned: Map<ContractAddress, u256>,
        spent: Map<ContractAddress, u256>,
        max_per_call: Map<ContractAddress, u256>,
        cap_ceiling: Map<ContractAddress, u256>,
        cap_proposal: Map<ContractAddress, CapProposal>,
        keeper_proposal: KeeperProposal,
        in_lock: bool,
        entered: bool,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        BurnBucketFunded: BurnBucketFunded,
        CreatorBuybackBurn: CreatorBuybackBurn,
        KeeperSet: KeeperSet,
        MaxBuybackPerCallSet: MaxBuybackPerCallSet,
        MaxBuybackPerCallProposed: MaxBuybackPerCallProposed,
        MaxBuybackPerCallCancelled: MaxBuybackPerCallCancelled,
        CapCeilingSet: CapCeilingSet,
        KeeperProposed: KeeperProposed,
        KeeperProposalCancelled: KeeperProposalCancelled,
        LauncherSet: LauncherSet,
    }

    #[derive(Drop, starknet::Event)]
    pub struct MaxBuybackPerCallProposed {
        #[key]
        pub quote: ContractAddress,
        pub max_amount: u256,
        pub ready_at: u64,
        pub expires_at: u64,
    }
    #[derive(Drop, starknet::Event)]
    pub struct MaxBuybackPerCallCancelled {
        #[key]
        pub quote: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct CapCeilingSet {
        #[key]
        pub quote: ContractAddress,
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
    pub struct BurnBucketFunded {
        #[key]
        pub token: ContractAddress,
        pub quote: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CreatorBuybackBurn {
        #[key]
        pub token: ContractAddress,
        pub quote: ContractAddress,
        pub quote_in: u256,
        pub tokens_burned: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct KeeperSet {
        pub keeper: ContractAddress,
    }
    #[derive(Drop, starknet::Event)]
    pub struct MaxBuybackPerCallSet {
        #[key]
        pub quote: ContractAddress,
        pub max_amount: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct LauncherSet {
        pub launcher: ContractAddress,
    }

    #[derive(Copy, Drop, Serde)]
    struct SwapData {
        pool_key: PoolKey,
        token: ContractAddress,
        quote: ContractAddress,
        amount: u128,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        core: ContractAddress,
        keeper: ContractAddress,
    ) {
        assert(core.is_non_zero(), 'ZERO_CORE');
        assert(keeper.is_non_zero(), 'ZERO_KEEPER');
        self.ownable.initializer(owner);
        self.core.write(core);
        self.keeper.write(keeper);
    }

    #[abi(embed_v0)]
    impl BurnerImpl of IQubytBurner<ContractState> {
        fn deposit(ref self: ContractState, token: ContractAddress, amount: u256) {
            let launcher = self.launcher.read();
            assert(launcher.is_non_zero() && get_caller_address() == launcher, 'ONLY_LAUNCHER');
            let info = IQubytLauncherDispatcher { contract_address: launcher }.get_launch(token);
            assert(info.token.is_non_zero(), 'UNKNOWN_TOKEN');
            assert(
                IERC20Dispatcher { contract_address: info.quote_token }
                    .transfer_from(launcher, get_contract_address(), amount),
                'TRANSFER_FROM_FAILED',
            );
            self.bucket.write(token, self.bucket.read(token) + amount);
            self.emit(BurnBucketFunded { token, quote: info.quote_token, amount });
        }

        /// Keeper only. `min_tokens_out` is the slippage protection; a non-zero per-quote
        /// per-call cap (<= its write-once ceiling) bounds the loss of a single call.
        fn buyback_and_burn(
            ref self: ContractState, token: ContractAddress, amount_in: u256, min_tokens_out: u256,
        ) -> u256 {
            self._enter();
            assert(get_caller_address() == self.keeper.read(), 'ONLY_KEEPER');
            assert(amount_in > 0, 'ZERO_AMOUNT');
            let launcher = IQubytLauncherDispatcher { contract_address: self.launcher.read() };
            let info = launcher.get_launch(token);
            assert(info.token.is_non_zero(), 'UNKNOWN_TOKEN');
            let cap = self.max_per_call.read(info.quote_token);
            assert(cap != 0, 'NO_CAP');
            assert(amount_in <= cap, 'EXCEEDS_MAX_PER_CALL');
            let bucket = self.bucket.read(token);
            assert(amount_in <= bucket, 'EXCEEDS_BUCKET');

            self.bucket.write(token, bucket - amount_in);
            let mut buf: Array<felt252> = array![];
            SwapData {
                pool_key: launcher.get_pool_key(token),
                token,
                quote: info.quote_token,
                amount: amount_in.try_into().expect('AMOUNT_TOO_LARGE'),
            }
                .serialize(ref buf);
            self.in_lock.write(true);
            let mut out = ICoreDispatcher { contract_address: self.core.read() }.lock(buf.span());
            self.in_lock.write(false);
            let (spent, bought): (u128, u128) = Serde::deserialize(ref out).expect('BAD_RESULT');
            let spent: u256 = spent.into();
            let bought: u256 = bought.into();
            // unspent quote (price limit reached) goes back to the bucket
            if spent < amount_in {
                self.bucket.write(token, self.bucket.read(token) + amount_in - spent);
            }
            assert(bought >= min_tokens_out, 'MIN_TOKENS_OUT');
            if bought > 0 {
                IQubytTokenDispatcher { contract_address: token }.burn(bought);
            }
            self.burned.write(token, self.burned.read(token) + bought);
            self.spent.write(token, self.spent.read(token) + spent);
            self
                .emit(
                    CreatorBuybackBurn {
                        token, quote: info.quote_token, quote_in: spent, tokens_burned: bought,
                    },
                );
            self._exit();
            bought
        }

        fn burn_bucket(self: @ContractState, token: ContractAddress) -> u256 {
            self.bucket.read(token)
        }
        fn total_burned_via_buyback(self: @ContractState, token: ContractAddress) -> u256 {
            self.burned.read(token)
        }
        fn total_quote_spent(self: @ContractState, token: ContractAddress) -> u256 {
            self.spent.read(token)
        }
        fn max_buyback_per_call(self: @ContractState, quote: ContractAddress) -> u256 {
            self.max_per_call.read(quote)
        }
        fn keeper(self: @ContractState) -> ContractAddress {
            self.keeper.read()
        }
        fn launcher(self: @ContractState) -> ContractAddress {
            self.launcher.read()
        }

        fn cap_ceiling(self: @ContractState, quote: ContractAddress) -> u256 {
            self.cap_ceiling.read(quote)
        }
        fn pending_max_buyback_per_call(
            self: @ContractState, quote: ContractAddress,
        ) -> CapProposal {
            self.cap_proposal.read(quote)
        }
        fn pending_keeper(self: @ContractState) -> KeeperProposal {
            self.keeper_proposal.read()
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

        /// Write-once ceiling for an allowlisted quote.
        fn set_cap_ceiling(ref self: ContractState, quote: ContractAddress, ceiling: u256) {
            self.ownable.assert_only_owner();
            assert(ceiling != 0, 'ZERO_CAP');
            assert(self.cap_ceiling.read(quote) == 0, 'CEILING_ALREADY_SET');
            let launcher = self.launcher.read();
            assert(launcher.is_non_zero(), 'LAUNCHER_NOT_SET');
            assert(
                IQubytLauncherDispatcher { contract_address: launcher }.is_quote_token(quote),
                'NOT_A_QUOTE',
            );
            self.cap_ceiling.write(quote, ceiling);
            self.emit(CapCeilingSet { quote, ceiling });
        }

        /// Lowering (or the first set) applies now; raising becomes a 48h proposal.
        fn set_max_buyback_per_call(
            ref self: ContractState, quote: ContractAddress, max_amount: u256,
        ) {
            self.ownable.assert_only_owner();
            assert(max_amount != 0, 'ZERO_CAP');
            let ceiling = self.cap_ceiling.read(quote);
            assert(ceiling != 0, 'NO_CEILING');
            assert(max_amount <= ceiling, 'ABOVE_CEILING');
            let current = self.max_per_call.read(quote);
            if current == 0 || max_amount <= current {
                self.max_per_call.write(quote, max_amount);
                self.emit(MaxBuybackPerCallSet { quote, max_amount });
            } else {
                let ready_at = get_block_timestamp() + math::ADMIN_DELAY;
                let expires_at = ready_at + math::ADMIN_EXPIRY;
                self
                    .cap_proposal
                    .write(quote, CapProposal { amount: max_amount, ready_at, expires_at });
                self.emit(MaxBuybackPerCallProposed { quote, max_amount, ready_at, expires_at });
            }
        }

        fn execute_max_buyback_per_call(ref self: ContractState, quote: ContractAddress) {
            let p = self.cap_proposal.read(quote);
            assert(p.ready_at != 0, 'NO_PROPOSAL');
            let now = get_block_timestamp();
            assert(now >= p.ready_at, 'TIMELOCK_NOT_PASSED');
            assert(now <= p.expires_at, 'PROPOSAL_EXPIRED');
            assert(p.amount <= self.cap_ceiling.read(quote), 'ABOVE_CEILING');
            self.cap_proposal.write(quote, CapProposal { amount: 0, ready_at: 0, expires_at: 0 });
            self.max_per_call.write(quote, p.amount);
            self.emit(MaxBuybackPerCallSet { quote, max_amount: p.amount });
        }

        fn cancel_max_buyback_per_call(ref self: ContractState, quote: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(self.cap_proposal.read(quote).ready_at != 0, 'NO_PROPOSAL');
            self.cap_proposal.write(quote, CapProposal { amount: 0, ready_at: 0, expires_at: 0 });
            self.emit(MaxBuybackPerCallCancelled { quote });
        }

        /// One-time wiring (breaks the Launcher <-> Burner constructor cycle).
        fn set_launcher(ref self: ContractState, launcher: ContractAddress) {
            self.ownable.assert_only_owner();
            assert(self.launcher.read().is_zero(), 'LAUNCHER_ALREADY_SET');
            assert(launcher.is_non_zero(), 'ZERO_LAUNCHER');
            self.launcher.write(launcher);
            self.emit(LauncherSet { launcher });
        }
    }

    #[abi(embed_v0)]
    impl LockerImpl of ILocker<ContractState> {
        fn locked(ref self: ContractState, id: u32, data: Span<felt252>) -> Span<felt252> {
            let core_addr = self.core.read();
            assert(get_caller_address() == core_addr, 'ONLY_CORE');
            assert(self.in_lock.read(), 'NOT_IN_LOCK');
            let mut data = data;
            let d: SwapData = Serde::deserialize(ref data).expect('BAD_LOCK_DATA');
            let core = ICoreDispatcher { contract_address: core_addr };
            // exact-input quote; price rises iff the input is token1 (math/swap.cairo)
            let is_token1 = d.pool_key.token1 == d.quote;
            assert(is_token1 || d.pool_key.token0 == d.quote, 'QUOTE_NOT_IN_POOL');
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
            let (quote_d, token_d) = if is_token1 {
                (delta.amount1, delta.amount0)
            } else {
                (delta.amount0, delta.amount1)
            };
            assert(!quote_d.is_negative(), 'BAD_DELTA_IN');
            assert(token_d.is_negative() || token_d.mag == 0, 'BAD_DELTA_OUT');
            assert(quote_d.mag <= d.amount, 'OVERSPENT');
            if quote_d.mag > 0 {
                IERC20Dispatcher { contract_address: d.quote }
                    .approve(core_addr, quote_d.mag.into());
                core.pay(d.quote);
            }
            if token_d.mag > 0 {
                core.withdraw(d.token, get_contract_address(), token_d.mag);
            }
            let mut out: Array<felt252> = array![];
            (quote_d.mag, token_d.mag).serialize(ref out);
            out.span()
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn _enter(ref self: ContractState) {
            assert(!self.entered.read(), 'REENTRANT');
            self.entered.write(true);
        }
        fn _exit(ref self: ContractState) {
            self.entered.write(false);
        }
    }
}
