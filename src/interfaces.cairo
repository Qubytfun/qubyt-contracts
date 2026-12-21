use starknet::ContractAddress;
use crate::ekubo::{PoolKey, i129};

// ---------------------------------------------------------------------------------------------
// QubytToken
// ---------------------------------------------------------------------------------------------

#[starknet::interface]
pub trait IQubytToken<TContractState> {
    fn burn(ref self: TContractState, amount: u256);
    fn metadata_uri(self: @TContractState) -> ByteArray;
    fn creator(self: @TContractState) -> ContractAddress;
    fn launcher(self: @TContractState) -> ContractAddress;
    fn reward_token(self: @TContractState) -> ContractAddress;
    // rewards
    fn deposit_rewards(ref self: TContractState, amount: u256);
    fn claimable(self: @TContractState, account: ContractAddress) -> u256;
    fn claim_rewards(ref self: TContractState) -> u256;
    fn total_rewards_distributed(self: @TContractState) -> u256;
    fn pending_rewards(self: @TContractState) -> u256;
    fn reward_rate(self: @TContractState) -> u256;
    fn period_finish(self: @TContractState) -> u64;
    fn rewards_remaining(self: @TContractState) -> u256;
    fn total_rewards_deposited(self: @TContractState) -> u256;
    fn eligible_supply(self: @TContractState) -> u256;
    fn excluded_supply(self: @TContractState) -> u256;
    fn acc_reward_per_token(self: @TContractState) -> u256;
    fn is_excluded(self: @TContractState, account: ContractAddress) -> bool;
    // launcher only
    fn set_excluded(ref self: TContractState, account: ContractAddress, excluded: bool);
    fn set_creator(ref self: TContractState, new_creator: ContractAddress);
}

// ---------------------------------------------------------------------------------------------
// QubytLauncher
// ---------------------------------------------------------------------------------------------

#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct LaunchInfo {
    pub token: ContractAddress,
    pub creator: ContractAddress,
    /// quote token of the pool; holder rewards and creator-side fees are paid in it
    pub quote_token: ContractAddress,
    pub position_id: u64,
    pub token_is_token0: bool,
    pub lower: i129,
    pub upper: i129,
    /// creator-chosen pool fee, one of 100..500 (1%..5%), frozen
    pub fee_bps: u16,
    /// platform share of the fees the launcher receives (after Ekubo's cut), frozen
    pub protocol_bps: u16,
    /// split of the creator side (sums to 10000), frozen
    pub creator_bps: u16,
    pub holder_bps: u16,
    pub burn_bps: u16,
    pub created_at: u64,
    pub launch_index: u64,
}

/// Graduation milestone + fee-to-liquidity state of one launch (see math::GRAD_TICKS).
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct GradState {
    /// first time the price was seen at/above the graduation price (0 = not currently above)
    pub seen_at: u64,
    /// 0 until graduated; then the graduation timestamp (sticky forever)
    pub graduated_at: u64,
    /// full-range Ekubo position (owned by the launcher, never withdrawable); 0 = not minted yet
    pub lp_position_id: u64,
    /// fee-to-LP amounts waiting for the other side (a full-range deposit needs both tokens)
    pub pending_token: u256,
    pub pending_quote: u256,
    /// cumulative amounts actually added to the locked liquidity
    pub lp_token_added: u256,
    pub lp_quote_added: u256,
    pub lp_liquidity: u128,
}

/// Allowlisted quote token. `starting_tick` is log_1.000001(price of 1 token in quote base units
/// per token base unit), i.e. it encodes both the target FDV and the quote's decimals.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct QuoteConfig {
    pub enabled: bool,
    pub decimals: u8,
    pub starting_tick: i129,
}

/// QubytPairLauncher: what a launch against `quote` would get right now.
#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct PairQuote {
    /// eligible: launched by an enabled source launcher, GRAD_CONFIRM old, not blocked, in range
    pub enabled: bool,
    /// launcher that launched the quote coin, and the quote it was launched against
    pub source: ContractAddress,
    pub source_quote: ContractAddress,
    pub decimals: u8,
    /// start tick of a new token priced in `quote` (unaligned; launch floors it to the spacing)
    pub starting_tick: i129,
    /// live price of the quote coin in source_quote (log_1.000001, raw units)
    pub quote_tick: i129,
    /// the source launcher's start tick for source_quote
    pub source_start_tick: i129,
}

