# Switching an Unzen chain to Etna

The switch of a live Unzen chain to Etna is described in [SWITCH.md][switch] and in the switching
steps of section 10 of the [Etna specification][spec]. This directory holds the Etna devnet
deployment scripts; the contracts below are the L1 side of the switch.

The switch takes two DAO proposals: **readiness** prepares L2 while Unzen stays open, and
**scheduling** installs the schedule on L1. A **postponement** batch moves an installed schedule
before the start is written. `MainnetDAOController.execute` runs each action list in order and
reverts on the first failed call, so each list is atomic. The controller checks only call success,
so every check in a list is a call to `EtnaSwitchGuard` that reverts with a named error.

## SGX-first internal devnets

For the dedicated SGX-only devnet composition and registration order, see
[the DevnetAnyVerifier deployment guide](DEVNET_VERIFIER.md).

## EtnaSwitchGuard

A stateless contract (`contracts/layer1/etna/switch/EtnaSwitchGuard.sol`); every time and schedule
it checks is a parameter fixed in the batch. `Schedule` is `(uint48 etnaForkTime, uint48
proposeMargin, uint48 fiMargin)`.

- `checkDeadline(uint48 etnaForkTime, uint48 proposalLead, uint48 fiMargin)`:
  `ProposalLeadNotAboveFiMargin` unless `proposalLead > fiMargin`; `ProposalLeadMissed` if
  `block.timestamp + proposalLead > etnaForkTime`.
- `checkL1SignalService(address signalService, address expectedImpl, bytes32 expectedCodeHash)`:
  `UnexpectedImplementation` unless the proxy's `impl()` is `expectedImpl`; `UnexpectedCodeHash`
  unless `expectedImpl.codehash` is `expectedCodeHash`; `BeaconRootsUsed` if the
  `EtnaSignalService`'s `usesBeaconRoots()` is true. An implementation without that getter, such
  as the Unzen `SignalService`, reverts.
- `checkSchedule(address unzenInbox, address etnaInbox, Schedule schedule, address originMultisig)`:
  `UnzenInboxMismatch`, `EtnaForkTimeMismatch`, `UnzenForkTimeMismatch`, `ProposeCutoffMismatch` or
  `ForcedInclusionCutoffMismatch` unless the EtnaInbox names the Unzen Inbox and both hold the
  schedule's fork time with the Unzen `proposeCutoff()` and `FI_CUTOFF()` its margins before it;
  `CheckpointPathMismatch` unless the Unzen Inbox's `getConfig().signalService` is the EtnaInbox;
  `OriginMultisigMismatch` unless the EtnaInbox's `originMultisig()` is `originMultisig`. The
  postponement batch keeps the installed multisig and pins it the same way.
- `checkPostponement(unzenInbox, etnaInbox, old, new, newProposalLead, deadline, unzenImpl, etnaImpl)`,
  `newProposalLead` and `deadline` `uint48`: `StartAlreadyWritten` once `etnaStart()` has a hash,
  the `checkSchedule` errors for `old`, `UnexpectedImplementation` unless both proxies' `impl()`
  are still `unzenImpl` and `etnaImpl`, `PostponementDeadlinePassed` unless
  `block.timestamp < deadline`, `DeadlineAfterCutoff` if the deadline is after the earlier of
  `old`'s cutoffs, then `ForkTimeNotLater`, `ProposalLeadNotAboveFiMargin` and
  `ProposalLeadMissed` for the new schedule.

## Cutoffs and retained state

`InboxWithEtnaCutoffs` keeps Unzen's storage and configuration except that `signalService` names the
EtnaInbox. `propose` reverts from `proposeCutoff() = ETNA_FORK_TIME - PROPOSE_MARGIN` on and
`saveForcedInclusion` from `FI_CUTOFF = ETNA_FORK_TIME - FI_MARGIN` on; `prove` and the bond
functions are unchanged. Its constructor requires `PROPOSE_MARGIN >= 12`,
`FI_MARGIN > PROPOSE_MARGIN + forcedInclusionDelay` and `FI_MARGIN < ETNA_FORK_TIME`. Choose the
buffer and, for L1 slots shorter than 12 s, the margin as SWITCH.md section 3 describes.

The L1 SignalService upgrade adds no storage and keeps `VERSION` 1, so the state roots of the
checkpoints the Unzen Inbox saved stay readable; `getCheckpoint` returns their hash as zero. It
accepts checkpoints only from the EtnaInbox and stores only their state roots. The EtnaInbox's
`saveCheckpoint` forwards the Unzen Inbox's checkpoints at any height until the start is written
and at none afterwards.

## The start

Once L1 reaches the fork time and Unzen's final proof has
saved its checkpoint, the designated multisig, `ORIGIN_MULTISIG`, verifies that S is the height of
Unzen's finalized tip and calls `EtnaInbox.setOrigin(S)`; any other caller is refused. It requires
the Unzen `proposeCutoff()` to be nonzero and reached, every accepted Unzen proposal to be finalized
with a nonzero `lastFinalizedBlockHash`, and a SignalService checkpoint at S with a nonzero state
root, and writes that hash and that state root into the start (START-10-5a, LAND-6.1-8a). Nothing
on L1 ties the hash to S: a wrong checkpointed height passes the one-time write, after which nodes
and guests reject the start and Etna halts, so the multisig must check S before signing. Nodes
start only from a finalized start-write block and check S's header, timestamp and L2
`SignalService` implementation themselves (SYNC-9-5a).

## Tests

```bash
FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/Etna{SwitchGuard,UnzenCutoffs}.t.sol'
FOUNDRY_PROFILE=layer1 forge test --match-path test/layer1/etna/DeployEtnaDevnet.t.sol
FOUNDRY_PROFILE=layer2 forge test --match-path test/layer2/etna/EtnaSignalServiceUpgradeGuard.t.sol
```

[spec]: ../../../docs/etna/SPEC.md
[switch]: ../../../docs/etna/SWITCH.md
