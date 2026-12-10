# CLAUDE.md

Rules that a tool can check are checked in CI, not written here. Each package's lint and test
commands are in its `package.json`, `justfile` or `Makefile`, and CI runs the same targets.

- Run `pnpm install` at the repository root before building `packages/protocol`: Foundry resolves
  the Solidity dependencies from `node_modules`.
- Never edit a `CHANGELOG.md`: release-please writes them.