#[derive(Copy, Drop, Serde, PartialEq, Debug)]
pub struct LauncherConfig {
    pub core: ContractAddress,
    pub positions: ContractAddress,
    pub strk: ContractAddress,
    pub fee_router: ContractAddress,
    pub burner: ContractAddress,
    pub token_class_hash: starknet::ClassHash,
    pub creation_fee: u256,
    pub protocol_bps: u16,
    pub paused: bool,
    pub tick_spacing: u128,
    pub total_supply: u256,
    pub min_fee_bps: u16,
    pub max_fee_bps: u16,
}

/// Pending keeper rotation (48h timelock). `ready_at == 0` means none.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct KeeperProposal {
    pub keeper: ContractAddress,
    pub ready_at: u64,
    pub expires_at: u64,
}

/// Pending per-call cap RAISE (48h timelock). `ready_at == 0` means none.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct CapProposal {
    pub amount: u256,
    pub ready_at: u64,
    pub expires_at: u64,
}

/// A pending reward-exclusion change. `ready_at == 0` means no proposal.
#[derive(Copy, Drop, Serde, PartialEq, Debug, starknet::Store)]
pub struct ExclusionProposal {
    pub excluded: bool,
    pub ready_at: u64,
    pub expires_at: u64,
}

/// Extra entry points of QubytPairLauncher (it also implements IQubytLauncher, with `launch`
/// disabled and `set_quote` reduced to blocking/unblocking a quote).
#[starknet::interface]
pub trait IQubytPairLauncher<TContractState> {
    fn launch_paired(
        ref self: TContractState,
        name: ByteArray,
        symbol: ByteArray,
        metadata_uri: ByteArray,
        quote_token: ContractAddress,
        fee_bps: u16,
        creator_bps: u16,
        holder_bps: u16,
        burn_bps: u16,
        dev_buy_amount: u256,
        dev_buy_min_tokens: u256,
        max_creation_fee: u256,
        min_start_tick: i129,
        max_start_tick: i129,
    ) -> ContractAddress;
    fn pair_quote(self: @TContractState, quote: ContractAddress) -> PairQuote;
    fn set_source(ref self: TContractState, launcher: ContractAddress, enabled: bool);
    fn sources(self: @TContractState) -> Array<ContractAddress>;
}

