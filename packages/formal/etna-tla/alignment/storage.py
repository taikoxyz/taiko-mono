"""Check Commit write retries and ABCI store reopening against CommitStorage."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, run, tlc
from client import index, replay, stage
from restart import compare, typed

StorageRow = namedtuple("StorageRow", "mode step result reported disk pending el fatal ready safe finalized")
CASES = {
    (1, 1, 2, 4),
    (2, 1, 2, 3, 4),
    (3, 1, 2, 3, 3, 5, 4),
    (4, 1, 2, 3, 6, 7, 5, 4),
    (5, 1, 2, 3, 6, 5, 3, 4),
    (6, 1, 2, 3, 5, 6, 5, 4),
    (7, 1, 2, 3, 4, 6, 7),
}


def controls(logs):
    normal, retry, twice, reopened, replayed, repeated, saved = (
        logs[key] for key in sorted(CASES)
    )
    return [
        changed(normal, 1, reported=45),
        changed(normal, 1, el=44),
        changed(normal, 1, finalized=40),  # Old trust target used instead of the selected anchor.
        changed(normal, pending=45),
        changed(retry, 2, result=0),
        changed(retry, 2, disk=45),
        changed(retry, 2, reported=45),
        changed(retry, 2, pending=0),
        changed(retry, 2, fatal=1),
        changed(retry, 2, ready=0),
        changed(retry, disk=44),
        changed(twice, 3, el=44),
        changed(twice, 4, pending=0),
        changed(twice, 4, safe=0),
        changed(reopened, 3, pending=45),
        changed(reopened, 3, ready=1),
        changed(reopened, 4, result=0),
        changed(reopened, 5, safe=45),  # Fresh app has no trust match yet.
        changed(reopened, 5, finalized=0),
        reopened[:5] + reopened[6:],  # Commit without replaying FinalizeBlock.
        changed(replayed, 5, pending=0),
        changed(replayed, 5, disk=45),
        changed(repeated, 4, el=44),
        changed(saved, 4, reported=44, disk=44),
        changed(saved, result=0),
        saved[:-1],
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of the client")
    parser.add_argument("--traces", action="store_true", help="print independent client observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna ABCI Commit storage at {revision}", flush=True)
    model = index(tlc(jar, "CommitStorage", module="StorageTrace", row_type=StorageRow), CASES)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)

        def observe(inputs):
            logs = replay(client, "restart::storage::replay", inputs)
            return index([typed(rows, StorageRow) for rows in logs], CASES)

        independent = observe(None)
        actual = observe(model.keys())
    compare(jar, "CommitStorage", "StorageTrace", StorageRow, model, actual, independent,
            controls, args.traces)


if __name__ == "__main__":
    main()
