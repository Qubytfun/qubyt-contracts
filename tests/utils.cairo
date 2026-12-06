use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use qubyt::ekubo::{I129Trait, i129};
use qubyt::interfaces::{
    IQubytBurnerDispatcherTrait, IQubytFeeRouterDispatcher, IQubytFeeRouterDispatcherTrait,
    IQubytLauncherDispatcher, IQubytLauncherDispatcherTrait,
};
use qubyt::mocks::{
    IMockCoreDispatcher, IMockERC20Dispatcher, IMockERC20DispatcherTrait, IMockPositionsDispatcher,
    IMockSwapperDispatcher,
};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
    start_cheat_block_timestamp_global,
};
use starknet::{ClassHash, ContractAddress};

pub const E18: u256 = 1_000_000_000_000_000_000;
pub const T0: u64 = 1_700_000_000;

pub fn addr(x: felt252) -> ContractAddress {
    x.try_into().unwrap()
}
pub fn owner() -> ContractAddress {
    addr('owner')
}
pub fn treasury() -> ContractAddress {
    addr('treasury')
}
pub fn keeper() -> ContractAddress {
    addr('keeper')
}
pub fn creator() -> ContractAddress {
    addr('creator')
}
pub fn alice() -> ContractAddress {
    addr('alice')
}
pub fn bob() -> ContractAddress {
    addr('bob')
}
pub fn carol() -> ContractAddress {
    addr('carol')
}
pub fn mallory() -> ContractAddress {
    addr('mallory')
}

/// The NEXT call from the test into `target` sees `who` as caller. Calls made by contracts to
/// each other are not affected (unlike a global caller cheat).
pub fn prank(target: ContractAddress, who: ContractAddress) {
    cheat_caller_address(target, who, CheatSpan::TargetCalls(1));
}

pub fn class_hash(name: ByteArray) -> ClassHash {
    *declare(name).unwrap().contract_class().class_hash
}

pub fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let (a, _) = declare(name).unwrap().contract_class().deploy(@calldata).unwrap();
    a
}

pub fn deploy_erc20(_tag: felt252) -> ContractAddress {
    let mut c = array![];
    let name: ByteArray = "Starknet Token";
    let sym: ByteArray = "STRK";
    name.serialize(ref c);
    sym.serialize(ref c);
    deploy("MockERC20", c)
}

pub fn mint(token: ContractAddress, to: ContractAddress, amount: u256) {
    IMockERC20Dispatcher { contract_address: token }.mint(to, amount);
}

pub fn bal(token: ContractAddress, a: ContractAddress) -> u256 {
    IERC20Dispatcher { contract_address: token }.balance_of(a)
}

pub fn approve_as(
    who: ContractAddress, token: ContractAddress, spender: ContractAddress, amount: u256,
) {
    prank(token, who);
    IERC20Dispatcher { contract_address: token }.approve(spender, amount);
}

/// Deploys a QubytToken with `launcher` acting as launcher and initial holder.
pub fn deploy_token(
    launcher: ContractAddress, reward: ContractAddress, supply: u256, _tag: felt252,
) -> ContractAddress {
    let mut c = array![];
    let name: ByteArray = "Test";
    let sym: ByteArray = "TST";
    let uri: ByteArray = "ipfs://meta";
    name.serialize(ref c);
    sym.serialize(ref c);
    uri.serialize(ref c);
    creator().serialize(ref c);
    launcher.serialize(ref c);
    reward.serialize(ref c);
    launcher.serialize(ref c);
    supply.serialize(ref c);
    deploy("QubytToken", c)
}

/// ~30,000 STRK FDV: ln(3e-5)/ln(1.000001)
pub fn start_tick() -> i129 {
    I129Trait::new(10414291, true)
}

#[derive(Copy, Drop)]
pub struct Env {
    pub strk: ContractAddress,
    pub core: ContractAddress,
    pub positions: ContractAddress,
    pub router: ContractAddress,
    pub launcher: ContractAddress,
    pub swapper: ContractAddress,
    pub burner: ContractAddress,
}

#[generate_trait]
pub impl EnvImpl of EnvTrait {
    fn l(self: @Env) -> IQubytLauncherDispatcher {
        IQubytLauncherDispatcher { contract_address: *self.launcher }
    }
    fn r(self: @Env) -> IQubytFeeRouterDispatcher {
        IQubytFeeRouterDispatcher { contract_address: *self.router }
    }
    fn mcore(self: @Env) -> IMockCoreDispatcher {
        IMockCoreDispatcher { contract_address: *self.core }
    }
    fn mpos(self: @Env) -> IMockPositionsDispatcher {
        IMockPositionsDispatcher { contract_address: *self.positions }
    }
    fn swp(self: @Env) -> IMockSwapperDispatcher {
        IMockSwapperDispatcher { contract_address: *self.swapper }
    }
    fn b(self: @Env) -> qubyt::interfaces::IQubytBurnerDispatcher {
        qubyt::interfaces::IQubytBurnerDispatcher { contract_address: *self.burner }
    }
}