#[starknet::interface]
pub trait IQubytLauncher<TContractState> {
    fn launch(
        ref self: TContractState,
        name: ByteArray,
        symbol: ByteArray,
        metadata_uri: ByteArray,
        quote_token: ContractAddress,
        fee_bps: u16,
        creator_bps: u16,
        holder_bps: u16,
        burn_bps: u16,
        dev_buy_amount: u256,
        dev_buy_min_tokens: u256,
        max_creation_fee: u256,
    ) -> ContractAddress;
    fn collect_fees(ref self: TContractState, token: ContractAddress) -> (u256, u256);
    /// Permissionless: records/advances the graduation check for `token`. Returns graduated.
    fn poke_graduation(ref self: TContractState, token: ContractAddress) -> bool;
    fn graduation(self: @TContractState, token: ContractAddress) -> GradState;
    fn is_graduated(self: @TContractState, token: ContractAddress) -> bool;
    fn set_creator(ref self: TContractState, token: ContractAddress, new_creator: ContractAddress);
    // views
    fn get_launch(self: @TContractState, token: ContractAddress) -> LaunchInfo;
    fn get_pool_key(self: @TContractState, token: ContractAddress) -> PoolKey;
    fn launch_count(self: @TContractState) -> u64;
    fn launch_at(self: @TContractState, index: u64) -> ContractAddress;
    fn creation_fee(self: @TContractState) -> u256;
    fn protocol_bps(self: @TContractState) -> u16;
    fn config(self: @TContractState) -> LauncherConfig;
    fn quote_tokens(self: @TContractState) -> Array<ContractAddress>;
    fn quote_config(self: @TContractState, quote: ContractAddress) -> QuoteConfig;
    /// true for every quote ever allowlisted (enabled or not)
    fn is_quote_token(self: @TContractState, token: ContractAddress) -> bool;
    /// launched tokens burned by collect_fees (holder + burn parts of the token-side fees)
    fn total_burned_via_fees(self: @TContractState, token: ContractAddress) -> u256;
    /// Creator fees accrued to `account` for `token`: (quote side, token side).
    fn creator_fees_owed(
        self: @TContractState, token: ContractAddress, account: ContractAddress,
    ) -> (u256, u256);
    /// Pays `account` its accrued creator fees (anyone may trigger; funds only go to `account`).
    fn claim_creator_fees(
        ref self: TContractState, token: ContractAddress, account: ContractAddress,
    ) -> (u256, u256);
    // admin
    fn set_creation_fee(ref self: TContractState, fee: u256);
    fn set_protocol_bps(ref self: TContractState, bps: u16);
    fn set_fee_router(ref self: TContractState, fee_router: ContractAddress);
    /// Adds or updates an allowlisted quote. Disabling only blocks new launches.
    fn set_quote(
        ref self: TContractState,
        quote: ContractAddress,
        enabled: bool,
        decimals: u8,
        starting_tick: i129,
    );
    fn set_paused(ref self: TContractState, paused: bool);
    /// Reward exclusions are timelocked (audit round 2, M-1): the owner proposes, anyone executes
    /// after EXCLUSION_DELAY (48h) and before the proposal expires (EXCLUSION_DELAY + 7d), the
    /// owner can cancel. Holders see every exclusion 48h before it takes effect.
    fn propose_reward_exclusion(
        ref self: TContractState, token: ContractAddress, account: ContractAddress, excluded: bool,
    );
    fn execute_reward_exclusion(
        ref self: TContractState, token: ContractAddress, account: ContractAddress,
    );
    fn cancel_reward_exclusion(
        ref self: TContractState, token: ContractAddress, account: ContractAddress,
    );
    fn get_reward_exclusion_proposal(
        self: @TContractState, token: ContractAddress, account: ContractAddress,
    ) -> ExclusionProposal;
    fn is_protected_exclusion(
        self: @TContractState, token: ContractAddress, account: ContractAddress,
    ) -> bool;
}

// ---------------------------------------------------------------------------------------------
// QubytFeeRouter
// ---------------------------------------------------------------------------------------------

#[starknet::interface]
pub trait IQubytFeeRouter<TContractState> {
    fn distribute(ref self: TContractState, token: ContractAddress) -> (u256, u256);
    fn buyback_and_burn(
        ref self: TContractState, token_in: ContractAddress, amount_in: u256, min_qbyt_out: u256,
    ) -> u256;
    fn claim_token_rewards(ref self: TContractState, token: ContractAddress) -> u256;
    // views
    fn native_token(self: @TContractState) -> ContractAddress;
    fn treasury(self: @TContractState) -> ContractAddress;
    fn keeper(self: @TContractState) -> ContractAddress;
    fn launcher(self: @TContractState) -> ContractAddress;
    fn buyback_reserve(self: @TContractState, token: ContractAddress) -> u256;
    fn total_to_treasury(self: @TContractState, token: ContractAddress) -> u256;
    fn total_qbyt_burned(self: @TContractState) -> u256;
    fn total_buyback_spent(self: @TContractState, token: ContractAddress) -> u256;
    // admin
    fn set_treasury(ref self: TContractState, treasury: ContractAddress);
    /// Keeper rotation is timelocked: propose (owner) -> execute (anyone, after 48h, before
    /// expiry) / cancel (owner).
    fn propose_keeper(ref self: TContractState, keeper: ContractAddress);
    fn execute_keeper(ref self: TContractState);
    fn cancel_keeper(ref self: TContractState);
    fn pending_keeper(self: @TContractState) -> KeeperProposal;
    fn set_native_token(ref self: TContractState, token: ContractAddress);
    fn set_launcher(ref self: TContractState, launcher: ContractAddress);
    /// Per-call cap on the amount of STRK / an allowlisted quote fed into a buyback leg. Must be
    /// non-zero and <= the write-once ceiling. Lowering (or the first set) is instant; raising
    /// creates a 48h proposal executed with execute_max_buyback_per_call.
    fn set_max_buyback_per_call(ref self: TContractState, token: ContractAddress, max_amount: u256);
    fn execute_max_buyback_per_call(ref self: TContractState, token: ContractAddress);
    fn cancel_max_buyback_per_call(ref self: TContractState, token: ContractAddress);
    fn pending_max_buyback_per_call(self: @TContractState, token: ContractAddress) -> CapProposal;
    fn max_buyback_per_call(self: @TContractState, token: ContractAddress) -> u256;
    /// Write-once upper bound for a token's per-call cap (STRK or an allowlisted quote).
    fn set_cap_ceiling(ref self: TContractState, token: ContractAddress, ceiling: u256);
    fn cap_ceiling(self: @TContractState, token: ContractAddress) -> u256;
    /// Ekubo quote/STRK pool used to convert a non-STRK quote into STRK during buybacks.
    fn set_conversion_pool(ref self: TContractState, quote: ContractAddress, pool_key: PoolKey);
    /// Zeroed PoolKey when unset (buybacks of that quote are then disabled).
    fn conversion_pool(self: @TContractState, quote: ContractAddress) -> PoolKey;
    /// Recover tokens sent here by mistake. Never STRK, an allowlisted quote, the native token or
    /// a launched token.
    fn sweep(ref self: TContractState, token: ContractAddress, to: ContractAddress) -> u256;
}

