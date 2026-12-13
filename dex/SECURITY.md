# Qubyt DEX: security notes

Live on Starknet mainnet: factory, router and LP locker since 2026-12-11, the coin launcher and its launch pools since 2026-12-12 (addresses in README.md). No farms on mainnet. Tests: `snforge test --features testing` (81 tests).

## Contracts

| Contract | Role | Admin powers |
|---|---|---|
| `QubytFactory` | Creates one `QubytPair` per token pair (anyone; fee chosen at creation or the default) | Owner (two-step Ownable) sets `fee_to`, the default fee and a pool's fee, always within 0.0001%–1% (hard-coded). Can't touch pool funds. |
| `QubytPair` | x·y=k pool + ERC-20 LP token; `mint` / `burn` / `swap` / `skim` / `sync`, reentrancy lock | Only the factory can change its fee. |
| `QubytRouter` | Stateless: add/remove liquidity, exact-in/out multi-hop swaps, `zap_in` (one-token add) | None. Holds tokens only inside a `zap_in` call and returns dust to the caller. |
| `QubytLpLocker` | Time locks for LP (or any ERC-20): lock, extend (later only), increase, split, transfer, withdraw after unlock, `claim_fees` for Qubyt LP | None. No owner, no admin withdraw. |
| `QubytFarm` | Synthetix-style staking rewards, one per pool | Owner funds periods and sets the duration between periods; `recover_erc20` refuses the staking and rewards tokens. |
| `QubytTestToken` | Faucet ERC-20 for testnets | None. Never deploy on mainnet. |
| `QubytDexLauncher` | Launches a coin in one transaction: deploys the `QubytToken`, deploys its `QubytLaunchPool`, sends the whole supply to the pool, optional dev buy as the first trade. Collects pool fees and splits them (protocol / creator / holders / burn; after graduation part goes back into the pool). | Owner (two-step Ownable) sets the creation fee, protocol share, fee router, keeper, quote tokens (virtual start, graduation market cap) and can pause new launches. Reward exclusions go through propose / execute with a 2-day delay. Can't withdraw pool funds; a coin's fee is fixed at launch. |
| `QubytLaunchPool` | One per launched coin: x·y=k against a virtual quote reserve (same curve as an Ekubo single-sided launch), `buy` / `sell` with slippage limits, fees set aside in the quote token | Only its launcher can `collect` the set-aside fees or `add_liquidity`. No withdraw of the reserves by anyone. |

## Known limits / things a reviewer should look at

- Fee-on-transfer and rebasing tokens aren't supported by the router math (the locker and farm measure what actually arrived).
- Reserves are capped at 2^104 − 1 per side so `balance × 1e6` products fit in u256; larger pools revert with `OVERFLOW`.
- `claim_fees` measures fee growth as `sqrt(r0·r1)/supply`. A protocol-fee mint that is still pending (minted at the next mint/burn) is counted for the lock owner until then, so a claim can include up to 1/6 of the fees that will go to `fee_to`. Bounded and small; rounding otherwise favours the lock.
- The locker trusts a token as Qubyt LP only if the factory lists it under its own `token0`/`token1`; locking with `qubyt_lp = true` reverts on plain ERC-20s (they have no `token0`).
- Farm `notify_reward_amount` checks the promised rewards against the contract's rewards-token balance, which includes rewards already earned but not claimed (same as Synthetix): the owner must fund in full.
- No price oracle / TWAP accumulators in the pair (kept out on purpose); nothing should use pool spot prices as an oracle.
