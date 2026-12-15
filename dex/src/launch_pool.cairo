//! QubytLaunchPool: the Qubyt DEX pool a coin launched with QubytDexLauncher trades in.
//!
//! Constant product (x * y = k) between the coin and its quote, where the quote side starts with a
//! VIRTUAL amount `virtual_quote` (the starting market cap) and zero real quote. This is the same
//! price curve as an Ekubo single-sided launch position from the start price upwards, so the
//! creator puts in nothing but the coins.
//!
//! Solvency: reserves live in storage (tokens sent in directly are ignored). The coin reserve can
//! never exceed the starting supply and k never decreases, so quote_reserve >= virtual_quote at all
//! times: a sell can only ever pay out real quote that buyers put in.
//!
//! Fees are taken in the quote on every trade (from the input of a buy, from the output of a sell)
//! and set aside for the launcher; they never enter the reserves.
//! There is no withdraw: the liquidity stays in the pool forever. The launcher can only take the
//! set-aside fees (`collect`) and add quote to the reserves (`add_liquidity`, after graduation).
//! Non-upgradeable.

use starknet::ContractAddress;

#[starknet::interface]
pub trait IQubytLaunchPool<T> {
    /// Pulls `quote_in` of the quote from the caller (approve first), sends the coins to `to`.
    fn buy(ref self: T, quote_in: u256, min_tokens_out: u256, to: ContractAddress) -> u256;
    /// Pulls `tokens_in` coins from the caller (approve first), sends the quote to `to`.
    fn sell(ref self: T, tokens_in: u256, min_quote_out: u256, to: ContractAddress) -> u256;
    /// Coins a buy of `quote_in` would get right now (after the fee).
    fn quote_buy(self: @T, quote_in: u256) -> u256;
    /// Quote a sell of `tokens_in` would get right now (after the fee).
    fn quote_sell(self: @T, tokens_in: u256) -> u256;
    /// (quote reserve incl. the virtual part, coin reserve, timestamp of the last trade)
    fn get_reserves(self: @T) -> (u256, u256, u64);
    /// Real quote held for the curve (quote reserve - virtual_quote).
    fn real_quote(self: @T) -> u256;
    fn virtual_quote(self: @T) -> u256;
    fn token(self: @T) -> ContractAddress;
    fn quote(self: @T) -> ContractAddress;
    fn launcher(self: @T) -> ContractAddress;
    /// Fee in pips (millionths): 10000 = 1%.
    fn fee(self: @T) -> u32;
    /// Quote fees set aside, not yet collected by the launcher.
    fn fees_accrued(self: @T) -> u256;
    /// Launcher only: sends the set-aside fees to the launcher.
    fn collect(ref self: T) -> u256;
    /// Launcher only: adds `amount` of quote (pulled from the launcher) to the reserves, for good.
    fn add_liquidity(ref self: T, amount: u256);
}

pub const FEE_DENOMINATOR: u256 = 1_000_000;

#[starknet::contract]
pub mod QubytLaunchPool {
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use super::{FEE_DENOMINATOR, IQubytLaunchPool};

    #[storage]
    struct Storage {
        launcher: ContractAddress,
        token: ContractAddress,
        quote: ContractAddress,
        fee: u32,
        virtual_quote: u256,
        reserve_quote: u256,
        reserve_token: u256,
        last_update: u64,
        fees_accrued: u256,
        locked: bool,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        Swap: Swap,
        Sync: Sync,
        FeesCollected: FeesCollected,
        LiquidityAdded: LiquidityAdded,
    }

    /// One trade. `fee` is in the quote (part of quote_in on a buy, withheld from quote_out on a
    /// sell).
    #[derive(Drop, starknet::Event)]
    pub struct Swap {
        #[key]
        pub sender: ContractAddress,
        #[key]
        pub to: ContractAddress,
        pub is_buy: bool,
        pub quote_in: u256,
        pub token_in: u256,
        pub quote_out: u256,
        pub token_out: u256,
        pub fee: u256,
    }

