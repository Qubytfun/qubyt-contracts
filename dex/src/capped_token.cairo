//! QubytCappedToken: QubytToken (qubyt::token, the class of every coin launched before
//! 2026-12-13) with ONE change: the 3.33% max wallet on buys never ends. Rewards, exclusions,
//! interface and constructor are identical, so the DEX launcher deploys it exactly like QubytToken.
//!
//! Max wallet, forever: no BUY may leave a wallet holding more than MAX_WALLET_BPS of the supply.
//! A buy = tokens coming out of a reward-excluded system account (the coin's pool, or any other
//! pool / payout account the launcher excluded). Aggregator buys are capped too: their router
//! receives from the pool first and is capped there.
//! Not capped:
//!   - wallet-to-wallet transfers, so locks (Locker V2 vaults) can always be withdrawn, and CEX
//!     deposits, multisigs and team splits work;
//!   - reward-excluded receivers (pool, launcher, fee router, token, dead, ...);
//!   - the creator's dev buy: the creator's FIRST receipt, only inside the launch block (the dev
//!     buy is atomic in the launch tx), so a dev buy of any size works; after it the creator's
//!     buys are capped like everyone's;
//!   - receivers the launcher reports as cap-exempt (ICapExempt; added there behind a 48h
//!     timelock).
//! A wallet above the cap can always sell or send. Best effort, not a guarantee: it caps buys per
//! address, so a buyer can split across wallets.
//!
//! Below: QubytToken's own notes, unchanged.
//!
//! Rewards are STREAMED (Synthetix StakingRewards style), not paid instantly: `deposit_rewards`
//! starts/extends a stream that emits `reward_rate` wei/second until `period_finish`. A deposit
//! moves the end out only in proportion to its share of what is still streaming
//! (math::restream), so new money streams over ~its fair share of REWARD_DURATION (24h) while
//! zero / dust deposits cannot delay the current stream. This removes just-in-time capture (buy ->
//! collect fees -> claim -> sell in one tx earns ~nothing because no time elapses while holding).
//!
//! The emitted amount is folded into a per-token accumulator (scaled 1e36) on every update; each
//! account has a snapshot of the accumulator. Every balance change goes through the OZ ERC20
//! `update` hook, where the accumulator is advanced and both `from` and `to` are settled with
//! their pre-transfer balance.
//!
//! Excluded accounts (pools, launcher, fee router, token, dead, and anything the launcher owner
//! excludes) do not accrue; their balances are tracked in `excluded_supply` so that
//! eligible_supply = total_supply - excluded_supply.
//! While eligible supply is below MIN_ELIGIBLE_SUPPLY the emitted stream is carried in
//! `pending` and re-streamed by the next deposit (overflow guard, see math.cairo).
//!
//! Solvency: at all times
//!   reward balance >= sum(owed) + accrued-not-settled + pending + reward_rate * time_left
//! (see math::distribute_rewards and math::new_stream).
//! No transfer tax of any kind.
//!
//! There is no scheduled start: every launch trades from the block of its launch transaction
//! (audit round 3, H-1: a token-level gate can't be sound because Ekubo Core saved balances let a
//! locker trade without moving the token).

use starknet::ContractAddress;

/// Implemented by the launcher that deploys QubytCappedToken: accounts allowed above the max
/// wallet.
#[starknet::interface]
pub trait ICapExempt<T> {
    fn is_cap_exempt(self: @T, account: ContractAddress) -> bool;
}

/// Views of the forever max wallet.
#[starknet::interface]
pub trait ICappedToken<T> {
    /// most tokens any non-exempt wallet may hold (3.33% of the current supply)
    fn max_wallet(self: @T) -> u256;
    fn max_wallet_bps(self: @T) -> u16;
    /// true once the creator's dev buy (or first receipt in the launch block) happened
    fn dev_buy_done(self: @T) -> bool;
}

