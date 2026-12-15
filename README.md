# Qubyt contracts

Cairo contracts for [Qubyt](https://qubyt.fun), the token launchpad built on Starknet and [Ekubo](https://ekubo.org).

Each launch is a single transaction: the token is created, its own STRK-paired Ekubo pool is initialized, 100% of supply goes in as liquidity, and that position is locked forever. The token is tradeable from the first block.

## Contracts

| Contract | Role |
|---|---|
| `QubytLauncher` | Creates the token, initializes the Ekubo pool, mints and holds the LP position. Non-upgradeable, with no function that withdraws liquidity. Collects LP fees and splits the creator side between the creator (pull-based claim), holder rewards and buyback & burn. |
| `QubytToken` | Fixed-supply ERC20 for each launch, with pro-rata rewards for holders and the anti-snipe max-wallet window (3.33% of supply for the first 10 minutes). |
| `QubytFeeRouter` | Receives the platform's share of fees. |
| `QubytBurner` | Holds each launch's buyback & burn share, buys the token through its own pool and burns it. |

## Design

- **Liquidity locked forever:** the Ekubo position NFT is owned by the launcher, which has no withdraw path.
- **Extension-free pools:** standard Ekubo pools (extension = 0), so Ekubo, AVNU and Fibrous can route them like any other pool.
- **Creator-chosen fee (1–5%):** set at launch and frozen. Fees are split between the creator, holder rewards and buyback & burn.
- **Graduation:** at ~17.25× the launch price, half of every fee bucket flows back into locked liquidity.

## Qubyt DEX

[`dex/`](dex/) holds Qubyt's own exchange: x·y=k pools with a per-pool fee, the LP locker, the coin launcher that
gives every coin launched on [Qubyt DEX](https://dex.qubyt.fun) its own pool (coins with a 3.33% max wallet on buys,
forever), and the peggers that keep new launches starting at ~$4k. Built with `scarb build` in `dex/`, the
class hashes match the mainnet classes; addresses and security notes are in [dex/README.md](dex/README.md).

## Build and test

The toolchain is pinned in `.tool-versions` (Scarb 2.22.0 / Sierra 1.10.0, Starknet Foundry 0.65.0).

```bash
scarb build
scarb run test   # snforge test --features testing
```

The suite has 192 tests, including mainnet-fork tests that run against the real Ekubo Core and Positions contracts. Test-only mocks in `src/mocks.cairo` are compiled only with the `testing` feature and are not part of production builds.

## Mainnet

Deployed on Starknet mainnet.

| Contract | Address |
|---|---|
| QubytLauncher | `0x7a8463abb62b8dbd2c9852ec82c9711122897eaf2b55800e22a63db03c81c06` |
| QubytFeeRouter | `0x705a670b682eb377b39e4a33f7d6641e705c202e09d82f1251502b72ab7388d` |
| QubytBurner | `0x605857d292eee55bd0cc14da0a4f83f014f93dbeafc95704587129f60cc0107` |
| QubytLauncher (QBYT pair) | `0x15ad1a0a686ec1d86706be04c615f4abfe31d8f926052b6909a911006977be3` |
| QubytBurner (QBYT pair) | `0x11a846981a2f961e244c1eecd1c5db6be694cbc03a0689f174b3dce2b894ed6` |
| QubytLauncher (wSPYx pair) | `0x71a6d3738b31ba58d8be75df8ce1326e44f2afade83cf018517673dd17f2bcf` |
| QubytBurner (wSPYx pair) | `0x3c981cc421f1070a6a507e96dea22375ba7b81be0b121e98e1daaedcf38a2d3` |

Each launched token is a `QubytToken` deployed by the launcher.

### Verify the deployed code

`scarb build` on this repo reproduces the exact class hashes declared on mainnet:

| Contract | Class hash |
|---|---|
| QubytToken | `0x7690662063bd090b5be69a3b76555b9317d7bd2df9ff44194601cababd891e` |
| QubytLauncher | `0x28a484f6fe9bc5acb7f88ae37bc995cd522925d34b215482994d1e5e5d0b71a` |
| QubytFeeRouter | `0x2d48e2dc93f2bb8aa2d4169c1761a7dc97e2ab3d245408e719c8806792f8578` |
| QubytBurner | `0x6c94ee235ce269e150a1f1421f4a2c64679b4b9910f4fd15109fbaae7611b58` |

## Perps (Starknet Sepolia testnet)

Two more packages live in their own folders, each with its own `Scarb.toml`:

| Folder | What it is |
|---|---|
| [`perps/`](perps) | Qubyt Perps: perpetual futures with one USDC pool as counterparty, oracle prices and an optional post-quantum gate. 27 testnet markets. |
| [`pq-account/`](pq-account) | Qubyt Quantum Account: a Falcon-512 (post-quantum) Starknet account, OpenZeppelin's preset under Qubyt's name. |

Both are testnet only and not audited. Try them at [qubyt.fun/perps](https://qubyt.fun/perps).

These contracts have not had a third-party audit. Use at your own risk.

## License

[Business Source License 1.1](LICENSE). You may read, build and test this code. Production or commercial use, including deploying it or a derivative, is not permitted until the Change Date (2029-12-06), after which the code becomes available under GPL-2.0-or-later.

---

[qubyt.fun](https://qubyt.fun) · [X @qubytfun](https://x.com/qubytfun)
