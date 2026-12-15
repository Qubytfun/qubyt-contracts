//! Mainnet fork check for QubytDexPegger against the REAL DEX launcher and the REAL Pragma oracle.
//! Nothing is broadcast. Run: snforge test pegger_fork --features testing --include-ignored
use openzeppelin_interfaces::access::ownable::{
    IOwnableTwoStepDispatcher, IOwnableTwoStepDispatcherTrait,
};
use qubyt::interfaces::{IQubytLauncherDispatcher, IQubytLauncherDispatcherTrait};
use qubyt_dex::ekubo_pegger::{
    EkuboPegParams, IQubytEkuboPeggerDispatcher, IQubytEkuboPeggerDispatcherTrait, mcap_for_tick,
};
use qubyt_dex::launcher::{IQubytDexLauncherDispatcher, IQubytDexLauncherDispatcherTrait};
use qubyt_dex::pegger::{IQubytDexPeggerDispatcher, IQubytDexPeggerDispatcherTrait, PegParams};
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
fn launcher() -> ContractAddress {
    addr(0x0254a3b61e824c8493275cf7d6520a9e6d0e87efb698cb484e33bef0ed3e3264)
}
fn pragma() -> ContractAddress {
    addr(0x02a85bd616f912537c50a49a4076db02c00b29b2cdc8a197ce92ed1837fa875b)
}
fn strk() -> ContractAddress {
    addr(0x04718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d)
}

#[test]
#[ignore]
#[fork("MAINNET_LATEST")]
fn mainnet_handover_and_repeg() {
    let p = PegParams {
        target_usd: 4000 * E18,
        grad_x100: 1725,
        max_age: 3600,
        min_sources: 3,
        min_change_bps: 200,
        min_virtual: 2_000 * E18,
        max_virtual: 1_000_000 * E18,
        active: true,
    };
    let mut c = array![
        treasury().into(), launcher().into(), pragma().into(), strk().into(), 'STRK/USD'
    ];
    p.serialize(ref c);
    let (pa, _) = declare("QubytDexPegger").unwrap().contract_class().deploy(@c).unwrap();
    let peg = IQubytDexPeggerDispatcher { contract_address: pa };
    let l = IQubytDexLauncherDispatcher { contract_address: launcher() };
    let before = l.quote_config(strk());

    let pv = peg.preview();
    println!(
        "pragma price {} (dec {}) age {}s sources {}; current start {} STRK, target {} STRK, grad {} STRK",
        pv.price,
        pv.decimals,
        pv.price_age,
        pv.sources,
        pv.current_virtual / E18,
        pv.target_virtual / E18,
        pv.target_grad / E18,
    );

    let mut raw: Array<felt252> = array![];
    pv.serialize(ref raw);
    println!("preview felts {:?}", raw);

    // what the treasury signs (one multicall): transfer_ownership, pegger.execute(accept), repeg
    cheat_caller_address(launcher(), treasury(), CheatSpan::TargetCalls(1));
    IOwnableTwoStepDispatcher { contract_address: launcher() }.transfer_ownership(pa);
    cheat_caller_address(pa, treasury(), CheatSpan::TargetCalls(1));
    peg
        .execute(
            array![
                Call {
                    to: launcher(),
                    selector: selector!("accept_ownership"),
                    calldata: array![].span()
                }
            ],
        );
    assert(IOwnableTwoStepDispatcher { contract_address: launcher() }.owner() == pa, 'handover');

    let changed = peg.repeg();
    let after = l.quote_config(strk());
    println!(
        "changed {} ; start {} -> {} STRK ; grad {} -> {} STRK",
        changed,
        before.virtual_quote / E18,
        after.virtual_quote / E18,
        before.grad_mcap / E18,
        after.grad_mcap / E18
    );
    // start in USD = start STRK * price
    let usd = after.virtual_quote * pv.price.into() / 100_000_000 / E18;
    println!("start now ~${}", usd);
    assert(usd >= 3990 && usd <= 4000, 'not $4k');
    assert(after.enabled == before.enabled, 'enabled kept');
}

#[test]
#[ignore]
#[fork("MAINNET_LATEST")]
fn mainnet_ekubo_launcher_handover_and_repeg() {
    let main: ContractAddress = addr(
        0x07a8463abb62b8dbd2c9852ec82c9711122897eaf2b55800e22a63db03c81c06,
    );
    let p = EkuboPegParams {
        target_usd: 4000 * E18,
        max_age: 3600,
        min_sources: 3,
        min_change_bps: 150,
        min_virtual: 2_000 * E18,
        max_virtual: 1_000_000 * E18,
        active: true,
    };
    let mut c = array![treasury().into(), main.into(), pragma().into(), strk().into(), 'STRK/USD'];
    p.serialize(ref c);
    let (pa, _) = declare("QubytEkuboPegger").unwrap().contract_class().deploy(@c).unwrap();
    let peg = IQubytEkuboPeggerDispatcher { contract_address: pa };
    let l = IQubytLauncherDispatcher { contract_address: main };
    let before = l.quote_config(strk());
    let pv = peg.preview();
    let mut raw: Array<felt252> = array![];
    pv.serialize(ref raw);
    println!("ekubo preview felts {:?}", raw);
    println!(
        "pragma {} ; start tick -{} = {} STRK ; target {} STRK ; new tick -{} = {} STRK ; change {}",
        pv.price,
        pv.current_tick.mag,
        pv.current_mcap / E18,
        pv.target_mcap / E18,
        pv.new_tick.mag,
        pv.new_mcap / E18,
        pv.would_change,
    );
    cheat_caller_address(main, treasury(), CheatSpan::TargetCalls(1));
    IOwnableTwoStepDispatcher { contract_address: main }.transfer_ownership(pa);
    cheat_caller_address(pa, treasury(), CheatSpan::TargetCalls(1));
    peg
        .execute(
            array![
                Call {
                    to: main, selector: selector!("accept_ownership"), calldata: array![].span()
                }
            ],
        );
    assert(IOwnableTwoStepDispatcher { contract_address: main }.owner() == pa, 'handover');
    peg.repeg();
    let after = l.quote_config(strk());
    let usd = mcap_for_tick(after.starting_tick) * pv.price.into() / 100_000_000 / E18;
    println!(
        "start tick -{} -> -{} ; start now ~${}",
        before.starting_tick.mag,
        after.starting_tick.mag,
        usd
    );
    assert(usd >= 3960 && usd <= 4040, 'not ~$4k');
    assert(after.enabled == before.enabled && after.decimals == before.decimals, 'kept');
}