pub const CREATION_FEE: u256 = 10_000_000_000_000_000_000; // 10 STRK

/// Wires FeeRouter, Burner -> Launcher in the same order as scripts/deploy.mjs.
/// Returns (router, launcher, burner).
pub fn wire(
    core: ContractAddress, positions: ContractAddress, strk: ContractAddress, tick: i129,
) -> (ContractAddress, ContractAddress, ContractAddress) {
    let router = deploy(
        "QubytFeeRouter",
        array![owner().into(), core.into(), strk.into(), treasury().into(), keeper().into()],
    );
    let burner = deploy("QubytBurner", array![owner().into(), core.into(), keeper().into()]);
    let mut c = array![
        owner().into(), core.into(), positions.into(), strk.into(), router.into(), burner.into(),
        class_hash("QubytToken").into(),
    ];
    tick.serialize(ref c);
    CREATION_FEE.serialize(ref c);
    let launcher = deploy("QubytLauncher", c);
    prank(router, owner());
    IQubytFeeRouterDispatcher { contract_address: router }.set_launcher(launcher);
    prank(burner, owner());
    qubyt::interfaces::IQubytBurnerDispatcher { contract_address: burner }.set_launcher(launcher);
    (router, launcher, burner)
}

/// Full stack on mocks.
pub fn setup() -> Env {
    start_cheat_block_timestamp_global(T0);
    let strk = deploy_erc20('strk');
    let core = deploy("MockCore", array![]);
    let positions = deploy("MockPositions", array![core.into()]);
    let swapper = deploy("MockSwapper", array![core.into()]);
    let (router, launcher, burner) = wire(core, positions, strk, start_tick());
    set_big_caps(router, burner, strk);
    Env { strk, core, positions, router, launcher, swapper, burner }
}

#[derive(Copy, Drop)]
pub struct LaunchOpts {
    pub quote: ContractAddress,
    pub fee_bps: u16,
    pub creator_bps: u16,
    pub holder_bps: u16,
    pub burn_bps: u16,
    pub dev_buy: u256,
}

/// STRK-quoted, 1% fee, creator/holders split only (like the original launch()).
pub fn opts(env: @Env, creator_bps: u16, dev_buy: u256) -> LaunchOpts {
    LaunchOpts {
        quote: *env.strk,
        fee_bps: 100,
        creator_bps,
        holder_bps: 10000 - creator_bps,
        burn_bps: 0,
        dev_buy,
    }
}

/// Launches as `who`, funding the STRK creation fee and the dev buy (in the quote token).
pub fn launch_with(env: @Env, who: ContractAddress, o: LaunchOpts) -> ContractAddress {
    if o.quote == *env.strk {
        mint(*env.strk, who, CREATION_FEE + o.dev_buy);
        approve_as(who, *env.strk, *env.launcher, CREATION_FEE + o.dev_buy);
    } else {
        mint(*env.strk, who, CREATION_FEE);
        approve_as(who, *env.strk, *env.launcher, CREATION_FEE);
        if o.dev_buy > 0 {
            mint(o.quote, who, o.dev_buy);
            approve_as(who, o.quote, *env.launcher, o.dev_buy);
        }
    }
    prank(*env.launcher, who);
    env
        .l()
        .launch(
            "Test",
            "TST",
            "ipfs://meta",
            o.quote,
            o.fee_bps,
            o.creator_bps,
            o.holder_bps,
            o.burn_bps,
            o.dev_buy,
            0,
            CREATION_FEE,
        )
}

/// Back-compat helper used by most tests: STRK quote, 1% fee, creator/holders split.
pub fn launch_as(
    env: @Env, who: ContractAddress, creator_bps: u16, dev_buy: u256,
) -> ContractAddress {
    launch_with(env, who, opts(env, creator_bps, dev_buy))
}

/// Generous STRK per-call caps (ceiling + cap) on the router and burner, so tests that are not
/// about caps are unaffected. Caps are mandatory since audit round 3 (M-1).
pub const BIG_CAP: u256 = 1_000_000_000_000_000_000_000_000_000_000; // 1e30
pub fn set_big_caps(router: ContractAddress, burner: ContractAddress, token: ContractAddress) {
    let r = IQubytFeeRouterDispatcher { contract_address: router };
    let b = qubyt::interfaces::IQubytBurnerDispatcher { contract_address: burner };
    if r.cap_ceiling(token) == 0 {
        prank(router, owner());
        r.set_cap_ceiling(token, BIG_CAP);
        prank(router, owner());
        r.set_max_buyback_per_call(token, BIG_CAP);
    }
    if b.cap_ceiling(token) == 0 {
        prank(burner, owner());
        b.set_cap_ceiling(token, BIG_CAP);
        prank(burner, owner());
        b.set_max_buyback_per_call(token, BIG_CAP);
    }
}
