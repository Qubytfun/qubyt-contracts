use openzeppelin_interfaces::erc20::{
    IERC20Dispatcher, IERC20DispatcherTrait, IERC20MetadataDispatcherTrait,
};
use qubyt::interfaces::{IQubytTokenDispatcher, IQubytTokenDispatcherTrait};
use qubyt::math::{MIN_ELIGIBLE_SUPPLY, REWARD_DURATION, TOTAL_SUPPLY};
use qubyt::token::QubytToken::{MAX_WALLET_BPS, SNIPE_WINDOW};
use snforge_std::start_cheat_block_timestamp_global;
use starknet::{ContractAddress, get_block_timestamp};
use crate::utils::{
    E18, T0, addr, alice, approve_as, bal, bob, carol, creator, deploy_erc20, deploy_token, mallory,
    mint, prank,
};

fn launcher_addr() -> ContractAddress {
    addr('launcher')
}
fn pool_addr() -> ContractAddress {
    addr('pool')
}
fn depositor() -> ContractAddress {
    addr('depositor')
}

#[derive(Copy, Drop)]
struct T {
    strk: ContractAddress,
    token: ContractAddress,
}

#[generate_trait]
impl TImpl of TTrait {
    fn q(self: @T) -> IQubytTokenDispatcher {
        IQubytTokenDispatcher { contract_address: *self.token }
    }
    fn e(self: @T) -> IERC20Dispatcher {
        IERC20Dispatcher { contract_address: *self.token }
    }
}

fn setup() -> T {
    start_cheat_block_timestamp_global(T0);
    let strk = deploy_erc20('strk');
    let token = deploy_token(launcher_addr(), strk, TOTAL_SUPPLY, 'tok');
    // launcher excludes the pool (like Core/Positions in production)
    prank(token, launcher_addr());
    IQubytTokenDispatcher { contract_address: token }.set_excluded(pool_addr(), true);
    T { strk, token }
}

fn send(t: @T, from: ContractAddress, to: ContractAddress, amount: u256) {
    prank(*t.token, from);
    t.e().transfer(to, amount);
}

/// Deposit and let the whole stream elapse.
fn deposit(t: @T, amount: u256) {
    deposit_only(t, amount);
    advance(REWARD_DURATION);
}

fn deposit_only(t: @T, amount: u256) {
    mint(*t.strk, depositor(), amount);
    approve_as(depositor(), *t.strk, *t.token, amount);
    prank(*t.token, depositor());
    t.q().deposit_rewards(amount);
}

fn advance(secs: u64) {
    start_cheat_block_timestamp_global(get_block_timestamp() + secs);
}

/// stream remainder (< REWARD_DURATION wei) is carried, plus per-update rounding
const TOL: u256 = 200_000;

/// sum of claimables + pending must be covered by the STRK held by the token
fn assert_solvent(t: @T, holders: Span<ContractAddress>) {
    let mut sum = t.q().pending_rewards() + t.q().rewards_remaining();
    for h in holders {
        sum += t.q().claimable(*h);
    }
    assert(sum <= bal(*t.strk, *t.token), 'INSOLVENT');
}

fn approx(a: u256, b: u256, tol: u256) -> bool {
    if a > b {
        a - b <= tol
    } else {
        b - a <= tol
    }
}

#[test]
fn test_constructor_state() {
    let t = setup();
    assert(t.e().total_supply() == TOTAL_SUPPLY, 'supply');
    assert(t.e().balance_of(launcher_addr()) == TOTAL_SUPPLY, 'minted to launcher');
    assert(t.q().is_excluded(launcher_addr()), 'launcher excluded');
    assert(t.q().is_excluded(t.token), 'self excluded');
    assert(t.q().is_excluded(addr(0xdead)), 'dead excluded');
    assert(t.q().is_excluded(addr(0)), 'zero excluded');
    assert(t.q().is_excluded(pool_addr()), 'pool excluded');
    assert(!t.q().is_excluded(alice()), 'alice eligible');
    assert(t.q().eligible_supply() == 0, 'no eligible');
    assert(t.q().excluded_supply() == TOTAL_SUPPLY, 'all excluded');
    assert(t.q().creator() == creator(), 'creator');
    assert(t.q().launcher() == launcher_addr(), 'launcher');
    assert(t.q().reward_token() == t.strk, 'reward token');
    assert(t.q().metadata_uri() == "ipfs://meta", 'uri');
    assert(
        openzeppelin_interfaces::erc20::IERC20MetadataDispatcher { contract_address: t.token }
            .decimals() == 18,
        'decimals',
    );
}

