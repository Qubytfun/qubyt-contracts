//! QubytFarm: stake a pool's LP tokens, earn a reward token (Synthetix StakingRewards design, one
//! farm per pool).
//!
//! - The owner funds a reward period: `notify_reward_amount` pulls the rewards in and spreads them
//! evenly over
//!   `rewards_duration` seconds, shared by stakers in proportion to their stake, every second.
//! - Stakers can stake, withdraw and claim at any time; staked LP keeps earning its pool's swap
//! fees too.
//! - The owner can never touch staked LP or rewards already promised; `recover_erc20` refuses both
//! tokens.

use starknet::ContractAddress;

#[starknet::interface]
pub trait IQubytFarm<T> {
    fn stake(ref self: T, amount: u256);
    fn withdraw(ref self: T, amount: u256);
    fn get_reward(ref self: T);
    /// withdraw everything + claim
    fn exit(ref self: T);

    /// Owner: pulls `reward` of the rewards token from the caller and starts (or tops up) a period.
    fn notify_reward_amount(ref self: T, reward: u256);
    /// Owner, only between periods.
    fn set_rewards_duration(ref self: T, duration: u64);
    /// Owner: rescue a token sent here by mistake (never the staking or rewards token).
    fn recover_erc20(ref self: T, token: ContractAddress, amount: u256);

    fn staking_token(self: @T) -> ContractAddress;
    fn rewards_token(self: @T) -> ContractAddress;
    fn total_staked(self: @T) -> u256;
    fn balance_of(self: @T, account: ContractAddress) -> u256;
    fn earned(self: @T, account: ContractAddress) -> u256;
    fn reward_rate(self: @T) -> u256;
    fn reward_per_token(self: @T) -> u256;
    fn period_finish(self: @T) -> u64;
    fn rewards_duration(self: @T) -> u64;
    fn last_time_reward_applicable(self: @T) -> u64;
}

const E18: u256 = 1_000_000_000_000_000_000;

#[starknet::contract]
pub mod QubytFarm {
    use core::cmp::min;
    use core::num::traits::Zero;
    use openzeppelin_access::ownable::OwnableComponent;
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use super::E18;

