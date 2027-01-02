"""Check that isolated TLA+ rule changes break the intended safety or progress property."""

import argparse
import subprocess
from functools import partial
from pathlib import Path

import anchor_rpc
import bond
import charge
import check
import cutover
import delivery
import forfeit
import handover_delay
import host_restart
import interrupted
import key_retry
import live_switch
import lander_reorg
import overlap_trust
import peer_gap
import pending
import persistence
import promotion
import registration
import seat_race
import proof_pair
import proof_service
import proof_success
import proposer
import pruned_join
import pruned_peer
import reference
import final_reorg
import recovery_lag
import recovery_node
import recovery_quorum
import recovery_reorg
import recovery_confirm
import recovery_finality
import recovery_fresh
import recovery_rounds
import recovery_rollover
import recovery_store
import recovery_engine
import recovery_views
import recovery_branch
import recovery_roster
import recovery_key_return
import recovery_offline
import recovery_threshold
import recovery_weight
import recovery_return
import recovery_catchup
import recovery_joint
import recovery_vote
import peer_pool
import reorg
import resubmit
import rejoin
import remote_archive
import restart
import resume_chain
import retired
import rollout
import runner_loop
import same_block
import snapshot_archive
import snapshot_reorg
import three_landers
import unzen_start
import withdrawal


# Some live comparisons index inputs and leave event order to the independent
# peer. Check event coverage on TLC exports even when no peer is running.
def event_baseline(index, events):
    def validate(histories):
        logs = index(histories)
        for key, rows in logs.items():
            actual = tuple(row.event for row in rows)
            if actual != events(key):
                raise SystemExit(f"Unexpected {index.__module__} events for {key}: {actual}")
        return logs
    return validate


def gap_events(key):
    gap, cut, _ = key
    # Optional original reply, loss, retry, then two replies at the overlap.
    retry = (1,) + (2,) * cut + (3, 4, 1, 2)
    overlap = (1, 2, 2, 5, 6, 7)
    # Each remaining successor through Tip = 6 permits one verify/save/apply.
    return retry + overlap + (1, 2, 5, 6, 7) * (6 - gap - 1) + (8,)


def pruned_events(key):
    base, offer = key
    # A short prefix requires another advertisement before the two replies
    # at base. Otherwise both replies belong to the initial delivery.
    if offer < base:
        prefix = (4,) * offer + (5,) * (offer - 1) + (3, 4, 4, 5)
    else:
        prefix = (4,) * (base + 1) + (5,) * (base - 1)
    suffix = 6 - base  # Heights above the overlap through Tip.
    return (1, 2, 3) + prefix + (4,) * suffix + (5,) * suffix + (6,)


def resume_events(key):
    _, _, late = key
    # Release finality before launch or after replay and the intermediate match.
    return (1, 2, 3, 4, 5, 5, 6, 7, 8) if late else (1, 2, 3, 7, 4, 5, 5, 8)


def rpc_baseline(histories):
    logs = anchor_rpc.histories(histories)
    for mode, rows in logs.items():
        samples = anchor_rpc.DRIVEN[mode]
        expected = [(1, 0), (4, 0)]  # Cold proposal miss.
        for sample in samples:
            expected.append((1, sample))
            if sample != 3:  # No numbered read after an RPC error.
                expected.append((2, sample))
            if sample in (1, 2, 7, 8, 9):  # Lagging tip needs a raw header.
                expected.append((3, sample))
        # Payload and commit, integrity error or persistent conflict, then reopen.
        if samples[-1] == 4:
            finish = (5, 6, 8)
        elif samples[-1] in (6, 7):
            finish = (10, 9)
        else:
            finish = (7, 9)
        expected.extend((event, 0) for event in finish)
        if [(row.event, row.sample) for row in rows] != expected:
            raise SystemExit(f"Incomplete or reordered RPC events for mode {mode}")
    return logs


def reference_baseline(histories):
    paths = reference.group(histories)
    for key, branches in paths.items():
        age, _, rival = key
        for rows in branches.values():
            # A failed submission or stale proof may require another poll.
            # Only a rival already at the target can skip settlement before idle.
            last = rows[-2]
            expected = (0, 2) if rival == 4 else (1, 3)
            if (rows[0].check_age != age or (last.receipt, last.outcome) != expected
                    or last.checkpoint != 4 or rows[-1].checkpoint != 4):
                raise SystemExit(f"Incomplete reference checks before idle for {key}")
    return paths


BASELINES = {
    "RecoveryViewsTrace": (recovery_views.Row, recovery_views.index),
    "RecoveryBranchTrace": (recovery_branch.Row, recovery_branch.index),
    "RecoveryRosterTrace": (recovery_roster.Row, recovery_roster.index),
    "RecoveryOfflineTrace": (recovery_offline.Row, recovery_offline.index),
    "RecoveryKeyReturnTrace": (recovery_key_return.Row, recovery_key_return.index),
    "RecoveryThresholdTrace": (recovery_threshold.Row, recovery_threshold.index),
    "RecoveryWeightTrace": (recovery_weight.Row, recovery_weight.index),
    "RecoveryReturnTrace": (recovery_return.Row, recovery_return.index),
    "RecoveryCatchupTrace": (recovery_catchup.Row, recovery_catchup.grid),
    "RecoveryJointTrace": (recovery_joint.Row, recovery_joint.index),
    "RecoveryEngineTrace": (recovery_engine.Row, recovery_engine.index),
    "RecoveryQuorumTrace": (recovery_quorum.Row, recovery_quorum.index),
    "RecoveryRoundsTrace": (recovery_rounds.Row, recovery_rounds.index),
    "RecoveryFreshTrace": (recovery_fresh.Row, recovery_fresh.index),
    "RecoveryConfirmTrace": (recovery_confirm.Row, recovery_confirm.index),
    "RecoveryFinalityTrace": (recovery_finality.Row, recovery_finality.index),
    "RecoveryRolloverTrace": (recovery_rollover.Row, recovery_rollover.index),
    "RecoveryStoreTrace": (recovery_store.Row, recovery_store.index),
    "RecoveryVoteTrace": (recovery_vote.Row, recovery_vote.index),
    "FinalReorgTrace": (final_reorg.Row, final_reorg.index),
    "RecoveryLagTrace": (recovery_lag.Row, recovery_lag.index),
    "RecoveryNodeTrace": (recovery_node.Row, recovery_node.index),
    "RecoveryReorgTrace": (recovery_reorg.Row, recovery_reorg.index),
    "SnapshotReorgTrace": (snapshot_reorg.Row, snapshot_reorg.index),
    "LanderReorgTrace": (lander_reorg.Row, lander_reorg.group),
    "ReorgTrace": (reorg.Row, reorg.index),
    "RunnerLoopTrace": (runner_loop.Row, runner_loop.index),
    "CollectionTrace": (runner_loop.CollectionRow, runner_loop.collection_index),
    "ReferenceTrace": (reference.Row, reference_baseline),
    "PeerHeadTrace": (peer_pool.HeadRow, peer_pool.head_index),
    "PeerPoolTrace": (peer_pool.Row, peer_pool.index),
    "ResubmitTrace": (resubmit.Row, resubmit.index),
    "ThreeLanderTrace": (three_landers.Row, three_landers.index),
    "ProofPairTrace": (proof_pair.Row, proof_pair.index),
    "SameBlockTrace": (same_block.Row, same_block.group),
    "PendingTrace": (pending.Row, pending.index),
    "HostRestartTrace": (host_restart.Row, host_restart.index),
    "WalTrace": (restart.WalRow, partial(restart.index, expected=restart.WAL)),
    "KeyRetryTrace": (key_retry.Row, key_retry.index),
    "PersistenceTrace": (persistence.Row, persistence.index),
    "PromotionTrace": (promotion.Row, promotion.index),
    "LiveSwitchTrace": (live_switch.Row, partial(live_switch.index, expected=live_switch.DRIVEN)),
    "ChargeTrace": (charge.Row, charge.group),
    "OverlapTrustTrace": (overlap_trust.Row, overlap_trust.group),
    "BondTrace": (bond.Row, bond.histories),
    "SeatRaceTrace": (seat_race.Row, seat_race.histories),
    "ForfeitTrace": (forfeit.Row, partial(forfeit.index, expected=forfeit.SCHEDULES)),
    "RegistrationTrace": (registration.Row, partial(registration.index, expected=registration.DRIVEN)),
    "WithdrawalTrace": (withdrawal.Row, partial(withdrawal.index, expected=withdrawal.DRIVEN)),
    "DeliveryTrace": (delivery.Row, delivery.group),
    "PeerGapTrace": (peer_gap.Row, event_baseline(peer_gap.index, gap_events)),
    "ProposerTrace": (proposer.Row, event_baseline(
        proposer.index, lambda source: (1, 2, 3) if source == 1 else (1, 3))),
    "RetiredTrace": (retired.Row, retired.shutdown_paths),
    "RejoinTrace": (rejoin.Row, rejoin.shutdown_paths),
    "ProofSuccessTrace": (proof_success.Row, partial(proof_success.index, expected=proof_success.DRIVEN)),
    "UnzenStartTrace": (unzen_start.Row, partial(unzen_start.index, expected=unzen_start.DRIVEN)),
    "AnchorRpcTrace": (anchor_rpc.Row, rpc_baseline),
    "ResumeChainTrace": (resume_chain.Row, event_baseline(resume_chain.index, resume_events)),
    "SnapshotArchiveTrace": (snapshot_archive.Row, partial(snapshot_archive.index, expected=snapshot_archive.EXPORT)),
    "CutoverTrace": (cutover.Row, cutover.shutdown_paths),
    "RolloutTrace": (rollout.Row, partial(rollout.index, expected=rollout.DRIVEN)),
    "InterruptedTrace": (interrupted.Row, interrupted.shutdown_paths),
    "PrunedPeerTrace": (pruned_peer.Row, event_baseline(pruned_peer.index, pruned_events)),
    "HandoverDelayTrace": (handover_delay.Row, handover_delay.group),
    "RemoteArchiveTrace": (remote_archive.Row, partial(remote_archive.index, expected=remote_archive.EXPORT)),
    "ProofServiceTrace": (proof_service.Row, partial(proof_service.index, expected=proof_service.DRIVEN)),
    "PrunedJoinTrace": (pruned_join.Row, partial(pruned_join.index, expected=pruned_join.EXPORT)),
}