#[test]
fn test_pro_rata_rewards_and_claim() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    send(@t, launcher_addr(), bob(), 300 * E18);
    assert(t.q().eligible_supply() == 400 * E18, 'eligible');
    deposit(@t, 1000 * E18);
    assert(approx(t.q().claimable(alice()), 250 * E18, TOL), 'alice 250');
    assert(approx(t.q().claimable(bob()), 750 * E18, TOL), 'bob 750');
    assert(t.q().claimable(launcher_addr()) == 0, 'launcher none');

    // no transfer tax: exact amounts move
    send(@t, alice(), carol(), 50 * E18);
    assert(t.e().balance_of(carol()) == 50 * E18, 'no tax');
    // alice keeps what she earned before the transfer
    assert(approx(t.q().claimable(alice()), 250 * E18, TOL), 'alice kept');
    assert(t.q().claimable(carol()) == 0, 'carol none yet');

    deposit(@t, 400 * E18);
    // shares now alice 50, bob 300, carol 50 of 400
    assert(approx(t.q().claimable(alice()), 300 * E18, TOL), 'alice 300');
    assert(approx(t.q().claimable(bob()), 1050 * E18, TOL), 'bob 1050');
    assert(approx(t.q().claimable(carol()), 50 * E18, TOL), 'carol 50');
    assert_solvent(@t, array![alice(), bob(), carol()].span());

    prank(t.token, alice());
    let got = t.q().claim_rewards();
    assert(approx(got, 300 * E18, TOL), 'claimed');
    assert(bal(t.strk, alice()) == got, 'strk received');
    assert(t.q().claimable(alice()) == 0, 'reset');
    // second claim is a no-op
    assert(t.q().claim_rewards() == 0, 'double claim');
    assert_solvent(@t, array![alice(), bob(), carol()].span());
    assert(t.q().total_rewards_distributed() <= 1400 * E18, 'total');
    assert(t.q().total_rewards_distributed() >= 1400 * E18 - TOL, 'total2');
}

#[test]
fn test_transfer_to_and_from_excluded() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    // alice sells into the pool (excluded): eligible supply drops
    send(@t, alice(), pool_addr(), 40 * E18);
    assert(t.q().eligible_supply() == 60 * E18, 'eligible after sell');
    // pool sends to bob (a buy)
    send(@t, pool_addr(), bob(), 20 * E18);
    assert(t.q().eligible_supply() == 80 * E18, 'eligible after buy');
    deposit(@t, 80 * E18);
    assert(approx(t.q().claimable(alice()), 60 * E18, TOL), 'alice');
    assert(approx(t.q().claimable(bob()), 20 * E18, TOL), 'bob');
    assert(t.q().claimable(pool_addr()) == 0, 'pool earns nothing');
    assert(
        t.q().excluded_supply() + t.q().eligible_supply() == t.e().total_supply(), 'supply split',
    );
}

#[test]
fn test_set_excluded_freezes_and_resumes() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    send(@t, launcher_addr(), bob(), 100 * E18);
    deposit(@t, 200 * E18);
    prank(t.token, launcher_addr());
    t.q().set_excluded(bob(), true);
    assert(t.q().eligible_supply() == 100 * E18, 'eligible');
    assert(approx(t.q().claimable(bob()), 100 * E18, TOL), 'bob kept earned');
    deposit(@t, 100 * E18);
    assert(approx(t.q().claimable(alice()), 200 * E18, TOL), 'alice all new');
    assert(approx(t.q().claimable(bob()), 100 * E18, TOL), 'bob frozen');
    // re-include: earns only from now on
    prank(t.token, launcher_addr());
    t.q().set_excluded(bob(), false);
    assert(t.q().eligible_supply() == 200 * E18, 'eligible back');
    deposit(@t, 200 * E18);
    assert(approx(t.q().claimable(bob()), 200 * E18, TOL), 'bob resumed');
    assert(approx(t.q().claimable(alice()), 300 * E18, TOL), 'alice');
    assert_solvent(@t, array![alice(), bob()].span());
    // excluded account can still claim what it earned before exclusion
    prank(t.token, launcher_addr());
    t.q().set_excluded(bob(), true);
    prank(t.token, bob());
    let got = t.q().claim_rewards();
    assert(approx(got, 200 * E18, TOL), 'bob claim while excluded');
}