#[starknet::contract]
pub mod QubytCappedToken {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use openzeppelin_token::erc20::{DefaultConfig, ERC20Component};
    use qubyt::interfaces::IQubytToken;
    use qubyt::math;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{
        ContractAddress, get_block_number, get_block_timestamp, get_caller_address,
        get_contract_address,
    };
    use super::{ICapExemptDispatcher, ICapExemptDispatcherTrait, ICappedToken};

    pub const DEAD_ADDRESS: felt252 = 0xdead;
    /// Max wallet on buys, forever (see the module notes): 3.33% of the supply.
    pub const MAX_WALLET_BPS: u256 = 333;

    component!(path: ERC20Component, storage: erc20, event: ERC20Event);

    #[abi(embed_v0)]
    impl ERC20MixinImpl = ERC20Component::ERC20MixinImpl<ContractState>;
    impl ERC20InternalImpl = ERC20Component::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        erc20: ERC20Component::Storage,
        metadata_uri: ByteArray,
        creator: ContractAddress,
        launcher: ContractAddress,
        reward_token: ContractAddress,
        // rewards: accumulator
        acc_per_token: u256,
        snapshot: Map<ContractAddress, u256>,
        owed: Map<ContractAddress, u256>,
        excluded: Map<ContractAddress, bool>,
        excluded_supply: u256,
        // rewards: stream
        reward_rate: u256,
        period_finish: u64,
        last_update: u64,
        pending: u256,
        // anti-snipe
        launched_at: u64,
        /// block of the launch tx: the only block the creator's dev buy can be in
        launch_block: u64,
        /// set by the creator's first receipt in the launch block (the dev buy)
        dev_buy_done: bool,
        // stats
        total_deposited: u256,
        total_distributed: u256,
        total_claimed: u256,
        reentrancy: bool,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        ERC20Event: ERC20Component::Event,
        RewardsDeposited: RewardsDeposited,
        RewardsClaimed: RewardsClaimed,
        ExclusionSet: ExclusionSet,
        CreatorSet: CreatorSet,
    }

    #[derive(Drop, starknet::Event)]
    pub struct RewardsDeposited {
        #[key]
        pub from: ContractAddress,
        pub amount: u256,
        /// new stream: amount + unstreamed remainder + carried, spread over REWARD_DURATION
        pub streamed_total: u256,
        pub reward_rate: u256,
        pub period_finish: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct RewardsClaimed {
        #[key]
        pub account: ContractAddress,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct ExclusionSet {
        #[key]
        pub account: ContractAddress,
        pub excluded: bool,
    }

    #[derive(Drop, starknet::Event)]
    pub struct CreatorSet {
        pub creator: ContractAddress,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        name: ByteArray,
        symbol: ByteArray,
        metadata_uri: ByteArray,
        creator: ContractAddress,
        launcher: ContractAddress,
        reward_token: ContractAddress,
        recipient: ContractAddress,
        supply: u256,
    ) {
        assert(launcher.is_non_zero(), 'ZERO_LAUNCHER');
        assert(reward_token.is_non_zero(), 'ZERO_REWARD_TOKEN');
        assert(recipient.is_non_zero(), 'ZERO_RECIPIENT');
        self.erc20.initializer(name, symbol);
        self.metadata_uri.write(metadata_uri);
        self.creator.write(creator);
        self.launcher.write(launcher);
        self.reward_token.write(reward_token);
        self.last_update.write(get_block_timestamp());
        self.launched_at.write(get_block_timestamp());
        self.launch_block.write(get_block_number());
        // Exclusions that must exist before the mint so the supply never counts as eligible.
        self._exclude_raw(launcher);
        self._exclude_raw(recipient);
        self._exclude_raw(get_contract_address());
        self._exclude_raw(DEAD_ADDRESS.try_into().unwrap());
        self.erc20.mint(recipient, supply);
    }

    // -----------------------------------------------------------------------------------------
    // ERC20 hooks: advance the stream and settle rewards on every balance change
    // -----------------------------------------------------------------------------------------

    impl ERC20HooksImpl of ERC20Component::ERC20HooksTrait<ContractState> {
        fn before_update(
            ref self: ERC20Component::ComponentState<ContractState>,
            from: ContractAddress,
            recipient: ContractAddress,
            amount: u256,
        ) {
            let mut state = self.get_contract_mut();
            // Max wallet on buys, forever (see the module notes): tokens leaving a system account
            // (a pool) for a regular wallet.
            if recipient.is_non_zero()
                && recipient != from
                && from.is_non_zero()
                && state.excluded.read(from)
                && !state.excluded.read(recipient) {
                let dev_buy = recipient == state.creator.read()
                    && !state.dev_buy_done.read()
                    && get_block_number() == state.launch_block.read();
                if dev_buy {
                    // the creator's first receipt in the launch block: the dev buy, any size, once
                    state.dev_buy_done.write(true);
                } else {
                    let cap = self.ERC20_total_supply.read() * MAX_WALLET_BPS / 10000;
                    if self.ERC20_balances.read(recipient) + amount > cap {
                        let exempt = ICapExemptDispatcher {
                            contract_address: state.launcher.read(),
                        }
                            .is_cap_exempt(recipient);
                        assert(exempt, 'MAX_WALLET');
                    }
                }
            }
            // Advance with the PRE-transfer eligible supply, then settle with pre-transfer
            // balances. Zero address = mint/burn side, never accrues.
            state._update_stream();
            if from.is_non_zero() {
                state._settle(from);
            }
            if recipient.is_non_zero() {
                state._settle(recipient);
            }
            // Track balances of excluded holders. Underflow on `from` is impossible: OZ checks the
            // balance right after this hook and reverts the whole tx if insufficient.
            let from_ex = from.is_non_zero() && state.excluded.read(from);
            let to_ex = recipient.is_non_zero() && state.excluded.read(recipient);
            if from_ex != to_ex {
                let ex = state.excluded_supply.read();
                if from_ex {
                    assert(ex >= amount, 'INSUFFICIENT_BALANCE');
                    state.excluded_supply.write(ex - amount);
                } else {
                    state.excluded_supply.write(ex + amount);
                }
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // External
    // -----------------------------------------------------------------------------------------

    #[abi(embed_v0)]
    impl CappedTokenImpl of ICappedToken<ContractState> {
        fn max_wallet(self: @ContractState) -> u256 {
            self.erc20.ERC20_total_supply.read() * MAX_WALLET_BPS / 10000
        }

        fn max_wallet_bps(self: @ContractState) -> u16 {
            333
        }

        fn dev_buy_done(self: @ContractState) -> bool {
            self.dev_buy_done.read()
        }
    }

    #[abi(embed_v0)]
    impl QubytTokenImpl of IQubytToken<ContractState> {
        fn burn(ref self: ContractState, amount: u256) {
            self.erc20.burn(get_caller_address(), amount);
        }

        fn metadata_uri(self: @ContractState) -> ByteArray {
            self.metadata_uri.read()
        }

        fn creator(self: @ContractState) -> ContractAddress {
            self.creator.read()
        }

        fn launcher(self: @ContractState) -> ContractAddress {
            self.launcher.read()
        }

        fn reward_token(self: @ContractState) -> ContractAddress {
            self.reward_token.read()
        }

        /// Anyone can add rewards. Pulls `amount` of reward_token from the caller and extends the
        /// stream per math::restream. `amount` may be 0 to re-stream carried rewards once no
        /// stream is running; it is a no-op while one is.
        fn deposit_rewards(ref self: ContractState, amount: u256) {
            self._enter();
            let caller = get_caller_address();
            if amount > 0 {
                let rt = IERC20Dispatcher { contract_address: self.reward_token.read() };
                assert(
                    rt.transfer_from(caller, get_contract_address(), amount),
                    'TRANSFER_FROM_FAILED',
                );
                self.total_deposited.write(self.total_deposited.read() + amount);
            }
            self._update_stream();
            let now = get_block_timestamp();
            let pending = self.pending.read();
            let remaining = math::stream_remaining(
                self.reward_rate.read(), self.period_finish.read(), now,
            );
            // see math::restream for the rule (no free/dust stretching, no JIT)
            if let Option::Some((rate, leftover, finish)) =
                math::restream(
                    amount,
                    remaining,
                    pending,
                    now,
                    self.period_finish.read(),
                    math::REWARD_DURATION,
                ) {
                self.reward_rate.write(rate);
                self.pending.write(leftover);
                self.period_finish.write(finish);
                self.last_update.write(now);
                self
                    .emit(
                        RewardsDeposited {
                            from: caller,
                            amount,
                            streamed_total: amount + remaining + pending - leftover,
                            reward_rate: rate,
                            period_finish: finish,
                        },
                    );
            } else {
                // nothing to (re)stream: the amount, if any, stays carried
                self.pending.write(pending + amount);
            }
            self._exit();
        }

        fn claimable(self: @ContractState, account: ContractAddress) -> u256 {
            let owed = self.owed.read(account);
            if account.is_zero() || self.excluded.read(account) {
                return owed;
            }
            let (acc, _) = self._preview_stream();
            owed
                + math::accrued(
                    self.erc20.ERC20_balances.read(account), acc, self.snapshot.read(account),
                )
        }

        fn claim_rewards(ref self: ContractState) -> u256 {
            self._enter();
            let caller = get_caller_address();
            self._update_stream();
            self._settle(caller);
            let amount = self.owed.read(caller);
            if amount > 0 {
                self.owed.write(caller, 0);
                self.total_claimed.write(self.total_claimed.read() + amount);
                let rt = IERC20Dispatcher { contract_address: self.reward_token.read() };
                assert(rt.transfer(caller, amount), 'TRANSFER_FAILED');
                self.emit(RewardsClaimed { account: caller, amount });
            }
            self._exit();
            amount
        }

        /// Total rewards streamed to holders so far (credited to the accumulator).
        fn total_rewards_distributed(self: @ContractState) -> u256 {
            let (_, extra) = self._preview_stream_distributed();
            self.total_distributed.read() + extra
        }

        /// Rewards carried (not streaming): emitted while eligible supply was below the minimum,
        /// rounding dust, and the < REWARD_DURATION wei remainder of the last deposit. They are
        /// re-streamed by the next deposit_rewards call (amount may be 0).
        fn pending_rewards(self: @ContractState) -> u256 {
            let (_, carried) = self._preview_stream();
            self.pending.read() + carried
        }

        fn reward_rate(self: @ContractState) -> u256 {
            self.reward_rate.read()
        }

        fn period_finish(self: @ContractState) -> u64 {
            self.period_finish.read()
        }

        /// Rewards still to be streamed by the current period.
        fn rewards_remaining(self: @ContractState) -> u256 {
            math::stream_remaining(
                self.reward_rate.read(), self.period_finish.read(), get_block_timestamp(),
            )
        }

        fn total_rewards_deposited(self: @ContractState) -> u256 {
            self.total_deposited.read()
        }

        fn eligible_supply(self: @ContractState) -> u256 {
            self._eligible()
        }

        fn excluded_supply(self: @ContractState) -> u256 {
            self.excluded_supply.read()
        }

        fn acc_reward_per_token(self: @ContractState) -> u256 {
            let (acc, _) = self._preview_stream();
            acc
        }

        fn is_excluded(self: @ContractState, account: ContractAddress) -> bool {
            account.is_zero() || self.excluded.read(account)
        }

        /// Launcher only. Excluding settles what the account earned so far (it stays claimable);
        /// re-including starts accrual from now. The token itself, the launcher and the dead
        /// address can never be re-included.
        fn set_excluded(ref self: ContractState, account: ContractAddress, excluded: bool) {
            assert(get_caller_address() == self.launcher.read(), 'ONLY_LAUNCHER');
            assert(account.is_non_zero(), 'ZERO_ADDRESS');
            if !excluded {
                assert(
                    account != get_contract_address()
                        && account != self.launcher.read()
                        && account != DEAD_ADDRESS.try_into().unwrap(),
                    'PROTECTED_EXCLUSION',
                );
            }
            if self.excluded.read(account) == excluded {
                return;
            }
            // advance the stream with the pre-change eligible supply, accrue so far
            self._update_stream();
            self._settle(account);
            let bal = self.erc20.ERC20_balances.read(account);
            if excluded {
                self.excluded_supply.write(self.excluded_supply.read() + bal);
            } else {
                self.excluded_supply.write(self.excluded_supply.read() - bal);
                // start accruing from now
                self.snapshot.write(account, self.acc_per_token.read());
            }
            self.excluded.write(account, excluded);
            self.emit(ExclusionSet { account, excluded });
        }

        fn set_creator(ref self: ContractState, new_creator: ContractAddress) {
            assert(get_caller_address() == self.launcher.read(), 'ONLY_LAUNCHER');
            self.creator.write(new_creator);
            self.emit(CreatorSet { creator: new_creator });
        }
    }

    // -----------------------------------------------------------------------------------------
    // Internal
    // -----------------------------------------------------------------------------------------

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn _eligible(self: @ContractState) -> u256 {
            self.erc20.ERC20_total_supply.read() - self.excluded_supply.read()
        }

        /// What `_update_stream` would do now: (new acc, newly carried, newly distributed).
        fn _compute_stream(self: @ContractState) -> (u256, u256, u256, u64) {
            let acc = self.acc_per_token.read();
            let (emitted, t) = math::stream_emitted(
                self.reward_rate.read(),
                self.last_update.read(),
                self.period_finish.read(),
                get_block_timestamp(),
            );
            if emitted == 0 {
                return (acc, 0, 0, t);
            }
            let (inc, consumed, carry) = math::distribute_rewards(emitted, self._eligible());
            (acc + inc, carry, consumed, t)
        }

        fn _preview_stream(self: @ContractState) -> (u256, u256) {
            let (acc, carry, _, _) = self._compute_stream();
            (acc, carry)
        }

        fn _preview_stream_distributed(self: @ContractState) -> (u256, u256) {
            let (acc, _, consumed, _) = self._compute_stream();
            (acc, consumed)
        }

        /// Credits everything emitted since the last update to the accumulator (or to `pending`
        /// when eligible supply is below the minimum). Uses the CURRENT eligible supply, so it
        /// must run before any balance/exclusion change.
        fn _update_stream(ref self: ContractState) {
            let (acc, carry, consumed, t) = self._compute_stream();
            if t > self.last_update.read() {
                self.last_update.write(t);
            }
            if consumed > 0 {
                self.acc_per_token.write(acc);
                self.total_distributed.write(self.total_distributed.read() + consumed);
            }
            if carry > 0 {
                self.pending.write(self.pending.read() + carry);
            }
        }

        /// Moves accrued rewards into `owed` and resets the snapshot. Idempotent within a tx.
        /// Callers must run `_update_stream` first.
        fn _settle(ref self: ContractState, account: ContractAddress) {
            let acc = self.acc_per_token.read();
            if !self.excluded.read(account) {
                let add = math::accrued(
                    self.erc20.ERC20_balances.read(account), acc, self.snapshot.read(account),
                );
                if add > 0 {
                    self.owed.write(account, self.owed.read(account) + add);
                }
            }
            self.snapshot.write(account, acc);
        }

        /// Constructor-only exclusion (balance is zero at this point).
        fn _exclude_raw(ref self: ContractState, account: ContractAddress) {
            if !self.excluded.read(account) {
                self.excluded.write(account, true);
                self.emit(ExclusionSet { account, excluded: true });
            }
        }

        fn _enter(ref self: ContractState) {
            assert(!self.reentrancy.read(), 'REENTRANT');
            self.reentrancy.write(true);
        }

        fn _exit(ref self: ContractState) {
            self.reentrancy.write(false);
        }
    }
}