# Change one transition at a time. Use only the scenarios' exported inputs,
# without implementation logs that could exclude the changed behavior.
SUITES = {
    "RecoveryKeyReturnTrace": ("RecoveryKeyReturn", "KeyOrder", (
        ("land only the first block", "LandAt(endpoint)", "LandAt(7)"),
        ("report the live tip on Info", "!.reply = peer.disk", "!.reply = tip"),
        ("target the saved anchor", "!.target = checkpoint", "!.target = peer.stored"),
        ("trust the unseen endpoint", "peer.disk >= checkpoint", "TRUE"),
        ("require a block beyond the target", "peer.disk >= checkpoint", "peer.disk > checkpoint"),
        ("start both cases with the key", "THEN 1 ELSE 0", "THEN 1 ELSE 1"),
        ("match on EL execution alone", "peer.cursor >= peer.target", "peer.el >= peer.target"),
        ("restart before the match", r"peer.route = 0 /\ matched = peer.target", "peer.route = 0"),
        ("rejoin without the key", r"peer.route # 0 /\ Rejoin", "Rejoin"),
        ("label a restart as a direct launch", "!.route = 2", "!.route = 1"),
        ("read the new votes as precommits", "THEN Keys(votes)", "THEN Keys(prevotes)"),
        ("carry a prevote into the next block", "prevotes' = {}", "prevotes' = prevotes"),
        ("substitute the old signing pair", "THEN Keys(prior')", "THEN Keys(AB)"),
        ("forget the carried votes at 13", "ELSE signed11", "ELSE 0"),
        ("reuse the old anchor after rejoining", "Live(tip',checkpoint,", "Live(tip',6,"),
        ("claim the new list before syncing", "peer.stored,peer.selected,", "peer.stored,Keys(active),"),
        ("report a match from the target alone", "peer.target,matched,", "peer.target,peer.target,"),
    )),
    "RecoveryOfflineTrace": ("RecoveryOffline", "OfflineOrder", (
        ("use the old pair for the first new vote", r"THEN active ELSE active", r"THEN AB ELSE active"),
        ("count the absent signer", r"ELSE active \ {C}", "ELSE active"),
        ("let one prevote release precommits", "2*Cardinality(active)", "Cardinality(active)"),
        ("carry a prevote across blocks", "tip' > tip THEN {}", "tip' > tip THEN prevotes"),
        ("copy the live head to a stopped app", "IF peer.up THEN Live", "IF TRUE THEN Live"),
        ("lose the queued list on stop", "!.up = FALSE", "!.up = FALSE, !.selected = 3"),
        ("stop after saving the selection", "IF MissNine /\\ phase' =", "IF FALSE /\\ phase' ="),
        ("learn the next list on stop", "!.up = FALSE", "!.up = FALSE, !.selected = IF MissNine THEN Survivor ELSE peer.selected"),
        ("report live height in the handshake", "!.reply = common", "!.reply = tip"),
        ("ignore the shorter EL", "peer.el < peer.disk THEN peer.el", "FALSE THEN peer.el"),
        ("omit the handshake replay", "THEN peer.el ELSE replayed", "THEN 0 ELSE replayed"),
        ("mislabel peer catch-up as replay", "peer.el <= peer.disk", "TRUE"),
        ("treat a missing 9 as saved", "peer.el <= peer.disk", "peer.el <= 9"),
        ("report replay before applying the block", "peer'.cursor > peer.cursor", "peer'.el > peer.cursor"),
        ("report the disk anchor on open", "THEN Block(peer.reply)[9]", "THEN peer.stored"),
        ("report the disk selection on open", "THEN Block(peer.reply)[14]", "THEN peer.selected"),
        ("advance the running app to the newest file on launch", "!.route = 1", "!.route = 1, !.cursor = peer.disk"),
        ("lose the last app file during EL replacement", "!.el = @-1", "!.el = @-1, !.disk = @-1"),
        ("trust only the old anchor", "!.target = checkpoint", "!.target = peer.stored"),
        ("take the follower route", "!.route = 1", "!.route = 2"),
        ("skip a missing execution block", "!.el = @+1", "!.el = @+2"),
        ("substitute the launch checkpoint", "!.stored = r[9]", "!.stored = peer.target"),
        ("replay the signing list instead of the queued list", "!.selected = r[14]", "!.selected = r[12]"),
        ("learn the list one block late", "!.selected = r[14]", "!.selected = IF peer.disk = 8 THEN 3 ELSE r[14]"),
        ("rejoin before applying a missed block", r"/\ peer.cursor = tip", r"/\ peer.cursor <= tip"),
        ("open before the late landing", 'IF Late THEN "run"', 'IF FALSE THEN "run"'),
        ("attribute the wait to C", "THEN Keys(prevotes)", "THEN Keys({C})"),
        ("convert the lone prevote to a precommit", "THEN Keys(votes)", "THEN Keys(prevotes)"),
        ("report current votes as the carried commit", "Keys(voters),Keys(prior)", "Keys(voters),Keys(voters)"),
    )),
    "RecoveryRosterTrace": ("RecoveryRoster", "RosterOrder", (
        ("reuse X instead of Y", 'THEN "X" ELSE "Y"', 'THEN "X" ELSE "X"'),
        ("keep both receipts", 'IF depth = 1 THEN {"X"} ELSE {}', "receipts"),
        ("remove both updates at depth one", "SubSeq(chain,1,Latest-depth)", "SubSeq(chain,1,2)"),
        ("skip a one-block replacement", r'Latest = 4 /\ depth > 0', r'Latest = 4 /\ depth > 1'),
        ("report pending keys as final", "Keys(Roster(Final))", "Keys(Roster(Latest))"),
        ("prefer the earlier list", r'IF "Y" \in Included(h)', "IF FALSE"),
        ("reuse the anchor", "anchor' = Roster(Final)", "anchor' = anchor"),
        ("skip a validator update", "queued' = Roster(Final)", "queued' = queued"),
        ("activate one block early", "active' = queued", "active' = Roster(Final)"),
        ("sign with the original pair", "signing' = active", "signing' = AB"),
        ("count departed keys", r'key \in active \ votes', r'key \in AB \ votes'),
        ("accept half the power", "2*Cardinality(active)", "Cardinality(active)"),
        ("carry the current votes", "prior' = voters", "prior' = votes"),
        ("record the current pair as the next pair", "Keys(active),Keys(queued)", "Keys(signing),Keys(queued)"),
        ("include an unchanged member", r"Keys(queued \ active)", "Keys(queued)"),
        ("omit the removals", r"Keys(active \ queued)", "0"),
        ("compare to the current signing set", r"Keys(queued \ active)", r"Keys(queued \ signing)"),
    )),
    "RecoveryThresholdTrace": ("RecoveryThreshold", "ThresholdOrder", (
        ("use the pending threshold", "IF Final >= 3 THEN Pending", "IF head >= 3 THEN Pending"),
        ("keep the replaced update", "IF first = 1 THEN mode", "IF first # 0 THEN mode"),
        ("force fallback at equality", "BelowMinimum == Settled = 2", r"BelowMinimum == Settled \in {0,2}"),
        ("ignore the ordinary increase", "BelowMinimum == Settled = 2", "BelowMinimum == FALSE"),
        ("report a forced switch as low stake", "IF Settled = 3 THEN 2", "IF Settled = 3 THEN 1"),
        ("ignore a lower minimum", "anchor' = Settled", "anchor' = (IF Settled = 1 THEN 0 ELSE Settled)"),
        ("skip the sibling", 'replace = 1 -> "swap"', 'FALSE -> "swap"'),
        ("never select fallback", "queued' = Flag(Reason # 0)", "queued' = 0"),
        ("activate one block early", "active' = queued", "active' = Flag(Reason # 0)"),
        ("keep the previous signers", "signing' = active", "signing' = signing"),
        ("count B after stopping", "Flag(ReadyA) + Flag(online)", "Flag(ReadyA) + 1"),
        ("use the proposal's queued power", "IF active = 1 THEN 2", "IF queued = 1 THEN 2"),
        ("carry candidate power into fallback", "IF active = 1 THEN 2", "IF active = 1 THEN 5"),
        ("vote before polling", "view + 4 > tip", "view + 4 >= tip"),
        ("apply beyond the local pin", "app < view+4", "TRUE"),
        ("omit the local block", "tip,app,stored,anchor,", "tip,app,app,anchor,"),
        ("omit A's vote", "12 + Flag(ReadyA)", "12"),
    )),
    "RecoveryWeightTrace": ("RecoveryWeight", "WeightOrder", (
        ("accept exactly two thirds", "3 * Sum(v) > 2", "3 * Sum(v) >= 2"),
        ("count keys instead of power", "3 * Sum(v) > 2 * Sum(Peers)",
         r"(A \in v \/ B \in v) /\ 3 \in v /\ 4 \in v"),
        ("miss the extra unit", "<<1,1,2,heavy>>", "<<1,1,2,2>>"),
        ("vote at the unsettled limit", "view[i] + 4 > Tip", "view[i] + 4 >= Tip"),
        ("apply beyond the pin", "app[i] < view[i]+4", "TRUE"),
        ("wake B early", "L1!Latest = 4+replace", "L1!Latest = 3+replace"),
        ("skip the sibling", r'replace = 1 /\ L1!First = 1', "FALSE"),
        ("keep the old receipt", "L1!Receipt,", "IF L1!First = 2 THEN 3 ELSE L1!Receipt,"),
        ("use latest as finalized", "Checkpoint == L1!Checkpoint", "Checkpoint == L1!Pending"),
        ("infer both stores from app heights", "stored[A],stored[B]", "app[A],app[B]"),
        ("use all voters for the earlier decision", "L1!Mask(decisions[1])", "15"),
    )),
    "RecoveryBranchTrace": ("RecoveryBranch", "BranchOrder", (
        ("advance from latest", "L1!Checkpoint = 9", "L1!Pending = 9"),
        ("keep the first landing", "staged = 1 /\\ L1!Latest = 3", "FALSE"),
        ("replace both branches", "staged = 1 /\\ L1!Latest = 3", "L1!Latest = 3"),
        ("reuse the orphaned receipt", "L1!Receipt,", "IF L1!First = 2 THEN 3 ELSE L1!Receipt,"),
        ("omit the receipt at finality", "L1!Receipt,", "IF L1!Checkpoint = 9 THEN 0 ELSE L1!Receipt,"),
        ("read latest as settled", "L1!Checkpoint-3>>", "L1!Pending-3>>"),
        ("take the wrong peer sample", "JointSample(rows[2]", "JointSample(rows[1]"),
        ("release B a slot early", "L1!Latest = 4+staged", "L1!Latest = 3+staged"),
        ("omit the final slot", "before == IF Step = 1+laggers", "before == IF FALSE"),
        ("skip the peer record after a slot", "Append(before,PeerSample(r,Len(before)))",
         "IF Step = 1+laggers THEN before ELSE Append(before,PeerSample(r,Len(before)))"),
    )),
    "RecoveryViewsTrace": ("RecoveryViews", "ViewsOrder", (
        ("admit two of four", "3 * Cardinality(s) > 2 * Cardinality(Peers)", "Cardinality(s) >= 2"),
        ("use network finality for proposals", "view[i] >= checkpoint", "TRUE"),
        ("count a peer whose app is behind", "app[i] = Tip", "TRUE"),
        ("assign H9 the whole active set", "IF Tip = 8 THEN votes", "IF FALSE THEN votes"),
        ("sign with the stopped peer", "Append(votes,active)", "Append(votes,Peers)"),
        ("let A run past a blocked Finalize", "stored[i] = app[i]", "TRUE"),
        ("report app as Comet store", "Tip,disk,app[A]", "Tip,app[A],app[A]"),
        ("record the wrong WAL end height", "wal' = stored[A]", "wal' = stored[A]+1"),
        ("leave Comet online during reopen", r'm = "stop" -> online \ {A}', 'm = "stop" -> online'),
        ("report the WAL height as Info", "info' = app[A]", "info' = wal"),
        ("skip replay on launch", "replaying' = TRUE", "replaying' = FALSE"),
        ("execute replay before release", "c <= view[i]", r"(c <= view[i] \/ (i = A /\ replaying))"),
        ("retain a completed handshake", "replaying' = (replaying /\\ i # A)", "replaying' = replaying"),
        ("execute without own finality", "c <= view[i]", "c <= checkpoint"),
        ("execute the newest network anchor", "decisions[h-8].anchor", "checkpoint"),
        ("leave safe behind", "<<h,h,c>>", "<<h,h-1,c>>"),
        ("advance finalized to the head", "<<h,h,c>>", "<<h,h,h>>"),
        ("skip a local app height", "app EXCEPT ![i] = stored[i]", "app EXCEPT ![i] = Tip"),
        ("stop the direct release at 5", '[cap EXCEPT ![A] = 8]',
         '[cap EXCEPT ![A] = IF staged = 0 THEN 5 ELSE 8]'),
        ("skip the intermediate pin", '[cap EXCEPT ![A] = 5]', '[cap EXCEPT ![A] = 8]'),
        ("omit the positive round", "Bit(stalled)", "0"),
        ("announce the current tip as confirmed", "Tip-1,Mask", "Tip,Mask"),
        ("use the successor's voters", "votes[Len(votes)-1]", "votes[Len(votes)]"),
    )),
    "RecoveryReturnTrace": ("RecoveryReturn", "ReturnOrder", (
        ("rewrite a finalized ancestor", "SubSeq(chain,1,Latest-1)", '<<"edited",chain[2]>>'),
        ("replace the shared parent", "SubSeq(chain,1,Latest-1)", '<<chain[1],"edited">>'),
        ("finalize one slot early", "Latest - 2", "Latest - 1"),
        ("replace X with another landing", 'Latest-1),"Y"', 'Latest-1),"retry9"'),
        ("retain the removed receipt", "Receipt,Pending", "IF First = 2 THEN 3 ELSE Receipt,Pending"),
        ("omit the replacement landing", '-> "retry9"', '-> "empty"'),
        ("land twice on the retained branch", "Latest = 3 /\\ Pending = 8", "Latest = 3"),
        ("keep the orphaned checkpoint at finality", "Inbox(Final)",
         "IF First = 2 /\\ Final = 3 THEN 9 ELSE Inbox(Final)"),
        ("trust latest instead of finalized", "target' = Checkpoint", "target' = Pending"),
        # Final samples alone cannot distinguish polls at the intermediate pins.
        ("miss the new target after skipping all intermediate pins", "target' = Checkpoint",
         r"target' = (IF Final = 8 /\ readAt = 4 THEN target ELSE Checkpoint)"),
        ("miss the new target after polling at offset 6", "target' = Checkpoint",
         r"target' = (IF Final = 8 /\ readAt = 6 THEN target ELSE Checkpoint)"),
        ("decide ahead of finalized depth", "Tip < Checkpoint + 4", "Tip < Pending + 4"),
        ("assume an unmatched target is ready", "IF app >= target'", "IF TRUE"),
        ("advance the app before launch", r"A \in online /\ app < Tip", "app < Tip"),
        ("launch with the key despite a missing checkpoint", "starts' = <<trusted = target>>", "starts' = <<TRUE>>"),
        ("promote before matching", r"~Keyed /\ trusted = target", "~Keyed"),
        ("collapse the follower restart", "THEN Len(starts) ELSE 0", "THEN 1 ELSE 0"),
        ("stop A instead of B", r"online' = online \ {B}", r"online' = online \ {A}"),
        ("count a stopped peer", "Append(votes,Voters)", "Append(votes,Peers)"),
        ("confirm the latest block", "Tip-1,Mask", "Tip,Mask"),
        ("use the current roster as previous signers", "Mask(votes[Len(votes)-1])", "Mask(online)"),
        ("attribute a commit to its successor's signers", "votes[Len(votes)-1]", "votes[Len(votes)]"),
    )),
    "RecoveryCatchupTrace": ("RecoveryCatchup", "CatchupOrder", (
        ("stop B instead of A before the first landing", r"online' = online \ {A}", r"online' = online \ {B}"),
        ("stop A again instead of B", r"online \ {B}", r"online \ {A}"),
        ("count the offline validator", "Append(votes,Voters)", "Append(votes,Peers)"),
        ("use the current roster as confirmed voters", "Mask(votes[Len(votes)-1],1)", "Mask(online,1)"),
        ("read the newest decision as confirmation", "votes[Len(votes)-1]", "votes[Len(votes)]"),
        ("confirm the tip", "<<Tip-1,Mask", "<<Tip,Mask"),
        ("target the saved anchor instead of the tip", "waited' = Last(files)", "waited' = anchor"),
        ("advance trust while waiting", "UNCHANGED trusted", "trusted' = landing'"),
        ("sync beyond the requested prefix", "![1] = waited]", "![1] = Tip]"),
        ("miss the lowest saved state during sync", "(tags[1]+1)..waited", "(tags[1]+2)..waited"),
        ("promote safe before replay", "![1] = waited]", "![1] = waited, ![2] = waited]"),
        ("promote finalized before replay", "![1] = waited]", "![1] = waited, ![3] = landing]"),
        ("return network height in Info", r"Last(files \cap held)", "Tip"),
        ("reuse disk trust on reopen", "trusted' = IF",
         """trusted' = IF phase = "refresh" THEN anchor ELSE IF"""),
        ("forget an unmatched target", "target' = landing", "target' = IF landing > Last(files) THEN 0 ELSE landing"),
        ("trust beyond the saved head", r"IF landing \in files \cap held", "IF TRUE"),
        ("require a successor at the last saved file", r"IF landing \in files \cap held",
         r"IF landing < Last(files) /\ landing \in files \cap held"),
        ("count a follower as a voter", r"THEN online ELSE online \ {A}", "THEN online ELSE online"),
        ("launch keyed while still behind", "starts' = <<trusted = target>>", "starts' = <<TRUE>>"),
        ("restart before matching the target", r"~Keyed /\ trusted = target", "~Keyed"),
        ("promote safe during untrusted replay", "IF trusted = 0 THEN tags[2] ELSE h", "h"),
        ("clear safe on a zero-safe request", "THEN tags[2] ELSE h", "THEN 0 ELSE h"),
        ("defer the first trusted safe update until keyed", "IF trusted = 0 THEN tags[2]", "IF ~Keyed THEN tags[2]"),
        ("hide safe retained after late match", r"anchor>> \o tags",
         r"anchor>> \o (IF route = 2 THEN [tags EXCEPT ![2] = d] ELSE tags)"),
        ("hide a follower restart", "THEN Len(starts) ELSE 0", "THEN 1 ELSE 0"),
        ("skip the first catch-up block", "h == comet + 1", "h == Tip"),
        ("roll back refreshed trust during replay", r"UNCHANGED <<landing,waited,info,trusted,online",
         r"trusted' = anchor' /\ UNCHANGED <<landing,waited,info,online"),
        ("retain stale trust after takeover", "Poll \\/ (trusted = landing", "Poll \\/ (TRUE"),
        *((f"overshoot trust at {phase}", "trusted' = IF",
           fr"""trusted' = IF landing > release /\ phase = "{phase}" THEN landing+1 ELSE IF""")
          for phase in ("decide", "apply", "live")),
        ("prune the next checkpoint too soon", r"(files \ {anchor})", r"(files \ {anchor+1})"),
    )),
    "RecoveryJointTrace": ("RecoveryJoint", "JointOrder", (
        ("ignore the second interruption", "tip - Plans[i][tip-5]))]", "tip - Plans[i][1]))]"),
        ("discard the newest file with a lagging EL", "tip = 8 THEN files",
         r"tip = 8 THEN All(landing..(tip-1))"),
        ("lose the EL checkpoint state", "landing..end(i)", "(landing+1)..end(i)"),
        ("ignore the EL cutoff", "end(i) == IF tip = 8", "end(i) == IF FALSE"),
        ("lose safe on restart", "THEN tags[i]", "THEN <<tip,landing,landing>>"),
        ("finalize all supplied blocks", "Floor(end(i))", "end(i)"),
        ("target the oldest file while waiting", "THEN Last(files[i]) ELSE 0", "THEN landing ELSE 0"),
        ("drop the checkpoint during sync", "THEN landing..waited[i]", "THEN (landing+1)..waited[i]"),
        ("promote safe on peer sync", "[tags[i] EXCEPT ![1] = waited[i]]",
         "[tags[i] EXCEPT ![1] = waited[i], ![2] = waited[i]]"),
        ("promote finalized on peer sync", "[tags[i] EXCEPT ![1] = waited[i]]",
         "[tags[i] EXCEPT ![1] = waited[i], ![3] = landing]"),
        ("always open the newest file", r"Last(files[i] \cap held[i])", "Last(files[i])"),
        ("always open the engine head", r"Last(files[i] \cap held[i])", "Last(held[i])"),
        ("choose only the oldest file", r"Last(files[i] \cap held[i])", "landing"),
        ("skip to the last file", r"files EXCEPT ![i] = @ \cup {h}", r"files EXCEPT ![i] = @ \cup {tip}"),
        ("skip to the last payload", r"held EXCEPT ![i] = @ \cup {h}", r"held EXCEPT ![i] = @ \cup {tip}"),
        ("resume after the first peer", r"\A i \in Peers : cursor[i] = tip",
         r"\E i \in Peers : cursor[i] = tip"),
        ("skip the last replay forkchoice", "IF h = tip THEN [tags", "IF FALSE THEN [tags"),
        ("confuse current and retained checkpoints", "h,Floor(h),Mask", "h,landing,Mask"),
        ("miss the second restart observation", 'Bit(phase = "cold")', r'Bit(phase = "cold" /\ tip # 7)'),
        ("declare the tip successor-confirmed", "<<tip,landing,tip-1>>", "<<tip,landing,tip>>"),
    )),
    "RecoveryEngineTrace": ("RecoveryEngine", "EngineOrder", (
        ("skip the restart before replay", "Step + 1 = input[5]", "Step = 2 /\\ input[5] = 3"),
        ("skip the restart before the successor", "Step + 1 = input[5]", "Step = 0 /\\ input[5] = 1"),
        ("read the parent after replay", "restored' = tags", "restored' = <<4,4,0>>"),
        ("restore safe to the latest block", "restored' = tags", "restored' = <<tags[1],tags[1],tags[3]>>"),
        ("lose the parent state", "THEN 1 ELSE 3", "THEN 1 ELSE 2"),
        ("lose the new state", "THEN 1 ELSE 3", "THEN 1 ELSE 1"),
        ("report an uncommitted payload as held", "THEN 1 ELSE 3", "THEN 3 ELSE 3"),
        ("drop a payload without finalization", "Accepted -> 5", "Live -> 5"),
        ("submit a rejected proposal", "Accepted -> 5", "TRUE -> 5"),
        ("forget a cold resubmission", "Replay -> 5", "Replay /\\ ~Accepted -> 5"),
        ("omit the successor payload", "3 -> 6", "3 -> 0"),
        ("promote a payload before forkchoice", "before' = tags",
         "before' = IF payload = 0 THEN tags ELSE <<payload,tags[2],tags[3]>>"),
        ("send forkchoice before the first cut", "Live -> <<5,5,1>>", "TRUE -> <<5,5,1>>"),
        ("skip a repeated request", "Replay -> <<5,", "Replay /\\ ~Live -> <<5,"),
        ("replay a saved response on the engine", "Replay -> <<5,", "TRUE -> <<5,"),
        ("assert an untrusted safe head", "IF Missing THEN 0 ELSE 5", "5"),
        ("ask for a newer finalized block", "ELSE 5,1>>", "ELSE 5,2>>"),
        ("clear safe on the unknown hash", "THEN tags[2] ELSE", "THEN 0 ELSE"),
        ("promote safe on the unknown hash", "THEN tags[2] ELSE", "THEN h ELSE"),
        ("hold finality on the unknown hash", "h,safe,request[3]", "h,safe,IF request[2] = 0 THEN 0 ELSE request[3]"),
        ("lose tags at reopen", "h = 0 THEN tags", "h = 0 THEN Idle"),
        ("leave the head at its parent", "<<h,safe,request[3]>>", "<<tags[1],safe,request[3]>>"),
        ("skip the successor", "3 -> <<6,6,2>>", "3 -> Idle"),
    )),
    "RecoveryStoreTrace": ("RecoveryStore", "StoreOrder", (
        ("reuse the previous proposer", "!.proposer = cur.proposer", "!.proposer = s.cur.proposer"),
        ("advance an inactive signer's last vote", "IF who \\in votes THEN h ELSE @", "h"),
        ("leave the previous seen vote set", "!.seen = votes", "!.seen = {}"),
        ("omit the stored parent commit", "!.confirmed = s.seen", "!.confirmed = {}"),
        ("save state with the block", "!.block = h,", "!.block = h, !.comet = h,"),
        ("execute before the first stop", 'After(0,"execute")', '"execute"'),
        ("leave the execution head behind", "!.el = s.block", "!.el = @"),
        ("expose the pending height as committed", "!.pending = s.block,", "!.pending = s.block, !.local = s.block,"),
        ("skip saving the response", "!.response = s.block", "!.response = @"),
        ("leave the app file at its parent", "!.disk = s.pending", "!.disk = @"),
        ("save the old checkpoint", "!.checkpoint = s.anchor", "!.checkpoint = @"),
        ("prune before the save interruption", 'After(3,"prune")', '"prune"'),
        ("leave the old retained file", "!.floor = s.checkpoint", "!.floor = @"),
        ("lose the application commit", "!.commits = @ + 1", "!.commits = @"),
        ("acknowledge a lost reply", 'After(4,"ack")', '"ack"'),
        ("lose the reply", "!.ack = @ + 1", "!.ack = @"),
        ("skip the state write", "!.comet = s.block", "!.comet = @"),
        ("reopen at the consensus height", "!.local = s.disk", "!.local = s.comet"),
        ("reopen with the old trust", "!.trust = 0", "!.trust = @"),
        ("reset the execution head on reopen", "!.local = s.disk,", "!.local = s.disk, !.el = s.disk,"),
        ("authenticate the previous checkpoint", "THEN 0 ELSE record", "THEN 0 ELSE 126"),
        ("count a synchronized store as a replay", "!.replay = todo", "!.replay = 1"),
        ("reuse a response before the app save", 's.local = s.comet -> IF',
         's.local = s.comet -> IF s.response = s.block THEN "record" ELSE IF'),
        ("miss the state-only replay", 's.response = s.block -> "state"', 's.response = s.block -> "record"'),
        ("omit the handshake replay count", "!.replay = todo", "!.replay = 0"),
        ("advance the next checkpoint too far", "!.trust = 128", "!.trust = 129"),
        ("accept a proposal before local finality", "!.accepted = Bit(localOK)", "!.accepted = 1"),
        ("confuse a matching root with the selected child", "tip |-> sibling",
         "tip |-> IF sibling = 2 THEN 0 ELSE sibling"),
        ("invent a landing on the other branch", "IF sibling = 1 THEN 126 ELSE 127", "127"),
        ("restore trust from the latest header", "record == 126 + s.finalized", "record == s.latest"),
        ("execute while the old sibling is current", 'THEN "replace" ELSE "execute"', 'THEN "execute" ELSE "execute"'),
        ("execute immediately on replacement", '!.phase = "wait", !.tip', '!.phase = "execute", !.tip'),
        ("lose the second pending observation", "!.latest = 127 + advance, !.polls = @ + 1",
         "!.latest = 127 + advance, !.polls = @"),
        ("drop the worker refresh", "!.trust = s.latest", "!.trust = @"),
        ("persist the old worker target", "!.checkpoint = s.anchor", "!.checkpoint = s.trust"),
        ("persist the latest landing instead of the anchor", "!.checkpoint = s.anchor", "!.checkpoint = s.latest"),
        ("let the latest landing finalize the EL", "!.settled = s.anchor", "!.settled = s.latest"),
        ("publish a safe head without a matched record", "IF s.trust = 0 THEN 0 ELSE s.block", "s.block"),
        ("lose the safe head on a matched replay", "IF s.trust = 0 THEN 0 ELSE s.block", "0"),
        ("drop the record target on a temporary failure", "!.known = record",
         "!.known = IF advance = 3 THEN 0 ELSE record"),
        ("treat the target as matched without its record", "IF advance = 3 THEN 0 ELSE record", "record"),
        ("lose the second landing during the wait", "!.finalized = 1 + advance", "!.finalized = 1"),
        ("use the intermediate L1 pin on restart", '!.latest = 128, !.finalized = 2]',
         '!.latest = 127, !.finalized = 1]'),
        ("return to the decided checkpoint during refresh", "!.known = s.latest, !.trust = s.latest",
         "!.known = s.checkpoint, !.trust = s.checkpoint"),
    )),
    "RecoveryFinalityTrace": ("RecoveryFinality", "FinalityOrder", (
        ("reuse the fallback committee at 131", "Advance(h130,Signing(mode,131))", "Advance(h130,Fallback)"),
        ("treat inclusion as local finality", "Ballot(First,early)", "Ballot(First,Peers)"),
        ("read every record before preparing", "IF poll = 1 THEN s.local ELSE {}", "s.local"),
        ("require a fresh record to prepare", "actor \\in {Mask({i}) : i \\in s.local}",
         "actor \\in {Mask({i}) : i \\in s.matched}"),
        ("prepare on a different peer", "!.prepared = actor", "!.prepared = 1"),
        ("accept every complete proposal", "!.accepted = IF s.full THEN s.local", "!.accepted = IF s.full THEN Peers"),
        ("lose an immediate rejection", "!.lag = IF s.full THEN Peers \\ s.local", "!.lag = IF s.full THEN {}"),
        ("accept a placeholder", "!.empty = IF s.full THEN {} ELSE Peers", "!.empty = {}"),
        ("count an observer prevote", r"v == s.accepted \cap Voters", "v == s.accepted"),
        ("drop a nil prevote", "!.nilPV = nil", "!.nilPV = {}"),
        ("skip the timeout in mode four", "IF EnoughFor(s.cur.power,v)",
         r"IF mode = 4 \/ EnoughFor(s.cur.power,v)"),
        ("let two thirds lock", "lock == EnoughFor(s.cur.power,s.votes)",
         r'lock == Cardinality(s.votes) >= 2 \/ (s.cur.power["C"] = 2 /\ "C" \in s.votes)'),
        ("only voters lock a decision", "!.locked = IF lock THEN Peers", "!.locked = IF lock THEN Voters"),
        ("drop a nil precommit", "!.nilPC = IF lock THEN {} ELSE Voters", "!.nilPC = {}"),
        ("decide from nil precommits", "IF EnoughFor(s.cur.power,s.commits)", "IF TRUE"),
        ("reuse round zero priorities", "Advance(s.cur,s.cur.power)", "s.cur"),
        ("forget a record on retry", "!.trusted = s.trusted", "!.trusted = {}"),
        ("advance all L1 views before round one", r"s.local \cup Voters", "Peers"),
        ("skip the cold path", "hit == s.accepted", "hit == Peers"),
        ("save before the L1 wait", "!.committed = hit", "!.committed = Peers"),
        ("forget a pending retry", "!.waited = missing", "!.waited = {}"),
        ("miss the other durable writes", "!.ahead = s.committed", "!.ahead = {}"),
        ("claim a cold read before finality", r"!.local = s.local \cup s.waited", "!.local = @"),
        ("drop an observer commit", r"!.committed = @ \cup s.cold", "!.committed = @"),
        ("forget the seen commit", "!.seen = s.commits", "!.seen = {}"),
        ("lose the confirmed parent votes", "!.confirmed = Eligible(Signing(mode,130))", "!.confirmed = {}"),
        ("retain checkpoint 126 while the observer waits", "!.anchored = hit", "!.anchored = {}"),
        ("skip pruning on a cold commit", r"!.pruned = @ \cup s.cold", "!.pruned = @"),
        ("prune the lagging app before its commit", "!.pruned = hit", "!.pruned = Peers"),
        ("leave trust stale", "!.trusted = s.local", "!.trusted = @"),
    )),
    "RecoveryRolloverTrace": ("RecoveryRollover", "RolloverOrder", (
        ("reuse the old signing set", "first == StartSet(Fallback)", "first == StartSet(Power(1,1,2))"),
        ("carry a pending G0 update", "Advance(first,Fallback)", 'Advance(first,Outstanding["B"])'),
        ("reset the live committee on restart", "!.live = s.disk", "!.live = Genesis"),
        ("reopen only A", "!.reopened = Peers", '!.reopened = {"A"}'),
        ("reuse the recovery record after pruning", "!.rechecked = s.finalized", "!.rechecked = G1.start"),
        ("trust the head on restart", "!.rechecked = s.finalized", "!.rechecked = s.disk.h"),
        ("trust the restored file before the L1 read", '!.phase = "recheck", !.live = s.disk',
         '!.phase = "recheck", !.live = s.disk, !.rechecked = s.finalized'),
        ("lose the restart marker", "!.restarted = TRUE", "!.restarted = FALSE"),
        ("drop C from the initial priority tie", "first == StartSet(Fallback)",
         "first == Ranked([power |-> Fallback, priority |-> Zero],Fallback,Power(1,2,3))"),
        ("prepare with a different proposer", "!.prepared = cur.proposer", "!.prepared = 2"),
        ("only voters process the proposal", "!.processed = Peers", "!.processed = Eligible(cur.power)"),
        ("lock at exactly two thirds", "!.locked = EnoughFor(s.signers,v)]\nCompletePrevote",
         "!.locked = TRUE]\nCompletePrevote"),
        ("decide at exactly two thirds", "!.decided = EnoughFor(s.signers,v)", "!.decided = TRUE"),
        ("accept a zero stake snapshot", "valid == MeetsMinimum(candidate)", "valid == TRUE"),
        ("reject the exact stake threshold", "Remainder(p) >= 2", "Remainder(p) > 2"),
        ("skip the generation store", "due == s.generation # G1.generation", "due == FALSE"),
        ("skip the epoch store", r"H \div 128 > s.full \div 128", "FALSE"),
        ("freeze the snapshot height", "!.stamp = H", "!.stamp = @"),
        ("copy active seats on every block", "!.full = IF due THEN H ELSE @", "!.full = H"),
        ("include block transactions in the snapshot", "IF due THEN s.seats",
         r"IF due THEN (IF H = 127 /\ mode \in {3,4} THEN BC ELSE s.seats)"),
        ("substitute a same-power committee", "THEN candidate ELSE Fallback", "THEN BC ELSE Fallback"),
        ("misreport the selection source", "IF valid THEN 2 ELSE 1", "IF valid THEN 1 ELSE 2"),
        ("skip the intermediate ABCI set", "!.appNext = s.live.app", "!.appNext = s.live.current.power"),
        ("promote one height early", "Image(H,prior,next", "Image(H,next,next"),
        ("do not advance priorities", "next == Advance(prior,s.pending)", "next == StartSet(s.pending)"),
        ("lose the latest seen commit", "next,s.commits,s.stored.app", "next,{},s.stored.app"),
        ("confirm the current signers", "!.confirmed = s.live.seen", "!.confirmed = Eligible(cur.power)"),
        ("skip one Comet store", "!.applied = Peers", r'!.applied = Peers \ {"B"}'),
        ("skip one ABCI Commit", "!.committed = Peers", r'!.committed = Peers \ {"A"}'),
        ("overwrite G0 on commit", "!.disk = saved", "!.disk = saved, !.archive = <<0,0,0,0,0>>"),
        ("skip inclusion on B", "!.included = Peers", r'!.included = Peers \ {"B"}'),
        ("release on inclusion", "LET ready == H <= Anchor + Limit", "LET ready == H <= Landing + Limit"),
        ("keep the previous finalized height", "!.finalized = Landing", "!.finalized = G1.start"),
        ("check only one landing record", "!.matched = Peers", '!.matched = {"A"}'),
        ("sign 131 with the old queued set", "cur == s.live.current",
         r'cur == IF H = 131 /\ branch # 0 THEN StartSet(Outstanding["B"]) ELSE s.live.current'),
        ("save the old checkpoint", "s.pending,s.anchor)", "s.pending,s.live.checkpoint)"),
        ("prune when finality changes", "!.finalized = Landing]", "!.finalized = Landing, !.floor = Landing]"),
        ("skip the durable app write", "!.stored = Stored(H,s.pending,s.anchor)", "!.stored = @"),
        ("acknowledge the app commit before pruning", "!.stored = Stored(H,s.pending,s.anchor)]",
         "!.stored = Stored(H,s.pending,s.anchor), !.committed = IF H = 131 THEN Peers ELSE {}]"),
        ("leave the old floor after pruning", "!.floor = s.stored.checkpoint", "!.floor = @"),
    )),
    "RecoveryConfirmTrace": ("RecoveryConfirm", "ConfirmOrder", (
        ("count queued nil in seen", "route # 5 THEN signed", "TRUE THEN signed"),
        ("send the later prevote instead of the deciding precommit",
         "IF route = 0 THEN Commit", "IF route \\in {0,8} THEN Commit"),
        ("give C A's record", '!.memory = seen["C"]', '!.memory = seen["A"]'),
        ("forget the parent anchor", "THEN 69 ELSE 68", "THEN 69 ELSE 69"),
        ("drop the vote at NewHeight", "IF arrival = slot", "IF FALSE"),
        ("accept the vote during Propose", "IF s.prepare = 0 THEN s.signed", "IF TRUE THEN s.signed"),
        ("prepare with the stored commit", "!.prepare = s.memory", '!.prepare = s.seen["C"]'),
        ("use the signed vote regardless of delivery", "!.embedded = s.prepare", "!.embedded = s.signed"),
        ("erase the nil at processing", "!.process = s.prepare",
         "!.process = IF s.prepare = Nil THEN Absent ELSE s.prepare"),
        ("clear A's bit for nil", "Bit(s.prepare # Commit)", "Bit(s.prepare = Absent)"),
        ("count all signed votes as misses", "!.miss = Bit(s.prepare # Commit)", "!.miss = 1"),
        ("claim early processing", '!.processed = {"C"}', "!.processed = Members"),
        ("omit the proposer prevote", '!.votes = {"C"}', "!.votes = {}"),
        ("leave A outside precommit", "!.commits = s.processed", r'!.commits = s.processed \ {"A"}'),
        ("finalize with the local commit", "!.decided = s.embedded", '!.decided = s.seen["A"]'),
        ("replace the confirmed record", "!.confirmed = s.embedded", '!.confirmed = s.seen["C"]'),
        ("forget the child seen commit", "!.seen7 = Members", "!.seen7 = {}"),
        ("reopen only C", "!.reopened = s.applied", '!.reopened = {"C"}'),
    )),
    "RecoveryFreshTrace": ("RecoveryFresh", "FreshOrder", (
        ("let C lock on half", "BlockQuorum(1,1,2,keys)", r'BlockQuorum(1,1,2,keys) \/ keys = {"C"}'),
        ("confirm the orphan", "step = 2 -> selected", "step = 2 -> old"),
        ("poll before confirmation", "inbox'.generation = 1 /\\ step = 11",
         "inbox.generation = 1 /\\ step = 11"),
        ("stop the G0 controls", "inbox'.generation = 1 /\\ step = 14", "step = 14"),
        ("lose the lock at round change", "!.entered = Members", "!.entered = Members, !.lockX = {}"),
        ("prepare using the pending tip", "empty == inbox.generation", "empty == latest"),
        ("build after supersession", "empty == inbox.generation = 1", "empty == FALSE"),
        ("drop the proposer pause", '!.superseded = IF empty THEN {"C"}', "!.superseded = IF empty THEN {}"),
        ("let B inherit C's pause", '!.placeholder = IF s.empty THEN {"B"}',
         '!.placeholder = IF s.empty THEN {"C"}'),
        ("process a proposal while locked", r"(delivered \ s.lockX)", "delivered"),
        ("follow the new proposal with a lock", "!.votesX = s.lockX", "!.votesX = {}"),
        ("retain X after a new quorum", "!.lockX = {}", "!.lockX = @"),
        ("precommit before receiving parts", "IF yes THEN s.parts", "IF yes THEN Members"),
        ("forget the old valid block on unlock", r"!.validX = @ \ lock", "!.validX = {}"),
        ("time out before route one", "yes == s.waitPV", "yes == FALSE"),
        ("lose the late proposal", "early == route \\in {1,2}", "early == route = 1"),
        ("count a queued nil as ingested", "nil /\\ route # 5", "nil"),
        ("substitute a different sufficient set", "IF atA THEN st.commits", "IF atA THEN BC"),
        ("apply on quorum alone", r"(recipients \ halted) \cap st.parts", r"(recipients \ halted)"),
        ("discard the cold execution", r"(done \ st.processed)", "{}"),
        ("skip the app write", r"!.disk6 = @ \cup done", "!.disk6 = @"),
        ("skip the header", 'route = 3 /\\ "A" \\notin halted', "FALSE"),
        ("accept a header at a stopped peer", 'route = 3 /\\ "A" \\notin halted', "route = 3"),
        ("require a header for late parts", "IF s.waitCommit /\\", "IF s.waitCommit /\\ s.header /\\"),
        ("deliver late parts to a stopped peer", "s.waitCommit /\\ \"A\" \\notin halted'", "s.waitCommit"),
        ("poll after consuming the parts", "s.waitCommit /\\ \"A\" \\notin halted'",
         r's.waitCommit /\ "A" \notin halted'),
        ("treat C's precommit as a decision", "others == Apply(local,BC)", "others == Apply(local,Members)"),
        ("ignore a mixed precommit timer", "!.mixed = mixed", "!.mixed = FALSE"),
        ("skip the repeated proposal", "!.enteredTwo = TRUE", "!.enteredTwo = FALSE"),
        ("sign a prevote before delivery", "!.prevotedTwo = route # 6", "!.prevotedTwo = TRUE"),
        ("ignore the proposal timeout", "!.prevoteTwoX = route = 8", "!.prevoteTwoX = route >= 7"),
        ("discard an earlier decision", "!.waitCommit = Quorum(s.commits \\cap BC)", "!.waitCommit = FALSE"),
        ("carry every EL at 45", "!.el45 = s.disk6", "!.el45 = Members"),
        ("persist the new height before commit", "!.pending = Members", "!.pending = Members, !.disk = 43"),
    )),
    "RecoveryRoundsTrace": ("RecoveryRounds", "RoundOrder", (
        ("treat half as a majority", "BlockQuorum(1,1,2,keys)",
         r'BlockQuorum(1,1,2,keys) \/ keys = {"C"}'),
        ("ignore the orphan", "step = 1 -> old", "step = 1 -> 0"),
        ("stay on the orphan", "step = 2 -> Bit(~Stable)", "step = 2 -> old"),
        ("finalize one step early", "IF step = after + 1 THEN 1", "IF step = after THEN 1"),
        ("read the old generation", "step = after + 1 /\\ latest = 1", "step = after + 1 /\\ old = 1"),
        ("stop one poll late", "2 * poll[v] = step", "2 * poll[v] + 2 = step"),
        ("omit the timeout prevote", '!.nilVotes = {"B"}', "!.nilVotes = {}"),
        ("lock on any prevote quorum", "!.lock0 = yes", "!.lock0 = any"),
        ("count nil as block", "!.commits0 = yes", "!.commits0 = any"),
        ("drop the late POL", r"!.pol = @ \cup learned", "!.pol = @"),
        ("lose C's valid block", r"!.valid0 = @ \cup learned", "!.valid0 = @"),
        ("clear a lock at round change", "!.entered = ready", "!.entered = ready, !.lock0 = {}"),
        ("resume a stopped voter", "ready == {v \\in Live", "ready == {v \\in Members"),
        ("skip the repeated process call", "!.processed = leader", "!.processed = {}"),
        ("give B the POL with the proposal", r"!.pol = @ \cup learned",
         r'!.pol = @ \cup learned \cup (ready \cap {"B"})'),
        ("deliver X on timeout", "IF route = 0 THEN fresh", "IF TRUE THEN fresh"),
        ("process a locked proposal again", r"(fresh \cap proposed \cap evidence) \ s.lock0",
         r"fresh \cap proposed \cap evidence"),
        ("require X to prevote a lock", r"locked == fresh \cap s.lock0",
         r"locked == fresh \cap s.lock0 \cap proposed"),
        ("discard votes in flight", "IF Quorum(s.votes) THEN Live",
         r"IF Quorum(s.votes \cap Live) THEN Live"),
        ("require X to relock", r"(s.proposal \cup s.lock0)", "s.proposal"),
        ("overwrite the valid round on timeout", r"(enough \cap s.proposal)", "enough"),
        ("lose the new valid block", r"!.valid1 = accepted \cap s.proposal", "!.valid1 = {}"),
        ("discard precommits in flight", "IF Quorum(s.commits) THEN Live",
         r"IF Quorum(s.commits \cap Live) THEN Live"),
        ("apply at a stopped peer", "IF Quorum(s.commits) THEN Live", "IF Quorum(s.commits) THEN Members"),
        ("wait for every signer", "IF Quorum(one) THEN one", "IF Quorum(one) THEN s.commits"),
        ("carry lock into the next height", r"!.lock1 = @ \ done", "!.lock1 = @"),
        ("start from an old speculative head", "!.disk = inbox.start", "!.disk = 45"),
        ("forget retained EL heads", "!.el45 = s.applied", "!.el45 = {}"),
        ("write through on FinalizeBlock", "!.pending = Members", "!.pending = Members, !.disk = 43"),
    )),
    "RecoveryQuorumTrace": ("RecoveryQuorum", "QuorumOrder", (
        ("swap power profiles", "IF profile = 1 THEN BlockQuorum", "IF profile = 2 THEN BlockQuorum"),
        ("count A and C at the boundary", "BlockQuorum(1,2,3,senders)", "BlockQuorum(1,1,3,senders)"),
        ("recover on the stable chain", "cut = 0 /\\ ~Stable", "cut = 0"),
        ("delay the trust poll", "poll[v] = cut", "poll[v] < cut"),
        ("prevote after a halt", r"Live \cap who", "who"),
        ("deliver held votes", r"IF route = 1 THEN signed \cap Live ELSE signed", "signed"),
        ("forget votes in flight", r"IF route = 1 THEN signed \cap Live ELSE signed", r"signed \cap Live"),
        ("ignore the B to A delay", r'IF missing THEN senders \ {"B"} ELSE senders', "senders"),
        ("use collector votes locally", 'Quorum(IF v = "A" THEN local ELSE shared)', "Quorum(shared)"),
        ("precommit without quorum", "Recipients(sharedVotes',aVotes')", "Live"),
        ("apply without quorum", "Recipients(sharedCommits',aCommits')", "Live"),
        ("require a local block signature", "Recipients(sharedCommits',aCommits')",
         r"Recipients(sharedCommits',aCommits') \cap precommits"),
        ("lose the nil signature", r'''aNil' = ("A" \in applied' /\ ~Quorum(aVotes))''', "aNil' = FALSE"),
        ("ignore precommit order", "IF route < 5 THEN", "IF TRUE THEN"),
        ("keep every signature after quorum", "IF Quorum(one) THEN one", "IF Quorum(one) THEN incoming"),
        ("save an insufficient prefix", "IF Quorum(two) THEN two", "IF two # {} THEN two"),
        ("advance a stopped block store", r"IF v \in Live THEN FirstCommit", "IF TRUE THEN FirstCommit"),
        ("start above the cut", "!.disk = inbox.start", "!.disk = inbox.start + 1"),
        ("lose the old head on restart", "!.el45 = applied", "!.el45 = {}"),
        ("reuse old trust on startup", "!.el45 = applied", "!.el45 = applied, !.ready = Members"),
        ("skip the first fork choice", "!.el43 = Members", "!.el43 = {}"),
        ("publish on FinalizeBlock", "!.pending = Members", "!.pending = Members, !.disk = 43"),
        ("omit the pending result", "!.pending = Members", "!.pending = {}"),
        ("retain the pending result", "!.pending = {}", "!.pending = Members"),
    )),
    "RecoveryVoteTrace": ("RecoveryVote", "VoteOrder", (
        ("move the retry forward", "elapsed' + 30", "elapsed' + 29"),
        ("move the retry back", "elapsed' + 30", "elapsed' + 31"),
        ("back off with an unmatched record", "due' = elapsed' + 1", "due' = elapsed' + 30"),
        ("move the record retry into the failed poll",
         'IF miss = "record" THEN ReadNow ELSE', r'IF miss = "record" THEN UNCHANGED <<elapsed,due,reads>> ELSE'),
        ("read during the pause", r"mode,due,reads,haltEvidence>>",
         r"mode,due,haltEvidence>> /\ reads' = reads + 1"),
        ("miss a due read", ">= due /\\ reads' = reads + 1", ">= due /\\ reads' = reads"),
        ("lose halt evidence", "ReadNow /\\ haltEvidence' = 1", "ReadNow /\\ haltEvidence' = 0"),
        ("reopen a stopped app", "haltEvidence = 1 THEN 2", "haltEvidence = 1 THEN 0"),
        ("reject an unchanged home", "THEN 2 ELSE 0", "THEN 2 ELSE 2"),
        ("drop the prior precommit", 's.prepare45 # "none" -> 36 [] OTHER -> 35',
         's.prepare45 # "none" -> 36 [] OTHER -> 36'),
        ("report a proposal as a vote", '"none" -> 36', '"none" -> 38'),
        ("confuse the two prevotes", '"block" -> 38', '"block" -> 37'),
        ("report a nil precommit as a block", '"nil" -> 39', '"nil" -> 40'),
        ("forget the block precommit", '"block" -> 40', '"block" -> 38'),
    )),
    "RecoveryLagTrace": ("RecoveryRace", "LagOrder", (
        ("use the first reader for resume", "seen == b[cursor+1]", "seen == b[depth+1]"),
        ("keep the lagging pin", "seen == b[cursor+1]", "seen == b[behind+1]"),
        ("install a previous generation", "fixed' = b[depth+1]", "fixed' = b[depth]"),
        ("wait on the stored generation", "live == IF waiting", "live == IF ~newer"),
        ("halt on a lagging view", "IF waiting THEN 0", "IF waiting THEN 3"),
        ("refuse instead of waiting", "fixed.generation THEN 1 ELSE 0", "fixed.generation THEN 1 ELSE 3"),
        ("resume after supersession", "cold == IF newer THEN 3", "cold == IF newer THEN 1"),
        ("retain the installation block as target", "IF live = 1 THEN cursor", "IF live = 1 THEN writer"),
        ("lose durable evidence on supersession", "IF live = 3 THEN seen.generation", "IF live = 3 THEN 0"),
        ("publish while waiting", "IF cold = 1 THEN 1", "IF cold # 3 THEN 1"),
    )),
    "RecoveryNodeTrace": ("RecoveryRace", "NodeOrder", (
        ("follow the unfinalized tip", "fin == b[depth+1]", "fin == b[4]"),
        ("stay on the orphan", "fin == b[depth+1]", "fin == a[depth+1]"),
        ("halt one observation late", "ELSE IF fin.generation > 0", "ELSE IF installed > 0"),
        ("replace the first halt", r"worker.phase = 3 \/ sec", "sec"),
        ("force adjacent recovery", "!.evidence = fin.generation", "!.evidence = 1"),
        ("move the target on halt", "!.phase = 3,", "!.phase = 3, !.pin = depth,"),
        ("lose the target on a missing header", "!.read = 2,", "!.read = 2, !.tip = 0,"),
        ("pause while catching up", "IF worker.phase = 1 THEN", "IF TRUE THEN"),
        ("retry a second early", "sec + 30", "sec + 29"),
        ("skip the due retry", "sec < worker.retry", "sec <= worker.retry"),
        ("never leave Ready", "IF fin.tip = 0 THEN 1 ELSE 2,", "1,"),
        ("resume an obsolete home", "fin.generation > 0 THEN 3", "fin.generation > 0 THEN 1"),
        ("reuse an existing installation", "generation > installed", "generation >= installed"),
        ("forget the retained cut", "Record(fin).start", "0"),
    )),
    "RecoveryReorgTrace": ("RecoveryRace", "ForkOrder", (
        ("forget a proof on the shared prefix", "a[4].generation = 0", "FALSE"),
        ("discard a proof after invalidation only", "h.tip = 4 -> 5", "h.tip = 4 \\/ h.nonce = 1 -> 5"),
        ("keep a proof after recovery", "h.generation # 0 -> 4", "FALSE -> 4"),
        ("reverse the calls in one block", '[Recover(s,"R",at) EXCEPT !.live = 3]',
         'Recover([s EXCEPT !.live = 3],"R",at)'),
        ("skip the historical list read", "b[r.block+1].live = r.keys THEN 2", "FALSE THEN 2"),
        ("trust the end of the recovery block", "THEN 2 ELSE 3\nObserve", "THEN 2 ELSE 2\nObserve"),
        ("reuse authorization after landing", "RecoveryResult(s.tip,cut", "RecoveryResult(cut,cut"),
        ("reuse the invalidated nonce", "s.nonce,auth,FALSE", "auth,auth,FALSE"),
        ("skip invalidation", "CancelNonce(s) EXCEPT", "s EXCEPT"),
        ("charge a nonce on revert", "ELSE [s EXCEPT !.receipt = 2]",
         "ELSE [CancelNonce(s) EXCEPT !.receipt = 2]"),
        ("report a rejected recovery as successful", "!.receipt = 2", "!.receipt = 1"),
        ("advance a generation twice", "AdvanceGeneration(s,s.tip)",
         "AdvanceGeneration(AdvanceGeneration(s,s.tip),s.tip)"),
        ("store a later block", "block |-> at", "block |-> at+1"),
        ("freeze the original fallback keys", "keys |-> s.live", "keys |-> 1"),
        ("build genesis with the latest keys", "Record(fin).keys", "fin.live"),
        ("substitute latest for finalized", "fin == b[depth+1]", "fin == latest"),
        ("finalize the orphan", "fin == b[depth+1]", "fin == a[depth+1]"),
        ("continue after an incompatible domain", "fin.generation THEN 1 ELSE 2",
         "fin.generation THEN 1 ELSE 1"),
    )),
    "FinalReorgTrace": ("Backpressure", "ViewOrder", (
        ("use the latest landing for the anchor", "finalDepth,c.final.height-40", "finalDepth,Frontier-40"),
        ("report the finalized landing as latest", "head,Frontier-40", "head,c.final.height-40"),
        ("read the parent at latest", "records[c.final.height]", "records[Frontier]"),
        ("discard the intermediate block", "0 THEN 1 ELSE depthB", "0 THEN depthB ELSE depthB"),
        ("finalize a delayed landing early", "late = 0 \\/ finalDepth'", "TRUE \\/ finalDepth'"),
        ("wait past the matching height", "r > finalDepth", "r >= finalDepth"),
        ("classify above finality", "r > finalDepth", "FALSE"),
        ("keep the old branch at finality", "id = head -> 2", "id = 1 -> 2"),
        ("give both old headers one status", "Classify(1,depth)", "Classify(1,1)"),
        ("treat a pending tip as confirmed", "Classify(2,depthB)", "Classify(2,1)"),
    )),
    "SnapshotReorgTrace": ("Backpressure", "ScanOrder", (
        ("replace the observed number", "THEN HeightNow ELSE read.number", "THEN HeightNow ELSE HeightNow"),
        ("resolve a missing number", "n > HeightNow -> 0", "n > HeightNow -> head"),
        ("substitute the tip on a longer branch", "n < HeightNow -> 3", "n < HeightNow -> head"),
        ("carry A into the hash lookup", "i = 2 THEN Resolve(n)", "i = 2 THEN IF split = 1 THEN 1 ELSE Resolve(n)"),
        ("read a later landing at the lower pin", "-> common", "-> sibling"),
        ("continue reading the orphan", "id = 1 /\\ head = 2 -> 3", "FALSE -> 3"),
        ("lose the partial checkpoint", "ScanTip(id) ELSE read.seen", "ScanTip(id) ELSE 5"),
        ("return data from an interrupted read", "THEN seen ELSE 5", "THEN seen ELSE seen"),
        ("keep the previous number on retry", "i = 1 THEN HeightNow", "i = 1 THEN IF Len(scans) = 1 THEN depth ELSE HeightNow"),
        ("report a missing block as a view error", "id = 0 -> 2", "id = 0 -> 3"),
    )),
    "LanderReorgTrace": ("Backpressure", "LanderOrder", (
        ("keep the orphan nonce", "!.nonce = 0", "!.nonce = @"),
        ("erase old calls on the new branch", "!.nonce = 0", "!.nonce = 0, !.sent = 0"),
        ("drop the intermediate parent", "path \\in {1,3,5}", "path \\in {1,5}"),
        ("invent the missing record", "path \\in {1,3,5}", "path \\in {1,2,3,5}"),
        ("read the proof origin as the tip parent", "inbox'.records[Frontier'].parent-40", "lo"),
        ("ignore a missing parent at estimation", '!.missing = @+Flag(verdict = "missing")',
         '!.missing = @'),
        ("charge a refused estimate", "!.quotes = @+1", '!.quotes = @+1, !.nonce = @+Flag(verdict = "missing")'),
        ("skip the retained starting cut", "ticket.parent.height <= Frontier", "ticket.parent.height <= Frontier /\\ Frontier # 42"),
        ("reject overlap even on a retained branch", "ticket.parent.height <= Frontier",
         "ticket.parent.height = Frontier"),
        ("drop the failed job before re-estimating", 'retry == receipt # 1 /\\ Current', "retry == FALSE"),
        ("mark a mined missing parent as settled", 'verdict = "missing" -> 3', 'verdict = "missing" -> 4'),
        ("charge only successful sends", "!.sent = @+1, !.nonce = @+1",
         '!.sent = @+1, !.nonce = @+Flag(VerdictAtL1(ticket,ticket,TRUE) = "ok")'),
        ("drop the successful old receipt", "Sample(4,ticket,receipt,", "Sample(4,ticket,IF leave THEN 0 ELSE receipt,"),
        ("rebuild every replacement from zero", "ticket' = Packet(Frontier,Applied)",
         "ticket' = Packet(IF onB THEN 40 ELSE Frontier,Applied)"),
        ("leave the quote off the log", "Sample(2,ticket,0,0)", "UNCHANGED observed"),
    )),
    "ReorgTrace": ("Backpressure", "ReorgOrder", (
        ("keep the losing sidecar", "IF held = receipt' THEN held", "IF held # 0 THEN held"),
        ("lose a retained sidecar", "IF held = receipt' THEN held", "IF FALSE THEN held"),
        ("label the receipt by its first inclusion", "THEN 0 ELSE head'", "THEN 0 ELSE 1"),
        ("silently republish after removal", "THEN limbo ELSE 0", "THEN receipt ELSE 0"),
        ("resurrect a consumed nonce", "nonce' = common.used THEN", "TRUE THEN"),
        ("carry the old fee across the switch", "paid' = sibling.spent", "paid' = paid"),
        ("count both branches' nonces", "nonce' = sibling.used", "nonce' = nonce+sibling.used"),
        ("ignore a different transaction in B", "THEN receipt ELSE 3-receipt", "THEN receipt ELSE receipt"),
        ("serve the canonical transaction for A", "archived'.tx,sibling'.tx", "receipt',sibling'.tx"),
        ("publish B while it is only stored", "e,head',held'", "e,IF e=3 THEN 2 ELSE head',held'"),
        ("report the repeat as new", "IF held = archived.tx THEN 2", "IF FALSE THEN 2"),
    )),
    "PeerHeadTrace": ("Backpressure", "HeadOrder", (
        ("publish the candidate checkpoint at execution", "ELSE headTip", "ELSE Frontier'-40"),
        ("keep the parent checkpoint after selection", r"prepared' = 0 \/ blocks' > 0", "prepared' = 0"),
        ("skip a candidate observation", "IF prepared' > prepared", "IF prepared' = prepared+2"),
        ("return only the landing block by hash", "<<prepared,receipt", "<<1,receipt"),
        ("read the other receipt by hash", "prepared,receipt,nonce", "prepared,3-receipt,nonce"),
        ("read the head nonce on the candidate", "receipt,nonce,Frontier", "receipt,PeerNonce,Frontier"),
        ("serve the parent tip for the candidate", "receipt,nonce,Frontier-40", "receipt,nonce,prefix"),
    )),
    "PeerPoolTrace": ("Backpressure", "PeerImportOrder", (
        ("observe the mining pool instead", "held' = peerPool'", "held' = pool'"),
        ("count the pending nonce as committed", "IF blocks = 0 THEN 0 ELSE nonce",
         "IF blocks = 0 THEN 1 ELSE nonce"),
        ("charge for a pending publication", "IF blocks' = 0 THEN 0 ELSE paid'",
         "IF blocks' = 0 THEN 1 ELSE paid'"),
        ("import only the landing block", "blocks' = prepared", "blocks' = 1"),
        ("drop only the mined hash", "IF PeerNonce' > 0", "IF held = receipt"),
        ("report the sibling receipt", "THEN 0 ELSE receipt'", "THEN 0 ELSE 3-receipt'"),
        ("admit a stale fee bump", "IF PeerNonce > 0", r"IF PeerNonce > 0 /\ v = 1"),
        ("forget the first rejection", "rejected \\cup {v}", "{v}"),
    )),
    "ResubmitTrace": ("Backpressure", "ResubmitOrder", (
        ("treat pending as mined", "Frontier'-40,Preview'-40", "Preview'-40,Preview'-40"),
        ("skip the proof return check", "Sample(2,1,0)", "Sample(2,0,0)"),
        ("price a bump on the latest block", "VerdictFor(proof,proof,TRUE,Preview,AfterLanding(proof.tip))",
         "VerdictAtL1(proof,proof,TRUE)"),
        ("count a refused quote as a send", r"UNCHANGED <<sends,pool>>", r"sends' = sends+1 /\ UNCHANGED pool"),
        ("require a fee tick before resolution", "THEN AfterEstimate(0)", 'THEN "tick"'),
        ("skip the second fee tick", "n < rounds", r"n = 0 /\ n < rounds"),
        ("keep the original in the retry pool", 'pool\' = 0 /\\ phase\' = "renew"', 'pool\' = 1 /\\ phase\' = "renew"'),
        ("forget the original broadcast", "sends' = sends + 1", "sends' = 1"),
        ("charge twice for a replacement", "paid' = paid + 1", "paid' = paid + sends"),
        ("mine two nonces", "nonce' = nonce + 1", "nonce' = nonce + sends"),
        ("always confirm the original", "receipt' = pool", "receipt' = 1"),
        ("always confirm the latest broadcast", "receipt' = pool", "receipt' = sends"),
        ("drop the original at RPC switch", "IF TwoPools THEN pool ELSE 0", "0"),
        ("hide the other pool's pending tip", "PeerPreview'-40", "0"),
        ("mine the retry when the original wins", "pool' = peerPool", "pool' = pool"),
        ("ignore relay into the original pool", "4 -> pool' = pool /\\ peerPool' = pool",
         "4 -> pool' = peerPool /\\ peerPool' = pool"),
        ("omit the original receipt request", r"IF 1 \in polled", "IF FALSE"),
        ("omit the idle check", "Sample(7,2,1)", "Sample(7,0,1)"),
        ("expose the new tip too early", "finalTag' = inbox.records[Frontier].parent", "finalTag' = Frontier"),
    )),
    "ThreeLanderTrace": ("Backpressure", "ThreeOrder", (
        ("rebuild the peer unconditionally", "IF peerParent = 0 THEN bids ELSE", "IF FALSE THEN bids ELSE"),
        ("drop the held proof parent", "bids EXCEPT ![2] = Packet(Frontier,40+target)",
         "bids EXCEPT ![1] = Packet(Frontier,44), ![2] = Packet(Frontier,40+target)"),
        ("show the peer as included while pending", "Frontier'-40,PendingTip'-40",
         "PendingTip'-40,PendingTip'-40"),
        ("claim a quote before releasing the proof", "Bit(timing < 2)", "Bit(timing <= 2)"),
        ("pay after a covered estimate", r'timing = 2 /\ estimate = "settled"', "FALSE"),
        ("omit the retryable response", "IF refused THEN 4 ELSE 0", "0"),
        ("swap ordered bids", "first' = IF timing = 0 THEN 1 ELSE 2", "first' = 2"),
        ("lose the paid nonce", "consumed EXCEPT ![who] = @+1", "consumed EXCEPT ![who] = @"),
        ("emit the proof parent as checkpoint", "1+(Frontier-40)", "1+(tx.parent.height-40)"),
        ("erase the paid revert", "receipts EXCEPT ![who] = 1]", "receipts EXCEPT ![who] = 0]"),
        ("hide the intermediate record", r"4*Bit(43 \in keys)", "0"),
        ("finalize both blocks together", "finalTag' = savedBlock", "finalTag' = BlockView"),
        ("read the latest instead of finalized records", "Mask(finalTag'.entries)", "Mask(inbox'.records)"),
        ("skip the paid checkpoint recheck", "THEN 2 ELSE 3,receipts'[1] = 1)", "THEN 2 ELSE 3,FALSE)"),
        ("miss the poll after refusal", "Sample(6,2,TRUE)", "Sample(6,2,FALSE)"),
        ("move a recheck before the receipt", "1+Bit(receipts'[1] # 0)", "1"),
        ("forget an intermediate signal", r"DOMAIN published \cup {h}", r"(DOMAIN published \ {43}) \cup {h}"),
        ("expose a root before finality", "Mask(finalTag'.signals)", "Mask(published')"),
        ("collapse the terminal link", "Link(44)'", "0"),
    )),
    "ReferenceTrace": ("Backpressure", "ReferenceOrder", (
        ("start history reads at age 256", "a > 256", "a >= 256"),
        ("skip the first history slot", "a > 256", "a > 257"),
        ("discard a usable quote at age 8190", "a < 8191", "a < 8190"),
        ("quote a job one block too late", "a < 8191", "a <= 8191"),
        ("refuse the final readable block", "1..8191", "1..8190"),
        ("extend the contract window", "1..8191", "1..8192"),
        ("ignore time after estimation", "quoted + (IF First THEN delay ELSE 0)", "quoted"),
        ("quote a fully covered job", "Frontier < ticket.packet.tip.height",
         "Frontier <= ticket.packet.tip.height"),
        ("lose a paid failed send", "sends == Bit(receipt # 0)", "sends == Bit(receipt = 1)"),
        ("misplace the post-receipt read", "2*ClientReads(b)", "ClientReads(b)"),
        ("skip the numbered lookup for recent blocks", "numbered |-> Bit(Sendable(a))",
         "numbered |-> ClientReads(a)"),
        ("skip the numbered recheck", "2*Bit(Sendable(b))", "0"),
        ("recheck a fully covered reference", "ReadPhases(IF current THEN AgeAtCheck ELSE 0,0)",
         "ReadPhases(AgeAtCheck,0)"),
        ("rebuild after exhausted gas", r"failed /\ Sendable(mined)", "FALSE"),
        ("prove a retained publication twice", "!.fresh = FALSE", "!.fresh = TRUE"),
        ("rebuild on the old parent", "Packet(Frontier,Applied)", "Packet(40,Applied)"),
        ("hide the stored parent", "inbox'.records[Frontier'].parent-40", "0"),
    )),
    "CollectionTrace": ("Collection", "CollectionOrder", (
        ("reset the timer at the first L1 advance", "<<Generation,Height,HashChanged>>",
         "<<Generation,Height,HashChanged,Bit(Changed)>>"),
        ("carry backoff through a successful poll", "Min(2*delay,30) ELSE period", "Min(2*delay,30) ELSE delay"),
        ("stop after a failed status at the new checkpoint", r" /\ history[Len(history)][9] = 1", ""),
        ("keep the age across generations", "<<Generation,Height,HashChanged>>",
         "<<Height,HashChanged>>"),
        ("ignore a changed checkpoint hash", "<<Generation,Height,HashChanged>>",
         "<<Generation,Height>>"),
        ("reconcile only on a successful status", "IF waiting.id = Id", r"IF Outage \/ waiting.id = Id"),
        ("clear the wait on a temporary error", "Outage -> prior", "Outage -> Empty"),
        ("retain the age across an empty backlog", "count = 0 \\/ due", "due"),
        ("miss the minimum by one block", "count >= 4", "count > 4"),
        ("wake after a whole interval", "Min(period,started+25-now)", "period"),
        ("cap an error retry at the collection deadline", "Outage -> delay",
         "Outage -> IF now < 25 THEN Min(delay,25-now) ELSE delay"),
        ("exceed the retry cap", "Min(2*delay,30)", "2*delay"),
        ("read blocks before the deadline", "Tip,size,Bit(due)", "Tip,count,Bit(due)"),
        ("retry the idle poll at the old delay", "waiting' = Empty -> period", "waiting' = Empty -> delay"),
    )),
    "RunnerLoopTrace": ("RunnerLoop", "LoopOrder", (
        ("start backoff before the deadline", "due + spent +", "due +"),
        ("hide time spent inside the provider", "frontier',spent,", "frontier',0,"),
        ("count a receipt for a refused estimate", r"sending /\ ~(fault /\ mode = 3)", "sending"),
        ("keep polling at ten seconds", "IF retry THEN delay", "IF retry THEN 10"),
        ("double past the cap", "Min(2*delay,30)", "2*delay"),
        ("keep the old delay after success", "IF retry THEN delay ELSE 10", "delay"),
        ("rebuild while a batch is retained", "fresh == job.held = 0", "fresh == TRUE"),
        ("reprove after a mined revert", "active /\\ job.held # 2", "active"),
        ("send before the proof returns", "active /\\ reply # 1", "active"),
        ("ignore the competing landing", "due >= 60", "due > 100"),
        ("send the fully covered batch", "active == start < h", "active == start < h \\/ ~fresh"),
        ("forget to cap the first job", "Min(start+6,Tip)", "Tip"),
    )),
    "PendingTrace": ("Backpressure", "PendingOrder", (
        ("read the pending tip as mined", "paid'[2],Frontier'-40", "paid'[2],Preview'-40"),
        ("forget the proof on refusal", r"held' = TRUE /\ UNCHANGED <<pool,sends>>",
         r"held' = FALSE /\ UNCHANGED <<pool,sends>>"),
        ("resolve after only one refusal", "IF covered' = rounds", "IF covered' = 1"),
        ("send despite a refused estimate", "UNCHANGED <<pool,sends>>",
         r"UNCHANGED pool /\ sends' = sends+1"),
        ("keep a dropped transaction pending", "pool' = <<0,0>>\n    /\\ UNCHANGED",
         "pool' = pool\n    /\\ UNCHANGED"),
        ("retire the job at its parent", "IF Frontier >= batch.tip.height",
         "IF Frontier >= batch.parent.height"),
        ("reuse the previous estimate", "attempts' = attempts+1",
         "attempts' = (IF pool[2] = 1 THEN attempts+1 ELSE attempts)"),
        ("consume the wrong nonce", "paid' = [paid EXCEPT ![who] = @+1]",
         "paid' = [paid EXCEPT ![3-who] = @+1]"),
        ("return a receipt to the other sender", "receipts' = [receipts EXCEPT ![who] = @+1]",
         "receipts' = [receipts EXCEPT ![3-who] = @+1]"),
        ("retain an obsolete job through the idle poll", r"""held' = FALSE /\ phase' = "poll" /\ Sample(6,2)""",
         r"""held' = TRUE /\ phase' = "poll" /\ Sample(6,2)"""),
        ("report a local settlement after the rival lands", "Sample(6,2)", "Sample(6,1)"),
    )),
    "SameBlockTrace": ("Backpressure", "BlockOrder", (
        ("put the second sender in the pool first", 'THEN 1+rivalFirst ELSE 2-rivalFirst',
         'THEN 2-rivalFirst ELSE 1+rivalFirst'),
        ("report the pool as included", "result,Frontier'-40", "result,Simulated'"),
        ("report a quote before the rival enters the pool", "IF timing = 2 THEN 0 ELSE 1",
         "1"),
        ("estimate against the mined view", "VerdictFor(bids[1],bids[1],TRUE,rival.height,AfterLanding(rival))",
         "VerdictAtL1(bids[1],bids[1],TRUE)"),
        ("count an estimate refusal as a paid revert", "Sample(8,4)", "Sample(8,3)"),
        ("omit the rebuild decision after rechecking", "Sample(4,2)", "Sample(4,0)"),
        ("hide the pending view", "blocks',Simulated'", "blocks',Frontier'-40"),
        ("lose a consumed nonce", "consumed' = [consumed EXCEPT ![who] = @+1]",
         "consumed' = consumed"),
        ("reverse the two receipts", "first' = 1+rivalFirst", "first' = 2-rivalFirst"),
        ("advance the pin between two transactions", "SettleAtPin(tx.tip, BlockPin) /\\ Receipt(who,1)",
         "SettleAtPin(tx.tip, BlockPin+1) /\\ Receipt(who,1)"),
        ("reuse the first pin on a later retry", "SettleAtPin(bids[1].tip, BlockPin+1)",
         "SettleAtPin(bids[1].tip, BlockPin)"),
        ("split the two transactions", r"UNCHANGED <<first,blocks>>",
         r"UNCHANGED first /\ blocks' = blocks+1"),
        ("count a covered transaction as successful", "Receipt(who,2)", "Receipt(who,1)"),
        ("retire the batch on a gas failure", "Sample(4,3)",
         "Sample(4,2)"),
        ("mistake inclusion for finality", "c'.final.height-40", "Frontier'-40"),
        ("drop the intermediate parent", "link-40,Applied'", "0,Applied'"),
        ("lose the retry nonce", "consumed' = [consumed EXCEPT ![1] = @+1]",
         "consumed' = consumed"),
    )),
    "HostRestartTrace": ("Backpressure", "HostOrder", (
        ("clear the batch on a lander deadline", "Retained(TRUE,1,FALSE)", "0"),
        ("keep a task across a memory-only restart", "IF cold = 1 THEN FALSE ELSE task", "task"),
        ("forget the running task", "IF cold = 1 THEN FALSE ELSE task", "FALSE"),
        ("rebuild against a newer L1 pin", "IF held = 1 THEN ticket", "IF FALSE THEN ticket"),
        ("request work on a covered batch", r'/\ Active /\ ~task', r'/\ ~task'),
        ("skip the second worker request", "posts' = posts+1", "posts' = posts"),
        ("report a running task after a cold restart", r"IF event \in {2,3,4,6} /\ task'",
         r"IF event \in {2,3,4,6}"),
        ("count the original response twice", "replies' = replies+1", "replies' = replies+2"),
        ("treat rival coverage as local publication", "Sample(7,2)", "Sample(7,1)"),
        ("equate inclusion with finality", "c'.final.height-40", "Frontier'-40"),
    )),
    "ProofPairTrace": ("ProofPair", "PairOrder", (
        ("swap the first reply", "IF fail THEN 0 ELSE first", "IF fail THEN 0 ELSE 3-first"),
        ("complete a pending sibling", "THEN Required ELSE history[2][7]",
         "THEN Required ELSE IF mode = 6 THEN 3-first ELSE history[2][7]"),
        ("send after one success", "send == ready = Required", "send == ready # 0"),
        ("send a covered batch", "Rival < 12", "Rival <= 12"),
        ("drop the retained prefix", "IF held # 0 THEN prev[4] ELSE prev[13]", "prev[13]"),
        ("classify cancellation as capacity", "Reply = 4 -> 4", "Reply = 4 -> 3"),
        ("miss an intervening landing", "IF mode = 3 THEN 6 ELSE prev[13]", "prev[13]"),
        ("ignore the range limit", r"THEN 12 \div 2 ELSE 12", "THEN 12 ELSE 12"),
        ("reuse a cancelled statement", "prev[4] ELSE prev[13]", "prev[4] ELSE 0"),
        ("prove again after a reverted receipt", "IF held = 2 THEN 0 ELSE Required", "Required"),
    )),
    "WalTrace": ("WalReplay", "RequestOrder", (
        ("repeat the precommit before the prevote", "retry' = \"prevote\"", "retry' = \"same\""),
        ("accept an earlier step", 'FileReply(request) = "saved"',
         r'request = "prevote" \/ FileReply(request) = "saved"'),
        ("claim the lock before the polka", r'block \in {"none","pending"} -> 0',
         'block = "pending" -> 1 [] block = "none" -> 0'),
        ("suppress the saved reply", 'FileReply(request) = "saved"', 'FileReply(request) = "missing"'),
        ("queue the vote inside FilePV", "Sample(3,retry,0)", "Sample(3,retry,1)"),
        ("discard the replayed vote", 'FileReply(retry) = "saved"', 'FileReply(retry) = "missing"'),
        ("queue a vote without a marker", "Append(history, Row(4)')",
         "Append(history, Sample(4,\"none\",1)')"),
    )),
    "KeyRetryTrace": ("SignerRestart", "RetryOrder", (
        ("skip the saved precommit extension", "IF Saved = 1 THEN 0 ELSE 3", "0"),
        ("request a saved prevote again", "IF ServiceSite = 0 THEN 0 ELSE 1", "1"),
        ("carry the extension through a restart", r"extended' = FALSE /\ Sample(4,0)",
         r"extended' = extended /\ Sample(4,0)"),
        ("reuse a refused extension", "UNCHANGED <<vars,extended>>",
         r"UNCHANGED vars /\ extended' = TRUE"),
        ("accept the final refusal", "refused < plan[2]", "refused+1 < plan[2]"),
        ("return before a retry", "Sample(2,0)", "Sample(2,1)"),
        ("reopen only after persistence", "IF plan[3] = 0 THEN Saved = 2 ELSE refused = plan[3]",
         "Saved = 2"),
        ("forget the first process's requests", "UNCHANGED <<calls,refused>>",
         r"calls' = 0 /\ UNCHANGED refused"),
    )),
    "PromotionTrace": ("Promotion", "PromotionOrder", (
        ("let a pending vote open the key", "Sample(1,Gate(CanLoad'),0,0)", "Sample(1,2,0,0)"),
        ("use the block store as app head", "Height(r'.head)", "Height(r'.disk.block)"),
        ("release on FinalizeBlock", "Sample(3,Gate(CanLoad'),0,0)", "Sample(3,2,0,0)"),
        ("equate a signal with restart", "IF r.signal THEN cut = 5", "IF r.signal THEN FALSE"),
        ("omit the second gate", "Sample(7,Gate(CanLoad),0,0)", "UNCHANGED samples"),
        ("report a failed start as joined", "IF r'.key THEN 1 ELSE 2", "1"),
        ("forget the replay", "PendingReplay.blocks", "0"),
    )),
    "PersistenceTrace": ("Persistence", "PersistenceOrder", (
        ("publish a block as state", "WriteBlock(disk, target)",
         "WriteConsensus(WriteBlock(disk, target))"),
        ("omit the saved response", "WriteResponse(disk)", "disk"),
        ("expose an uncommitted head", "WriteResponse(disk)", "WriteApplication(WriteResponse(disk))"),
        ("lose Commit", "WriteApplication(disk)", "disk"),
        ("report a clean restart on panic", "h.result, h.blocks", "1, h.blocks"),
        ("send a second Commit on saved replay", "h.calls, h.calls", "h.calls, h.blocks"),
        ("skip InitChain", "h.calls, h.init", "h.calls, 0"),
    )),
    "ProposerTrace": ("ProposerRestore", "OfferOrder", (
        ("use the preceding proposer height", "Applied+1+(142-44)", "Applied+(142-44)"),
        ("assume that the joining author always agrees", "Bit(~WrongAuthor)", "1"),
        ("hide the rejection until timeout", 'Bit(f.author # "pending")', "Bit(Nil44)"),
        ("count rejection as a signed vote", "Saved,Bit(VotedBlock)",
         '(IF f.author = "rejected" THEN 1 ELSE Saved),Bit(VotedBlock)'),
        ("report nil as a block vote", "Bit(VotedBlock),Bit(Nil44)", "Bit(Complete),0"),
        ("sample a vote instead of the waiting state", "ELSE Sample(2)'", "ELSE Sample(3)'"),
    )),
    "LiveSwitchTrace": ("Backpressure", "HandoffOrder", (
        ("open on inclusion", "IF sealed THEN Height(InitialStart)", "IF written THEN Height(InitialStart)"),
        ("sign at the switch", "Height(InitialStart)+1", "Height(InitialStart)"),
        ("keep the old preconfirmation", "oldHead' = 0", "oldHead' = oldHead"),
        ("hide the successor", "Applied' >= 42 THEN Height(41)", "Applied' > 42 THEN Height(41)"),
        ("carry trust into restart", "!.matched = Unmatched", "!.matched = c.matched"),
        ("reuse the same L1 observation", "!.final.pin = @+1", "!.final.pin = @"),
        ("finalize before the early restart", "IF early = 0 THEN FinalizeLanding",
         "IF early = 1 THEN FinalizeLanding"),
        ("trust the included tip", "IF shown THEN Height(c'.matched.height)",
         "IF shown THEN Height(Frontier')"),
    )),
    "ChargeTrace": ("MissReturn", "ChargeOrder", (
        ("count a held vote", r"counted \in 0..direct", r"counted \in 0..1"),
        ("reverse the first absence", "StopAt = 225+counted", "StopAt = 226-counted"),
        ("signal premature relay", "Entry(history[3],1,direct)", "Entry(history[3],1,1)"),
        ("change the immutable successor on release", "Entry(history[3],2,1)",
         "Entry([history[3] EXCEPT ![2] = 1-@],2,1)"),
        ("omit the first continuing charge", "Range(history,4)", "Range(history,5)"),
        ("lose a later store", "IF Len(history') = Len(history) THEN rows",
         r"IF Len(history') = Len(history) \/ Absolute(CommitteeHeight') = 384 THEN rows"),
    )),
    "OverlapTrustTrace": ("Backpressure", "OverlapOrder", (
        ("restart at an ordinary parent", "WindowInit(ProofWindow)",
         'WindowInit([ProofWindow EXCEPT !.exercise = "none"])'),
        ("discard the first block on return",
         r"UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,ticket,rivals,online,replica>>",
         r"UNCHANGED <<cfg,p,chain,f,view,s,jobs,boot,w,history,rivals,online,replica>>"
         r" /\ ticket' = IF Frontier = 41 THEN Packet(41,42) ELSE ticket"),
        ("send after a complete rival landing", 'result = "settled" /\\ UNCHANGED <<inbox,c,sent>>',
         'result = "settled" /\\ UNCHANGED <<inbox,c>> /\\ sent\' = sent+1'),
        ("report the proof parent instead of the stored parent",
         "record.parent-40", "ticket'.parent.height-40"),
        ("trust the included checkpoint early", "THEN c'.matched.height-40", "THEN Frontier'-40"),
        ("advance the stopped EL", "IF online THEN Applied' ELSE replica", "Applied'"),
        ("lose a retryable estimate", 'phase\' = "retry" /\\ Sample(7,3)',
         'phase\' = "drain" /\\ Sample(4,2)'),
        ("count a second attempt", "attempts' = attempts+1", "attempts' = attempts+2"),
        ("skip a successful estimate", 'phase\' = "race" /\\ Sample(8,0)',
         'phase\' = "race" /\\ UNCHANGED observed'),
        ("drop the failed receipt", "reverted' = reverted+1", "UNCHANGED reverted"),
        ("report a reverted transaction as settled",
         "reverted' = reverted+1 /\\ Sample(4,2)", "reverted' = reverted+1 /\\ Sample(4,1)"),
        ("forget the failed prefix transaction", "reverted' = 1 /\\ Sample(9,4)",
         "reverted' = 0 /\\ Sample(9,4)"),
        ("retain the stale checkpoint on retry", "FinalizeLanding /\\ UNCHANGED <<inbox,sent,observed>>",
         "UNCHANGED <<c,inbox,sent,observed>>"),
        ("drop the second receipt", "Settle(ticket.tip) /\\ sent' = sent+1\n    /\\ UNCHANGED <<cfg,p,chain",
         "Settle(ticket.tip) /\\ UNCHANGED sent\n    /\\ UNCHANGED <<cfg,p,chain"),
        ("resume without catching up", "online' = TRUE /\\ replica' = Applied",
         "online' = TRUE /\\ replica' = replica"),
    )),
    "BondTrace": ("Bond", "Accounting", (
        ("ignore long-run misses", "post,h,Miss(h),Deposit(h),Rule",
         "post,h,IF mode = 8 THEN FALSE ELSE Miss(h),Deposit(h),Rule"),
        ("record released stake", "IF bond.held THEN", "IF TRUE THEN"),
        ("release one block late", "10800 [] mode = 5", "10801 [] mode = 5"),
        ("charge one block early", "THEN 3600 ELSE 3", "THEN 3599 ELSE 3"),
        ("drop the user deposit", "Deposit(h),Rule", "0,Rule"),
        ("discard voting power", r"bond.eff \div Unit", "0"),
    )),
    "SeatRaceTrace": ("SeatRace", "Accounting", (
        ("reverse the two claims", "Claim(r,3+action)", "Claim(r,6-action)"),
        ("fund a failed claim", "IF empty = {} THEN r ELSE", "IF empty = {} THEN funded ELSE"),
        ("leave a vacancy in the live set", "!.live[first] = k", "!.live[first] = 0"),
        ("store seats before charging", "Store(AfterCharge(r.live,bond)", "Store(r.live"),
    )),
    "ForfeitTrace": ("Forfeit", "Accounting", (
        ("repeat the deduction", "IF r.forfeited THEN", "IF FALSE THEN"),
        ("reject at expiry", "TimeAt(r.height) > deadline", "TimeAt(r.height) >= deadline"),
        ("overwrite an earlier exit", "IF @ = 0 THEN r.height ELSE @", "r.height"),
        ("consume the flag on transfer failure", "a = 5 -> [r EXCEPT !.outcome = 6]",
         "a = 5 -> [r EXCEPT !.outcome = 6, !.forfeited = TRUE]"),
        ("activate one block early", "!.signing = post.following", "!.signing = post.queued"),
    )),
    "RegistrationTrace": ("Registration", "RegistrationOrder", (
        ("forget a retained registration", "i = 4 -> prefix", "i = 4 -> Base"),
        ("retain the old forfeiture flag", "i = 4 -> prefix", "i = 4 -> [prefix EXCEPT !.flag = st.flag]"),
        ("retain the old bond count", "i = 4 -> prefix", "i = 4 -> [prefix EXCEPT !.count = st.count]"),
        ("retain the old sink balance", "i = 4 -> prefix", "i = 4 -> [prefix EXCEPT !.sink = st.sink]"),
        ("reject at the first block deadline", "t <= Deadline", "t < Deadline"),
        ("skip an available id", "s.count+1", "s.count+1+Bit(~old)"),
    )),
    "WithdrawalTrace": ("Forfeit", "WithdrawalOrder", (
        ("consume an out-of-order message", "id = st.last+1", "id >= st.last+1"),
        ("refuse at the deadline", "Time(h) <= Deadline", "Time(h) < Deadline"),
        ("ignore the deadline", "Time(h) <= Deadline", "TRUE"),
        ("advance on failed retry", "retry THEN [st EXCEPT !.outcome = 3]",
         "retry THEN [st EXCEPT !.outcome = 3, !.last = id]"),
        ("restart the withdrawal delay", "IF h < @ THEN h ELSE @", "h"),
        ("clear the lifetime flag", "!.owner0 = FALSE", "!.owner0 = FALSE, !.flag0 = FALSE"),
        ("keep an empty bond open", r"owner \/ st.eff0 = 0", "owner"),
    )),
    "DeliveryTrace": ("StakeSwitch", "DeliveryOrder", (
        ("use the incoming set to weigh the vote", "origin' = f'.seats.last", "origin' = f'.seats.active"),
        ("release before the successor", "held' = (direct = 0)", "held' = FALSE"),
        ("count an undelivered vote", "IF held THEN Others ELSE Voters", "Voters"),
        ("charge a key without a seat", r"\cap Accountable", r"\cap Voters"),
        ("retain the departing key's miss", "Charge(bond,FALSE,DevnetRule)", "bond"),
        ("edit a sealed commit on release", "UNCHANGED <<vars,origin,following,included>>",
         r"UNCHANGED <<vars,origin,following>> /\ included' = Voters"),
    )),
    "PeerGapTrace": ("PeerGap", "GapSafety", (
        ("reuse a departed supplier's reply", r"pending' = {} /\ Sample(3", r"pending' = pending /\ Sample(3"),
        ("retry through the departed peer", "Sample(1,gap,Recovery)", "Sample(1,gap,1)"),
        ("verify the successor as the current block", "checked' = disk+1", "checked' = disk+2"),
        ("lose the verified block", "disk' = checked", "disk' = checked-1"),
        ("apply the following height", "applied' = disk", "applied' = disk+1"),
    )),
    "RetiredTrace": ("RecoveryCutover", "RetiredOrder", (
        ("create a home during the gap", r"phase' = 2 /\ UNCHANGED <<home, files>>",
         r"phase' = 2 /\ home' = TRUE /\ UNCHANGED files"),
        ("lose the old halt on refusal", "!.published = FALSE]", "!.published = FALSE, !.oldFatal = FALSE]"),
        ("promote a nonce invalidation", "action = 1 -> CancelNonce(r)",
         "action = 1 -> AdvanceGeneration(r, Cut)"),
        ("reuse the first generation", "action = 2 -> AdvanceGeneration(r, Cut)",
         "action = 2 -> CancelNonce(r)"),
        ("initialize the skipped signing domain", "files' = {r.generation}", "files' = 1..r.generation"),
    )),
    "ProofSuccessTrace": ("Backpressure", "SuccessOrder", (
        ("prove from the old checkpoint", "packet |-> Packet(Frontier,Applied)", "packet |-> Packet(40,Applied)"),
        ("rebuild after a temporary failure", 'IF Retrying THEN ticket ELSE Fresh', 'Fresh'),
        ("count a lost reply as verified", "Sample(8,0)", "Sample(2,0)"),
        ("repeat the lander call after a lost reply", 'IF phase = "restored" THEN calls ELSE calls+1', 'calls+1'),
        ("encode a new job on retransmission", "\n    /\\ ticket' = ticket", "\n    /\\ ticket' = Fresh"),
        ("skip the retry while offline", 'THEN "offline"', 'THEN "restored"'),
        ("hide the host timeout", "Sample(11,3)", "Sample(11,0)"),
        ("reuse the expired host task", "calls' = calls+1 /\\ UNCHANGED", "calls' = calls /\\ UNCHANGED"),
        ("count a refused job as a proof", "Sample(7,3)", "Sample(2,0)"),
        ("lose a completed proof", "verified' = verified+1", "verified' = verified"),
        ("count the local landing twice", "sent' = sent+1", "sent' = sent+2"),
        ("treat a stale response as a local settlement", "Sample(4,2)", "Sample(4,1)"),
        ("report inclusion as finality", "c'.final.height-40", "Frontier'-40"),
    )),
    "UnzenStartTrace": ("StateSync", "SwitchOrder", (
        ("trust on the first attempted slot", r"slots = 2 /\ Trusted'", "slots >= 1"),
        ("replace the genesis record anchor", "!.anchor = RecordAt", "!.anchor = Tip"),
        ("retain the dropped preconfirmation", "!.dropped = FALSE, !.head = h", "!.dropped = node.dropped, !.head = h"),
        ("count a seen commit before its successor", "!.confirmed = node.comet", "!.confirmed = h"),
        ("lose the vote on app restart", "!.verified = FALSE, !.pin = 0",
         "!.verified = FALSE, !.pin = 0, !.signed = 0"),
    )),
    "AnchorRpcTrace": ("Anchor", "Durable", (
        ("write during finalization", "[] OTHER -> saved",
         '[] stage = "confirmed" -> [saved EXCEPT !.height = 3, !.anchor = 66]\n'
         '                        [] OTHER -> saved'),
        ("forget a halt", "!.halted = TRUE", "!.halted = FALSE"),
        ("skip the payload", "THEN calls + 1 ELSE calls", "THEN calls ELSE calls"),
        ("ignore the JSON timestamp", r"reply \in {8,9} THEN", "reply = 8 THEN"),
    )),
    "ResumeChainTrace": ("FullNodeResume", "ResumeOrder", (
        ("release finality before replay", r"THEN running /\ Trusted /\ Applied = 43 ELSE",
         "THEN running ELSE"),
        ("release before the intermediate match", r"THEN running /\ Trusted /\ Applied = 43 ELSE",
         r"THEN running /\ Applied = 43 ELSE"),
        ("lose the root on restart", "fin, root, file", "fin, IF event = 1 THEN root ELSE 0, file"),
        ("match before replay", r"running /\ Applied = 43 /\ Next /\ ReadRecord",
         r"running /\ Next /\ ReadRecord"),
    )),
    "SnapshotArchiveTrace": ("Settlement", "ProbeOrder", (
        ("accept before finality", r"latest /\ at <= c.final.height", "latest"),
        ("skip the interior height", "IF competitor = 42 THEN 43 ELSE 42", "44"),
        ("probe a different seed", "ELSE 42,baseAt", "ELSE 42,44"),
        ("accept a missing record", "IF latest THEN 1 ELSE 2", "IF latest THEN 1 ELSE 3"),
        ("execute the overlap again", "row[8] - SeedHeight",
         "row[8] - SeedHeight + (IF row[7] <= row[4] THEN 1 ELSE 0)"),
        ("advance before installation", "0, at-40, 0, 0", "0, at-40, 0, 1"),
    )),
    "RejoinTrace": ("RecoveryRejoin", "HistorySafe", (
        ("request the key before Commit", '!.stage = "responded", !.disk',
         '!.stage = "responded", !.signal = TRUE, !.disk'),
        ("skip consensus recovery", '!.disk = h.disk, !.key', '!.disk = r.disk, !.key'),
        ("use the startup gauge as a running signer", '!.key = (h.result = 1)', '!.key = TRUE'),
        ("omit the peer stop", "DisconnectResults(~live)", "DisconnectResults(FALSE)"),
        ("reopen before closing", '!.peer = "closed"', '!.peer = "halted"'),
        ("drop the pending vote", '!.stage = "restored", !.vote = 1', '!.stage = "restored", !.vote = 0'),
    )),
    "CutoverTrace": ("RecoveryCutover", "HistorySafe", (
        ("lose the observed stop", "DisconnectResults(event = 3)", "DisconnectResults(FALSE)"),
        ("retain the old key", "!.key = FALSE, !.ready = FALSE", "!.key = TRUE, !.ready = FALSE"),
        ("lose the halt", "!.oldFatal = TRUE", "!.oldFatal = FALSE"),
        ("lose the signing history", "!.oldFatal = TRUE", "!.oldFatal = TRUE, !.oldKept = FALSE"),
        ("skip start verification", "!.verified = TRUE", "!.verified = FALSE"),
        ("confirm without a successor", "!.comet = r.comet + 1", "!.comet = r.comet"),
    )),
    "RolloutTrace": ("Upgrade", "Preserved", (
        ("check the stop at the candidate", "0, p, Threshold + 2", "0, Threshold + 2, Threshold + 2"),
        ("check the ruleset at the parent", "0, p, Threshold + 2", "0, p, p"),
        ("keep the previous binary", r"IF late = 1 /\ Len(history) = 2 THEN 1 ELSE 2", "1"),
        ("ignore cancellation", "!.l1 = AfterL1", "!.l1 = Pending"),
        ("drop signing history", '!.phase = "running"', '!.kept = FALSE, !.phase = "running"'),
    )),
    "InterruptedTrace": ("RecoveryCutover", "ResumeOrder", (
        ("sign before launching Comet", "[r EXCEPT !.verified = FALSE]",
         "[r EXCEPT !.verified = FALSE, !.newFile = First]"),
        ("keep the key active while stopped", "!.key = FALSE, !.verified = FALSE",
         "!.key = TRUE, !.verified = FALSE"),
        ("reset FilePV on interruption", "!.ready = FALSE, !.key = FALSE",
         "!.newFile = 0, !.ready = FALSE, !.key = FALSE"),
        ("collect before replay", r"replayed = StopAtVote /\ Collect", r"TRUE /\ Collect"),
    )),
    "PrunedPeerTrace": ("PrunedPeer", "Safety", (
        ("drop retained evidence", "body, body, 1, 1,", "body, body, 0, 0,"),
        ("use an unreachable peer", "base <= NextHeight THEN Tip", "base <= NextHeight + 1 THEN Tip"),
        ("apply without a successor", r"{NextHeight, NextHeight+1} \subseteq pending",
         r"NextHeight \in pending"),
        ("skip a height", r"applied' = NextHeight /\ pending'",
         r"applied' = NextHeight + 1 /\ pending'"),
        ("count one source twice", "3-history[Len(history)][5]", "history[Len(history)][5]"),
        ("reopen early", "applied = Tip-1 /\\ stage' = \"done\"",
         "applied = Tip-2 /\\ stage' = \"done\""),
    )),
    "HandoverDelayTrace": ("HandoverDelay", "DelaySafety", (
        ("charge using the next set", "power == PowerOf(r.last)", "power == PowerOf(r.active)"),
        ("vote before restart", "h <= restartAt THEN {0}", "h < restartAt THEN {0}"),
        ("charge an ineligible member", "bit == power > 0", "bit == TRUE"),
        ("count restart as a vote", r"h > restartAt /\ signed = 1", "h >= restartAt"),
    )),
    "RemoteArchiveTrace": ("Settlement", "RemoteOrder", (
        ("decode on a miss", "fetched' = (~missing /\\ ~stale)", "fetched' = TRUE"),
        ("decode a stale HTTP success", r"~missing /\ ~stale", "~missing"),
        ("skip a request", "requests' = requests + 1", "requests' = requests + 2"),
        ("advance during retrieval", "Len(imported), Len(imported), c.final.height-40",
         "Len(imported), Len(imported)+1, c.final.height-40"),
        ("pay twice", "THEN 123 ELSE 0,", "THEN 246 ELSE 0,"),
        ("execute the overlap again", "Sample(0,SubSeq(history'[Len(history')],3,10))",
         "LET r == history'[Len(history')] IN Sample(0,SubSeq([r EXCEPT ![8] = "
         "IF r[7] <= r[4] THEN @+1 ELSE @],3,10))"),
    )),
    "ProofServiceTrace": ("Backpressure", "CapacityOrder", (
        ("discard a retained job", "same' = 1", "same' = 0"),
        ("halve before a temporary retry", r'''same' = 1 /\ UNCHANGED ceiling''',
         r'''same' = 1 /\ ceiling' = 1'''),
        ("keep the refused size", r"ceiling' = ceiling \div 2", "ceiling' = ceiling"),
        ("carry the cap into the new checkpoint", "THEN 2 ELSE ceiling", "THEN 1 ELSE ceiling"),
        ("reuse a terminated lander", "early = 0 -> \"stopped\"", "FALSE -> \"stopped\""),
        ("skip exhaustion", '''[] early = 1 -> "rival"''', '''[] TRUE -> "rival"'''),
    )),
    "PrunedJoinTrace": ("HaltedJoin", "JoinOrder", (
        ("discard evidence", "Base,0,1,1,0,0,0", "Base,0,0,0,0,0,0"),
        ("claim complete history", "IF h < Base THEN 7", "IF h < Base THEN 15"),
        ("skip replay", "local' = local + 1", "local' = local + 2"),
        ("use the peer base locally", "Shifted(boot.oldest),root", "Base,root"),
        ("match at the tip", "root,Shifted(c.matched.height)", "root,Tip"),
    )),
}


