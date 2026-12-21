# Qubyt DEX

Qubyt's own exchange on Starknet ([dex.qubyt.fun](https://dex.qubyt.fun)): constant-product (x·y=k) pools, the LP locker,
and the coin launcher that gives every coin launched on Qubyt DEX its own pool.

- `QubytFactory` / `QubytPair` / `QubytRouter`: pools for any token pair (per-pool fee, 0.0001% to 1%), ERC-20 LP tokens, multi-hop router.
- `QubytLpLocker`: time locks for LP tokens, fees still claimable while locked.
- `QubytDexLauncher` / `QubytLaunchPool`: one transaction launches a coin and its pool vs STRK (virtual starting reserve,
  creator-chosen fee 1% to 5%, graduation at 17.25x the start). The whole supply goes into the pool; nobody can withdraw it.
- `QubytCappedToken`: the coin launched by launchers v2 and v3. Same as `QubytToken`, plus a 3.33% max wallet on
  buys that never ends (the creator's dev buy is exempt once; wallet-to-wallet transfers aren't capped).
- `QubytDexPegger` / `QubytEkuboPegger`: own the launchers and keep new launches starting at ~$4k market cap from
  Pragma's STRK/USD price (permissionless `repeg`, bounded by owner-set limits; only new launches are affected).
- `QubytDexPairHelper`: lets anyone launch a coin paired with any Qubyt coin. The creator's launch transaction calls
  `prepare(coin)` first, which turns that coin on as a quote on the launcher (through the pegger it owns), priced from the
  any-pair launcher's `pair_quote`. It never changes a quote the owner set by hand (STRK, ETH, USDC, ...).

Security notes and admin powers: [SECURITY.md](SECURITY.md).

## Mainnet

| Contract | Address | Class hash |
|---|---|---|
| QubytFactory | `0x067f3070544f1370c169f8b6979e1d08be12870129a460c3a13c4efc5e1439f6` | `0x00e7b5d08e5c8de07e322266fdc2ea8e98e3f38814c48aeb880129d0a6e6fec5` |
| QubytRouter | `0x05c136c401d12856001574e364cd3a7e75b96173aeceb670cc37391de5f81690` | `0x019bd0cd2e048461097c966475bce98e3a4d0afb4fb3d2c1a03e7feebc683959` |
| QubytLpLocker | `0x003aeda63633d42a1b7b921aad4f0e8b0f866ad9baaa5a36c692cfcd9513415a` | `0x050da75f49bb89724c6d62ee3ec7e381640ac5557e03663bc3d28a22bcc20716` |
| QubytPair (class) | one per pool, from the factory | `0x0165d787a2178e9f4a519dd963260199fa7ed9b31addb1de4fcba8ce4b99c75d` |
| QubytDexLauncher v3 (current) | `0x07ed4e7b071683adf6695688983450f0406663ed975065daf6a613eb56332011` | `0x0791ff504847d47ff6d640bf00703411aaf682683691ac4340bba6e525bf167c` |
| QubytDexPegger (launcher v3) | `0x055a81f126904bd024a9c62428b90fb490c3f2f80cdeb91c7af2763f5434b058` | `0x06d41deada52a8e7b085a066b2ca5b0a1a7bbfb220c55b9a0819a1c93e73c119` |
| QubytDexPairHelper (launcher v3) | `0x041d488d0fd85acb604d24bc80a5a027e9a7ec30b046b265cbc6b8180bebe9ee` | `0x05dfe306c5a3fae5dab0ac6b893cb100edf722f9b19b9e96ba64b7deeb509954` |
| QubytDexLauncher v2 | `0x05210ce26c6e33ec183d94eff53358f797d1e743ced8d7cedfecf311e229cefd` | `0x05a4eb145e3624822eccda0a019ed8cdd92baf1459eb6027a31e4c624e76367a` |
| QubytCappedToken (class) | one per coin, from launchers v2 and v3 | `0x055343d4a5c54889a97ceb031483fb1b771595783560115532b284ba11a0d34b` |
| QubytDexLauncher v1 (paused) | `0x0254a3b61e824c8493275cf7d6520a9e6d0e87efb698cb484e33bef0ed3e3264` | `0x06f81d06613b9ec5ce6e75c992c269adefb6c982775f8b6b78e9fc399d30887f` |
| QubytLaunchPool (class) | one per coin, from every DEX launcher | `0x021ad6ccba7943adab14d42850e396961a9ad619cc5efb1693310b598d48dc8b` |
| QubytDexPegger (launcher v2) | `0x02315985ad0851bd783f081ea40b9c6fcfd3433c310d11f3c54cb0a9d435ddd8` | `0x06d41deada52a8e7b085a066b2ca5b0a1a7bbfb220c55b9a0819a1c93e73c119` |
| QubytDexPegger (launcher v1) | `0x0797f9b1280fae7a3005df08e8f741a5c0d9de08b6d89ddc38ba8f14df011607` | `0x06d41deada52a8e7b085a066b2ca5b0a1a7bbfb220c55b9a0819a1c93e73c119` |
| QubytDexPairHelper (launcher v2) | `0x01a3b21735104920dc97b37816d8c5634c33a1fa1057f1cd27fc6cc006ea7dcb` | `0x05dfe306c5a3fae5dab0ac6b893cb100edf722f9b19b9e96ba64b7deeb509954` |
| QubytEkuboPegger (main Ekubo launcher) | `0x005a8f51fcdad92ad132d2eb2fde0f1e95c5e6cf2789c0ad6a3fb0a44c06d34f` | `0x027cd76a3eb9558f61a3c0955e3404084d06ef0585847f8b5e7a216539e545c7` |

