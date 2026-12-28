"""Compare the bounded fresh-finality join graph with the ABCI app in both directions."""

import argparse
from collections import Counter, defaultdict, deque, namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, run, tlc
from client import replay
from restart import typed
from sync import stage_sync

Row = namedtuple("Row", "step base initial session final head floor root "
                        "phase target record pin published paused")
STARTS = {(base, pin, 1) for base in (8, 10) for pin in (100, 101)}
COUNTS = {1: 4, 2: 212, 3: 280, 4: 177, 5: 70, 6: 280, 8: 28, 11: 308}


def actions(row):
    """Choose the next fixture inputs from the client observation alone."""
    if row.head < 10:
        yield 2
    if row.final == 100:
        yield 5
    yield 11
    if row.paused:
        yield 8
        return
    yield 3
    # A cached record for the same landing avoids the record RPC entirely.
    if not row.record or row.target != (row.base if row.final == 100 else 10):
        yield 4
    yield 6


def index(traces, expected):
    paths = {}
    for trace in traces:
        if not trace or any(row[1:3] != trace[0][1:3] for row in trace):
            raise SystemExit(f"Invalid prefix inputs: {trace}")
        key = (*trace[0][1:3], *(row.step for row in trace))
        if key in paths:
            raise SystemExit(f"Duplicate prefix {key}")
        paths[key] = trace
    if paths.keys() != expected:
        raise SystemExit(f"Missing prefixes {expected - paths.keys()}, extra {paths.keys() - expected}")
    return paths


def source(trace):
    """Use the final input as the label on both ends of the last edge."""
    after = trace[-1]
    return after if len(trace) == 1 else trace[-2]._replace(step=after.step)


def relation(paths):
    return {(source(trace), trace[-1]) for trace in paths.values()}


def pair_inputs(paths):
    # The projected graph must be deterministic before using input pairs.
    return {(source(trace[:-1]), trace[-1].step)
            for trace in paths.values() if len(trace) > 1}


def pair_plans(paths, edges):
    """Try each second action on both searches' histories of the first edge."""
    if relation(paths) != edges:
        raise SystemExit("Expected a client path to each source and action")
    outgoing = defaultdict(list)
    for before, after in sorted(edges):
        if before.step != 1:
            outgoing[before[1:]].append(after)
    return {(*key, after.step): (*trace, after)
            for key, trace in paths.items() for after in outgoing[trace[-1][1:]]}


def model_paths(edges):
    """Find one shortest input prefix for every projected TLC edge."""
    outgoing = defaultdict(list)
    seen = set()
    queue = deque()
    for before, after in sorted(edges):
        if before in seen:
            raise SystemExit(f"ambiguous projected action {before}")
        seen.add(before)
        if before.step != after.step or before[1:3] != after[1:3]:
            raise SystemExit(f"Invalid edge labels {before}, {after}")
        if before.step == 1:
            if before != after:
                raise SystemExit(f"Invalid initial edge {before}, {after}")
            queue.append(((*after[1:3], 1), (after,)))
        else:
            outgoing[before[1:]].append(after)
    paths = {}
    while queue:
        key, trace = queue.popleft()
        if key in paths:
            raise SystemExit(f"ambiguous initial inputs {key}")
        paths[key] = trace
        for after in outgoing.pop(trace[-1][1:], ()):
            queue.append(((*key, after.step), (*trace, after)))
    if outgoing:
        raise SystemExit(f"unreachable projected state {min(outgoing)}")
    return paths


def client_paths(read, starts=STARTS):
    """Expand each observed client state once. Never consult TLC during exploration."""
    paths = {}
    visited = set()
    waiting = {key: () for key in starts}
    while waiting:
        if len(paths) + len(waiting) > sum(COUNTS.values()):
            raise SystemExit("Client exploration exceeded the bounded prefix count")
        batch = read(waiting.keys())
        # Prefer the opposite order to the TLC traversal when shortest histories tie.
        following = {}
        for key in sorted(waiting, reverse=True):
            trace = batch[key]
            if trace[:-1] != waiting[key]:
                raise SystemExit(f"Changed client prefix {key}: {waiting[key]} vs {trace[:-1]}")
            paths[key] = trace
            row = trace[-1]
            if row[1:] not in visited:
                visited.add(row[1:])
                for step in actions(row):
                    following[(*key, step)] = trace
        waiting = following
    return paths


def compare_edges(paths, edges):
    observed = relation(paths)
    if observed != edges:
        missing, extra = edges - observed, observed - edges
        raise SystemExit(f"Missing {len(missing)} edges, first {min(missing, default=None)}. "
                         f"Extra {len(extra)} edges, first {min(extra, default=None)}")
    counts = Counter(before.step for before, after in observed)
    if counts != COUNTS or len(paths) != len(edges):
        raise SystemExit(f"Unexpected coverage {len(paths)} prefixes, counts {counts}")


def compare_paths(expected, observed):
    for key, trace in expected.items():
        if observed[key] != trace:
            raise SystemExit(f"Prefix {key}: expected {trace}, observed {observed[key]}")


def followups(paths, edges):
    """Probe immediate retries, deadline expiry and the first read after reopen."""
    successors = dict(edges)
    extra = {}
    for key, trace in paths.items():
        if trace[-1].paused:
            steps = (8, 3)
        elif trace[-1].step in (6, 8, 11):
            steps = (3,)
        else:
            continue
        for step in steps:
            source = trace[-1]._replace(step=step)
            if source not in successors:
                raise SystemExit(f"Missing continuation from {source}")
            trace = (*trace, successors[source])
            key = (*key, step)
            if key not in paths:
                extra[key] = trace
    return extra