FAIRNESS = {
    "RecoveryOfflineTrace": "WF_offlineVars(OfflineNext)",
    "RecoveryKeyReturnTrace": "WF_keyVars(KeyNext)",
    "RecoveryRosterTrace": "WF_vars(Next)",
    "RecoveryThresholdTrace": "WF_vars(Next)",
    "RecoveryWeightTrace": "WF_vars(Next)",
    "RecoveryViewsTrace": "WF_vars(Next)",
    "RecoveryBranchTrace": "WF_branchVars(BranchNext)",
    "RecoveryReturnTrace": "WF_vars(Next)",
    "RecoveryCatchupTrace": "WF_vars(Next)",
    "RecoveryJointTrace": "WF_vars(Next)",
    "RecoveryQuorumTrace": "WF_vars(Next)",
    "RecoveryRoundsTrace": "WF_vars(Next)",
    "RecoveryFreshTrace": "WF_vars(Next)",
    "RecoveryConfirmTrace": "WF_vars(Next)",
    "RecoveryFinalityTrace": "WF_vars(Next)",
    "RecoveryRolloverTrace": "WF_vars(Next)",
    "RecoveryEngineTrace": "WF_vars(Next)",
    "RecoveryStoreTrace": "WF_vars(Next)",
    "RecoveryVoteTrace": "WF_voteVars(VoteNext)",
    "RecoveryLagTrace": "WF_lagVars(LagNext)",
    "RecoveryNodeTrace": "WF_nodeVars(NodeNext)",
    "RecoveryReorgTrace": "WF_vars(Next)",
    "FinalReorgTrace": "WF_viewVars(ViewNext)",
    "SnapshotReorgTrace": "WF_scanVars(ScanNext)",
    "LanderReorgTrace": "WF_landerVars(LanderNext)",
    "ReorgTrace": "WF_forkVars(ReorgNext)",
    "PeerHeadTrace": "WF_headVars(HeadNext)",
    "PeerPoolTrace": "WF_peerVars(PeerNext)",
    "ResubmitTrace": "WF_retryVars(RetryNext)",
    "PersistenceTrace": "WF_diskVars(TraceNext)",
    "PromotionTrace": "WF_promotionVars(PromotionNext)",
    "KeyRetryTrace": "WF_retryVars(RetryNext)",
    "RunnerLoopTrace": "WF_loopVars(LoopNext)",
    "CollectionTrace": "WF_vars(Poll)",
    "ReferenceTrace": "WF_referenceVars(ReferenceNext)",
    "ThreeLanderTrace": "WF_threeVars(ThreeNext)",
    "ProofSuccessTrace": "WF_successVars(SuccessNext)",
    "HostRestartTrace": "WF_hostVars(HostNext)",
    "SameBlockTrace": "WF_blockVars(BlockNext)",
    "PendingTrace": "WF_pendingVars(PendingNext)",
}


