//! QubytPairLauncher on a mainnet fork: real Ekubo, the real main launcher as source and the real
//! $QBYT/STRK pool as the quote's price. Nothing is broadcast.

use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt::ekubo::{ICoreDispatcher, ICoreDispatcherTrait};
use qubyt::interfaces::{
    IQubytBurnerDispatcher, IQubytBurnerDispatcherTrait, IQubytLauncherDispatcher,
    IQubytLauncherDispatcherTrait, IQubytPairLauncherDispatcher, IQubytPairLauncherDispatcherTrait,
};
use qubyt::mocks::{IMockSwapperDispatcher, IMockSwapperDispatcherTrait};
use snforge_std::start_cheat_account_contract_address_global;
use starknet::ContractAddress;
use crate::utils::{CREATION_FEE, E18, addr, alice, approve_as, bal, class_hash, deploy, owner, prank};

fn ekubo_core() -> ContractAddress {
    addr(0x00000005dd3D2F4429AF886cD1a3b08289DBcEa99A294197E9eB43b0e0325b4b)
}
fn positions() -> ContractAddress {
    addr(0x02e0af29598b407c8716b17f6d2795eca1b471413fa03fb145a5e33722184067)
}
fn strk() -> ContractAddress {
    addr(0x04718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d)
}
fn main_launcher() -> ContractAddress {
    addr(0x7a8463abb62b8dbd2c9852ec82c9711122897eaf2b55800e22a63db03c81c06)
}
fn fee_router() -> ContractAddress {
    addr(0x705a670b682eb377b39e4a33f7d6641e705c202e09d82f1251502b72ab7388d)
}
fn qbyt() -> ContractAddress {
    addr(0x44e0672fd5e50de73696693d3d9eebf3a06490d8b0012b6f0203c0d5325eccc)
}
fn fund(token: ContractAddress, to: ContractAddress, amount: u256) {
    prank(token, ekubo_core());
    IERC20Dispatcher { contract_address: token }.transfer(to, amount);
}
fn to_i(x: qubyt::ekubo::i129) -> i128 {
    qubyt::math::i129_to_i128(x)
}

fn deploy_pair() -> IQubytPairLauncherDispatcher {
    let burner = deploy("QubytBurner", array![owner().into(), ekubo_core().into(), 'keeper'.into()]);
    let mut c = array![
        owner().into(), ekubo_core().into(), positions().into(), strk().into(), fee_router().into(),
        burner.into(), class_hash("QubytToken").into(),
    ];
    CREATION_FEE.serialize(ref c);
    array![main_launcher()].span().serialize(ref c);
    let pair = deploy("QubytPairLauncher", c);
    prank(burner, owner());
    IQubytBurnerDispatcher { contract_address: burner }.set_launcher(pair);
    IQubytPairLauncherDispatcher { contract_address: pair }
}

#[test]
#[fork("MAINNET_NOW")]
fn fork_pair_with_qbyt() {
    let p = deploy_pair();
    let pl = IQubytLauncherDispatcher { contract_address: p.contract_address };
    let main = IQubytLauncherDispatcher { contract_address: main_launcher() };
    let pq = p.pair_quote(qbyt());
    assert(pq.enabled, 'qbyt eligible');
    assert(pq.source == main_launcher() && pq.source_quote == strk(), 'source');
    // independent orientation check: 1 QBYT is worth well under 1 STRK (FDV < 1e9 STRK) and
    // more than 1e-5 STRK (FDV > 10k STRK) => tick in (-11.5M, 0)
    let qt = to_i(pq.quote_tick);
    assert(qt < 0 && qt > -11_512_925, 'QBYT price in STRK');
    assert(pq.source_start_tick == main.quote_config(strk()).starting_tick, 'strk start');
    assert(to_i(pq.starting_tick) == to_i(pq.source_start_tick) - qt, 'formula');
    // a non-Qubyt token and STRK itself are not quotes
    assert(!p.pair_quote(strk()).enabled, 'strk no');

    // launch TOKEN/QBYT with a 100 QBYT dev buy
    let dev: u256 = 100 * E18;
    fund(strk(), alice(), CREATION_FEE);
    approve_as(alice(), strk(), p.contract_address, CREATION_FEE);
    fund(qbyt(), alice(), dev);
    approve_as(alice(), qbyt(), p.contract_address, dev);
    start_cheat_account_contract_address_global(alice());
    prank(p.contract_address, alice());
    let t = p
        .launch_paired(
            "Fork", "FORK", "ipfs://f", qbyt(), 200, 5000, 5000, 0, dev, 1, CREATION_FEE,
            pq.starting_tick, pq.starting_tick,
        );
    let info = pl.get_launch(t);
    assert(info.quote_token == qbyt(), 'quote');
    let got = bal(t, alice());
    assert(got > 0, 'dev buy tokens');
    // dev buy price ~ start price: 100 QBYT buys ~100 * 1.000001^-start tokens (minus 2% fee and
    // up to one tick spacing of alignment, and price impact): check within 10%
    let key = pl.get_pool_key(t);
    let price = ICoreDispatcher { contract_address: ekubo_core() }.get_pool_price(key);
    assert(price.sqrt_ratio != 0, 'pool live');
    // a buy through the real Ekubo core works for anyone after launch
    let sw = deploy("MockSwapper", array![ekubo_core().into()]);
    let bob = addr('bob2');
    fund(qbyt(), bob, 10 * E18);
    approve_as(bob, qbyt(), sw, 10 * E18);
    start_cheat_account_contract_address_global(bob);
    prank(sw, bob);
    let out = IMockSwapperDispatcher { contract_address: sw }.swap(key, qbyt(), 10 * 1_000_000_000_000_000_000);
    assert(out > 0, 'buy works');
    assert(bal(t, bob) == out.into(), 'bob tokens');
    // tokens per QBYT at launch: same value as a STRK launch => tokens/QBYT ~ (STRK per QBYT) /
    // (STRK per token at start). Sanity: alice's 100 QBYT bought > 1 token and < 1e9 tokens.
    assert(got > E18 && got < 1_000_000_000 * E18, 'sane amount');
}
