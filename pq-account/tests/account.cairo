use openzeppelin_interfaces::accounts::{
    IFeltArrayPublicKeyDispatcher, IFeltArrayPublicKeyDispatcherTrait, ISRC6Dispatcher,
    ISRC6DispatcherTrait,
};
use snforge_std::{ContractClassTrait, DeclareResultTrait, declare};
use starknet::{ContractAddress, VALIDATED};
use super::fixture::{msg, public_key, signature};

fn deploy_account(key: Array<felt252>) -> ContractAddress {
    let mut calldata = array![];
    key.serialize(ref calldata);
    let (a, _) = declare("QubytQuantumAccount")
        .unwrap()
        .contract_class()
        .deploy(@calldata)
        .unwrap();
    a
}

#[test]
fn falcon_signature_is_valid() {
    let a = deploy_account(public_key());
    let r = ISRC6Dispatcher { contract_address: a }.is_valid_signature(msg(), signature());
    assert_eq!(r, VALIDATED);
}

#[test]
fn wrong_message_is_rejected() {
    let a = deploy_account(public_key());
    let r = ISRC6Dispatcher { contract_address: a }.is_valid_signature(msg() + 1, signature());
    assert_eq!(r, 0);
}

#[test]
fn tampered_signature_is_rejected() {
    let a = deploy_account(public_key());
    let mut sig = signature();
    let mut tampered = array![];
    let first = sig.pop_front().unwrap();
    tampered.append(first + 1);
    for x in sig {
        tampered.append(x);
    }
    let r = ISRC6Dispatcher { contract_address: a }.is_valid_signature(msg(), tampered);
    assert_eq!(r, 0);
}

#[test]
fn stores_public_key() {
    let a = deploy_account(public_key());
    assert_eq!(IFeltArrayPublicKeyDispatcher { contract_address: a }.get_public_key(), public_key());
}

#[test]
#[should_panic]
fn rejects_bad_public_key() {
    deploy_account(array![1, 2, 3]);
}

/// A key and signature made by our own signer (signer/qubyt_falcon.py) must verify on-chain.
#[test]
fn our_signer_output_verifies() {
    use super::our_signer_fixture as ours;
    let a = deploy_account(ours::public_key());
    let r = ISRC6Dispatcher { contract_address: a }.is_valid_signature(ours::msg(), ours::signature());
    assert_eq!(r, VALIDATED);
    let r2 = ISRC6Dispatcher { contract_address: a }
        .is_valid_signature(ours::msg() + 1, ours::signature());
    assert_eq!(r2, 0);
}
