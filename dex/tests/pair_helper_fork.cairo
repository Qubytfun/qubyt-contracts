//! Mainnet fork check for QubytDexPairHelper against the REAL Qubyt DEX launcher v2, its pegger v2
//! and the REAL any-pair launcher. Nothing is broadcast.
//! Run: snforge test pair_helper --features testing --include-ignored
use openzeppelin_interfaces::access::ownable::{
    IOwnableTwoStepDispatcher, IOwnableTwoStepDispatcherTrait,
};
use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt::ekubo::I129Trait;
use qubyt_dex::launcher::{IQubytDexLauncherDispatcher, IQubytDexLauncherDispatcherTrait};
use qubyt_dex::pair_helper::{
    IQubytDexPairHelperDispatcher, IQubytDexPairHelperDispatcherTrait, mcap_for_tick,
};
use qubyt_dex::pegger::{IQubytDexPeggerDispatcher, IQubytDexPeggerDispatcherTrait};
use snforge_std::{CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare};
use starknet::ContractAddress;
use starknet::account::Call;

const E18: u256 = 1_000_000_000_000_000_000;

fn addr(x: felt252) -> ContractAddress {
    x.try_into().unwrap()
}
fn treasury() -> ContractAddress {
    addr(0x036a389f20e8156d6062f05f5eb4fb883b5459f6aea833aa3c63ded546869204)
}
fn launcher_v2() -> ContractAddress {
    addr(0x05210ce26c6e33ec183d94eff53358f797d1e743ced8d7cedfecf311e229cefd)
}
fn pegger_v2() -> ContractAddress {
    addr(0x02315985ad0851bd783f081ea40b9c6fcfd3433c310d11f3c54cb0a9d435ddd8)
}
fn any_pair() -> ContractAddress {
    addr(0x05c2617dd49979aaaa1d308d59a3dec6a6c33876b183910c37bd77da8fd6c27b)
}
fn strk() -> ContractAddress {
    addr(0x04718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d)
}
fn qbyt() -> ContractAddress {
    addr(0x044e0672fd5e50de73696693d3d9eebf3a06490d8b0012b6f0203c0d5325eccc)
}
// a Qubyt coin worth more than ~$4k (negative start tick) and one worth less (positive)
fn myhomo() -> ContractAddress {
    addr(0x0652025341bbc9dfd0311b4deea74b0c8f0cfb9c0dfc50216a16b708be618787)
}
fn opcat() -> ContractAddress {
    addr(0x03775fdd53071e94eaaebecfd254a8bdfae31855c70446ddf77bf1b240a73369)
}

#[test]
fn tick_math() {
    // tick 0: 1 quote wei per token wei -> 1e27
    assert(mcap_for_tick(I129Trait::new(0, false)) == 1_000_000_000 * E18, 'zero');
    // +/-693147 ticks = x2 / x0.5 (ln 2 / ln 1.000001)
    let up = mcap_for_tick(I129Trait::new(693147, false));
    let down = mcap_for_tick(I129Trait::new(693147, true));
    assert(up > 1_999_990_000 * E18 && up < 2_000_010_000 * E18, 'x2');
    assert(down > 499_997_000 * E18 && down < 500_003_000 * E18, 'x0.5');
    // out of range -> 0
    assert(mcap_for_tick(I129Trait::new(88722884, false)) == 0, 'range');
}

fn handover() -> IQubytDexPairHelperDispatcher {
    let c = array![treasury().into(), pegger_v2().into(), any_pair().into(), 125, 1725,];
    let (ha, _) = declare("QubytDexPairHelper").unwrap().contract_class().deploy(@c).unwrap();
    let h = IQubytDexPairHelperDispatcher { contract_address: ha };
    assert(h.launcher() == launcher_v2(), 'launcher read');
    // what the treasury signs: pegger.transfer_ownership(helper),
    // helper.execute([pegger.accept_ownership()])
    cheat_caller_address(pegger_v2(), treasury(), CheatSpan::TargetCalls(1));
    IOwnableTwoStepDispatcher { contract_address: pegger_v2() }.transfer_ownership(ha);
    cheat_caller_address(ha, treasury(), CheatSpan::TargetCalls(1));
    h
        .execute(
            array![
                Call {
                    to: pegger_v2(),
                    selector: selector!("accept_ownership"),
                    calldata: array![].span(),
                },
            ],
        );
    assert(IOwnableTwoStepDispatcher { contract_address: pegger_v2() }.owner() == ha, 'handover');
    h
}

#[test]
#[ignore]
#[fork("MAINNET_LATEST")]
fn mainnet_prepare_and_launch() {
    let h = handover();
    let l = IQubytDexLauncherDispatcher { contract_address: launcher_v2() };

    // owner-set pairs are left alone
    let pq = h.preview(qbyt());
    assert(pq.owner_pair, 'qbyt is owner pair');
    let ps = h.preview(strk());
    assert(ps.owner_pair, 'strk is owner pair');

    // a coin worth more than ~$4k and one worth less
    for coin in array![myhomo(), opcat()] {
        let p = h.preview(coin);
        println!(
            "preview eligible {} start {} grad {}",
            p.eligible,
            p.virtual_quote / E18,
            p.grad_mcap / E18
        );
        assert(p.eligible && !p.owner_pair, 'eligible');
        let (v, g) = h.prepare(coin);
        let cfg = l.quote_config(coin);
        assert(cfg.enabled && cfg.virtual_quote == v && cfg.grad_mcap == g, 'set');
        assert(h.is_managed(coin), 'managed');
        // re-preparing a managed coin is fine (re-priced)
        h.prepare(coin);

        // launch against it like a creator would: approve the STRK creation fee, launch, no dev buy
        let fee = l.config().creation_fee;
        cheat_caller_address(strk(), treasury(), CheatSpan::TargetCalls(1));
        IERC20Dispatcher { contract_address: strk() }.approve(launcher_v2(), fee);
        cheat_caller_address(launcher_v2(), treasury(), CheatSpan::TargetCalls(1));
        let t = l.launch("Pair Test", "PTEST", "", coin, 20000, 5000, 5000, 0, 0, 0, fee);
        let info = l.get_launch(t);
        assert(info.quote_token == coin && info.creator == treasury(), 'launched');
    }

    // STRK auto-peg still works for anyone
    IQubytDexPeggerDispatcher { contract_address: pegger_v2() }.repeg();
    // and the treasury still runs launcher settings: helper -> pegger -> launcher
    cheat_caller_address(h.contract_address, treasury(), CheatSpan::TargetCalls(1));
    h
        .execute(
            array![
                Call {
                    to: pegger_v2(),
                    selector: selector!("execute"),
                    calldata: array![1, launcher_v2().into(), selector!("set_paused"), 1, 0,]
                        .span(),
                },
            ],
        );
}

#[test]
#[ignore]
#[fork("MAINNET_LATEST")]
#[should_panic(expected: 'OWNER_PAIR')]
fn mainnet_owner_pair_refused() {
    let h = handover();
    h.prepare(qbyt());
}
