# Qubyt DEX

Qubyt's own exchange on Starknet ([dex.qubyt.fun](https://dex.qubyt.fun)): constant-product (x·y=k) pools, the LP locker,
and the coin launcher that gives every coin launched on Qubyt DEX its own pool.

- `QubytFactory` / `QubytPair` / `QubytRouter`: pools for any token pair (per-pool fee, 0.0001% to 1%), ERC-20 LP tokens, multi-hop router.
- `QubytLpLocker`: time locks for LP tokens, fees still claimable while locked.
- `QubytDexLauncher` / `QubytLaunchPool`: one transaction launches a coin and its pool vs STRK (virtual starting reserve,
  creator-chosen fee 1% to 5%, graduation at 17.25x the start). The whole supply goes into the pool; nobody can withdraw it.

Security notes and admin powers: [SECURITY.md](SECURITY.md).

## Mainnet

| Contract | Address | Class hash |
|---|---|---|
| QubytFactory | `0x067f3070544f1370c169f8b6979e1d08be12870129a460c3a13c4efc5e1439f6` | `0x00e7b5d08e5c8de07e322266fdc2ea8e98e3f38814c48aeb880129d0a6e6fec5` |
| QubytRouter | `0x05c136c401d12856001574e364cd3a7e75b96173aeceb670cc37391de5f81690` | `0x019bd0cd2e048461097c966475bce98e3a4d0afb4fb3d2c1a03e7feebc683959` |
| QubytLpLocker | `0x003aeda63633d42a1b7b921aad4f0e8b0f866ad9baaa5a36c692cfcd9513415a` | `0x050da75f49bb89724c6d62ee3ec7e381640ac5557e03663bc3d28a22bcc20716` |
| QubytPair (class) | one per pool, from the factory | `0x0165d787a2178e9f4a519dd963260199fa7ed9b31addb1de4fcba8ce4b99c75d` |
| QubytDexLauncher | `0x0254a3b61e824c8493275cf7d6520a9e6d0e87efb698cb484e33bef0ed3e3264` | `0x06f81d06613b9ec5ce6e75c992c269adefb6c982775f8b6b78e9fc399d30887f` |
| QubytLaunchPool (class) | one per coin, from the launcher | `0x021ad6ccba7943adab14d42850e396961a9ad619cc5efb1693310b598d48dc8b` |

Owner of the factory and the launcher: `0x036a389f20e8156d6062f05f5eb4fb883b5459f6aea833aa3c63ded546869204`.
Factory start block 19,333,733; launcher start block 19,385,117. Every pool the launcher created: `launch_count()`,
`launch_at(i)`, then `get_launch(token).pool`.

## Build and verify

This package depends on the launchpad package at the repo root (`qubyt = { path = ".." }`). Toolchain: `.tool-versions`.

```bash
cd dex
scarb build            # dev profile, which is what was declared on mainnet
scarb run test         # snforge test --features testing
```

The class hashes of `target/dev/qubyt_dex_*.contract_class.json` match the mainnet class hashes above.

## Data feed for trackers

Every trade in the launch pools, in the DEX Screener / GeckoTerminal adapter format:
`https://qubyt.fun/api/v1/adapter/{latest-block, asset?id=, pair?id=, events?fromBlock=&toBlock=}`.
