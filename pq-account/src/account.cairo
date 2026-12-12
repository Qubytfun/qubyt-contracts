//! Qubyt Quantum Account: a Starknet account secured by Falcon-512 (a lattice-based,
//! post-quantum signature scheme) instead of ECDSA.
//!
//! This is OpenZeppelin's `Falcon512ShakeAccountUpgradeable` preset (cairo-contracts
//! v4.1.0-rc.0, MIT) under Qubyt's name, unchanged in behaviour:
//! - `__validate__` / `is_valid_signature` verify a Falcon-512 signature (SHAKE-256 hash-to-point,
//!   with a verifier-checked multiplication hint) over the transaction hash;
//! - public key: 29 felts (packed NTT-domain h); signature: 60 felts
//!   (packed s1 ‖ 2 salt felts ‖ packed s1*h hint);
//! - SRC9 outside execution v2, so a paymaster can sponsor gas;
//! - `upgrade` is callable only by the account itself.
//!
//! UNAUDITED release-candidate code. Testnet use only until OpenZeppelin ships a final release.
#[starknet::contract(account)]
pub mod QubytQuantumAccount {
    use openzeppelin_account::extensions::SRC9Component;
    use openzeppelin_account::{Falcon512AccountComponent, Falcon512ShakeVerifier};
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_introspection::src5::SRC5Component;
    use openzeppelin_upgrades::UpgradeableComponent;
    use starknet::ClassHash;

    component!(path: Falcon512AccountComponent, storage: account, event: AccountEvent);
    component!(path: SRC5Component, storage: src5, event: SRC5Event);
    component!(path: SRC9Component, storage: src9, event: SRC9Event);
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);

    #[abi(embed_v0)]
    pub(crate) impl Falcon512AccountMixinImpl =
        Falcon512AccountComponent::Falcon512AccountMixinImpl<ContractState, Falcon512ShakeVerifier>;
    impl Falcon512AccountInternalImpl = Falcon512AccountComponent::InternalImpl<ContractState>;

    #[abi(embed_v0)]
    impl OutsideExecutionV2Impl =
        SRC9Component::OutsideExecutionV2Impl<ContractState>;
    impl OutsideExecutionInternalImpl = SRC9Component::InternalImpl<ContractState>;

    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;

    #[storage]
    pub struct Storage {
        #[substorage(v0)]
        pub account: Falcon512AccountComponent::Storage,
        #[substorage(v0)]
        pub src5: SRC5Component::Storage,
        #[substorage(v0)]
        pub src9: SRC9Component::Storage,
        #[substorage(v0)]
        pub upgradeable: UpgradeableComponent::Storage,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        AccountEvent: Falcon512AccountComponent::Event,
        #[flat]
        SRC5Event: SRC5Component::Event,
        #[flat]
        SRC9Event: SRC9Component::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
    }

    /// `public_key`: a nonzero, canonical 29-felt packed NTT-domain Falcon-512 public key.
    #[constructor]
    pub fn constructor(ref self: ContractState, public_key: Array<felt252>) {
        self.account.initializer::<Falcon512ShakeVerifier>(public_key);
        self.src9.initializer();
    }

    #[abi(embed_v0)]
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            self.account.assert_only_self();
            self.upgradeable.upgrade(new_class_hash);
        }
    }
}