    /// Reserves after every change (quote incl. the virtual part).
    #[derive(Drop, starknet::Event)]
    pub struct Sync {
        pub reserve_quote: u256,
        pub reserve_token: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct FeesCollected {
        pub amount: u256,
    }

    #[derive(Drop, starknet::Event)]
    pub struct LiquidityAdded {
        pub amount: u256,
    }

    /// Deployed by the launcher, which then sends `token_reserve` coins in the same transaction.
    #[constructor]
    fn constructor(
        ref self: ContractState,
        token: ContractAddress,
        quote: ContractAddress,
        fee: u32,
        virtual_quote: u256,
        token_reserve: u256,
    ) {
        assert(virtual_quote > 0 && token_reserve > 0, 'ZERO_RESERVE');
        assert(fee.into() < FEE_DENOMINATOR, 'FEE');
        self.launcher.write(get_caller_address());
        self.token.write(token);
        self.quote.write(quote);
        self.fee.write(fee);
        self.virtual_quote.write(virtual_quote);
        self.reserve_quote.write(virtual_quote);
        self.reserve_token.write(token_reserve);
        self.last_update.write(get_block_timestamp());
    }

    #[abi(embed_v0)]
    impl PoolImpl of IQubytLaunchPool<ContractState> {
        fn buy(
            ref self: ContractState, quote_in: u256, min_tokens_out: u256, to: ContractAddress,
        ) -> u256 {
            self.lock();
            assert(quote_in > 0, 'ZERO_IN');
            let received = self.pull(self.quote.read(), quote_in);
            let (out, fee) = buy_out(
                received, self.reserve_quote.read(), self.reserve_token.read(), self.fee.read(),
            );
            assert(out > 0 && out >= min_tokens_out, 'SLIPPAGE');
            let net = received - fee;
            self.reserve_quote.write(self.reserve_quote.read() + net);
            self.reserve_token.write(self.reserve_token.read() - out);
            self.fees_accrued.write(self.fees_accrued.read() + fee);
            self.pay(self.token.read(), to, out);
            self.after_trade(to, true, received, 0, 0, out, fee);
            self.unlock();
            out
        }

        fn sell(
            ref self: ContractState, tokens_in: u256, min_quote_out: u256, to: ContractAddress,
        ) -> u256 {
            self.lock();
            assert(tokens_in > 0, 'ZERO_IN');
            let received = self.pull(self.token.read(), tokens_in);
            let (out, fee, gross) = sell_out(
                received, self.reserve_quote.read(), self.reserve_token.read(), self.fee.read(),
            );
            assert(out > 0 && out >= min_quote_out, 'SLIPPAGE');
            let rq = self.reserve_quote.read() - gross;
            assert(rq >= self.virtual_quote.read(), 'SOLVENCY');
            self.reserve_quote.write(rq);
            self.reserve_token.write(self.reserve_token.read() + received);
            self.fees_accrued.write(self.fees_accrued.read() + fee);
            self.pay(self.quote.read(), to, out);
            self.after_trade(to, false, 0, received, out, 0, fee);
            self.unlock();
            out
        }

        fn quote_buy(self: @ContractState, quote_in: u256) -> u256 {
            if quote_in == 0 {
                return 0;
            }
            let (out, _) = buy_out(
                quote_in, self.reserve_quote.read(), self.reserve_token.read(), self.fee.read(),
            );
            out
        }

        fn quote_sell(self: @ContractState, tokens_in: u256) -> u256 {
            if tokens_in == 0 {
                return 0;
            }
            let (out, _, _) = sell_out(
                tokens_in, self.reserve_quote.read(), self.reserve_token.read(), self.fee.read(),
            );
            out
        }

