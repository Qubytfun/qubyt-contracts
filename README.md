# Qubyt contracts

Cairo contracts for [Qubyt](https://qubyt.fun), the token launchpad built on Starknet and [Ekubo](https://ekubo.org).

Each launch is a single transaction: the token is created, its own STRK-paired Ekubo pool is initialized, 100% of supply goes in as liquidity, and that position is locked forever. The token is tradeable from the first block.

## Contracts

| Contract | Role |
|---|---|
| `QubytLauncher` | Creates the token, initializes the Ekubo pool, mints and holds the LP position. Non-upgradeable, with no function that withdraws liquidity. Collects LP fees and splits the creator side between the creator (pull-based claim), holder rewards and buyback & burn. |
| `QubytPairLauncher` | Same launch, paired with any coin already launched on Qubyt; the start price comes from that coin's live pool. Non-upgradeable. |
| `QubytToken` | Fixed-supply ERC20 for each launch, with pro-rata rewards for holders and the anti-snipe max-wallet window (3.33% of supply for the first 10 minutes). |
| `QubytFeeRouter` | Receives the platform's share of fees. |
| `QubytBurner` | Holds each launch's buyback & burn share, buys the token through its own pool and burns it. |

## Design

- **Liquidity locked forever:** the Ekubo position NFT is owned by the launcher, which has no withdraw path.
- **Extension-free pools:** standard Ekubo pools (extension = 0), so Ekubo, AVNU and Fibrous can route them like any other pool.
- **Creator-chosen fee (1–5%):** set at launch and frozen. Fees are split between the creator, holder rewards and buyback & burn.
- **Graduation:** at ~17.25× the launch price, part of the fees flows back into locked liquidity (v1: half of every fee bucket; v3: 10% of the creator side, an owner setting).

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

The suite includes mainnet-fork tests that run against the real Ekubo Core and Positions contracts. Test-only mocks in `src/mocks.cairo` are compiled only with the `testing` feature and are not part of production builds.

## Mainnet

Every Qubyt contract on Starknet mainnet. All of them (not the tokens, which their launchers deploy) were deployed from the Qubyt deployer account
`0x042f07722e69f59173f15256970262b9f236d35d16c4b704cbe61a8c42d41f20`; the owner (treasury) is
`0x036a389f20e8156d6062f05f5eb4fb883b5459f6aea833aa3c63ded546869204`. Machine-readable list:
[deployments/mainnet.json](deployments/mainnet.json).

### Launchpad (Ekubo pools)

| Contract | Address |
|---|---|
| QubytLauncher v3 (current; STRK, ETH, USDC, strkBTC, SLAY and QBYT pairs) | `0x4c3bd457c318607d28a05b4422e792d5307d1ccdeb6dd039d247311e9726950` |
| QubytBurner (launcher v3) | `0x5a09258df42c6905e6940b380a8bde6858024c0fbbf5f469acc7d398d00d4c1` |
| QubytEkuboPegger (launcher v3) | `0x12632efee72d8912db9019be921f559506a9ddb076d37a7cc0adf53414f2b48` |
| QubytPairLauncher v3 (current; pairs with any Qubyt coin) | `0x3350bbdfccf03f101257e6d9d9b4906b0a6f8923e5acd91cfdcf262f751d701` |
| QubytBurner (pair launcher v3) | `0x2c289f9458abac40e99ab5b2f7be80802b3f153982b81832e98f10c2549e192` |
| QubytLauncher (v1) | `0x7a8463abb62b8dbd2c9852ec82c9711122897eaf2b55800e22a63db03c81c06` |
| QubytFeeRouter | `0x705a670b682eb377b39e4a33f7d6641e705c202e09d82f1251502b72ab7388d` |
| QubytBurner | `0x605857d292eee55bd0cc14da0a4f83f014f93dbeafc95704587129f60cc0107` |
| QubytEkuboPegger (launcher v1) | `0x5a8f51fcdad92ad132d2eb2fde0f1e95c5e6cf2789c0ad6a3fb0a44c06d34f` |
| QubytLauncher (QBYT pair) | `0x15ad1a0a686ec1d86706be04c615f4abfe31d8f926052b6909a911006977be3` |
| QubytBurner (QBYT pair) | `0x11a846981a2f961e244c1eecd1c5db6be694cbc03a0689f174b3dce2b894ed6` |
| QubytLauncher (wSPYx pair) | `0x71a6d3738b31ba58d8be75df8ce1326e44f2afade83cf018517673dd17f2bcf` |
| QubytBurner (wSPYx pair) | `0x3c981cc421f1070a6a507e96dea22375ba7b81be0b121e98e1daaedcf38a2d3` |
| QubytPairLauncher (v1, pairs with any Qubyt coin) | `0x5c2617dd49979aaaa1d308d59a3dec6a6c33876b183910c37bd77da8fd6c27b` |
| QubytBurner (pair launcher v1) | `0x79f81c7140e49b566af4a9c89ebb0d1a43da7fb74b8b8e8eef078a805e4f495` |
| QubytSpecialLauncher | `0x3039793e301720137ac2dd4660ca62b1456f7313f32a93164b308e0d4d05c4e` |
| QubytBurner (special launcher) | `0x2c0164aa980958fb5cee01fe5f670334d76886b1ac447c9d367460a9aa1eed3` |
| QubytDropVault | `0x461bfec9417ceea701ebd5ea04c44263ce3adfe64ceec7f28b0e99438840b7d` |
| QubytLocker (LP locker) | `0x2d72c4ed4003877ecf94e0db29781e811179f513bd09c8bd4c0ab09664284ba` |
| QubytLockerV2 (LP locker) | `0x30f7f77a76fb39246e7af4c6df5afeb791ec77a842ec55558f56dc0c11b5ff9` |

### Qubyt DEX

Source and class hashes: [dex/README.md](dex/README.md).

| Contract | Address |
|---|---|
| QubytFactory | `0x67f3070544f1370c169f8b6979e1d08be12870129a460c3a13c4efc5e1439f6` |
| QubytRouter | `0x5c136c401d12856001574e364cd3a7e75b96173aeceb670cc37391de5f81690` |
| QubytLpLocker | `0x3aeda63633d42a1b7b921aad4f0e8b0f866ad9baaa5a36c692cfcd9513415a` |
| QubytDexLauncher v3 (current) | `0x7ed4e7b071683adf6695688983450f0406663ed975065daf6a613eb56332011` |
| QubytDexPegger (launcher v3) | `0x55a81f126904bd024a9c62428b90fb490c3f2f80cdeb91c7af2763f5434b058` |
| QubytDexPairHelper (launcher v3) | `0x41d488d0fd85acb604d24bc80a5a027e9a7ec30b046b265cbc6b8180bebe9ee` |
| QubytDexLauncher v2 | `0x5210ce26c6e33ec183d94eff53358f797d1e743ced8d7cedfecf311e229cefd` |
| QubytDexPegger (launcher v2) | `0x2315985ad0851bd783f081ea40b9c6fcfd3433c310d11f3c54cb0a9d435ddd8` |
| QubytDexPairHelper (launcher v2) | `0x1a3b21735104920dc97b37816d8c5634c33a1fa1057f1cd27fc6cc006ea7dcb` |
| QubytDexLauncher v1 (paused) | `0x254a3b61e824c8493275cf7d6520a9e6d0e87efb698cb484e33bef0ed3e3264` |
| QubytDexPegger (launcher v1) | `0x797f9b1280fae7a3005df08e8f741a5c0d9de08b6d89ddc38ba8f14df011607` |

### Tokens

| Token | Address |
|---|---|
| QBYT (Qubyt platform token, a `QubytToken`) | `0x44e0672fd5e50de73696693d3d9eebf3a06490d8b0012b6f0203c0d5325eccc` |

Each coin launched on the Ekubo launchers is a `QubytToken` deployed by its launcher; each coin launched on Qubyt DEX
(v2, v3) is a `QubytCappedToken`. Every launch is listed on-chain by its launcher (`launch_count()`, `launch_at(i)`,
`get_launch(token)`). Source for the special launcher, drop vault and lockers is not in this repo yet.

### Verify the deployed code

`scarb build` on this repo reproduces the exact class hashes declared on mainnet:

| Contract | Class hash |
|---|---|
| QubytToken | `0x7690662063bd090b5be69a3b76555b9317d7bd2df9ff44194601cababd891e` |
| QubytLauncher (v3) | `0x19c635a515e17abbd06d1702c2510a04a46fa7ccafa0b386f224dc9ed5cb77b` |
| QubytPairLauncher (v3) | `0x5abf3cfc78ffa6efa7b4d90faddefd986c260bdcac945f2d07231b26f1e98a8` |
| QubytFeeRouter | `0x2d48e2dc93f2bb8aa2d4169c1761a7dc97e2ab3d245408e719c8806792f8578` |
| QubytBurner | `0x6c94ee235ce269e150a1f1421f4a2c64679b4b9910f4fd15109fbaae7611b58` |

The v1 launcher (class `0x28a484f6fe9bc5acb7f88ae37bc995cd522925d34b215482994d1e5e5d0b71a`) builds from commit
[e4b4de5](https://github.com/Qubytfun/qubyt-contracts/tree/e4b4de5). All burners share one class.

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
