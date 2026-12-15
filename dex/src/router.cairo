//! QubytRouter: what wallets call. Stateless and ownerless; it never holds tokens between
//! calls. The caller approves the router for the input token (same multicall) first.

use starknet::ContractAddress;

#[starknet::interface]
pub trait IQubytRouter<T> {
    fn factory(self: @T) -> ContractAddress;
    fn quote(self: @T, amount_a: u256, reserve_a: u256, reserve_b: u256) -> u256;
    fn get_amount_out(
        self: @T, amount_in: u256, reserve_in: u256, reserve_out: u256, fee: u32,
    ) -> u256;
    fn get_amount_in(
        self: @T, amount_out: u256, reserve_in: u256, reserve_out: u256, fee: u32,
    ) -> u256;
    /// Reserves of the pair, in the order of the arguments.
    fn get_reserves(self: @T, token_a: ContractAddress, token_b: ContractAddress) -> (u256, u256);
    fn get_amounts_out(self: @T, amount_in: u256, path: Span<ContractAddress>) -> Array<u256>;
    fn get_amounts_in(self: @T, amount_out: u256, path: Span<ContractAddress>) -> Array<u256>;

    /// Creates the pair if needed. Returns (amount_a, amount_b, liquidity).
    fn add_liquidity(
        ref self: T,
        token_a: ContractAddress,
        token_b: ContractAddress,
        amount_a_desired: u256,
        amount_b_desired: u256,
        amount_a_min: u256,
        amount_b_min: u256,
        to: ContractAddress,
        deadline: u64,
    ) -> (u256, u256, u256);
    fn remove_liquidity(
        ref self: T,
        token_a: ContractAddress,
        token_b: ContractAddress,
        liquidity: u256,
        amount_a_min: u256,
        amount_b_min: u256,
        to: ContractAddress,
        deadline: u64,
    ) -> (u256, u256);
    fn swap_exact_tokens_for_tokens(
        ref self: T,
        amount_in: u256,
        amount_out_min: u256,
        path: Span<ContractAddress>,
        to: ContractAddress,
        deadline: u64,
    ) -> Array<u256>;
    /// Adds liquidity with one token: swaps the right part of `amount_in` of `token_in` into
    /// `token_other` through their pool, adds both as liquidity for `to`, and returns any leftover
    /// dust to the caller. Returns the LP minted.
    fn zap_in(
        ref self: T,
        token_in: ContractAddress,
        token_other: ContractAddress,
        amount_in: u256,
        swap_out_min: u256,
        liquidity_min: u256,
        to: ContractAddress,
        deadline: u64,
    ) -> u256;
    fn swap_tokens_for_exact_tokens(
        ref self: T,
        amount_out: u256,
        amount_in_max: u256,
        path: Span<ContractAddress>,
        to: ContractAddress,
        deadline: u64,
    ) -> Array<u256>;
}

#[starknet::contract]
pub mod QubytRouter {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use crate::factory::{IQubytFactoryDispatcher, IQubytFactoryDispatcherTrait};
    use crate::math;
    use crate::pair::{IQubytPairDispatcher, IQubytPairDispatcherTrait};

    #[storage]
    struct Storage {
        factory: ContractAddress,
    }

    #[constructor]
    fn constructor(ref self: ContractState, factory: ContractAddress) {
        assert(!factory.is_zero(), 'ZERO_FACTORY');
        self.factory.write(factory);
    }

    #[abi(embed_v0)]
    impl RouterImpl of super::IQubytRouter<ContractState> {
        fn factory(self: @ContractState) -> ContractAddress {
            self.factory.read()
        }
        fn quote(self: @ContractState, amount_a: u256, reserve_a: u256, reserve_b: u256) -> u256 {
            math::quote(amount_a, reserve_a, reserve_b)
        }
        fn get_amount_out(
            self: @ContractState, amount_in: u256, reserve_in: u256, reserve_out: u256, fee: u32,
        ) -> u256 {
            math::get_amount_out(amount_in, reserve_in, reserve_out, fee)
        }
        fn get_amount_in(
            self: @ContractState, amount_out: u256, reserve_in: u256, reserve_out: u256, fee: u32,
        ) -> u256 {
            math::get_amount_in(amount_out, reserve_in, reserve_out, fee)
        }
        fn get_reserves(
            self: @ContractState, token_a: ContractAddress, token_b: ContractAddress,
        ) -> (u256, u256) {
            self.reserves(token_a, token_b)
        }
        fn get_amounts_out(
            self: @ContractState, amount_in: u256, path: Span<ContractAddress>,
        ) -> Array<u256> {
            self.amounts_out(amount_in, path)
        }
        fn get_amounts_in(
            self: @ContractState, amount_out: u256, path: Span<ContractAddress>,
        ) -> Array<u256> {
            self.amounts_in(amount_out, path)
        }