#[test]
fn test_carry_when_no_eligible_supply() {
    let t = setup();
    deposit(@t, 500 * E18);
    assert(t.q().pending_rewards() == 500 * E18, 'carried');
    assert(t.q().total_rewards_distributed() == 0, 'none distributed');
    // dust eligible supply below threshold still carries
    send(@t, launcher_addr(), alice(), MIN_ELIGIBLE_SUPPLY - 1);
    deposit(@t, 100 * E18);
    assert(t.q().pending_rewards() == 600 * E18, 'still carried');
    // once eligible, a zero-amount deposit flushes
    send(@t, launcher_addr(), bob(), 99 * E18);
    prank(t.token, depositor());
    t.q().deposit_rewards(0);
    advance(REWARD_DURATION);
    assert(t.q().pending_rewards() <= TOL, 'flushed');
    let total = t.q().claimable(alice()) + t.q().claimable(bob());
    assert(approx(total, 600 * E18, TOL), 'all distributed');
    assert_solvent(@t, array![alice(), bob()].span());
}

#[test]
fn test_burn_reduces_supply_and_rewards_math() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    send(@t, launcher_addr(), bob(), 100 * E18);
    prank(t.token, alice());
    t.q().burn(50 * E18);
    assert(t.e().total_supply() == TOTAL_SUPPLY - 50 * E18, 'supply');
    assert(t.q().eligible_supply() == 150 * E18, 'eligible');
    // launcher (excluded) burns too
    prank(t.token, launcher_addr());
    t.q().burn(1000 * E18);
    assert(t.q().eligible_supply() == 150 * E18, 'eligible unchanged');
    deposit(@t, 150 * E18);
    assert(approx(t.q().claimable(alice()), 50 * E18, TOL), 'alice');
    assert(approx(t.q().claimable(bob()), 100 * E18, TOL), 'bob');
}

#[test]
fn test_self_transfer_no_double_count() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    deposit(@t, 100 * E18);
    send(@t, alice(), alice(), 10 * E18);
    send(@t, alice(), alice(), 10 * E18);
    assert(approx(t.q().claimable(alice()), 100 * E18, TOL), 'no double count');
    assert_solvent(@t, array![alice()].span());
}

#[test]
fn test_transfer_from_settles() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    deposit(@t, 100 * E18);
    prank(t.token, alice());
    t.e().approve(bob(), 100 * E18);
    prank(t.token, bob());
    t.e().transfer_from(alice(), carol(), 100 * E18);
    assert(approx(t.q().claimable(alice()), 100 * E18, TOL), 'alice kept');
    assert(t.q().claimable(carol()) == 0, 'carol new');
}

#[test]
#[should_panic(expected: ('ONLY_LAUNCHER', 'ENTRYPOINT_FAILED'))]
fn test_set_excluded_only_launcher() {
    let t = setup();
    prank(t.token, mallory());
    t.q().set_excluded(alice(), true);
}

#[test]
#[should_panic(expected: ('ONLY_LAUNCHER', 'ENTRYPOINT_FAILED'))]
fn test_set_creator_only_launcher() {
    let t = setup();
    prank(t.token, creator());
    t.q().set_creator(mallory());
}

#[test]
#[should_panic(expected: ('ZERO_ADDRESS', 'ENTRYPOINT_FAILED'))]
fn test_set_excluded_zero_rejected() {
    let t = setup();
    prank(t.token, launcher_addr());
    t.q().set_excluded(addr(0), false);
}

