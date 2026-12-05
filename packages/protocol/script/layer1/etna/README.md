# Etna devnet scripts

This directory holds the Etna devnet deployment scripts. `DeployEtnaDevnet.s.sol` is described
under [Deployment](../../../contracts/layer1/etna/README.md#deployment) in the contracts README;
`DeployEtnaDevnetVerifier.s.sol` in [the DevnetAnyVerifier deployment guide](DEVNET_VERIFIER.md).

## Tests

```bash
FOUNDRY_PROFILE=layer1 forge test --match-path test/layer1/etna/DeployEtnaDevnet.t.sol
```
