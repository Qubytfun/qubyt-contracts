# Security notes

This code is a testnet prototype. It has not had an audit and must not hold real funds. A mainnet version will only ship after an outside audit.

What you trust today:

- **The owner.** The owner adds and edits markets (leverage, fees, open-interest caps, funding), changes the oracle, pauses trading, sets the post-quantum allowlist and can force a feed price.
- **The price keeper.** Pairs that Pragma does not cover are priced by a keeper pushing to `QubytPriceFeed`. Each push is limited to a maximum move, but a wrong price inside that limit would still be used.
- **The pool.** Liquidity providers take the other side of every trade. If traders win, the pool loses.

The post-quantum gate covers the account that signs a trade. Starknet's proofs and the rest of the network are a separate matter: this is not a fully post-quantum system.

Report issues to [@qubytfun](https://x.com/qubytfun) on X.