#[test]
fn test_set_creator_by_launcher() {
    let t = setup();
    prank(t.token, launcher_addr());
    t.q().set_creator(bob());
    assert(t.q().creator() == bob(), 'creator');
}

#[test]
#[should_panic(expected: ('ERC20: insufficient balance', 'ENTRYPOINT_FAILED'))]
fn test_burn_more_than_balance() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 1 * E18);
    prank(t.token, alice());
    t.q().burn(2 * E18);
}

// ---------------------------------------------------------------------------------------------
// Streaming (audit HIGH-1 fix)
// ---------------------------------------------------------------------------------------------

#[test]
fn test_stream_is_linear_and_views() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    send(@t, launcher_addr(), bob(), 300 * E18);
    deposit_only(@t, 864 * E18); // 0.01 STRK / s
    assert(t.q().reward_rate() == 864 * E18 / 86400, 'rate');
    assert(t.q().period_finish() == T0 + REWARD_DURATION, 'finish');
    assert(t.q().claimable(alice()) == 0 && t.q().claimable(bob()) == 0, 'nothing at t0');
    advance(REWARD_DURATION / 2);
    assert(approx(t.q().claimable(alice()), 108 * E18, TOL), 'alice half');
    assert(approx(t.q().claimable(bob()), 324 * E18, TOL), 'bob half');
    assert(approx(t.q().rewards_remaining(), 432 * E18, TOL), 'remaining');
    assert_solvent(@t, array![alice(), bob()].span());
    advance(REWARD_DURATION); // past the end: no more emission
    assert(approx(t.q().claimable(alice()), 216 * E18, TOL), 'alice full');
    assert(t.q().rewards_remaining() == 0, 'done');
    assert(t.q().total_rewards_deposited() == 864 * E18, 'deposited');
}

#[test]
fn test_jit_holder_gets_nothing_in_same_block() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    deposit_only(@t, 1000 * E18);
    // attacker becomes the dominant holder and claims in the same block as the deposit
    send(@t, launcher_addr(), mallory(), 900 * E18);
    prank(t.token, mallory());
    assert(t.q().claim_rewards() == 0, 'jit gets zero');
    // one second later the attacker earns one second of the stream, nothing more
    advance(1);
    let one_sec = t.q().claimable(mallory());
    assert(one_sec <= 1000 * E18 * 9 / 10 / 86400 + 1, 'one second only');
    send(@t, mallory(), launcher_addr(), 900 * E18); // exits
    advance(REWARD_DURATION);
    // alice, who stayed, gets the rest of the day's stream
    assert(t.q().claimable(alice()) > 999 * E18, 'holder gets stream');
    assert_solvent(@t, array![alice(), mallory()].span());
}

#[test]
fn test_new_deposit_folds_unstreamed_remainder() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    deposit_only(@t, 864 * E18);
    advance(REWARD_DURATION / 2);
    deposit_only(@t, 864 * E18);
    let now = get_block_timestamp();
    // 864 new vs 432 still streaming: the end moves out by 24h * 864/1296 = 16h from now, and
    // all 1296 streams until then (round 2 L-1 rule)
    assert(t.q().period_finish() == now + 57600, 'proportional finish');
    assert(approx(t.q().reward_rate() * 57600, 1296 * E18, 57600), 'folded rate');
    advance(REWARD_DURATION);
    assert(approx(t.q().claimable(alice()), 1728 * E18, TOL), 'all streamed');
    assert_solvent(@t, array![alice()].span());
}

#[test]
fn test_zero_deposit_does_not_stretch_stream() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    deposit_only(@t, 864 * E18);
    advance(3600);
    let finish = t.q().period_finish();
    let rate = t.q().reward_rate();
    prank(t.token, mallory());
    t.q().deposit_rewards(0);
    assert(t.q().period_finish() == finish && t.q().reward_rate() == rate, 'not stretched');
}

