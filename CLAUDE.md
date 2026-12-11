# CLAUDE.md

Rules that a tool can check are checked in CI, not written here. Each package's lint and test
commands are in its `package.json`, `justfile` or `Makefile`, and CI runs the same targets.

- Run `pnpm install` at the repository root before building `packages/protocol`: Foundry resolves
  the Solidity dependencies from `node_modules`.
- Never edit a `CHANGELOG.md`: release-please writes them.

## Solidity rules that CI does not check

- Write the full NatSpec (`@notice`, `@param`, `@return`) on the interface function. On the
  function that implements it, write `/// @inheritdoc <Interface>`, and add `@dev` only for
  behavior that the interface does not describe.
- Before you change an upgradeable contract that is deployed, review the diff of its regenerated
  `*_Layout.sol` file (the `pnpm layout:*` scripts) by hand. Never reorder, retype, or remove a
  variable. Append a new variable and shrink `__gap` by the slots that it takes. The CI layout
  step only warns, and it cannot see struct members.
