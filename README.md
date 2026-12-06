# Qubyt contracts

Cairo contracts for [Qubyt](https://qubyt.fun), the token launchpad built on Starknet and [Ekubo](https://ekubo.org).

Each launch is a single transaction: the token is created, its own STRK-paired Ekubo pool is initialized, 100% of supply goes in as liquidity, and that position is locked forever. The token is tradeable from the first block.

## Contracts

| Contract | Role |
|---|---|
| `QubytLauncher` | Creates the token, initializes the Ekubo pool, mints and holds the LP position. Non-upgradeable, with no function that withdraws liquidity. Collects LP fees and splits the creator side between the creator (pull-based claim), holder rewards and buyback & burn. |
| `QubytToken` | Fixed-supply ERC20 for each launch, with pro-rata rewards for holders and the anti-snipe max-wallet window (3.33% of supply for the first 3 minutes). |
| `QubytFeeRouter` | Receives the platform's share of fees. |
| `QubytBurner` | Holds each launch's buyback & burn share, buys the token through its own pool and burns it. |

## Design

- **Liquidity locked forever:** the Ekubo position NFT is owned by the launcher, which has no withdraw path.
- **Extension-free pools:** standard Ekubo pools (extension = 0), so Ekubo, AVNU and Fibrous can route them like any other pool.
- **Creator-chosen fee (1–5%):** set at launch and frozen. Fees are split between the creator, holder rewards and buyback & burn.
- **Graduation:** at ~17.25× the launch price, half of every fee bucket flows back into locked liquidity.

## Build and test

The toolchain is pinned in `.tool-versions` (Scarb 2.21.0 / Sierra 1.9.5, Starknet Foundry 0.65.0), which is what Starknet mainnet currently accepts.

```bash
scarb build
scarb run test   # snforge test --features testing
```

The suite has 192 tests, including mainnet-fork tests that run against the real Ekubo Core and Positions contracts. Test-only mocks in `src/mocks.cairo` are compiled only with the `testing` feature and are not part of production builds.

## Status

Built and tested. Mainnet deployment is waiting on Starknet's declare allowlist ([starkware-libs/sequencer#15330](https://github.com/starkware-libs/sequencer/issues/15330)). Contract addresses will be listed here once deployed.

These contracts have not had a third-party audit. Use at your own risk.

## License

[Business Source License 1.1](LICENSE). You may read, build and test this code. Production or commercial use, including deploying it or a derivative, is not permitted until the Change Date (2029-12-06), after which the code becomes available under GPL-2.0-or-later.

---

[qubyt.fun](https://qubyt.fun) · [X @qubytfun](https://x.com/qubytfun)