#[test]
fn test_stream_carried_while_no_eligible_supply() {
    let t = setup();
    deposit_only(@t, 864 * E18);
    advance(REWARD_DURATION / 2);
    // nobody eligible for the first half: it is carried, not lost
    assert(approx(t.q().pending_rewards(), 432 * E18, TOL), 'carried half');
    send(@t, launcher_addr(), alice(), 100 * E18);
    advance(REWARD_DURATION);
    assert(approx(t.q().claimable(alice()), 432 * E18, TOL), 'alice second half');
    // re-stream the carried half
    prank(t.token, depositor());
    t.q().deposit_rewards(0);
    advance(REWARD_DURATION);
    assert(approx(t.q().claimable(alice()), 864 * E18, 2 * TOL), 'alice everything');
    assert_solvent(@t, array![alice()].span());
}

#[test]
fn test_solvency_under_mixed_activity() {
    let t = setup();
    advance(SNIPE_WINDOW); // big transfers below; the max-wallet window has its own tests
    let holders = array![alice(), bob(), carol(), mallory()].span();
    send(@t, launcher_addr(), alice(), 123_456_789 * E18);
    deposit_only(@t, 777 * E18 + 13);
    advance(1001);
    send(@t, launcher_addr(), bob(), 7);
    send(@t, alice(), carol(), 3 * E18 + 1);
    assert_solvent(@t, holders);
    advance(40_000);
    deposit_only(@t, 5);
    send(@t, carol(), mallory(), E18);
    prank(t.token, bob());
    t.q().claim_rewards();
    assert_solvent(@t, holders);
    advance(90_000);
    prank(t.token, alice());
    t.q().claim_rewards();
    prank(t.token, carol());
    t.q().claim_rewards();
    prank(t.token, mallory());
    t.q().claim_rewards();
    assert_solvent(@t, holders);
    assert(bal(t.strk, t.token) >= t.q().pending_rewards() + t.q().rewards_remaining(), 'left');
}

#[test]
#[should_panic(expected: ('PROTECTED_EXCLUSION', 'ENTRYPOINT_FAILED'))]
fn test_cannot_include_token_itself() {
    let t = setup();
    prank(t.token, launcher_addr());
    t.q().set_excluded(t.token, false);
}

#[test]
#[should_panic(expected: ('PROTECTED_EXCLUSION', 'ENTRYPOINT_FAILED'))]
fn test_cannot_include_dead() {
    let t = setup();
    prank(t.token, launcher_addr());
    t.q().set_excluded(addr(0xdead), false);
}

#[test]
#[should_panic(expected: ('PROTECTED_EXCLUSION', 'ENTRYPOINT_FAILED'))]
fn test_cannot_include_launcher() {
    let t = setup();
    prank(t.token, launcher_addr());
    t.q().set_excluded(launcher_addr(), false);
}

// ---------------------------------------------------------------------------------------------
// Audit round 2 (L-1): zero / dust deposits can't delay payouts; new money can't be JIT-paid
// ---------------------------------------------------------------------------------------------

/// Regression for the round-2 L-1 PoC: a stranger "restarting" every 10 minutes for 24h with
/// deposit_rewards(0) (or 1 wei) no longer delays the sole holder.
#[test]
fn test_audit2_l1_restart_spam_does_not_delay() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    deposit_only(@t, 100 * E18);
    assert(t.q().pending_rewards() > 0, 'remainder carried');
    let finish0 = t.q().period_finish();
    let mut i: u32 = 0;
    while i < 144 {
        advance(600);
        prank(t.token, mallory());
        t.q().deposit_rewards(0);
        if i % 2 == 0 {
            // dust variant: 1 wei
            mint(t.strk, mallory(), 1);
            approve_as(mallory(), t.strk, t.token, 1);
            prank(t.token, mallory());
            t.q().deposit_rewards(1);
        }
        i += 1;
    }
    // 1-wei deposits move the end by at most 24h * 1 / remaining ~ 0 s
    assert(t.q().period_finish() <= finish0 + 1, 'not stretched');
    assert(get_block_timestamp() >= finish0, 'at 24h');
    let got = t.q().claimable(alice());
    assert(got >= 99 * E18, '>= 99% paid by 24h');
    assert_solvent(@t, array![alice()].span());
}

