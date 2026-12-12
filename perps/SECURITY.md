# Security notes

This code is a testnet prototype. It has not had an audit and must not hold real funds. A mainnet version will only ship after an outside audit.

What you trust today:

- **The owner.** The owner adds and edits markets (leverage, fees, open-interest caps, funding), changes the oracle and its signers, pauses trading, sets the post-quantum allowlist and can force a feed price.
- **The executors.** Orders are filled by allowlisted executors, which also open and close markets for trading hours. An executor can't choose the price: it must use one published after the order. But it decides when an order is filled, and it can cancel an order (the funds go back to the trader). If executors stop, orders wait until their owners cancel them.
- **The price signers.** Pairs that Pragma does not cover are priced by `QubytPriceFeed`. A price needs at least two signers that agree within 1%, and each update is capped at a 20% move (25% per hour). Signers that collude could still push a wrong price inside those limits.
- **The pool.** Liquidity providers take the other side of every trade. If traders win, the pool loses.

The post-quantum gate covers the account that signs a trade. Starknet's proofs and the rest of the network are a separate matter: this is not a fully post-quantum system.

Report issues to [@qubytfun](https://x.com/qubytfun) on X.