def prefix_tree(traces):
    """Number every distinct observed prefix once. Position zero is the empty root."""
    children = [[]]
    ids = {(): 0}
    nodes = {}
    for trace in traces:
        for end, row in enumerate(trace, 1):
            prefix = trace[:end]
            if prefix not in ids:
                parent = ids[prefix[:-1]]
                position = len(children)
                children[parent].append((position, row))
                children.append([])
                ids[prefix] = position
                nodes[position] = prefix
    return children, nodes


def check_reached(nodes, reached):
    expected = {(trace[-1]._replace(step=i),) for i, trace in nodes.items()}
    if reached - expected:
        raise SystemExit(f"Unexpected prefix result {min(reached - expected)}")
    if expected - reached:
        missing, = min(expected - reached)
        raise SystemExit(f"unreachable prefix {nodes[missing.step]}")


def controls(traces):
    """Reuse a real outcome of the same input from a different prior state."""
    options = defaultdict(set)
    for trace in traces:
        options[trace[-1][:3]].add(trace[-1])
    wrong = set()
    for trace in traces:
        row = trace[-1]
        if row.step == 1:
            continue
        alternatives = options[row[:3]] - {row}
        if not alternatives:
            raise SystemExit(f"No alternate observation for {row}")
        other = min(alternatives, key=lambda r: (sum(a != b for a, b in zip(row, r)), r))
        wrong.add((*trace[:-1], other))
    if wrong & traces or len(wrong) != sum(len(trace) > 1 for trace in traces):
        raise SystemExit("Expected one distinct negative control per noninitial prefix")
    return wrong


def playback(jar, traces, limit=4096):
    # Histories never cross starting inputs. Partition the prefix trees so
    # even the pair check fits the same TLC heap as the other comparisons.
    groups = defaultdict(set)
    for trace in traces:
        groups[(*trace[0][1:3], trace[0].step)].add(trace)
    if groups.keys() != STARTS:
        raise SystemExit(f"Unexpected starting inputs {sorted(groups)}")
    total = rejected = 0
    for key in sorted(groups):
        batch = groups[key]
        wrong = controls(batch)
        samples = sorted(batch | wrong)
        for start in range(0, len(samples), limit):
            # Rebuild all ancestors from Init even if some appeared in an earlier tree.
            children, nodes = prefix_tree(samples[start:start + limit])
            expected = {i: prefix for i, prefix in nodes.items() if prefix in batch}
            reached = tlc(jar, "JoinRefresh", [children], module="JoinEdgeTrace", row_type=Row)
            check_reached(expected, reached)
        total += len(batch)
        rejected += len(wrong)
    print(f"TLC reached {total} distinct observation prefixes, "
          f"rejected {rejected} negative controls")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of both clients")
    parser.add_argument("--traces", action="store_true", help="print the observed prefixes")
    parser.add_argument("--pairs", action="store_true", help="also check every adjacent edge pair")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna fresh-finality join graph at {revision}", flush=True)
    with TemporaryDirectory() as temp:
        client = stage_sync(Path(temp), revision)

        def observe(keys):
            logs = replay(client, "ancestry::prefixes", keys, suite="landed")
            return index([typed(rows, Row) for rows in logs], set(keys))

        independent = client_paths(observe)
        edges = tlc(jar, "JoinRefresh", module="JoinEdgeTrace", row_type=Row)
        model = model_paths(edges)
        compare_edges(independent, edges)
        # Give the client only input schedules, including the path to each source.
        actual = observe(model.keys())
        compare_paths(model, actual)
        compare_edges(actual, edges)
        # A shortest path can stop exactly at expiry. Check the actual next
        # request at the deadline and the first request after a clean reopen.
        extra = followups({**independent, **actual}, edges)
        probes = observe(extra.keys())
        compare_paths(extra, probes)
        groups = [("client -> TLC", independent), ("TLC -> client", actual),
                  ("retry and reopen", probes)]
        paths = {**independent, **actual, **probes}
        if args.pairs:
            plans = pair_plans({**independent, **actual}, edges)
            pairs = {}
            # Limit the size of the schedule argument passed to each process.
            keys = sorted(plans.keys() - paths.keys())
            for start in range(0, len(keys), 512):
                pairs.update(observe(keys[start:start + 512]))
            paths.update(pairs)
            compare_paths(plans, paths)
            if len(pair_inputs(plans)) != 6144 or len(plans) != 10240 or len(pairs) != 6955:
                raise SystemExit("Incomplete two-step coverage")
            groups.append(("additional pairs", pairs))

    playback(jar, paths.values())
    if args.pairs:
        print("Checked all 6144 consecutive edge pairs")
    print(f"{len({row[1:] for _, row in edges})} states, {len(edges)} labelled edges, "
          f"{sum(before == after for before, after in edges)} unchanged including starts")
    print(f"{len(model.keys() - independent.keys())} different prefix choices per direction")
    for name, paths in groups:
        print(f"JoinRefresh {name}: {len(paths)} prefixes, {sum(map(len, paths.values()))} rows")
        if args.traces:
            print(" ".join(Row._fields))
            for key in sorted(paths):
                print("  " + " | ".join(" ".join(map(str, row)) for row in paths[key]))


if __name__ == "__main__":
    main()
