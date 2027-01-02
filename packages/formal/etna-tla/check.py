"""Check safety and progress before asking TLC for each reachability trace."""

import argparse
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
WITNESSES = {
    "ReplayRestart": (
        "NoRetainedBeforeCommit", "NoRepeatPrefix", "NoKeepPrefix", "NoLostPrefix",
        "NoRepeatFinal", "NoUseSaved", "NoRedoAfterPersist", "NoRestartChecked",
    ),
    "ParentReplay": (
        "NoPrefixCommit", "NoReplayPending", "NoReplayPrune", "NoThreeReplayed",
        "NoTwoReplayed", "NoOneReplayed", "NoDelayedRedo",
    ),
    "ParentRecovery": (
        "NoHeldParent", "NoUnknownParent", "NoParentConflict", "NoDelayedLoss",
        "NoEarlierInfo", "NoPrunedInfo", "NoLowerTip", "NoRestoredHead",
        "NoBackfilledHead", "NoAlignmentRetry", "NoAlignmentConflict",
    ),
    "ExecutionRetry": (
        "NoCachedExecution", "NoColdExecution", "NoDoubleResend", "NoParentRead",
        "NoPayloadRetry", "NoOtherHeadRetry", "NoCanonicalCompletion", "NoMixedRetry",
    ),
    "CommitStorage": (
        "NoPendingWrite", "NoDirectRetry", "NoRepeatedWrite", "NoLostPending",
        "NoReplayWrite", "NoColdAfterRepeat", "NoReopenAfterSave",
    ),
    "ShutdownRace": (
        "NoExitWins", "NoClosingPrevote", "NoClosingPrecommit", "NoBothClosingVotes",
    ),
    "CheckpointExit": (
        "NoReopenBeforeProposal", "NoReopenAfterProposal", "NoReopenAfterAccept",
        "NoReopenAfterPrevote", "NoReopenAfterPrecommit", "NoReopenAfterReadMiss",
    ),
    "CommitReplay": (
        "NoColdReplay", "NoSavedReplay", "NoPollBeforeHandshake", "NoPollDuringReplay",
        "NoPollAfterReplay", "NoEarlyKey", "NoLateTrust", "NoSavedHalt",
        "NoReplayRetry",
    ),
    "CommitRefresh": (
        "NoSignedExit", "NoDecidedExit", "NoPendingExit", "NoDurableExit",
        "NoLatePrecommit", "NoLateCommit", "NoStaleSubmission", "NoCommitWins",
    ),
    "ProposalRefresh": (
        "NoPlaceholderExit", "NoRejectedExit", "NoEnvelopeExit", "NoAcceptedExit",
        "NoLateJudgment", "NoRecoveryAfterAccept", "NoBlockVoteExit",
    ),
    "GenerationExit": (
        "NoExitBeforeVote", "NoExitAfterPrevote", "NoExitAfterPrecommit", "NoPressurePrecommit",
    ),
    "FirstVote": (
        "NoPendingPrevote", "NoMatchedPrevote", "NoCachedPrevote",
        "NoLimitNil", "NoGenerationNil", "NoHaltBeforeVote",
    ),
    "Admission": (
        "NoExecWait", "NoExecRefreshed", "NoPendingInstall", "NoUnseenLanding",
        "NoUnseenGeneration", "NoHaltBeforeExec", "NoHaltAfterWrite", "NoHaltAfterStart",
    ),
    "FinalizeHandover": (
        "NoEarlyReturn", "NoFallbackWait", "NoThirdWait", "NoMinorityProgress", "NoLateRecovery",
    ),
    "FallbackKeys": (
        "NoListThird", "NoListLate", "NoListCached", "NoListCold",
        "NoListResume", "NoListCandidate", "NoListInherited", "NoListPrefetch",
        "NoCacheLoss", "NoMissingListRecord", "NoTrustedWait", "NoRefetchedPending", "NoRefetchedCommit",
        "NoStoredUntrusted", "NoStoredTrusted",
        "NoLostPendingList", "NoTrustBeforeRedo", "NoTrustDuringRedo", "NoColdListCommit",
    ),
    "SnapshotBoundary": (
        "NoFrozenSeats", "NoLowSnapshot", "NoStaleBoundary", "NoNextStore",
        "NoSecondRetry", "NoStaleAgain", "NoRefreshedSigners",
        "NoIncludedAtLimit", "NoFinalAtLimit", "NoMatchedAtLimit", "NoAdoptedAtLimit",
        "NoFallbackRelease", "NoCandidateRelease",
    ),
    "SnapshotReplay": (
        "NoPendingSnapshot", "NoCommittedSnapshot", "NoLiveStoreRetry", "NoSavedStoreRetry",
        "NoLiveRelease", "NoSavedRelease",
    ),
    "SnapshotRelease": (
        "NoPendingAnchor", "NoPersistedAnchor", "NoRestoredLimit",
        "NoSecondIncluded", "NoSecondFinal", "NoSecondMatch", "NoLiveResume", "NoSavedResume",
    ),
    "StakeSwitch": (
        "NoLaterStakePin",
        "NoFirstBondSet", "NoQueuedBonds", "NoBondedSigners", "NoMaximumUpdate",
        "NoEqualStake", "NoBriefFallback", "NoCandidateReturn", "NoDeferredFallback",
    ),
    "SeatTurnover": (
        "NoVacatedSeat", "NoEqualReplacement", "NoPairUpdate",
        "NoBoundaryRegistration", "NoBoundaryExit", "NoOldSigner", "NoNewSigner",
        "NoVacancyFallback", "NoExitingSigner",
    ),
    "SeatRefresh": (
        "NoStableRefresh", "NoFallbackRefresh", "NoDeferredPair", "NoLastFallback",
        "NoLastOriginal", "NoContinuedSeat", "NoRecoveredSeat", "NoDeferredSeat",
    ),
    "MissEligibility": (
        "NoSharedCharge", "NoSeatedObserver", "NoContinuedCount", "NoLastFallbackParent",
        "NoFirstCandidateMiss", "NoSharedReset", "NoCandidateReset",
        "NoDelayedReset", "NoMissAfterReset", "NoLateCharge", "NoUnconfirmedReturn",
    ),
    "MissRelease": (
        "NoCompoundedFee", "NoReleaseAtStore", "NoReducedPower", "NoLateRelease",
        "NoUnmappedMiss", "NoIneligibleKey", "NoReducedSigner",
    ),
    "MissReturn": (
        "NoRetakenFallback", "NoRetainedWeight", "NoRestoredWeight", "NoRestoredGroup",
        "NoPendingRetake", "NoRestoredQuorum",
    ),
    "MissRetry": (
        "NoRolledBackFee", "NoSecondRollback", "NoChargedRetry", "NoResetOnRetry",
        "NoDeferredCharge", "NoRestoredAfterRetry", "NoTemporaryFallback",
    ),
    "CommitteeRotation": (
        "NoQueuedFallback", "NoWeightedMajority", "NoExactTwoThirds", "NoFallbackQuorum",
        "NoFallbackRetained", "NoReturnToCandidate", "NoPartialRotation", "NoSameMembers",
        "NoBeforeCommitCut", "NoAfterCommitCut", "NoLiveRotation", "NoSavedRotation",
    ),
    "FallbackHandover": (
        "NoLocalPlaceholder", "NoPeerListWait", "NoDecidedListWait", "NoListAfterExecution",
        "NoPendingFallback", "NoLocalHandover", "NoPeerHandover", "NoColdHandover", "NoStoredHandover",
    ),
    "RosterWait": (
        "NoHeldMajority", "NoThreeAhead", "NoBothNeeded", "NoJointResume", "NoLateCatchUp",
        "NoBlockAfterPeer", "NoNilAfterPeer", "NoMixedDelivery", "NoResumeVoting",
    ),
    "RosterLimit": ("NoRosterIncluded", "NoRosterFinal", "NoRosterMatched"),
    "RosterProgress": (
        "NoSignedBeforePoll", "NoSecondLimit", "NoSecondPollCommit", "NoUnpolledPair",
        "NoIndependentDecision",
    ),
    "ProposalWait": (
        "NoLateWait", "NoLateResume", "NoLateProposal", "NoLateDirectApply",
        "NoThirdPause", "NoThirdProgress",
        "NoInvalidReject", "NoAnchorRetry", "NoSoloRecovery",
    ),
    "ConsensusLifecycle": ("NoDelayedCommit", "NoDoubleWaitRecovery"),
    "Anchor": (
        "NoLagWait", "NoOfflineWait", "NoTimeoutWait", "NoL1Recovery",
        "NoContradiction", "NoBothWaits", "NoFreshVote", "NoRepeatNil", "NoThirdReject",
    ),
    "Settlement": (
        "NoFirstCut", "NoSecondCut", "NoSkippedCut", "NoEqualTip", "NoOvertaken",
        "NoMissingParent", "NoShortCuts", "NoBadCutEL", "NoBadCutComet", "NoSuffixBlobs",
        "NoSignalRevert", "NoForeignParent", "NoInteriorProof", "NoSecondCutConflict",
    ),
    "ProposerRestore": ("NoAlignedVote", "NoTrustedNil", "NoNilWait", "NoMinorityNil"),
    "JoinRefresh": (
        "NoParentReady", "NoLaterFinality", "NoNewTargetWait", "NoNewRecordWait",
        "NoLateRecord", "NoNewTargetReady", "NoPausedMatch", "NoPausedAtTip",
        "NoLaterObservation", "NoEarlierRecord", "NoEarlierMatch", "NoLaterRecord",
        "NoFirstEarlierRead", "NoFirstEarlierMatch", "NoEarlierAtTip", "NoEarlierBelowTip",
        "NoBaseResume", "NoFirstResume", "NoRootResume", "NoLaterResume", "NoReadyResume",
        "NoEvenAtBase", "NoEvenMatched",
    ),
    "HaltedJoin": (
        "NoTipBackfill", "NoTipFirst", "NoTipFresh", "NoTipUnmatched",
        "NoTipMissingRecord", "NoTipRechecked",
        "NoTipShallow", "NoTipGenesis", "NoTipAncestor", "NoTipPenultimate",
        "NoTipBeforeMatch", "NoTipRetained",
    ),
    "FullNodeResume": (
        "NoResumeLag", "NoResumeFirst", "NoResumeAwaitRecord", "NoResumeLatest",
        "NoResumeRefresh", "NoResumeAfterReadMiss",
    ),
    "StateSync": (
        "NoHaltedTip", "NoPostCommitRestart", "NoAtOrigin", "NoBadOrigin",
        "NoFirstOffset", "NoSecondOffset",
        "NoThirdOffset", "NoShallowSync", "NoSkippedImport", "NoAheadOfL1", "NoMissingBaseState",
        "NoAheadIncluded", "NoAheadRepoll", "NoAheadReady",
        "NoBadCommit", "NoConsumedRetry",
        "NoEarlyRoot", "NoReadRetry", "NoImportExit", "NoShortHistory", "NoBadGenesis",
        "NoForeignImport", "NoMissingRecord", "NoSourceRefusal", "NoCorrectedStart",
        "NoMissingRPC", "NoForeignChain",
        "NoWrongRoot", "NoBadFirstLink", "NoBadSecondLink", "NoBadAppHash", "NoRebootstrap",
        "NoParamReject", "NoHalfInstall", "NoCommitRetry", "NoReadyRetry", "NoBlockReplay",
        "NoCatchUpFence", "NoFenceLift",
        "NoSupersededImport", "NoSyncRecovery", "NoLateGeneration", "NoPendingAdmission",
        "NoMovingTarget", "NoJoinedConflict", "NoJoinVote",
    ),
    "RecoveryRace": (
        "NoLandFirst", "NoRecoverFirst", "NoBeforeStart", "NoNonceCancel",
        "NoExpiredAuth", "NoLateSubmission", "NoNewLanding", "NoOldCutAfterRecovery",
    ),
    "RecoveryGeneration": (
        "NoQuietRecovery", "NoSupersededRestart", "NoSupersededObserver",
        "NoNewerProposal", "NoNewerDecision", "NoWrongFallback", "NoStartMismatch",
        "NoStartCometMismatch", "NoStartMatch", "NoDiscard", "NoDomainRetry", "NoBothDomains",
    ),
    "WalReplay": (
        "NoKeptLock", "NoMissingMarker", "NoSameBlock", "NoBelowThird",
        "NoAtThird", "NoUnlock", "NoFreshPol", "NoSplitRound", "NoContinuousLock",
    ),
    "StoreRestore": (
        "NoOlderApp", "NoHomeReplay", "NoRestoredWait", "NoRestoredResume", "NoRestoredPending",
        "NoUntrustedCleanup", "NoLateRestoreTrust",
    ),
    "SignerRestart": (
        "NoLivePending", "NoSyncHandshake", "NoFreshCheck", "NoResumePending",
        "NoReplayCommit", "NoRetryConflict", "NoEarlierStep", "NoUnsentRestart",
        "NoUnsentWait", "NoUnsentReplay", "NoRebuiltWait", "NoRebuiltStall", "NoRebuiltResume",
        "NoUncertainHistory", "NoRestartMissing", "NoRestartMismatch",
    ),
    "Checkpoint": (
        "NoParentMatch", "NoAboveParent", "NoAnchorConflict", "NoAhead", "NoPending",
        "NoMatchedLock", "NoAheadNil", "NoAlertBeforePoll",
        "NoHaltBeforeProposal", "NoHaltBetweenVotes", "NoHaltAfterNil",
        "NoRejoin", "NoPendingReadMiss", "NoELConflict", "NoLateTarget", "NoLateConflict",
        "NoRecordRetry", "NoWrongPin", "NoWrongPinAfterWait", "NoRecordConflict", "NoCometConflict",
        "NoLostTrustBeforeSign", "NoLostTrustAfterSign",
    ),
    "Backpressure": (
        "NoAtLimit", "NoIncluded", "NoFinalOnly", "NoAdopted", "NoTwoLandings",
        "NoWhileSyncing", "NoStaleReject",
    ),
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path, help="path to tla2tools.jar")
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--scenario", choices=WITNESSES, help="run only this scenario")
    scope.add_argument("--modules-only", action="store_true", help="check alignment modules with SANY")
    parser.add_argument("--traces", action="store_true", help="show reachability traces")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    sources = {path.name: path.read_bytes() for path in HERE.glob("*.tla")}
    if args.scenario is None:
        from alignment.check import check_modules

        check_modules(jar, sources)
        if args.modules_only:
            return
    scenarios = [args.scenario] if args.scenario else WITNESSES
    for scenario in scenarios:
        check(scenario, sources, jar, args.traces)


