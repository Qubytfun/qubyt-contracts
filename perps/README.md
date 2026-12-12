# Qubyt Perps (Starknet Sepolia testnet)

Perpetual futures on Starknet with an optional post-quantum gate: when it is on, only Falcon-512 accounts (see [`../pq-account`](../pq-account)) can open positions or add liquidity.

**Testnet only. Not audited.** Read [SECURITY.md](SECURITY.md) first.

## How it works

- **One USDC pool is the counterparty.** Traders open long or short positions with USDC margin. Liquidity providers hold QLP shares of the pool, which pays winners and keeps what losers lose.
- **Isolated margin.** One position per trader per market.
- **Oracle prices.** Prices are read through Pragma's ABI (`get_data_median`). `QubytOracleRouter` sends each pair either to Pragma or to `QubytPriceFeed`, a keeper-pushed feed for pairs Pragma does not cover. The feed caps how far a price can move in one push.
- **Funding.** The side with more open interest pays the pool every second, up to 0.1% per hour when one side holds all of it.
- **Post-quantum gate.** With `pq_only` on, opening a position or adding liquidity requires an account whose class hash is on the allowlist. Closing and withdrawing always work.

## Contracts

| Contract | File | Role |
|---|---|---|
| `QubytPerps` | `src/perps.cairo` | Markets, positions, funding, liquidations and the QLP pool |
| `QubytPriceFeed` | `src/oracle.cairo` | Keeper-pushed prices behind Pragma's ABI |
| `QubytOracleRouter` | `src/oracle.cairo` | Sends each pair to Pragma or to the feed |
| `TestUsd` | `src/test_usd.cairo` | tUSD, the testnet margin token (6 decimals, 10,000 per day from the faucet) |

## Build and test

Scarb 2.21.0 and Starknet Foundry 0.65.0 (pinned in `.tool-versions`):

```bash
cd perps
scarb build
scarb run test   # snforge test --features testing
```

37 tests.

## Sepolia deployment

27 markets: 11 crypto, 9 stocks and 7 macro (indices, gold, silver, oil, FX). BTC, ETH and STRK are priced by Pragma and the rest by `QubytPriceFeed`. Addresses are in [`deployments/sepolia.json`](deployments/sepolia.json).

| Contract | Address |
|---|---|
| QubytPerps | `0x011841cdb037b7bf9716ef598d15f6b854600c23b068503900ddc8a972d9edac` |
| tUSD | `0x058782c39d5479e48a335b5916da4ef6d126205a9cfc3c28ba5002853fbf1d54` |
| QubytPriceFeed | `0x040b68b7995bd76b904de28115a88f6575e4cf461244cd5b8261dc680f62fffd` |
| QubytOracleRouter | `0x02a84292d5fb0caa3570e34254fbbed0be30ee8419cbf9467287c0aac361b43f` |

Try it at [qubyt.fun/perps](https://qubyt.fun/perps).