        fn get_reserves(self: @ContractState) -> (u256, u256, u64) {
            (self.reserve_quote.read(), self.reserve_token.read(), self.last_update.read())
        }
        fn real_quote(self: @ContractState) -> u256 {
            self.reserve_quote.read() - self.virtual_quote.read()
        }
        fn virtual_quote(self: @ContractState) -> u256 {
            self.virtual_quote.read()
        }
        fn token(self: @ContractState) -> ContractAddress {
            self.token.read()
        }
        fn quote(self: @ContractState) -> ContractAddress {
            self.quote.read()
        }
        fn launcher(self: @ContractState) -> ContractAddress {
            self.launcher.read()
        }
        fn fee(self: @ContractState) -> u32 {
            self.fee.read()
        }
        fn fees_accrued(self: @ContractState) -> u256 {
            self.fees_accrued.read()
        }

        fn collect(ref self: ContractState) -> u256 {
            self.lock();
            let launcher = self.launcher.read();
            assert(get_caller_address() == launcher, 'ONLY_LAUNCHER');
            let amount = self.fees_accrued.read();
            if amount > 0 {
                self.fees_accrued.write(0);
                self.pay(self.quote.read(), launcher, amount);
                self.emit(FeesCollected { amount });
            }
            self.unlock();
            amount
        }

        fn add_liquidity(ref self: ContractState, amount: u256) {
            self.lock();
            let launcher = self.launcher.read();
            assert(get_caller_address() == launcher, 'ONLY_LAUNCHER');
            assert(amount > 0, 'ZERO_AMOUNT');
            let received = self.pull(self.quote.read(), amount);
            let rq = self.reserve_quote.read() + received;
            self.reserve_quote.write(rq);
            self.emit(LiquidityAdded { amount: received });
            self.emit(Sync { reserve_quote: rq, reserve_token: self.reserve_token.read() });
            self.unlock();
        }
    }

    /// (coins out, fee) for a buy of `quote_in`. Fee rounds up, output rounds down (k never
    /// shrinks).
    fn buy_out(quote_in: u256, rq: u256, rt: u256, fee: u32) -> (u256, u256) {
        let f = (quote_in * fee.into() + FEE_DENOMINATOR - 1) / FEE_DENOMINATOR;
        let net = quote_in - f;
        (net * rt / (rq + net), f)
    }

    /// (quote out, fee, gross quote leaving the reserves) for a sell of `tokens_in`.
    fn sell_out(tokens_in: u256, rq: u256, rt: u256, fee: u32) -> (u256, u256, u256) {
        let gross = tokens_in * rq / (rt + tokens_in);
        let f = (gross * fee.into() + FEE_DENOMINATOR - 1) / FEE_DENOMINATOR;
        (gross - f, f, gross)
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn lock(ref self: ContractState) {
            assert(!self.locked.read(), 'LOCKED');
            self.locked.write(true);
        }
        fn unlock(ref self: ContractState) {
            self.locked.write(false);
        }

        /// Pulls `amount` from the caller; returns what actually arrived.
        fn pull(ref self: ContractState, token: ContractAddress, amount: u256) -> u256 {
            let t = IERC20Dispatcher { contract_address: token };
            let this = get_contract_address();
            let before = t.balance_of(this);
            assert(t.transfer_from(get_caller_address(), this, amount), 'TRANSFER_FROM_FAILED');
            let received = t.balance_of(this) - before;
            assert(received > 0, 'NOTHING_RECEIVED');
            received
        }

        fn pay(ref self: ContractState, token: ContractAddress, to: ContractAddress, amount: u256) {
            assert(
                IERC20Dispatcher { contract_address: token }.transfer(to, amount),
                'TRANSFER_FAILED',
            );
        }

        fn after_trade(
            ref self: ContractState,
            to: ContractAddress,
            is_buy: bool,
            quote_in: u256,
            token_in: u256,
            quote_out: u256,
            token_out: u256,
            fee: u256,
        ) {
            self.last_update.write(get_block_timestamp());
            self
                .emit(
                    Swap {
                        sender: get_caller_address(),
                        to,
                        is_buy,
                        quote_in,
                        token_in,
                        quote_out,
                        token_out,
                        fee,
                    },
                );
            self
                .emit(
                    Sync {
                        reserve_quote: self.reserve_quote.read(),
                        reserve_token: self.reserve_token.read(),
                    },
                );
        }
    }
}