def check(scenario, sources, jar, traces):
    print(f"Checking {scenario}", flush=True)
    command = [
        "-XX:+UseParallelGC", "-cp", str(jar),
        "tlc2.TLC", "-workers", "1", "Etna",
    ]
    normal = (HERE / f"{scenario}.cfg").read_text()
    # RosterProgress explores both voting orders beyond catch-up, including
    # decisions by B alone. Its liveness graph spans all temporal branches.
    # Witness runs skip that pass and keep the default heap.
    temporal_timeout = {
        "RosterProgress": 3600,
        "StateSync": 900,
        "RosterLimit": 240,
        "JoinRefresh": 240,
        "Backpressure": 240,
        "ProposerRestore": 240,
        "SnapshotBoundary": 240,
        "SnapshotReplay": 240,
        "SnapshotRelease": 240,
        "StakeSwitch": 240,
        "SeatTurnover": 240,
        "SeatRefresh": 240,
        "MissRelease": 240,
        "MissEligibility": 240,
        "MissReturn": 240,
        "MissRetry": 240,
    }.get(scenario, 60)

    for witness in (None, *WITNESSES[scenario]):
        with TemporaryDirectory() as work:
            for name, source in sources.items():
                Path(work, name).write_bytes(source)
            # Once the full run passes, reachability needs the same state
            # graph and invariants, without recomputing temporal properties.
            config = normal
            if witness:
                config = "".join(
                    line for line in normal.splitlines(keepends=True)
                    if line.strip() not in {"PROPERTY Order", "PROPERTY Progress", "PROPERTY ResumeProgress"}
                )
                config += f"\nINVARIANT {witness}\n"
            Path(work, "Etna.cfg").write_text(config)
            heap = "1536m" if scenario == "RosterProgress" and not witness else "256m"
            run = subprocess.run(
                # TLC extracts shared module names into the JVM temporary directory.
                ["java", f"-Djava.io.tmpdir={work}", f"-Xmx{heap}", *command], cwd=work,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, timeout=60 if witness else temporal_timeout,
            )

        if witness:
            # TLC exit 12 alone could be an unrelated invariant failure.
            message = f"Error: Invariant {witness} is violated."
            ok = run.returncode == 12 and message in run.stdout.splitlines()
        else:
            ok = (
                run.returncode == 0
                and "Finished checking temporal properties" in run.stdout
                and "Model checking completed. No error has been found." in run.stdout
            )
        if not witness or traces or not ok:
            print(run.stdout, end="")
        if not ok:
            raise SystemExit(f"Unexpected TLC result for {witness or 'normal'} (exit {run.returncode})")
        if witness:
            print(f"Reached {witness[2:]}")


if __name__ == "__main__":
    main()