Owner of the factory, the peggers and the pair helper: `0x036a389f20e8156d6062f05f5eb4fb883b5459f6aea833aa3c63ded546869204`.
Each launcher is owned by its pegger; the owner controls it through `pegger.execute`. The launcher v2 and v3 peggers
are owned by their pair helpers, so the owner reaches them through `helper.execute([pegger.execute(..)])`.
Factory start block 19,333,733; launcher v1 start block 19,385,117; launcher v2 start block 19,443,380; pair helper
start block 19,732,529; launcher v3 start block 19,807,229. Every pool a
launcher created: `launch_count()`, `launch_at(i)`, then `get_launch(token).pool`.

`src/launcher.cairo` is launcher v3 (v3.1, the code running at the address above). Launcher v3 is upgradeable by its
owner and its owner settings (fee range, graduation liquidity share, gas refund cap, ...) take effect at once; see
SECURITY.md. Launcher v2's source is in commit [e4b4de5](https://github.com/Qubytfun/qubyt-contracts/tree/e4b4de5/dex)
and launcher v1's in commit [2abbe5d](https://github.com/Qubytfun/qubyt-contracts/tree/2abbe5d/dex)
(`dex/src/launcher.cairo`).

## Build and verify

This package depends on the launchpad package at the repo root (`qubyt = { path = ".." }`). Toolchain: `.tool-versions`.

```bash
cd dex
scarb build            # dev profile, which is what was declared on mainnet
scarb run test         # snforge test --features testing (mainnet fork checks: add --include-ignored)
```

The class hashes of `target/dev/qubyt_dex_*.contract_class.json` match the mainnet class hashes above (launcher v1: build commit 2abbe5d; launcher v2: build commit e4b4de5; launcher v3 was first deployed as class
`0x06a0be1f6750ce9b3b30901351133b31a0730ac64e8bbe197536f1f1ef008106` and upgraded to the class above).

## Data feed for trackers

Every trade in the launch pools, in the DEX Screener / GeckoTerminal adapter format:
`https://qubyt.fun/api/v1/adapter/{latest-block, asset?id=, pair?id=, events?fromBlock=&toBlock=}`.
