//! Qubyt DEX: Qubyt's own constant-product (x * y = k) exchange.
//!
//! - `QubytFactory` creates one `QubytPair` per token pair (anyone can create one).
//! - `QubytPair` holds the two tokens and is also the ERC-20 LP token of its pool.
//! - `QubytRouter` is what wallets call: add/remove liquidity and multi-hop swaps with
//!   slippage limits and deadlines.
//!
//! Each pool has its own swap fee (in millionths, capped at 1% forever), set by the factory owner
//! so every pool can be cheaper than other DEXes on the same pair. The fee stays in the pool for
//! liquidity providers; when the factory's `fee_to` is set, 1/6 of it goes to Qubyt as LP tokens.
//!
//! `QubytDexPairHelper` lets a launch use any Qubyt coin as its pair: `prepare(coin)` prices that
//! coin from the any-pair launcher and sets it as a quote on the launcher, inside the launch tx.
//!
//! See ../SECURITY.md for the security notes.

pub mod capped_token;
pub mod ekubo_pegger;
pub mod factory;
pub mod farm;
pub mod launch_pool;
pub mod launcher;
pub mod locker;
pub mod math;
pub mod pair;
pub mod pair_helper;
pub mod pegger;
pub mod router;
pub mod test_token;
