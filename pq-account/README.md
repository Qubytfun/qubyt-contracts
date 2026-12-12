# Qubyt Quantum Account (Starknet Sepolia testnet)

A Starknet account that signs with **Falcon-512**, a lattice-based post-quantum signature scheme, instead of ECDSA.

It is OpenZeppelin's `Falcon512ShakeAccountUpgradeable` preset from cairo-contracts v4.1.0-rc.0 (MIT), deployed under Qubyt's name with no change in behaviour:

- `__validate__` and `is_valid_signature` check a Falcon-512 signature over the transaction hash (SHAKE-256 hash-to-point).
- Public key: 29 felts. Signature: 60 felts.
- SRC9 outside execution v2, so a paymaster can pay the gas.
- Only the account itself can call `upgrade`.

**Testnet only.** It is built on an OpenZeppelin release candidate and has not had a Qubyt-specific audit.

## Build and test

Scarb 2.21.0 and Starknet Foundry 0.65.0:

```bash
cd pq-account
scarb build
scarb run test
```

6 tests. `tests/fixture.cairo` is OpenZeppelin's test vector, and `tests/our_signer_fixture.cairo` checks a signature from Qubyt's own off-chain signer.

## Sepolia

| | |
|---|---|
| Class hash | `0x0569d5f9c8bc02b5c3cddaa4ee355ac994361cdd20e33cc77d6cfb397e9083e` |
| Demo account | `0x06149aebd11c30941812098bbb460c649febe13255f3547ef63fc0c18c9727eb` |
| First Falcon-signed perps trade | [`0x05cbfea1…9e643`](https://sepolia.voyager.online/tx/0x05cbfea1cbf8330027d2a9b72b7fbf86cb86551868be81326545f6af0289e643) |

## License

The account code is OpenZeppelin's, under the MIT license.
