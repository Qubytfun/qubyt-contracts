//! Mainnet fork check for the launcher v3 -> v3.1 upgrade (keeper gas paid by each coin's own
//! fees): the REAL launcher v3, upgraded in place by its REAL owner (pegger v3), keeps its owner,
//! settings and pairs; then a coin is launched, traded, collected and burned with the keeper's gas
//! refund. Nothing is broadcast.
//! Run: snforge test launcher_upgrade --features testing --include-ignored
use openzeppelin_interfaces::access::ownable::{IOwnableDispatcher, IOwnableDispatcherTrait};
use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt_dex::launch_pool::{IQubytLaunchPoolDispatcher, IQubytLaunchPoolDispatcherTrait};
use qubyt_dex::launcher::{IQubytDexLauncherDispatcher, IQubytDexLauncherDispatcherTrait};
use snforge_std::{
    DeclareResultTrait, declare, start_cheat_block_timestamp_global, start_cheat_caller_address,
    stop_cheat_caller_address,
};
use starknet::{ContractAddress, get_block_timestamp};

const E18: u256 = 1_000_000_000_000_000_000;

fn addr(x: felt252) -> ContractAddress {
    x.try_into().unwrap()
}
fn launcher_v3() -> ContractAddress {
    addr(0x07ed4e7b071683adf6695688983450f0406663ed975065daf6a613eb56332011)
}
fn pegger_v3() -> ContractAddress {
    addr(0x055a81f126904bd024a9c62428b90fb490c3f2f80cdeb91c7af2763f5434b058)
}
fn strk() -> ContractAddress {
    addr(0x04718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d)
}
/// Ekubo core: holds plenty of STRK to fund the test wallet on the fork
fn whale() -> ContractAddress {
    addr(0x00000005dd3d2f4429af886cd1a3b08289dbcea99a294197e9eb43b0e0325b4b)
}
fn alice() -> ContractAddress {
    addr(0xa11ce)
}

fn give(to: ContractAddress, amount: u256) {
    start_cheat_caller_address(strk(), whale());
    assert(IERC20Dispatcher { contract_address: strk() }.transfer(to, amount), 'fund');
    stop_cheat_caller_address(strk());
}
fn approve(token: ContractAddress, who: ContractAddress, spender: ContractAddress, amount: u256) {
    start_cheat_caller_address(token, who);
    IERC20Dispatcher { contract_address: token }.approve(spender, amount);
    stop_cheat_caller_address(token);
}
fn bal(token: ContractAddress, who: ContractAddress) -> u256 {
    IERC20Dispatcher { contract_address: token }.balance_of(who)
}

#[test]
#[ignore]
#[fork("MAINNET_LATEST")]
fn upgrade_keeps_everything_and_keeper_gas_comes_from_the_coin() {
    let l = IQubytDexLauncherDispatcher { contract_address: launcher_v3() };
    let before = l.config();
    let quotes_before = l.quote_tokens();
    let count_before = l.launch_count();
    let strk_q = l.quote_config(strk());
    assert(IOwnableDispatcher { contract_address: launcher_v3() }.owner() == pegger_v3(), 'owner');

    // the owner (pegger v3, run by the treasury through the helper) switches to the new code
    let class = *declare("QubytDexLauncher").unwrap().contract_class();
    start_cheat_caller_address(launcher_v3(), pegger_v3());
    l.upgrade(class.class_hash);
    stop_cheat_caller_address(launcher_v3());

    let after = l.config();
    assert(IOwnableDispatcher { contract_address: launcher_v3() }.owner() == pegger_v3(), 'owner kept');
    assert(after.keeper == before.keeper && after.fee_router == before.fee_router, 'roles kept');
    assert(after.token_class_hash == before.token_class_hash, 'token class kept');
    assert(after.pool_class_hash == before.pool_class_hash, 'pool class kept');
    assert(after.creation_fee == before.creation_fee, 'creation fee kept');
    assert(after.protocol_bps == before.protocol_bps && after.grad_lp_bps == 1000, 'bps kept');
    assert(after.paused == before.paused, 'paused kept');
    assert(after.min_fee == before.min_fee && after.max_fee == before.max_fee, 'fee range kept');
    assert(l.quote_tokens().len() == quotes_before.len(), 'pairs kept');
    assert(l.launch_count() == count_before, 'launches kept');
    let q = l.quote_config(strk());
    assert(q.virtual_quote == strk_q.virtual_quote && q.grad_mcap == strk_q.grad_mcap, 'start kept');
    // nothing is refunded until the owner sets a maximum per pair
    assert(l.gas_refund(strk()) == (500, 0), 'gas defaults');
    start_cheat_caller_address(launcher_v3(), pegger_v3());
    l.set_gas_refund_max(strk(), E18);
    stop_cheat_caller_address(launcher_v3());
    assert(l.gas_refund(strk()) == (500, E18), 'gas max set');

    // a coin launched on the upgraded launcher, traded after the opening window
    give(alice(), 100_000 * E18);
    approve(strk(), alice(), launcher_v3(), after.creation_fee);
    start_cheat_caller_address(launcher_v3(), alice());
    let token = l
        .launch(
            "Gas Test",
            "GAST",
            "ipfs://x",
            strk(),
            after.min_fee,
            5000,
            0,
            5000,
            0,
            0,
            after.creation_fee,
        );
    stop_cheat_caller_address(launcher_v3());
    let pool = IQubytLaunchPoolDispatcher { contract_address: l.get_launch(token).pool };
    start_cheat_block_timestamp_global(get_block_timestamp() + 3600);
    let mut i: u32 = 0;
    while i < 20 {
        approve(strk(), alice(), pool.contract_address, 2000 * E18);
        start_cheat_caller_address(pool.contract_address, alice());
        let got = pool.buy(2000 * E18, 0, alice());
        stop_cheat_caller_address(pool.contract_address);
        approve(token, alice(), pool.contract_address, got);
        start_cheat_caller_address(pool.contract_address, alice());
        pool.sell(got, 0, alice());
        stop_cheat_caller_address(pool.contract_address);
        i += 1;
    }

    // the keeper collects and gets its gas back from the coin's fees, capped at 1 STRK
    let pending = l.pending_fees(token);
    assert(pending > 20 * E18, 'fees');
    let k0 = bal(strk(), after.keeper);
    let r0 = bal(strk(), after.fee_router);
    start_cheat_caller_address(launcher_v3(), after.keeper);
    l.collect_fees_paid(token, 7 * E18 / 10);
    stop_cheat_caller_address(launcher_v3());
    assert(bal(strk(), after.keeper) - k0 == 7 * E18 / 10, 'keeper gas');
    // Qubyt's share is of what is left after the gas
    let qubyt = bal(strk(), after.fee_router) - r0;
    let expect = (pending - 7 * E18 / 10) * after.protocol_bps.into() / 10000;
    assert(qubyt == expect, 'qubyt share');

    // the creator burn pays the keeper out of the same bucket
    let bucket = l.burn_bucket(token);
    assert(bucket > E18, 'bucket');
    let k1 = bal(strk(), after.keeper);
    start_cheat_caller_address(launcher_v3(), after.keeper);
    l.buyback_and_burn_paid(token, bucket - E18, 0, 35 * E18 / 100);
    stop_cheat_caller_address(launcher_v3());
    assert(bal(strk(), after.keeper) - k1 == 35 * E18 / 100, 'burn gas');
    assert(l.burn_bucket(token) == E18 - 35 * E18 / 100, 'bucket after');
    assert(l.total_burned(token) > 0, 'burned');
}
