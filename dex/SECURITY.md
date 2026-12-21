# Qubyt DEX: security notes

Live on Starknet mainnet: factory, router and LP locker since 2026-12-11, the coin launcher and its launch pools since 2026-12-12, the peggers and launcher v2 (3.33% max wallet) since 2026-12-13, the pair helpers since 2026-12-19, launcher v3 since 2026-12-20 (addresses in README.md). No farms on mainnet. Tests: `snforge test --features testing` (104 tests; 2 mainnet-fork checks run with `--include-ignored`).

## Contracts

| Contract | Role | Admin powers |
|---|---|---|
| `QubytFactory` | Creates one `QubytPair` per token pair (anyone; fee chosen at creation or the default) | Owner (two-step Ownable) sets `fee_to`, the default fee and a pool's fee, always within 0.0001%–1% (hard-coded). Can't touch pool funds. |
| `QubytPair` | x·y=k pool + ERC-20 LP token; `mint` / `burn` / `swap` / `skim` / `sync`, reentrancy lock | Only the factory can change its fee. |
| `QubytRouter` | Stateless: add/remove liquidity, exact-in/out multi-hop swaps, `zap_in` (one-token add) | None. Holds tokens only inside a `zap_in` call and returns dust to the caller. |
| `QubytLpLocker` | Time locks for LP (or any ERC-20): lock, extend (later only), increase, split, transfer, withdraw after unlock, `claim_fees` for Qubyt LP | None. No owner, no admin withdraw. |
| `QubytFarm` | Synthetix-style staking rewards, one per pool | Owner funds periods and sets the duration between periods; `recover_erc20` refuses the staking and rewards tokens. |
| `QubytTestToken` | Faucet ERC-20 for testnets | None. Never deploy on mainnet. |
| `QubytDexLauncher` | Launches a coin in one transaction: deploys the coin (`QubytCappedToken` on v2, `QubytToken` on v1), deploys its `QubytLaunchPool`, sends the whole supply to the pool, optional dev buy as the first trade. Collects pool fees and splits them (protocol / creator / holders / burn; after graduation part goes back into the pool). | Owner (two-step Ownable) sets the creation fee, protocol share, fee router, keeper, quote tokens (virtual start, graduation market cap) and can pause new launches. Reward exclusions go through propose / execute with a 2-day delay; on v2, max-wallet exemptions (`propose_cap_exempt` / `execute_cap_exempt`) wait 48 hours too. Can't withdraw pool funds; a coin's fee is fixed at launch. |
| `QubytCappedToken` | The coin from launcher v2: `QubytToken` plus a max wallet on buys of 3.33% of supply, forever. A buy = tokens coming out of a reward-excluded system account (the pool, aggregators' routers are capped as they receive). Not capped: wallet-to-wallet transfers (locks, CEX, multisigs keep working), reward-excluded receivers, the creator's first receipt in the launch block (dev buy), receivers the launcher lists as cap-exempt. A wallet above the cap can always sell or send. Per address only, so a buyer can split across wallets. | None of its own; exemptions come from the launcher (48h delay). |
| `QubytDexPegger` | Owner of a `QubytDexLauncher`. Permissionless `repeg()` sets the launcher's STRK start / graduation to `target_usd` (~$4k, 17.25x) from Pragma's STRK/USD median: price must be ≤ `max_age` old, from ≥ `min_sources`, and give a start inside `[min_virtual, max_virtual]` or it reverts; skips moves under `min_change_bps`. Only new launches are affected. | Owner (treasury, two-step Ownable) sets the params and forwards any call to the launcher through `execute` (fees, pause, exclusions, handing ownership back). A wrong-but-in-band Pragma price can only mis-set the start of NEW launches within the band until the next repeg; it can't touch any pool or funds. |
| `QubytEkuboPegger` | Owner of the main (Ekubo) Qubyt launcher. Same `repeg()` rules, but sets the launcher's starting Ekubo tick: picks the tick-spacing-aligned tick closest to `target_usd` (≤ ~1% off) and only moves when off by ≥ `min_change_bps` (> half a step, so it can't flip between two steps). Graduation follows the start (fixed 17.25x). | Same as `QubytDexPegger`: owner sets params and controls the launcher through `execute`. |
| `QubytLaunchPool` | One per launched coin: x·y=k against a virtual quote reserve (same curve as an Ekubo single-sided launch), `buy` / `sell` with slippage limits, fees set aside in the quote token | Only its launcher can `collect` the set-aside fees or `add_liquidity`. No withdraw of the reserves by anyone. |

| `QubytDexPairHelper` | Owner of a launcher's `QubytDexPegger`. Permissionless `prepare(coin)` turns a Qubyt coin on as a quote, priced from the any-pair launcher's `pair_quote` (coin must be eligible there). Refuses quotes the owner set by hand (`OWNER_PAIR`). | Owner (treasury) sets the start/graduation multipliers and forwards any call to the pegger (and through it the launcher) with `execute`, including taking the pegger back. |

## Launcher v3: upgradeable, settings take effect at once

`QubytDexLauncher` v3 (`src/launcher.cairo`) is NOT immutable. Its owner can `upgrade(class_hash)` at once, with no delay, and
every owner setting (fee range, protocol share, graduation liquidity share up to 50%, token and pool classes for new launches,
max-wallet exemptions, reward exclusions, keeper gas refund and its cap, quote setters) also takes effect at once. There are no
timelocks on v3. Whoever holds the owner key (the treasury, through the pair helper and pegger) could change the launcher's code
and rules in one transaction, so a stolen owner key is a real risk for coins launched on v3. Existing launch pools are separate
contracts with no withdraw function, and their reserves stay in them. v1 and v2 keep the timelocks described above.

Keeper gas (v3.1): the keeper's own fee collections and burns can take back their gas from the coin's own fees, at most
`gas_refund_bps` of the amount (default 5%, capped at 20%) and an owner-set cap per quote token.

## Known limits / things a reviewer should look at

- Fee-on-transfer and rebasing tokens aren't supported by the router math (the locker and farm measure what actually arrived).
- Reserves are capped at 2^104 − 1 per side so `balance × 1e6` products fit in u256; larger pools revert with `OVERFLOW`.
- `claim_fees` measures fee growth as `sqrt(r0·r1)/supply`. A protocol-fee mint that is still pending (minted at the next mint/burn) is counted for the lock owner until then, so a claim can include up to 1/6 of the fees that will go to `fee_to`. Bounded and small; rounding otherwise favours the lock.
- The locker trusts a token as Qubyt LP only if the factory lists it under its own `token0`/`token1`; locking with `qubyt_lp = true` reverts on plain ERC-20s (they have no `token0`).
- Farm `notify_reward_amount` checks the promised rewards against the contract's rewards-token balance, which includes rewards already earned but not claimed (same as Synthetix): the owner must fund in full.
- No price oracle / TWAP accumulators in the pair (kept out on purpose); nothing should use pool spot prices as an oracle.
