# Qubyt Perps (Starknet Sepolia testnet)

Perpetual futures on Starknet with an optional post-quantum gate: when it is on, only Falcon-512 accounts (see [`../pq-account`](../pq-account)) can open positions or add liquidity.

**Testnet only. Not audited.** Read [SECURITY.md](SECURITY.md) first.

## How it works

- **One USDC pool is the counterparty.** Traders open long or short positions with USDC margin. Liquidity providers hold QLP shares of the pool, which pays winners and keeps what losers lose.
- **Two-step orders.** Every trade, deposit and withdrawal is first an order, with its funds held by the contract. An executor then fills it at a price published *after* the order was made, so nobody can trade on a price they already know is stale. If an order isn't filled in time, its owner can cancel it and get the funds back.
- **Isolated margin.** One position per trader per market.
- **Oracle prices.** Prices are read through Pragma's ABI (`get_data_median`). `QubytOracleRouter` sends each pair either to Pragma or to `QubytPriceFeed`. On the feed, a price only counts when at least two independent signers agree within 1% inside a 60-second window, and it can move at most 20% per update and 25% per hour.
- **Market hours.** Markets that follow real trading hours (stocks, indices, metals, FX) close when their market is closed. Nothing trades or liquidates there until they reopen.
- **Funding.** The side with more open interest pays the pool every second, up to 0.1% per hour when one side holds all of it.
- **Post-quantum gate.** With `pq_only` on, opening a position or adding liquidity requires an account whose class hash is on the allowlist. Closing and withdrawing always work.

## Contracts

| Contract | File | Role |
|---|---|---|
| `QubytPerps` | `src/perps.cairo` | Orders, markets, positions, funding, liquidations and the QLP pool |
| `QubytPriceFeed` | `src/oracle.cairo` | Multi-signer price feed behind Pragma's ABI |
| `QubytOracleRouter` | `src/oracle.cairo` | Sends each pair to Pragma or to the feed |
| `TestUsd` | `src/test_usd.cairo` | tUSD, the testnet margin token (6 decimals, 10,000 per day from the faucet) |

## Build and test

Scarb 2.21.0 and Starknet Foundry 0.65.0 (pinned in `.tool-versions`):

```bash
cd perps
scarb build
scarb run test   # snforge test --features testing
```

63 tests.

## Sepolia deployment (v2)

27 markets: 11 crypto, 9 stocks and 7 macro (indices, gold, silver, oil, FX). BTC, ETH and STRK are priced by Pragma and the rest by `QubytPriceFeed`. Addresses are in [`deployments/sepolia-v2.json`](deployments/sepolia-v2.json). The first version is kept in [`deployments/sepolia.json`](deployments/sepolia.json) for reference.

| Contract | Address |
|---|---|
| QubytPerps | `0x049469baeb7f62f0f7505042d881ce4fd48a770db826aa8df887993e6912f82c` |
| tUSD | `0x058782c39d5479e48a335b5916da4ef6d126205a9cfc3c28ba5002853fbf1d54` |
| QubytPriceFeed | `0x04ff148cec1870656218f2b71f6c0655ae2a2460fc5aa3a49b12423d24a6bf48` |
| QubytOracleRouter | `0x05db376bdb08096bc2ec86ea871319f9e3dd5f3587d0c4a9dcbd0454865d227d` |

Try it at [qubyt.fun/perps](https://qubyt.fun/perps).
