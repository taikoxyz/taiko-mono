# Overview

**See the fork diff page at [geth.taiko.xyz](https://geth.taiko.xyz).**

This package contains:

- The `fork.yaml` configuration which is used by [forkdiff](https://github.com/protolambda/forkdiff) to generate the `index.html`.
- The `main.go` file which is also used by [forkdiff](https://github.com/protolambda/forkdiff) to generate the `index.html` (just makes "Other changes" and "Ignored changes" lowercase to look cleaner).

## Steps to update the fork diff page

First update `version_config.json` to the geth version you want to compare against the `taiko` branch of `taiko-geth`.

### Check the page

1. Make any desired changes to `fork.yaml`, and then open a PR.
2. The `Fork Diff` workflow builds the page. Download the `fork-diff` artifact from its run, open `index.html`, and see if it looks good.
3. Merge the PR.

### Production release

1. Merge the fork-diff release branch.
2. Run the `Fork Diff` workflow on `main` from the GitHub UI. It deploys after another maintainer approves it.

> It is possible that state expiry might be unnecessary in a world where Verkle Tries succeed at their goals.

Can anyone explain this like I'm 5? I don't even know what a Verkle Trie is outside of people saying Merkle Tries are annoying and these are better.