def progress_changes(module):
    yield "remove weak fairness", fr" /\ {FAIRNESS[module]}", ""
    if module == "RecoveryKeyReturnTrace":
        yield "withhold the landing", "-> Batch", "-> FALSE"
        yield "skip the live vote", r"(Collect \/ WaitForC)", "WaitForC"
        yield "never reopen", "-> Reopen", "-> FALSE"
        yield "never launch", "-> Start", "-> FALSE"
        yield "require a new decision to match", r"\/ MatchTarget", r"\/ (MatchTarget /\ tip > 10)"
        yield "never restart with the key", r"\/ Restart", r"\/ FALSE"
        yield "omit the first missing execution", r"/\ Execute \/", r"/\ (Execute /\ peer.disk > 8) \/"
        yield "omit the final app commit", r"\/ Apply \/", r"\/ (Apply /\ peer.el < tip) \/"
        yield "keep C out after catch-up", r"/\ Rejoin)", r"/\ FALSE)"
        yield "omit the confirming block", r"Enough /\ Decide", r"Enough /\ Decide /\ tip # 11"
        yield "stop at 12 in both cases", r"Enough /\ Decide", r"Enough /\ Decide /\ tip < 12"
    if module == "RecoveryOfflineTrace":
        yield "skip the outage", '-> Stop', '-> FALSE'
        yield "wait for C before the old pair can vote", "-> Collect", r"-> (Collect /\ peer.up)"
        yield "withhold C's vote after rejoining", r"Present \ prevotes", r"(Present \ prevotes) \ {C}"
        yield "never observe the quorum wait", r"\/ WaitForC", r"\/ FALSE"
        yield "never reopen", "-> Open", "-> FALSE"
        yield "never install the shorter EL", "-> ReplaceEL", "-> FALSE"
        yield "wait for C on the selecting block", "-> Collect", r"-> (Collect /\ (peer.up \/ tip # 8))"
        yield "omit the saved block that restores the list", "-> Execute", r"-> (Execute /\ ~(peer.cursor = 8 /\ peer.disk = 9))"
        yield "omit the first block missing from disk", "-> Execute", r"-> (Execute /\ peer.disk # 8)"
        yield "never start consensus", "-> Launch", "-> FALSE"
        yield "wait for fresh progress to execute the last missing block", "-> Execute", r"-> (Execute /\ tip > peer.el+1)"
        yield "leave the app behind the EL", r"\/ Apply", r"\/ FALSE"
        yield "never release the returning signer", r"\/ Rejoin", r"\/ FALSE"
        yield "stop before confirmation", '-> Record(7,"done")', '-> FALSE'
    if module == "RecoveryRosterTrace":
        yield "never write the second list", "-> Write", r"-> Write /\ Latest < 3"
        yield "never replace Y", "-> Replace", "-> FALSE"
        yield "stop the next landing", "-> Land", "-> FALSE"
        yield "withhold the newly active vote", "-> Vote", r"-> (Vote /\ 4 \notin votes')"
        yield "never decide with the new set", r"\/ Decide", r"\/ (Decide /\ tip < 10)"
        yield "omit successor confirmation", "-> Observe", r"-> (Observe /\ tip < 12)"
    if module == "RecoveryThresholdTrace":
        yield "never replace X", "Final < 3", "FALSE"
        yield "stop landing", "-> Land", "-> FALSE"
        yield "leave A at checkpoint six", "delayed' = FALSE", "FALSE"
        yield "stop before the first new vote", r"Decide \/ Poll", r"(Decide /\ tip < 10) \/ Poll"
        yield "withhold the block", r"\/ Store \/", r"\/ FALSE \/"
        yield "freeze A's application", r"\/ Apply \/", r"\/ FALSE \/"
    if module == "RecoveryWeightTrace":
        yield "withhold B's update", "released' = TRUE", "FALSE"
        yield "stop deciding", r'Decide \/ Observe', r'FALSE \/ Observe'
        yield "never replace X", "ELSE L1!Replace", "ELSE FALSE"
        yield "stop the retry", "THEN L1!Mine", r"THEN L1!Mine /\ L1!First # 2"
        yield "hold A's app", r"\/ Apply(i)", r"\/ (Apply(i) /\ i # A)"
        yield "hold B's store", r"\/ Store(i)", r"\/ (Store(i) /\ i # B)"
    if module == "RecoveryBranchTrace":
        yield "never replace the landing", '-> L1!Replace', '-> FALSE'
        yield "never resubmit", '-> L1!Mine', r'-> L1!Mine /\ L1!First # 2'
        yield "stop before finality", '-> L1!Mine', r'-> L1!Mine /\ L1!Latest < 4'
        yield "never wake the waiting validators", r"~Waiting \/ Ready", "~Waiting"
        yield "keep B behind after the split", r"Ready \/ ReleaseB", "Ready"
        yield "withhold A's intermediate pin", "ELSE /\\ Next", r'ELSE /\ Next /\ ~(phase = "move" /\ Moves[Step] = "partial")'
    if module == "RecoveryViewsTrace":
        for prefix, action in (("-> ", "Move"), ("-> ", "Sample"), ("(", "Decide"),
                               ("\\/ ", "Stall"), ("\\/ ", "Quiet"), ("\\/ ", "Record"),
                               ("-> ", "Open"), ("-> ", "Launch")):
            yield f"disable {action}", prefix + action, prefix + "FALSE"
        yield "wait for a fresh decision before replay", "c <= view[i]", r"c <= view[i] /\ ~replaying"
        yield "withhold B after the unsuccessful round", "view[i] < Goal(i)", (
            r"view[i] < Goal(i) /\ ~(i = B /\ laggers = 2 /\ Step = 2)")
        yield "block the direct release", "view[i] < Goal(i)", "view[i] + 1 = Goal(i)"
        yield "block the second partial release", "view[i] < Goal(i)", r"view[i] < Goal(i) /\ ~(i = A /\ view[i] = 5)"
        yield "require every app before deciding", r"/\ Enough(approvers)", r"/\ Enough(approvers) /\ active = online"
        yield "disable A's local save", "stored[i] < Tip", r"stored[i] < Tip /\ i # A"
        yield "require the newest anchor before replay", "c <= view[i]", r"c <= view[i] /\ view[i] = checkpoint"
        yield "skip A's app commit", "app[i] < tags[i][1]", r"app[i] < tags[i][1] /\ i # A"
    if module == "RecoveryReturnTrace":
        for phase, action in (("mine", "Mine"), ("replace", "Replace"),
                              ("launch", "Launch"), ("depart", "Depart")):
            yield f"stop at {phase}", f'"{phase}" -> {action}', f'"{phase}" -> FALSE'
        yield "never finalize the successor landing", "Latest < 10", "Latest < 9"
        yield "skip refreshing the frozen L1", "~seen", "FALSE"
        yield "require the fourth voter", "3 * Cardinality(Voters) > 2 * Cardinality(Peers)", "Voters = Peers"
        yield "require the validator key for catch-up", r"A \in online /\ app < Tip", r"Keyed /\ app < Tip"
        yield "skip the second launch", r"\/ Promote \/", r"\/ FALSE \/"
        yield "wait for a new receipt after replacement", "Latest < 10", r"Latest < 10 /\ First # 2"
    if module == "RecoveryCatchupTrace":
        for phase, action in (("second", 'Retry("land")'), ("sync", "Sync"), ("open", "Open"),
                              ("refresh", 'Refresh("info")'), ("join", "Join"), ("swap", "Swap")):
            yield f"stop at {phase}", f'"{phase}" -> {action}', f'"{phase}" -> FALSE'
        yield "stall on the second landing", "landing < release + 2 /\\", "landing < 5 /\\"
        yield "require all validators", "3 * Cardinality(Voters) > 2 * Cardinality(Peers)", "Voters = Peers"
        yield "refuse to replay without the key", "h <= Tip", r"Keyed /\ h <= Tip"
        yield "never match a replayed checkpoint", r"trusted = 0 /\ target \in files \cap held", "FALSE"
        yield "miss the key restart at the tip", "~Keyed", r"~Keyed /\ comet < Tip"
        yield "leave the newest decision unapplied", "h <= Tip", "h < Tip"
        yield "stall trust after apply", "trusted < landing", r'trusted < landing /\ phase # "live"'
        yield "require B after takeover", "Tip + 1 <= landing + 4", r"B \in online /\ Tip + 1 <= landing + 4"
    if module == "RecoveryJointTrace":
        for phase, action in (("land", "Land"), ("stop", "Stop"), ("restart", "Restart"),
                              ("open", "IF Missing = {} THEN Open ELSE WaitForPeer"),
                              ("sync", "Sync"), ("synced", "Open"), ("info", 'Sample("replay")')):
            yield f"stop at {phase}", f'"{phase}" -> {action}', f'"{phase}" -> FALSE'
        yield "leave the last missing file", "h <= tip", "h < tip"
        yield "never finish the third replay", r"\/ Finish", r"\/ (tip < 8 /\ Finish)"
    if module == "RecoveryEngineTrace":
        for phase, action in (("restart", "Restart"), ("submit", "Submit"), ("issue", "Issue"),
                              ("apply", "Apply"), ("read", "Read")):
            yield f"stop at {phase}", f'"{phase}" -> {action}', f'"{phase}" -> FALSE'
    if module == "RecoveryStoreTrace":
        for phase, action in (("decide", "Decide"), ("execute", "Execute"), ("result", "SaveResult"),
                              ("save", "SaveApp"), ("prune", "Prune"), ("commit", "Commit"),
                              ("ack", "Reply"), ("state", "SaveState"), ("reopen", "Reopen"),
                              ("ahead", "Ahead"), ("read", "Authenticate"), ("handshake", "Handshake"),
                              ("replace", "WaitForSibling"), ("wait", "WaitForFinality"),
                              ("refresh", "Refresh"), ("land", "LandNext")):
            yield f"stop at {phase}", f'"{phase}" -> {action}', f'"{phase}" -> FALSE'
    if module == "RecoveryFinalityTrace":
        yield "do not start a new round", 's.phase = "retry" THEN Retry', 's.phase = "retry" THEN FALSE'
        for phase, action in (("prepare", "Prepare"), ("process", "Process"), ("vote", "Prevote"),
                              ("timeout", "Timeout"), ("precommit", "Precommit"), ("decide", "Decide"),
                              ("hot", "Hot"), ("wait", "Wait"), ("release", "Release"),
                              ("finish", "Finish"), ("trust", "Trust")):
            yield f"stop at {phase}", f'"{phase}" -> {action}', f'"{phase}" -> FALSE'
    if module == "RecoveryRolloverTrace":
        for phase, action in (("restore", "Reopen"), ("recheck", "Recheck"),
                              ("include", "Include"), ("probe", "Probe"),
                              ("finality", "FinalizeLanding"), ("read", "ReadLanding"), ("offer", "Propose"),
                              ("fullPV", "CompletePrevote"), ("partialPC", "PartialPrecommit"),
                              ("fullPC", "CompletePrecommit"), ("apply", "Finalize"),
                              ("save", "SaveApp"), ("prune", "Prune"), ("commit", "Commit")):
            yield f"stop at {phase}", f'"{phase}" -> {action}', f'"{phase}" -> FALSE'
    if module == "RecoveryConfirmTrace":
        yield "never start Propose", "n = 3 -> s' =", "n = 3 -> FALSE /\\ s' ="
        yield "never assemble the proposal", "n = 5 -> Propose", "n = 5 -> FALSE"
        yield "never deliver to A and B", "n = 6 -> Relay", "n = 6 -> FALSE"
        yield "never save the child", "n = 8 -> Save", "n = 8 -> FALSE"
        yield "never reopen the stores", "n = 9 -> Reopen", "n = 9 -> FALSE"
    if module == "RecoveryFreshTrace":
        yield "never rebuild", "step = 4 -> Build", "step = 4 -> FALSE"
        yield "never collect prevotes", "step = 8 -> RelayPrevotes", "step = 8 -> FALSE"
        yield "wait forever for A's vote", "step = 10 -> Decide", "step = 10 -> FALSE"
        yield "never change round again", "THEN ChangeAgain ELSE", "THEN FALSE ELSE"
        yield "never finish the missing parts", "step = 13 -> LateParts", "step = 13 -> FALSE"
        yield "leave the last worker running", "Len(rows) < End", "Len(rows) < 13"
        yield "leave the G1 commit pending", "home.pending = Members", "FALSE"
    if module == "RecoveryRoundsTrace":
        yield "never time out on mixed votes", "any = Members", "FALSE"
        yield "never change round", "step = 4 -> ChangeRound", "step = 4 -> FALSE"
        yield "never release the old vote", "step = 6 -> PrevoteAgain", "step = 6 -> FALSE"
        yield "never deliver round one votes", "step = 8 -> Relock", "step = 8 -> FALSE"
        yield "stop before the last poll", "Len(rows) < End", "Len(rows) < 10"
        yield "leave G1 pending", "home.pending = Members", "FALSE"
    if module == "RecoveryQuorumTrace":
        yield "never deliver prevotes", "step = 5 -> RelayPrevotes", "step = 5 -> FALSE"
        yield "never deliver precommits", "step = 7 -> RelayPrecommits", "step = 7 -> FALSE"
        yield "skip the last poll", "Len(rows) < End", "Len(rows) < 7"
        yield "never install G1", "THEN NewGeneration(step)", "THEN FALSE"
        yield "never finalize the first G1 block", "fresh.ready = Members", "FALSE"
        yield "never commit the first G1 block", "fresh.pending = Members", "FALSE"
    if module == "RecoveryVoteTrace":
        yield "lose the failed read", "THEN Missed", "THEN FALSE"
        yield "forget the failed record", "ELSE MissRecord", "ELSE FALSE"
        yield "stop the timer", "THEN HoldTicks", "THEN FALSE"
        yield "never retry on a stable chain", "THEN MatchAgain", "THEN FALSE"
        yield "skip the final store read", "ELSE ReloadSigner", "ELSE FALSE"
    if module == "RecoveryLagTrace":
        yield "never install at R", r"\/ Install", r"\/ FALSE"
        yield "keep both readers apart", r"\/ CatchUp", r"\/ FALSE"
        yield "skip the final retry", "Len(attempts) < 3", "Len(attempts) < 2"
    if module == "RecoveryNodeTrace":
        yield "never select B", r"\/ Select \/ Finalize", r"\/ FALSE \/ Finalize"
        yield "stop polling at B2", "sec < 32", "sec < 4"
        yield "skip the retry boundary", "sec < 32", "sec < 31"
    if module == "RecoveryReorgTrace":
        yield "never select the sibling", r"\/ Select \/ Finalize", r"\/ FALSE \/ Finalize"
        yield "stop at the first finalized block", "depth < 3", "depth < 1"
        yield "skip the last read", "Len(rows) + 1 =", "Len(rows) < 4 /\\ Len(rows) + 1 ="
    if module == "FinalReorgTrace":
        yield "leave the prefix unconfirmed", r"\/ SealPrefix", r"\/ FALSE"
        yield "never confirm B", r"\/ SealB", r"\/ FALSE"
        yield "omit the last observation", "Len(views) < ViewCount", "Len(views)+1 < ViewCount"
    if module == "SnapshotReorgTrace":
        yield "never release the switch", r"/\ SelectB", r"/\ FALSE /\ SelectB"
        yield "stop before the final view", "Len(scans) < 2", r"Len(scans) < 2 /\ read.count < 6"
        yield "skip the fresh lookup", "Len(scans) < 2", "Len(scans) = 0"
    if module == "LanderReorgTrace":
        yield "never select the replacement", r'/\ stage = "switch" /\ ~onB', r'/\ FALSE'
        yield "never recheck a preserved proof", r'/\ stage = "check" /\ UNCHANGED', (
            r'/\ stage = "check" /\ calls.sent = 0 /\ UNCHANGED')
        yield "never request a replacement proof", r'/\ stage = "build" /\ Frontier < Applied', (
            r'/\ stage = "build" /\ Frontier < Applied /\ turn = 1')
        yield "skip the idle poll on B", r'/\ stage = "build" /\ Frontier = Applied', r'/\ FALSE'
    if module == "ReorgTrace":
        yield "never execute the sibling", r"/\ head = 1 /\ Len(forkRows) = 2", r"/\ FALSE"
        yield "never select the sibling", r"/\ head = 1 /\ Len(forkRows) = 3", r"/\ FALSE"
        yield "never repeat an absent offer", "Len(forkRows) = 4", r"Len(forkRows) = 4 /\ held # 0"
    if module == "PeerHeadTrace":
        yield "stop after one candidate", r"/\ PeerStep", r"/\ PeerStep /\ prepared' <= 1"
        yield "never select the candidate", r"/\ PeerStep", r"/\ PeerStep /\ blocks' = 0"
    if module == "PeerPoolTrace":
        yield "never build descendants", "prepared < depth", "prepared = 0"
        yield "never import a batch", "prepared = depth", r"prepared = depth /\ depth = 1"
        yield "stop after the first stale send", "tried # {1,2}", "tried = {}"
    if module == "ResubmitTrace":
        yield "suppress fee ticks", r'phase \in {"submit","tick","renew"}', r'phase \in {"submit","renew"}'
        yield "never republish after a new estimate", r'phase \in {"submit","tick","renew"}', r'phase \in {"submit","tick"}'
        yield "never mine the new version", 'phase = "mine" /\\ pool # 0', 'phase = "mine" /\\ pool = 1'
        yield "never select the relay", 'phase = "select" /\\ pool = 2', 'phase = "select" /\\ route # 4 /\\ pool = 2'
        yield "stop tracking the original", r"version \in {1,2}", r"version \in {2}"
        yield "skip mining the earlier hash", 'phase = "mine" /\\ pool # 0', 'phase = "mine" /\\ route # 2 /\\ pool # 0'
        yield "never finish at the idle poll", 'Idle ==', 'Idle ==\n    /\\ FALSE'
    if module == "ThreeLanderTrace":
        yield "never admit the second bidder", r'/\ phase = "another"', r'/\ FALSE'
        yield "never finish an ordered block", "MineSecond ==", "MineSecond ==\n    /\\ FALSE"
        yield "never reconcile a declined estimate", r'phase \in {"recheck","idle"}', 'phase = "idle"'
        yield "never expose the finalized tip", r'phase \in {"lag","final"}', 'phase = "lag"'
    if module == "ReferenceTrace":
        yield "never mine the quoted publication", "Mine ==", "Mine ==\n    /\\ FALSE"
        yield "never rebuild an expired publication", 'Frontier < Applied', r'Frontier < Applied /\ First'
        yield "never recheck a retained publication", r'/\ phase = "check"', r'/\ phase = "check" /\ ticket.fresh'
        yield "never poll after settlement", 'Frontier = Applied', 'FALSE'
    if module == "ProofSuccessTrace":
        # Keep fairness. Disable only one recovery path in each run.
        yield "never restore within deadline", r'/\ phase \in {"down","offline"}', (
            r'/\ (phase = "down" \/ (phase = "offline" /\ mode = 3))')
        yield "never resubmit after timeout", r'/\ phase = "expired"', r'/\ FALSE'
    if module == "CollectionTrace":
        yield "never resume after the first error", r"/\ ~Done /\ UNCHANGED", (
            r"/\ ~Done /\ (delay = period) /\ UNCHANGED")
        yield "skip the first idle poll", r"/\ ~Done /\ UNCHANGED", (
            r"/\ ~Done /\ settled = 0 /\ UNCHANGED")
    if module == "PendingTrace":
        yield "skip a second refusal", r'/\ phase = "estimate"', r'/\ phase = "estimate" /\ (pool[2] = 0 \/ covered = 0)'
        yield "never send after removal", r'/\ result = "ok"', r'/\ FALSE'
        yield "never check the idle runner", r'/\ phase = "poll"', r'/\ FALSE'
        yield "never retire a mined rival", r'/\ phase = "recheck"', r'/\ phase = "recheck" /\ keep = 0'
    if module == "SameBlockTrace":
        yield "never estimate against the pool", r'/\ phase = "estimateLocal"', r'/\ FALSE'
        yield "never reconcile the refused job", r'/\ phase = "recheck"', r'/\ FALSE'
        yield "never execute the second transaction", r'/\ phase = "inside" /\ UNCHANGED', (
            r'/\ FALSE /\ UNCHANGED')
        yield "never retry with a fresh estimate", r'/\ phase = "retry"', r'/\ FALSE'
    if module == "HostRestartTrace":
        # Leave all warm retries enabled while isolating each branch.
        yield "never repost after a cold restart", r'/\ Active /\ ~task', r'/\ FALSE'
        yield "never retire a covered batch", r'/\ phase \in {"check","submitted"}', (
            r'/\ phase \in {"check","submitted"} /\ Active')