#[test]
fn test_zero_deposit_restreams_carry_only_when_idle() {
    let t = setup();
    deposit_only(@t, 864 * E18); // nobody eligible: everything streams into carry
    advance(REWARD_DURATION);
    send(@t, launcher_addr(), alice(), 100 * E18);
    let carried = t.q().pending_rewards();
    assert(approx(carried, 864 * E18, TOL), 'carried');
    prank(t.token, mallory());
    t.q().deposit_rewards(0); // idle + carry >= MIN_RESTREAM => restream over 24h
    assert(t.q().period_finish() == get_block_timestamp() + REWARD_DURATION, 'restarted');
    advance(REWARD_DURATION);
    assert(approx(t.q().claimable(alice()), 864 * E18, TOL), 'delivered');
}

/// JIT property: a large deposit made when the old stream is about to end still streams over
/// ~24h, so a holder who only holds for a block gets ~nothing.
#[test]
fn test_large_deposit_near_stream_end_streams_full_day() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    deposit_only(@t, 10 * E18);
    advance(REWARD_DURATION - 60); // old stream almost done
    deposit_only(@t, 1000 * E18);
    let now = get_block_timestamp();
    let finish = t.q().period_finish();
    // 1000 vs ~0.007 remaining: ~the full 24h
    assert(finish >= now + REWARD_DURATION - 1, 'full day');
    // a holder that appears now and leaves after 1 block earns ~1/86400 of the stream
    send(@t, launcher_addr(), mallory(), 900 * E18);
    advance(1);
    send(@t, mallory(), launcher_addr(), 900 * E18);
    assert(t.q().claimable(mallory()) < 1000 * E18 / 86400, 'no jit');
}

/// A deposit equal to what is still streaming extends the end to max(old, now + 12h).
#[test]
fn test_proportional_extension() {
    let t = setup();
    send(@t, launcher_addr(), alice(), 100 * E18);
    deposit_only(@t, 864 * E18);
    advance(REWARD_DURATION / 4); // 648 remaining, old finish = now + 18h
    let old_finish = t.q().period_finish();
    deposit_only(@t, 648 * E18); // now + 24h * 1/2 = now + 12h < old finish
    assert(t.q().period_finish() == old_finish, 'kept old finish');
    deposit_only(@t, 10_000 * E18); // dominates: ~ now + 22.6h > old finish
    let now = get_block_timestamp();
    assert(t.q().period_finish() > old_finish, 'extended');
    assert(t.q().period_finish() <= now + REWARD_DURATION, 'at most 24h');
    advance(REWARD_DURATION);
    assert(approx(t.q().claimable(alice()), (864 + 648 + 10_000) * E18, 2 * TOL), 'all paid');
    assert_solvent(@t, array![alice()].span());
}


/// Audit round 2 fuzz-style solvency tests (kept from the auditor's PoC file).
// -----------------------------------------------------------------------------------------------
// Anti-snipe max wallet (first SNIPE_WINDOW seconds)
// -----------------------------------------------------------------------------------------------

#[test]
fn test_max_wallet_window_bounds() {
    let t = setup();
    let cap = TOTAL_SUPPLY * MAX_WALLET_BPS / 10000;
    // excluded sender (launcher) -> normal wallet: exactly the cap is fine
    send(@t, launcher_addr(), alice(), cap);
    // excluded recipients are never capped (pool / launcher)
    send(@t, launcher_addr(), pool_addr(), cap * 5);
    // the creator is exempt
    send(@t, launcher_addr(), creator(), cap * 2);
    // sending to yourself is not a "receive"
    send(@t, alice(), alice(), cap);
    // at the window end the cap is gone
    start_cheat_block_timestamp_global(T0 + SNIPE_WINDOW);
    send(@t, launcher_addr(), alice(), cap);
    assert(bal(t.token, alice()) == cap * 2, 'no cap after window');
}

#[test]
#[should_panic(expected: 'MAX_WALLET')]
fn test_max_wallet_over_cap_reverts() {
    let t = setup();
    let cap = TOTAL_SUPPLY * MAX_WALLET_BPS / 10000;
    start_cheat_block_timestamp_global(T0 + SNIPE_WINDOW - 1);
    send(@t, launcher_addr(), alice(), cap + 1);
}