    component!(path: OwnableComponent, storage: ownable, event: OwnableEvent);
    #[abi(embed_v0)]
    impl OwnableMixinImpl =
        OwnableComponent::OwnableTwoStepMixinImpl<ContractState>;
    impl OwnableInternalImpl = OwnableComponent::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        ownable: OwnableComponent::Storage,
        staking_token: ContractAddress,
        rewards_token: ContractAddress,
        period_finish: u64,
        reward_rate: u256,
        rewards_duration: u64,
        last_update_time: u64,
        reward_per_token_stored: u256,
        user_reward_per_token_paid: Map<ContractAddress, u256>,
        rewards: Map<ContractAddress, u256>,
        total_staked: u256,
        balances: Map<ContractAddress, u256>,
        entered: bool,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        #[flat]
        OwnableEvent: OwnableComponent::Event,
        Staked: Staked,
        Withdrawn: Withdrawn,
        RewardPaid: RewardPaid,
        RewardAdded: RewardAdded,
        RewardsDurationUpdated: RewardsDurationUpdated,
        Recovered: Recovered,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Staked {
        #[key]
        pub user: ContractAddress,
        pub amount: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct Withdrawn {
        #[key]
        pub user: ContractAddress,
        pub amount: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct RewardPaid {
        #[key]
        pub user: ContractAddress,
        pub reward: u256,
    }
    #[derive(Drop, starknet::Event)]
    pub struct RewardAdded {
        pub reward: u256,
        pub period_finish: u64,
    }
    #[derive(Drop, starknet::Event)]
    pub struct RewardsDurationUpdated {
        pub duration: u64,
    }
    #[derive(Drop, starknet::Event)]
    pub struct Recovered {
        pub token: ContractAddress,
        pub amount: u256,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        owner: ContractAddress,
        staking_token: ContractAddress,
        rewards_token: ContractAddress,
        rewards_duration: u64,
    ) {
        assert(!staking_token.is_zero() && !rewards_token.is_zero(), 'ZERO_TOKEN');
        assert(staking_token != rewards_token, 'SAME_TOKEN');
        assert(rewards_duration > 0, 'ZERO_DURATION');
        self.ownable.initializer(owner);
        self.staking_token.write(staking_token);
        self.rewards_token.write(rewards_token);
        self.rewards_duration.write(rewards_duration);
    }

    #[abi(embed_v0)]
    impl FarmImpl of super::IQubytFarm<ContractState> {
        fn stake(ref self: ContractState, amount: u256) {
            self.enter();
            assert(amount > 0, 'ZERO_AMOUNT');
            let user = get_caller_address();
            self.update_reward(user);
            let t = IERC20Dispatcher { contract_address: self.staking_token.read() };
            let this = get_contract_address();
            let before = t.balance_of(this);
            assert(t.transfer_from(user, this, amount), 'TRANSFER_FROM_FAILED');
            let received = t.balance_of(this) - before;
            self.total_staked.write(self.total_staked.read() + received);
            self.balances.write(user, self.balances.read(user) + received);
            self.emit(Staked { user, amount: received });
            self.leave();
        }

        fn withdraw(ref self: ContractState, amount: u256) {
            self.enter();
            self.withdraw_internal(get_caller_address(), amount);
            self.leave();
        }

        fn get_reward(ref self: ContractState) {
            self.enter();
            self.claim(get_caller_address());
            self.leave();
        }

        fn exit(ref self: ContractState) {
            self.enter();
            let user = get_caller_address();
            let bal = self.balances.read(user);
            if bal > 0 {
                self.withdraw_internal(user, bal);
            }
            self.claim(user);
            self.leave();
        }

        fn notify_reward_amount(ref self: ContractState, reward: u256) {
            self.ownable.assert_only_owner();
            self.enter();
            assert(reward > 0, 'ZERO_REWARD');
            self.update_reward(Zero::zero());
            let rt = IERC20Dispatcher { contract_address: self.rewards_token.read() };
            assert(
                rt.transfer_from(get_caller_address(), get_contract_address(), reward),
                'TRANSFER_FROM_FAILED',
            );
            let now = get_block_timestamp();
            let duration = self.rewards_duration.read();
            let finish = self.period_finish.read();
            let rate = if now >= finish {
                reward / duration.into()
            } else {
                let leftover = (finish - now).into() * self.reward_rate.read();
                (reward + leftover) / duration.into()
            };
            assert(rate > 0, 'REWARD_TOO_SMALL');
            // everything promised must be in the contract
            assert(
                rate * duration.into() <= rt.balance_of(get_contract_address()), 'REWARD_TOO_HIGH',
            );
            self.reward_rate.write(rate);
            self.last_update_time.write(now);
            self.period_finish.write(now + duration);
            self.emit(RewardAdded { reward, period_finish: now + duration });
            self.leave();
        }

        fn set_rewards_duration(ref self: ContractState, duration: u64) {
            self.ownable.assert_only_owner();
            assert(get_block_timestamp() >= self.period_finish.read(), 'PERIOD_RUNNING');
            assert(duration > 0, 'ZERO_DURATION');
            self.rewards_duration.write(duration);
            self.emit(RewardsDurationUpdated { duration });
        }

        fn recover_erc20(ref self: ContractState, token: ContractAddress, amount: u256) {
            self.ownable.assert_only_owner();
            assert(
                token != self.staking_token.read() && token != self.rewards_token.read(),
                'PROTECTED_TOKEN',
            );
            assert(
                IERC20Dispatcher { contract_address: token }.transfer(self.ownable.owner(), amount),
                'TRANSFER_FAILED',
            );
            self.emit(Recovered { token, amount });
        }

        fn staking_token(self: @ContractState) -> ContractAddress {
            self.staking_token.read()
        }
        fn rewards_token(self: @ContractState) -> ContractAddress {
            self.rewards_token.read()
        }
        fn total_staked(self: @ContractState) -> u256 {
            self.total_staked.read()
        }
        fn balance_of(self: @ContractState, account: ContractAddress) -> u256 {
            self.balances.read(account)
        }
        fn earned(self: @ContractState, account: ContractAddress) -> u256 {
            self.earned_of(account)
        }
        fn reward_rate(self: @ContractState) -> u256 {
            self.reward_rate.read()
        }
        fn reward_per_token(self: @ContractState) -> u256 {
            self.rpt()
        }
        fn period_finish(self: @ContractState) -> u64 {
            self.period_finish.read()
        }
        fn rewards_duration(self: @ContractState) -> u64 {
            self.rewards_duration.read()
        }
        fn last_time_reward_applicable(self: @ContractState) -> u64 {
            self.last_applicable()
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn enter(ref self: ContractState) {
            assert(!self.entered.read(), 'REENTRANT');
            self.entered.write(true);
        }
        fn leave(ref self: ContractState) {
            self.entered.write(false);
        }

        fn last_applicable(self: @ContractState) -> u64 {
            min(get_block_timestamp(), self.period_finish.read())
        }

        fn rpt(self: @ContractState) -> u256 {
            let supply = self.total_staked.read();
            let stored = self.reward_per_token_stored.read();
            let last = self.last_update_time.read();
            let applicable = self.last_applicable();
            if supply == 0 || applicable <= last {
                return stored;
            }
            stored + (applicable - last).into() * self.reward_rate.read() * E18 / supply
        }

        fn earned_of(self: @ContractState, account: ContractAddress) -> u256 {
            self.balances.read(account)
                * (self.rpt() - self.user_reward_per_token_paid.read(account))
                / E18
                + self.rewards.read(account)
        }

        fn update_reward(ref self: ContractState, account: ContractAddress) {
            let rpt = self.rpt();
            self.reward_per_token_stored.write(rpt);
            self.last_update_time.write(self.last_applicable());
            if !account.is_zero() {
                self.rewards.write(account, self.earned_of(account));
                self.user_reward_per_token_paid.write(account, rpt);
            }
        }

        fn withdraw_internal(ref self: ContractState, user: ContractAddress, amount: u256) {
            assert(amount > 0, 'ZERO_AMOUNT');
            self.update_reward(user);
            let bal = self.balances.read(user);
            assert(amount <= bal, 'MORE_THAN_STAKED');
            self.balances.write(user, bal - amount);
            self.total_staked.write(self.total_staked.read() - amount);
            assert(
                IERC20Dispatcher { contract_address: self.staking_token.read() }
                    .transfer(user, amount),
                'TRANSFER_FAILED',
            );
            self.emit(Withdrawn { user, amount });
        }

        fn claim(ref self: ContractState, user: ContractAddress) {
            self.update_reward(user);
            let reward = self.rewards.read(user);
            if reward > 0 {
                self.rewards.write(user, 0);
                assert(
                    IERC20Dispatcher { contract_address: self.rewards_token.read() }
                        .transfer(user, reward),
                    'TRANSFER_FAILED',
                );
                self.emit(RewardPaid { user, reward });
            }
        }
    }
}