def edit(source, old, new):
    if source.count(old) != 1 or old == new:
        raise ValueError(f"Expected one distinct rule change at {old!r}")
    return source.replace(old, new)


def expected(code, output, invariant):
    lines = output.splitlines()
    if invariant is None:
        return (code == 0 and "Model checking completed. No error has been found." in lines
                and any(line.startswith('"ETNA ') for line in lines))
    # TLC prints a different line for an invariant broken at initialization.
    prefix = f"Error: Invariant {invariant} is violated"
    return code == 12 and (prefix + "." in lines or prefix + " by the initial state:" in lines)


def counterexample(code, output):
    lines = output.splitlines()
    errors = [line for line in lines if line.startswith("Error:")]
    return (code == 13 and check.temporal_complete(output)
            and errors == ["Error: Temporal properties were violated.",
                           "Error: The following behavior constitutes a counter-example:"]
            and any(line.startswith("State 1: ") for line in lines))


def sequence_field(rows):
    """Identify consecutive step or round numbers, starting at zero or one."""
    for field in ("step", "round"):
        start = getattr(rows[0], field, None) if rows else None
        if start in (0, 1) and all(getattr(r, field) == n for n, r in enumerate(rows, start)):
            return field
    return None


def check_exports(module, scenario, output):
    """Verify the clean baseline and that its validator detects every omission."""
    row, validate = BASELINES[module]
    traces = check.parse_traces(output, row)
    validate(traces)

    def require_rejection(incomplete, omission):
        try:
            validate(incomplete)
        except SystemExit as error:
            if error.code not in (None, 0):
                return
        raise SystemExit(f"{module} {scenario} baseline accepted missing {omission}")

    # Number the distinct histories deterministically, independent of TLC print order.
    for i, rows in enumerate(sorted(traces), 1):
        others = traces - {rows}
        require_rejection(others, f"history {i}")
        field = sequence_field(rows)
        for j in range(len(rows)):
            shortened = rows[:j] + rows[j + 1:]
            omission = f"history {i}, observation {j + 1}"
            require_rejection(others | {shortened}, omission)
            # A missing sample before numbering leaves no gap in the exported sequence.
            if field and j + 1 < len(rows):
                suffix = tuple(r._replace(**{field: getattr(r, field) - 1}) for r in rows[j + 1:])
                require_rejection(others | {rows[:j] + suffix}, f"{omission} with renumbered {field}s")