mod audit2_fuzz {
    use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use qubyt::interfaces::{IQubytTokenDispatcher, IQubytTokenDispatcherTrait};
    use qubyt::math::{MIN_ELIGIBLE_SUPPLY, REWARD_DURATION, TOTAL_SUPPLY};
    use qubyt::token::QubytToken::SNIPE_WINDOW;
    use snforge_std::start_cheat_block_timestamp_global;
    use starknet::{ContractAddress, get_block_timestamp};
    use crate::utils::{
        E18, T0, addr, alice, approve_as, bal, bob, carol, deploy_erc20, deploy_token, mallory,
        mint, prank,
    };

    fn q(t: ContractAddress) -> IQubytTokenDispatcher {
        IQubytTokenDispatcher { contract_address: t }
    }
    fn e(t: ContractAddress) -> IERC20Dispatcher {
        IERC20Dispatcher { contract_address: t }
    }
    fn launcher_addr() -> ContractAddress {
        addr('launcher')
    }
    fn pool_addr() -> ContractAddress {
        addr('pool')
    }
    fn depositor() -> ContractAddress {
        addr('depositor')
    }
    fn warp(secs: u64) {
        start_cheat_block_timestamp_global(get_block_timestamp() + secs);
    }
    fn send(token: ContractAddress, from: ContractAddress, to: ContractAddress, amount: u256) {
        prank(token, from);
        e(token).transfer(to, amount);
    }
    fn deposit_as(
        strk: ContractAddress, token: ContractAddress, who: ContractAddress, amount: u256,
    ) {
        if amount > 0 {
            mint(strk, who, amount);
            approve_as(who, strk, token, amount);
        }
        prank(token, who);
        q(token).deposit_rewards(amount);
    }
    fn token_setup() -> (ContractAddress, ContractAddress) {
        start_cheat_block_timestamp_global(T0);
        let strk = deploy_erc20('strk');
        let token = deploy_token(launcher_addr(), strk, TOTAL_SUPPLY, 'tok');
        prank(token, launcher_addr());
        q(token).set_excluded(pool_addr(), true);
        // these sequences are about rewards, not the launch-time max-wallet window
        start_cheat_block_timestamp_global(T0 + SNIPE_WINDOW);
        (strk, token)
    }
    // =============================================================================================
    // Fuzz: streaming solvency. Random sequences of deposit (incl. 0 / dust), transfer (incl.
    // to/from the excluded pool and around MIN_ELIGIBLE_SUPPLY), claim, burn, exclusion toggle and
    // time warp. After every step:
    //   sum(claimable) + pending_rewards + rewards_remaining <= STRK balance of the token
    //   eligible_supply == sum of balances of non-excluded holders
    // At the end everybody claims; the STRK left must still cover pending + remaining, and the
    // stranded rounding dust must be tiny.
    // =============================================================================================

    fn rnd(seed: u64, i: u32, salt: felt252) -> u256 {
        let h = core::poseidon::poseidon_hash_span(array![seed.into(), i.into(), salt].span());
        h.into()
    }

    fn holder(k: u256) -> ContractAddress {
        let k: u32 = (k % 6).try_into().unwrap();
        if k == 0 {
            alice()
        } else if k == 1 {
            bob()
        } else if k == 2 {
            carol()
        } else if k == 3 {
            mallory()
        } else if k == 4 {
            pool_addr()
        } else {
            launcher_addr()
        }
    }

    fn all_holders() -> Span<ContractAddress> {
        array![alice(), bob(), carol(), mallory(), pool_addr(), launcher_addr()].span()
    }

    fn check(strk: ContractAddress, token: ContractAddress) {
        let mut sum = q(token).pending_rewards() + q(token).rewards_remaining();
        let mut eligible: u256 = 0;
        for h in all_holders() {
            sum += q(token).claimable(*h);
            if !q(token).is_excluded(*h) {
                eligible += bal(token, *h);
            }
        }
        assert(sum <= bal(strk, token), 'INSOLVENT');
        assert(eligible == q(token).eligible_supply(), 'ELIGIBLE_MISMATCH');
    }

