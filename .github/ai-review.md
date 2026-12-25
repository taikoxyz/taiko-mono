This repository is the monorepo of Taiko, a based rollup on Ethereum (a type-1 ZK-EVM): the smart contracts (Solidity, Foundry) in `packages/protocol`, Go services (`taiko-client`, `relayer`, `eventindexer`), Rust services (`taiko-client-rs`) and frontends (SvelteKit, TypeScript).

Look hardest at:

- Anything that could lead to a loss of funds, a chain halt, or nodes that disagree about the chain.
- Solidity: access control, reentrancy, overflow, and the storage layout of upgradeable contracts that are already deployed.
- Go and Rust: errors that are swallowed, race conditions, leaked resources, and contexts that aren't passed on or cancelled.
- TypeScript: unsafe types, XSS and unsafe API calls.