def probe(jar, module, scenario, invariant=None, change=None):
    with check.trace_run(jar, scenario, module, None) as (root, command):
        label = "baseline"
        if change is not None:
            label, old, new = change
            path = root / f"{module}.tla"
            path.write_text(edit(path.read_text(), old, new))
        result = subprocess.run(command, cwd=root, text=True, timeout=180,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if change is not None and invariant is None:
        goal = check.PROGRESS[module]
        matched = counterexample(result.returncode, result.stdout)
    else:
        goal = invariant or "clean export"
        matched = expected(result.returncode, result.stdout, invariant)
    if not matched:
        lines = [line for line in result.stdout.splitlines() if line.startswith("Error:")]
        detail = lines[0] if lines else result.stdout[-500:]
        raise SystemExit(f"{module} {scenario} {label} expected {goal}, "
                         f"got exit {result.returncode}\n{detail}")
    if change is None:
        check.require_temporal(module, result.stdout)
        check_exports(module, scenario, result.stdout)
    if invariant is None:
        label += f" {scenario}"
    print(module, label, "->", goal, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--module", choices=SUITES)
    parser.add_argument("--exports-only", action="store_true",
                        help="check the input grids and rejection of missing histories and observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)

    def baseline(module, scenario):
        probe(jar, module, scenario)
        if not args.exports_only and module in check.PROGRESS:
            for change in progress_changes(module):
                probe(jar, module, scenario, change=change)

    for module in ([args.module] if args.module else SUITES):
        scenario, invariant, changes = SUITES[module]
        baseline(module, scenario)
        if args.exports_only:
            continue
        for change in changes:
            probe(jar, module, scenario, invariant, change)
    # The same bounded inputs must also run with the first-height replay
    # rule, even on CI workers without a Go toolchain or either patch.
    for module, scenario in [(persistence.MODULE, persistence.INITIAL),
                             (promotion.MODULE, promotion.INITIAL)]:
        if not args.module or args.module == module:
            baseline(module, scenario)


if __name__ == "__main__":
    main()