        fn add_liquidity(
            ref self: ContractState,
            token_a: ContractAddress,
            token_b: ContractAddress,
            amount_a_desired: u256,
            amount_b_desired: u256,
            amount_a_min: u256,
            amount_b_min: u256,
            to: ContractAddress,
            deadline: u64,
        ) -> (u256, u256, u256) {
            check_deadline(deadline);
            let factory = IQubytFactoryDispatcher { contract_address: self.factory.read() };
            let mut pair = factory.get_pair(token_a, token_b);
            if pair.is_zero() {
                pair = factory.create_pair(token_a, token_b);
            }
            let (reserve_a, reserve_b) = self.reserves(token_a, token_b);
            let (amount_a, amount_b) = if reserve_a == 0 && reserve_b == 0 {
                (amount_a_desired, amount_b_desired)
            } else {
                let b_optimal = math::quote(amount_a_desired, reserve_a, reserve_b);
                if b_optimal <= amount_b_desired {
                    assert(b_optimal >= amount_b_min, 'INSUFFICIENT_B_AMOUNT');
                    (amount_a_desired, b_optimal)
                } else {
                    let a_optimal = math::quote(amount_b_desired, reserve_b, reserve_a);
                    assert(a_optimal <= amount_a_desired, 'EXCESSIVE_A_AMOUNT');
                    assert(a_optimal >= amount_a_min, 'INSUFFICIENT_A_AMOUNT');
                    (a_optimal, amount_b_desired)
                }
            };
            let caller = get_caller_address();
            pull(token_a, caller, pair, amount_a);
            pull(token_b, caller, pair, amount_b);
            let liquidity = IQubytPairDispatcher { contract_address: pair }.mint(to);
            (amount_a, amount_b, liquidity)
        }

        fn remove_liquidity(
            ref self: ContractState,
            token_a: ContractAddress,
            token_b: ContractAddress,
            liquidity: u256,
            amount_a_min: u256,
            amount_b_min: u256,
            to: ContractAddress,
            deadline: u64,
        ) -> (u256, u256) {
            check_deadline(deadline);
            let pair = self.pair_for(token_a, token_b);
            pull(pair, get_caller_address(), pair, liquidity);
            let (amount0, amount1) = IQubytPairDispatcher { contract_address: pair }.burn(to);
            let (token0, _) = math::sort_tokens(token_a, token_b);
            let (amount_a, amount_b) = if token_a == token0 {
                (amount0, amount1)
            } else {
                (amount1, amount0)
            };
            assert(amount_a >= amount_a_min, 'INSUFFICIENT_A_AMOUNT');
            assert(amount_b >= amount_b_min, 'INSUFFICIENT_B_AMOUNT');
            (amount_a, amount_b)
        }

        fn swap_exact_tokens_for_tokens(
            ref self: ContractState,
            amount_in: u256,
            amount_out_min: u256,
            path: Span<ContractAddress>,
            to: ContractAddress,
            deadline: u64,
        ) -> Array<u256> {
            check_deadline(deadline);
            let amounts = self.amounts_out(amount_in, path);
            assert(*amounts.at(amounts.len() - 1) >= amount_out_min, 'INSUFFICIENT_OUTPUT_AMOUNT');
            pull(
                *path.at(0),
                get_caller_address(),
                self.pair_for(*path.at(0), *path.at(1)),
                *amounts.at(0),
            );
            self.swap(amounts.span(), path, to);
            amounts
        }

        fn zap_in(
            ref self: ContractState,
            token_in: ContractAddress,
            token_other: ContractAddress,
            amount_in: u256,
            swap_out_min: u256,
            liquidity_min: u256,
            to: ContractAddress,
            deadline: u64,
        ) -> u256 {
            check_deadline(deadline);
            let pair_addr = self.pair_for(token_in, token_other);
            let pair = IQubytPairDispatcher { contract_address: pair_addr };
            let (r_in, r_out) = self.reserves(token_in, token_other);
            assert(r_in > 0 && r_out > 0, 'INSUFFICIENT_LIQUIDITY');
            let fee = pair.fee();
            let caller = get_caller_address();
            let this = get_contract_address();
            let s = math::optimal_swap_in(amount_in, r_in, fee);
            assert(s > 0 && s < amount_in, 'ZAP_TOO_SMALL');
            let out = math::get_amount_out(s, r_in, r_out, fee);
            assert(out >= swap_out_min, 'INSUFFICIENT_OUTPUT_AMOUNT');
            // swap: caller -> pair, pair pays the router
            pull(token_in, caller, pair_addr, s);
            let (token0, _) = math::sort_tokens(token_in, token_other);
            let (out0, out1) = if token_in == token0 {
                (0, out)
            } else {
                (out, 0)
            };
            pair.swap(out0, out1, this);
            // add at the new price; the side that would overshoot is trimmed
            let a_rem = amount_in - s;
            let (nr_in, nr_out) = (r_in + s, r_out - out);
            let b_opt = math::quote(a_rem, nr_in, nr_out);
            let (use_a, use_b) = if b_opt <= out {
                (a_rem, b_opt)
            } else {
                (math::quote(out, nr_out, nr_in), out)
            };
            pull(token_in, caller, pair_addr, use_a);
            pay(token_other, pair_addr, use_b);
            let liquidity = pair.mint(to);
            assert(liquidity >= liquidity_min, 'INSUFFICIENT_LIQUIDITY_MINTED');
            // dust: the unused token_in never left the caller; return the unused token_other
            if out > use_b {
                pay(token_other, caller, out - use_b);
            }
            liquidity
        }