// ---------------------------------------------------------------------------------------------
// QubytBurner: creator-chosen buyback & burn buckets (separate from protocol revenue)
// ---------------------------------------------------------------------------------------------

#[starknet::interface]
pub trait IQubytBurner<TContractState> {
    /// Launcher only: pulls `amount` of the launch's quote token into `token`'s burn bucket.
    fn deposit(ref self: TContractState, token: ContractAddress, amount: u256);
    /// Keeper only: buys `token` with `amount_in` of its quote through its own pool and burns it.
    fn buyback_and_burn(
        ref self: TContractState, token: ContractAddress, amount_in: u256, min_tokens_out: u256,
    ) -> u256;
    // views
    fn burn_bucket(self: @TContractState, token: ContractAddress) -> u256;
    fn total_burned_via_buyback(self: @TContractState, token: ContractAddress) -> u256;
    fn total_quote_spent(self: @TContractState, token: ContractAddress) -> u256;
    fn max_buyback_per_call(self: @TContractState, quote: ContractAddress) -> u256;
    fn cap_ceiling(self: @TContractState, quote: ContractAddress) -> u256;
    fn pending_max_buyback_per_call(self: @TContractState, quote: ContractAddress) -> CapProposal;
    fn keeper(self: @TContractState) -> ContractAddress;
    fn pending_keeper(self: @TContractState) -> KeeperProposal;
    fn launcher(self: @TContractState) -> ContractAddress;
    // admin (same timelock rules as the FeeRouter)
    fn propose_keeper(ref self: TContractState, keeper: ContractAddress);
    fn execute_keeper(ref self: TContractState);
    fn cancel_keeper(ref self: TContractState);
    fn set_cap_ceiling(ref self: TContractState, quote: ContractAddress, ceiling: u256);
    fn set_max_buyback_per_call(ref self: TContractState, quote: ContractAddress, max_amount: u256);
    fn execute_max_buyback_per_call(ref self: TContractState, quote: ContractAddress);
    fn cancel_max_buyback_per_call(ref self: TContractState, quote: ContractAddress);
    fn set_launcher(ref self: TContractState, launcher: ContractAddress);
}

/// Owner settings added with the 2026-12 launchers (kept apart from IQubytLauncher so older
/// launchers and everything reading them stay as they are).
#[starknet::interface]
pub trait IQubytLauncherSettings<TContractState> {
    /// Share of the creator side (creator + holders + burn buckets) added to the locked
    /// full-range liquidity after graduation, in bps. Applies to every coin of the launcher.
    fn set_grad_lp_bps(ref self: TContractState, bps: u16);
    fn grad_lp_bps(self: @TContractState) -> u16;
    /// Coin code used by future launches (live coins never change).
    fn set_token_class_hash(ref self: TContractState, class_hash: starknet::ClassHash);
}
