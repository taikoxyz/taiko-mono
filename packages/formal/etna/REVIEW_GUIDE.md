# How to review this small TLA+ verification package

The goal is to help a protocol reviewer determine what was checked and how far
the conclusion extends. You do not need to learn to write every model first.
Start with one concrete interleaving, then inspect its actions, properties, CFGs
and raw traces.

## First pass: understand modeling through recovery

The protocol rules are `RECOV-8.3-3/7/8` in the pinned SPEC: authorization binds
the generation, current checkpoint, nonce and deadline. Authorization does not
freeze landing. Recovery checks the arguments again at execution.

A useful sequence to check is:

```text
checkpoint = 100
Authorize recovery with arguments bound to checkpoint 100
A competitor lands a valid proof; checkpoint advances to 105
Attempt to execute the original recovery authorization
Reject it; checkpoint, generation and nonce must have no partial updates
```

The heights 100/105 are explanatory labels; the finite model uses a smaller
height domain. `LandingRecovery.tla` is the entry point for these rules. It must
also permit legitimate recovery without a competing landing. Otherwise, "never
accepts stale authorization" might hold only because recovery never happens.

Answer three questions before looking at whether TLC passes:

1. Does `Next` allow landing between authorization and execution? If the model
   forbids that order, it has excluded the case we wanted to examine.
2. Does acceptance compare against execution-time state? Checking the arguments
   once during preparation is insufficient.
3. Does removing the checkpoint guard actually violate the observed property?
   The same fault switch must not disable the observation as well as the guard.

When reading a raw counterexample, inspect changes and action names step by
step. Then compare it to the protocol: did the protocol allow the error, did the
model express it incorrectly, or did an environment premise fail? Do not label
every TLC error as a protocol defect.

## Notation to learn first

| Notation                        | Intuition                                                                                                |
| ------------------------------- | -------------------------------------------------------------------------------------------------------- |
| `VARIABLES`                     | The state this model tracks; omitted real-world information may have been abstracted away.               |
| `Init`                          | Allowed starting states, potentially more than one set of initial values.                                |
| `x' = x + 1`                    | A relation between states before and after an action; the prime denotes x in the next state.             |
| `/\` and `\/`                   | Conjunction and disjunction. Disjunctions in `Next` usually represent alternative events.                |
| `UNCHANGED x`                   | This action does not change x; check whether anything that should be preserved or updated was omitted.   |
| `Spec == Init /\ [][Next]_vars` | Start in an initial state; every step satisfies Next or leaves all tracked variables unchanged.          |
| `INVARIANTS`                    | State properties actually enabled by the CFG; defining a property alone does not make TLC check it.      |
| `PROPERTY` / fairness           | Temporal properties and scheduling premises; safety checks do not automatically prove eventual recovery. |

TLC explores the finite state space permitted by the model and CFG. It does not
invent missing actions or automatically generalize a two-key result to arbitrary
committee sizes.

## Second pass: read the CFG, then the result

Each CFG's first line states the wrapper's expected result; the second states
the evidence category:

```tla
\* EXPECT: PASS
\* KIND: safety
SPECIFICATION Spec
```

`EXPECT`/`KIND` are comments interpreted by the wrapper. TLC's actual task is set
by `SPECIFICATION`, constants, `INVARIANT`/`INVARIANTS` and other directives below
them. Inspect both. This package accepts only its explicit small CFG contract.

- `safety`: explore the complete normal graph while preserving all enabled
  properties. The search must finish.
- `control`: deliberately remove a critical rule and require its specified
  invariant to fail. A parser error or a `TypeOK` violation cannot replace the
  stale-authorization error we intended to detect.
- `witness`: assert that a target state is never reached, then find a
  counterexample. This establishes one history reaching the target, not eventual
  reachability in every fair execution.

Run the complete small bank with the README command. Add `--case` to inspect a
single example; the output `receipt.json` marks that run as partial. Check exit
codes, categories and raw `tlc.log` files first. Then inspect search completion,
which property the counterexample violated and whether the trace matches the
intended semantics.

From the repository root, configure the tools and output variables as described
in the README, then run these three concrete cases:

```sh
"$PYTHON" -I -S -B packages/formal/etna/check.py \
  --java "$JAVA" --tlc-jar "$TLA2TOOLS_JAR" --output-dir "$EVIDENCE_DIR" \
  --case LandingRecovery--normal \
  --case LandingRecovery--stale-recovery \
  --case LandingRecovery--stale-rejection-recovery
```

| Actual configuration                            | Model choice and checked property                 | Interpretation                                                                                            |
| ----------------------------------------------- | ------------------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| `LandingRecovery--normal.cfg`                   | `Fault="none"`, all conjuncts of `Safety`         | The finite normal graph must be exhausted.                                                                |
| `LandingRecovery--stale-recovery.cfg`           | `Fault="stale-recovery"`, `RecoveryExecutionTime` | Incorrect acceptance of an old-c authorization must violate this property.                                |
| `LandingRecovery--stale-rejection-recovery.cfg` | `Fault="none"`, `DenyStaleRejectionAndRecovery`   | Its counterexample shows that stale rejection can be followed by reauthorization and legitimate recovery. |

A projection of the third case's actual witness is: `Authorize` captures c=0,
`Compete` advances c to 1, `Recover` rejects the stale arguments, and another
`Authorize`/`Recover` succeeds. Inspect `s.auth.c`, `s.c`, `s.g` and `s.nonce` in
the log. Rejection must leave protocol state completely unchanged. Success keeps
c=1 and increments generation/nonce once each. Rejecting the arguments and
avoiding partial writes on rejection are separate obligations; both require
assertions over actual post-state.

## Four valuable reviewer challenges

1. **Were bad inputs assumed away?** "Callers always submit the latest
   authorization" is an environment constraint, not a substitute for rejecting
   stale arguments at execution.
2. **Does the good path really exist?** Disabling every operation can satisfy
   many safety properties. Inspect witnesses for legitimate recovery, an old job
   landing across an interior checkpoint, and safe restart.
3. **Does the reduction preserve the issue?** Inspect finite bounds, fixed event
   orders, state merging, symmetry and external certificate interfaces. Remaining
   limitations must appear in COVERAGE.
4. **Can the checks see real mistakes?** Removing a critical guard, corrupting a
   write or reusing stale state must produce the corresponding counterexample,
   rather than merely a green wrapper summary.

## What you should be able to confirm independently

For each coverage claim, try answering these without the author's summary:

```text
Which SPEC rule is involved?
Which state and actions express it? Which facts are only external premises?
Which property checks it? Is that property actually enabled by the CFG?
What are the finite bounds? Did the search finish? Did a good path occur?
Which broken rule produces which counterexample?
What does this evidence still not establish?
```

Then review the committee and signer models. Passing all three separately does
not establish verification of their whole-protocol composition or equivalence
to real contracts/clients/guests. This package's completion criteria are those
reviewable conclusions, not a whole-protocol completion percentage.
