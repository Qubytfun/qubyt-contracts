//! QubytLpLocker: lock LP tokens (or any ERC-20) until a date, publicly, so traders can see the
//! liquidity can't be pulled. Qubyt DEX LP tokens keep earning while locked: swap fees stay in the
//! pool and raise what every LP token is worth, so the owner withdraws more value than they locked.
//!
//! - lock: deposit `amount` until `unlock_at`; the caller owns the lock.
//! - extend: push `unlock_at` later (never earlier). increase: add more tokens to the same lock.
//! - transfer_lock: hand the lock (and the right to withdraw) to someone else.
//! - withdraw: after `unlock_at`, take out some or all of it.
//! - split: move part of a lock into a new lock (same owner, same unlock), e.g. to hand part of it
//! to someone.
//! - claim_fees: for Qubyt DEX LP, take out only the swap fees the locked LP earned since it was
//! locked (or since
//!   the last claim), while the original liquidity stays locked. Measured with sqrt(reserve0 *
//!   reserve1) per LP token, which only grows from fees: the LP tokens paid out are worth exactly
//!   the growth, so the remaining locked LP is worth what was locked.
//! No owner, no fees, no admin withdraw: nothing but the lock's own owner can ever move a lock's
//! tokens, and only after its unlock time (fee claims excepted, as above).

use starknet::ContractAddress;

#[derive(Drop, Copy, Serde, starknet::Store, PartialEq, Debug)]
pub struct Lock {
    pub token: ContractAddress,
    pub owner: ContractAddress,
    pub amount: u256,
    pub locked_at: u64,
    pub unlock_at: u64,
    /// sqrt(reserve0 * reserve1) * 1e18 / LP supply when the lock last settled fees; 0 for
    /// non-Qubyt-pair tokens.
    pub value_per_lp: u256,
}

#[starknet::interface]
pub trait IQubytLpLocker<T> {
    /// `qubyt_lp`: true for Qubyt DEX LP tokens (checked; enables claim_fees), false for any other
    /// ERC-20.
    fn lock(
        ref self: T, token: ContractAddress, amount: u256, unlock_at: u64, qubyt_lp: bool,
    ) -> u64;
    fn extend(ref self: T, lock_id: u64, unlock_at: u64);
    fn increase(ref self: T, lock_id: u64, amount: u256);
    fn transfer_lock(ref self: T, lock_id: u64, new_owner: ContractAddress);
    fn withdraw(ref self: T, lock_id: u64, amount: u256);
    fn split(ref self: T, lock_id: u64, amount: u256) -> u64;
    /// Qubyt DEX LP only: pays out the LP tokens that represent fees earned while locked. Returns
    /// the LP amount.
    fn claim_fees(ref self: T, lock_id: u64) -> u256;
    /// LP tokens `claim_fees` would pay right now (0 for other tokens).
    fn claimable_fees(self: @T, lock_id: u64) -> u256;
    /// The DEX factory used to recognise Qubyt LP tokens.
    fn factory(self: @T) -> ContractAddress;

    fn get_lock(self: @T, lock_id: u64) -> Lock;
    fn lock_count(self: @T) -> u64;
    /// Total of `token` locked right now (all locks, including ones past unlock but not yet
    /// withdrawn).
    fn total_locked(self: @T, token: ContractAddress) -> u256;
    /// Every lock ever created for `token` (check `amount` > 0 for live ones).
    fn token_lock_count(self: @T, token: ContractAddress) -> u64;
    fn token_lock_at(self: @T, token: ContractAddress, index: u64) -> u64;
    /// Every lock `owner` ever held or received (check `owner` on the lock: it may have been
    /// transferred on).
    fn owner_lock_count(self: @T, owner: ContractAddress) -> u64;
    fn owner_lock_at(self: @T, owner: ContractAddress, index: u64) -> u64;
}

/// Longest allowed lock: 50 years (guards against typos that lock forever by accident).
pub const MAX_LOCK_SECONDS: u64 = 50 * 365 * 86400;