        fn swap_tokens_for_exact_tokens(
            ref self: ContractState,
            amount_out: u256,
            amount_in_max: u256,
            path: Span<ContractAddress>,
            to: ContractAddress,
            deadline: u64,
        ) -> Array<u256> {
            check_deadline(deadline);
            let amounts = self.amounts_in(amount_out, path);
            assert(*amounts.at(0) <= amount_in_max, 'EXCESSIVE_INPUT_AMOUNT');
            pull(
                *path.at(0),
                get_caller_address(),
                self.pair_for(*path.at(0), *path.at(1)),
                *amounts.at(0),
            );
            self.swap(amounts.span(), path, to);
            amounts
        }
    }

    fn check_deadline(deadline: u64) {
        assert(get_block_timestamp() <= deadline, 'EXPIRED');
    }

    fn pay(token: ContractAddress, to: ContractAddress, amount: u256) {
        assert(
            IERC20Dispatcher { contract_address: token }.transfer(to, amount), 'TRANSFER_FAILED',
        );
    }

    fn pull(token: ContractAddress, from: ContractAddress, to: ContractAddress, amount: u256) {
        assert(
            IERC20Dispatcher { contract_address: token }.transfer_from(from, to, amount),
            'TRANSFER_FROM_FAILED',
        );
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn pair_for(
            self: @ContractState, token_a: ContractAddress, token_b: ContractAddress,
        ) -> ContractAddress {
            let pair = IQubytFactoryDispatcher { contract_address: self.factory.read() }
                .get_pair(token_a, token_b);
            assert(!pair.is_zero(), 'PAIR_NOT_FOUND');
            pair
        }

        fn reserves(
            self: @ContractState, token_a: ContractAddress, token_b: ContractAddress,
        ) -> (u256, u256) {
            let (token0, _) = math::sort_tokens(token_a, token_b);
            let pair = IQubytFactoryDispatcher { contract_address: self.factory.read() }
                .get_pair(token_a, token_b);
            if pair.is_zero() {
                return (0, 0);
            }
            let (r0, r1, _) = IQubytPairDispatcher { contract_address: pair }.get_reserves();
            if token_a == token0 {
                (r0, r1)
            } else {
                (r1, r0)
            }
        }

        fn amounts_out(
            self: @ContractState, amount_in: u256, path: Span<ContractAddress>,
        ) -> Array<u256> {
            assert(path.len() >= 2, 'INVALID_PATH');
            let mut amounts = array![amount_in];
            let mut last = amount_in;
            for i in 0..path.len() - 1 {
                let fee = IQubytPairDispatcher {
                    contract_address: self.pair_for(*path.at(i), *path.at(i + 1)),
                }
                    .fee();
                let (r_in, r_out) = self.reserves(*path.at(i), *path.at(i + 1));
                last = math::get_amount_out(last, r_in, r_out, fee);
                amounts.append(last);
            }
            amounts
        }

        fn amounts_in(
            self: @ContractState, amount_out: u256, path: Span<ContractAddress>,
        ) -> Array<u256> {
            assert(path.len() >= 2, 'INVALID_PATH');
            // Walk the path backwards, then reverse.
            let mut rev = array![amount_out];
            let mut last = amount_out;
            let mut i = path.len() - 1;
            while i > 0 {
                let fee = IQubytPairDispatcher {
                    contract_address: self.pair_for(*path.at(i - 1), *path.at(i)),
                }
                    .fee();
                let (r_in, r_out) = self.reserves(*path.at(i - 1), *path.at(i));
                last = math::get_amount_in(last, r_in, r_out, fee);
                rev.append(last);
                i -= 1;
            }
            let mut amounts = array![];
            let mut j = rev.len();
            while j > 0 {
                j -= 1;
                amounts.append(*rev.at(j));
            }
            amounts
        }

        /// The input is already in the first pair; each pair pays the next one, the last pays `to`.
        fn swap(
            self: @ContractState,
            amounts: Span<u256>,
            path: Span<ContractAddress>,
            to: ContractAddress,
        ) {
            let hops = path.len() - 1;
            for i in 0..hops {
                let (input, output) = (*path.at(i), *path.at(i + 1));
                let (token0, _) = math::sort_tokens(input, output);
                let amount_out = *amounts.at(i + 1);
                let (out0, out1) = if input == token0 {
                    (0, amount_out)
                } else {
                    (amount_out, 0)
                };
                let recipient = if i < hops - 1 {
                    self.pair_for(output, *path.at(i + 2))
                } else {
                    to
                };
                IQubytPairDispatcher { contract_address: self.pair_for(input, output) }
                    .swap(out0, out1, recipient);
            }
        }
    }
}