    fn pick_amount(r: u256, balance: u256) -> u256 {
        let mode = r % 5;
        let x = r / 5;
        if balance == 0 {
            return 0;
        }
        let a = if mode == 0 {
            balance
        } else if mode == 1 {
            x % (balance + 1)
        } else if mode == 2 {
            x % (2 * MIN_ELIGIBLE_SUPPLY)
        } else if mode == 3 {
            x % 1000
        } else {
            x % (balance / 1000 + 1)
        };
        if a > balance {
            balance
        } else {
            a
        }
    }

    fn run_sequence(seed: u64, steps: u32) -> u256 {
        let (strk, token) = token_setup();
        // pool holds most of the supply (excluded), launcher keeps the rest (excluded)
        send(token, launcher_addr(), pool_addr(), 900_000_000 * E18);
        let mut i: u32 = 0;
        while i < steps {
            let r = rnd(seed, i, 'op');
            let op = r % 9;
            let r2 = rnd(seed, i, 'a');
            let r3 = rnd(seed, i, 'b');
            if op == 0 || op == 1 {
                // deposit: 0, 1 wei, dust, or real amounts
                let m = r2 % 4;
                let amt = if m == 0 {
                    0
                } else if m == 1 {
                    r3 % 100
                } else if m == 2 {
                    r3 % 200_000
                } else {
                    r3 % (10_000 * E18)
                };
                deposit_as(strk, token, depositor(), amt);
            } else if op == 2 || op == 3 {
                let from = holder(r2);
                let to = holder(r2 / 7);
                let amt = pick_amount(r3, bal(token, from));
                send(token, from, to, amt);
            } else if op == 4 {
                let who = holder(r2);
                prank(token, who);
                q(token).claim_rewards();
            } else if op == 5 || op == 6 {
                let m = r2 % 4;
                let dt: u64 = if m == 0 {
                    0
                } else if m == 1 {
                    1
                } else if m == 2 {
                    (r3 % 3600).try_into().unwrap()
                } else {
                    (r3 % 200_000).try_into().unwrap()
                };
                warp(dt);
            } else if op == 7 {
                // toggle exclusion of a non-protected holder (users + pool)
                let who = holder(r2 % 5);
                let ex = q(token).is_excluded(who);
                prank(token, launcher_addr());
                q(token).set_excluded(who, !ex);
            } else {
                let who = holder(r2);
                let amt = pick_amount(r3, bal(token, who));
                prank(token, who);
                q(token).burn(amt);
            }
            check(strk, token);
            i += 1;
        }
        // drain: let everything stream, flush carry, stream again, everybody claims
        warp(2 * REWARD_DURATION);
        // make sure someone is eligible so the carry can be flushed
        if q(token).is_excluded(alice()) {
            prank(token, launcher_addr());
            q(token).set_excluded(alice(), false);
        }
        let pb = bal(token, pool_addr());
        send(token, pool_addr(), alice(), if pb < 10 * E18 {
            pb
        } else {
            10 * E18
        });
        prank(token, depositor());
        q(token).deposit_rewards(0);
        warp(2 * REWARD_DURATION);
        for h in all_holders() {
            prank(token, *h);
            q(token).claim_rewards();
        }
        check(strk, token);
        let left = bal(strk, token);
        let owed = q(token).pending_rewards() + q(token).rewards_remaining();
        assert(left >= owed, 'END_INSOLVENT');
        // stranded dust: floors in per-account accrual (<= a few wei per settle)
        assert(left - owed <= 1_000_000, 'DUST_TOO_LARGE');
        // total STRK actually paid out to holders (non-vacuity check)
        let mut paid: u256 = 0;
        for h in all_holders() {
            paid += bal(strk, *h);
        }
        paid
    }

    #[test]
    #[fuzzer(runs: 300, seed: 20261204)]
    fn fuzz_streaming_solvency(seed: u64) {
        run_sequence(seed, 60);
    }

    /// Deterministic long sequence (fixed seed) to cover many restarts in one run.
    #[test]
    fn audit2_long_sequence_solvency() {
        let paid = run_sequence(0xC0FFEE, 400);
        assert(paid > 1000 * E18, 'sequence paid real rewards');
    }
}