#[starknet::contract]
pub mod QubytLpLocker {
    use core::num::traits::{Sqrt, Zero};
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use crate::factory::{IQubytFactoryDispatcher, IQubytFactoryDispatcherTrait};
    use crate::pair::{IQubytPairDispatcher, IQubytPairDispatcherTrait};
    use super::{Lock, MAX_LOCK_SECONDS};

    const E18: u256 = 1_000_000_000_000_000_000;

    #[storage]
    struct Storage {
        factory: ContractAddress,
        locks: Map<u64, Lock>,
        lock_count: u64,
        total_locked: Map<ContractAddress, u256>,
        token_locks: Map<(ContractAddress, u64), u64>,
        token_lock_count: Map<ContractAddress, u64>,
        owner_locks: Map<(ContractAddress, u64), u64>,
        owner_lock_count: Map<ContractAddress, u64>,
        entered: bool,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        Locked: Locked,
        Extended: Extended,
        Increased: Increased,
        LockTransferred: LockTransferred,
        Withdrawn: Withdrawn,
        Split: Split,
        FeesClaimed: FeesClaimed,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Split {
        #[key]
        pub lock_id: u64,
        pub new_lock_id: u64,
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct FeesClaimed {
        #[key]
        pub lock_id: u64,
        pub to: ContractAddress,
        pub lp_amount: u256,
    }

    #[constructor]
    fn constructor(ref self: ContractState, factory: ContractAddress) {
        self.factory.write(factory);
    }

    #[derive(Drop, starknet::Event)]
    pub struct Locked {
        #[key]
        pub lock_id: u64,
        #[key]
        pub token: ContractAddress,
        #[key]
        pub owner: ContractAddress,
        pub amount: u256,
        pub unlock_at: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Extended {
        #[key]
        pub lock_id: u64,
        pub unlock_at: u64,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Increased {
        #[key]
        pub lock_id: u64,
        pub amount: u256,
        pub total: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct LockTransferred {
        #[key]
        pub lock_id: u64,
        pub from: ContractAddress,
        pub to: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    pub struct Withdrawn {
        #[key]
        pub lock_id: u64,
        pub to: ContractAddress,
        pub amount: u256,
        pub remaining: u256,
    }

    #[abi(embed_v0)]
    impl LockerImpl of super::IQubytLpLocker<ContractState> {
        fn lock(
            ref self: ContractState,
            token: ContractAddress,
            amount: u256,
            unlock_at: u64,
            qubyt_lp: bool,
        ) -> u64 {
            self.enter();
            assert(!token.is_zero(), 'ZERO_TOKEN');
            assert(amount > 0, 'ZERO_AMOUNT');
            let now = get_block_timestamp();
            assert(unlock_at > now, 'UNLOCK_IN_PAST');
            assert(unlock_at - now <= MAX_LOCK_SECONDS, 'LOCK_TOO_LONG');
            let caller = get_caller_address();
            let received = self.pull(token, caller, amount);
            let value_per_lp = if qubyt_lp {
                let v = self.value_per_lp(token);
                assert(v > 0, 'NOT_QUBYT_LP');
                v
            } else {
                0
            };
            let id = self
                .store_new(
                    Lock {
                        token,
                        owner: caller,
                        amount: received,
                        locked_at: now,
                        unlock_at,
                        value_per_lp,
                    },
                );
            self.total_locked.write(token, self.total_locked.read(token) + received);
            self.emit(Locked { lock_id: id, token, owner: caller, amount: received, unlock_at });
            self.leave();
            id
        }

        fn extend(ref self: ContractState, lock_id: u64, unlock_at: u64) {
            let mut l = self.owned(lock_id);
            assert(unlock_at > l.unlock_at, 'ONLY_LATER');
            assert(unlock_at - get_block_timestamp() <= MAX_LOCK_SECONDS, 'LOCK_TOO_LONG');
            l.unlock_at = unlock_at;
            self.locks.write(lock_id, l);
            self.emit(Extended { lock_id, unlock_at });
        }

        fn increase(ref self: ContractState, lock_id: u64, amount: u256) {
            self.enter();
            let mut l = self.owned(lock_id);
            assert(amount > 0, 'ZERO_AMOUNT');
            assert(l.unlock_at > get_block_timestamp(), 'ALREADY_UNLOCKED');
            let received = self.pull(l.token, get_caller_address(), amount);
            // blend: the added LP enters at today's value, so earlier fees stay claimable and no
            // new ones appear
            if l.value_per_lp > 0 {
                let now_v = self.value_per_lp(l.token);
                l.value_per_lp = (l.amount * l.value_per_lp + received * now_v)
                    / (l.amount + received);
            }
            l.amount += received;
            self.locks.write(lock_id, l);
            self.total_locked.write(l.token, self.total_locked.read(l.token) + received);
            self.emit(Increased { lock_id, amount: received, total: l.amount });
            self.leave();
        }

        fn transfer_lock(ref self: ContractState, lock_id: u64, new_owner: ContractAddress) {
            let mut l = self.owned(lock_id);
            assert(!new_owner.is_zero(), 'ZERO_OWNER');
            assert(new_owner != l.owner, 'SAME_OWNER');
            let from = l.owner;
            l.owner = new_owner;
            self.locks.write(lock_id, l);
            self.index_owner(new_owner, lock_id);
            self.emit(LockTransferred { lock_id, from, to: new_owner });
        }

        fn withdraw(ref self: ContractState, lock_id: u64, amount: u256) {
            self.enter();
            let mut l = self.owned(lock_id);
            assert(get_block_timestamp() >= l.unlock_at, 'STILL_LOCKED');
            assert(amount > 0 && amount <= l.amount, 'BAD_AMOUNT');
            l.amount -= amount;
            self.locks.write(lock_id, l);
            self.total_locked.write(l.token, self.total_locked.read(l.token) - amount);
            assert(
                IERC20Dispatcher { contract_address: l.token }.transfer(l.owner, amount),
                'TRANSFER_FAILED',
            );
            self.emit(Withdrawn { lock_id, to: l.owner, amount, remaining: l.amount });
            self.leave();
        }

        fn split(ref self: ContractState, lock_id: u64, amount: u256) -> u64 {
            let mut l = self.owned(lock_id);
            assert(amount > 0 && amount < l.amount, 'BAD_AMOUNT');
            l.amount -= amount;
            self.locks.write(lock_id, l);
            let new_id = self.store_new(Lock { amount, ..l });
            self.emit(Split { lock_id, new_lock_id: new_id, amount });
            new_id
        }

        fn claim_fees(ref self: ContractState, lock_id: u64) -> u256 {
            self.enter();
            let mut l = self.owned(lock_id);
            let (fee_lp, now_v) = self.fee_lp(@l);
            assert(fee_lp > 0, 'NO_FEES');
            l.amount -= fee_lp;
            l.value_per_lp = now_v;
            self.locks.write(lock_id, l);
            self.total_locked.write(l.token, self.total_locked.read(l.token) - fee_lp);
            assert(
                IERC20Dispatcher { contract_address: l.token }.transfer(l.owner, fee_lp),
                'TRANSFER_FAILED',
            );
            self.emit(FeesClaimed { lock_id, to: l.owner, lp_amount: fee_lp });
            self.leave();
            fee_lp
        }

        fn claimable_fees(self: @ContractState, lock_id: u64) -> u256 {
            assert(lock_id < self.lock_count.read(), 'NO_LOCK');
            let l = self.locks.read(lock_id);
            let (fee_lp, _) = self.fee_lp(@l);
            fee_lp
        }

        fn factory(self: @ContractState) -> ContractAddress {
            self.factory.read()
        }

        fn get_lock(self: @ContractState, lock_id: u64) -> Lock {
            assert(lock_id < self.lock_count.read(), 'NO_LOCK');
            self.locks.read(lock_id)
        }
        fn lock_count(self: @ContractState) -> u64 {
            self.lock_count.read()
        }
        fn total_locked(self: @ContractState, token: ContractAddress) -> u256 {
            self.total_locked.read(token)
        }
        fn token_lock_count(self: @ContractState, token: ContractAddress) -> u64 {
            self.token_lock_count.read(token)
        }
        fn token_lock_at(self: @ContractState, token: ContractAddress, index: u64) -> u64 {
            self.token_locks.read((token, index))
        }
        fn owner_lock_count(self: @ContractState, owner: ContractAddress) -> u64 {
            self.owner_lock_count.read(owner)
        }
        fn owner_lock_at(self: @ContractState, owner: ContractAddress, index: u64) -> u64 {
            self.owner_locks.read((owner, index))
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

        /// The lock, checked to exist and to belong to the caller.
        fn owned(self: @ContractState, lock_id: u64) -> Lock {
            assert(lock_id < self.lock_count.read(), 'NO_LOCK');
            let l = self.locks.read(lock_id);
            assert(l.owner == get_caller_address(), 'NOT_LOCK_OWNER');
            l
        }

        /// Pulls `amount` and returns what actually arrived (fee-on-transfer tokens deliver less).
        fn pull(
            ref self: ContractState, token: ContractAddress, from: ContractAddress, amount: u256,
        ) -> u256 {
            let t = IERC20Dispatcher { contract_address: token };
            let this = get_contract_address();
            let before = t.balance_of(this);
            assert(t.transfer_from(from, this, amount), 'TRANSFER_FROM_FAILED');
            let received = t.balance_of(this) - before;
            assert(received > 0, 'NOTHING_RECEIVED');
            received
        }

        fn store_new(ref self: ContractState, l: Lock) -> u64 {
            let id = self.lock_count.read();
            self.lock_count.write(id + 1);
            self.locks.write(id, l);
            let ti = self.token_lock_count.read(l.token);
            self.token_locks.write((l.token, ti), id);
            self.token_lock_count.write(l.token, ti + 1);
            self.index_owner(l.owner, id);
            id
        }

        /// sqrt(r0 * r1) * 1e18 / supply for a Qubyt DEX LP token, 0 if it isn't one of the
        /// factory's pairs. Only call it for tokens that have token0/token1 (it reverts on plain
        /// ERC-20s).
        fn value_per_lp(self: @ContractState, token: ContractAddress) -> u256 {
            let factory = self.factory.read();
            if factory.is_zero() {
                return 0;
            }
            let pair = IQubytPairDispatcher { contract_address: token };
            // a Qubyt pair is one the factory knows under its own tokens (checked before trusting
            // its numbers)
            let (t0, t1) = (pair.token0(), pair.token1());
            let known = IQubytFactoryDispatcher { contract_address: factory }.get_pair(t0, t1);
            if known != token {
                return 0;
            }
            let supply = IERC20Dispatcher { contract_address: token }.total_supply();
            if supply == 0 {
                return 0;
            }
            let (r0, r1, _) = pair.get_reserves();
            let root: u256 = (r0 * r1).sqrt().into();
            root * E18 / supply
        }

        /// LP tokens worth the value growth since the lock last settled: amount * (1 - then / now).
        fn fee_lp(self: @ContractState, l: @Lock) -> (u256, u256) {
            let then = *l.value_per_lp;
            if then == 0 || *l.amount == 0 {
                return (0, 0);
            }
            let now_v = self.value_per_lp(*l.token);
            if now_v <= then {
                return (0, now_v);
            }
            let keep = *l.amount * then / now_v
                + 1; // round the kept part up: never pay out principal
            if keep >= *l.amount {
                return (0, now_v);
            }
            (*l.amount - keep, now_v)
        }

        fn index_owner(ref self: ContractState, owner: ContractAddress, lock_id: u64) {
            let i = self.owner_lock_count.read(owner);
            self.owner_locks.write((owner, i), lock_id);
            self.owner_lock_count.write(owner, i + 1);
        }
    }
}
