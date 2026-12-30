"""Compare the Etna alignment pin with an explicit local Git revision."""

import argparse
import os
import subprocess
import sys

from check import REVISION, ROOT

# Inputs staged by the contract, client and peer pool tests, plus rules and tool versions. Installed
# dependencies and uncommitted working tree changes are outside this comparison.
INPUTS = (
    "go.mod",
    "go.sum",
    "packages/protocol/docs/etna",
    "packages/protocol/contracts",
    "packages/protocol/test",
    "packages/protocol/.tool-versions",
    "packages/protocol/foundry.toml",
    "packages/protocol/package.json",
    "packages/taiko-client-rs",
    "testdata/etna_vectors/vectors.json",
)


def compare(target, *, root=ROOT, pin=REVISION):
    def git(*args):
        # A partial clone may try to fetch missing objects even during a diff.
        env = {**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": ""}
        return subprocess.check_output(
            ["git", "--no-replace-objects", *args], cwd=root, env=env,
            stderr=subprocess.PIPE, text=True, timeout=30,
        ).rstrip("\n")

    try:
        base, head = (git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}")
                      for ref in (pin, target))
        behind, ahead = git("rev-list", "--left-right", "--count", f"{base}...{head}").split()
        print(f"pin {base}\ntarget {head}\ntarget ahead {ahead}, behind {behind}")
        # A rename out of the scope is a deletion of an input.
        paths = git("diff", "--name-only", "--no-renames", "--no-ext-diff",
                    "--ignore-submodules=none", base, head, "--", *INPUTS)
    except (OSError, subprocess.SubprocessError) as error:
        detail = getattr(error, "stderr", None) or str(error)
        print(f"Local comparison failed for {pin} and {target}\n{detail.strip()}", file=sys.stderr)
        return 2
    if paths:
        print("Changed alignment inputs", paths, sep="\n")
    if behind != "0":
        print("Target does not contain the pin in local history", file=sys.stderr)
        return 2
    if paths:
        return 1
    print("No changes to tracked alignment inputs")
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", help="local ref or commit to compare with the pinned sources")
    sys.exit(compare(parser.parse_args().target))
