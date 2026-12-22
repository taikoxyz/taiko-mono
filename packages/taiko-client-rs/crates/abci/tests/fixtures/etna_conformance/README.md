# Etna client conformance fixtures

Two vector families follow the Etna specification at
[`54994dc92`](https://github.com/taikoxyz/taiko-mono/tree/54994dc92ba3367fd98820ab2b5334936438dfca/packages/protocol/docs/etna),
each file's `provenance.specCommit`. `../../etna_conformance.rs` runs every vector through the
client's validation, its `missBitmap` derivation and its signing-set decision.

`miss_bitmap.json` and `candidate.json` are written by hand from the specification's
accept/reject vectors. Each vector's `row` names the file and row it transcribes; `id`s
describe the case in words.

- `miss_bitmap.json` (30 vectors): every row of the miss bitmap table in `rules/vectors/3.4.md`
  and the `extraData` rows of `rules/vectors/3.2.md`. A vector gives the set that signs the
  parent, the LastCommit flag of each of its validators, the key-to-seat words and snapshot seat
  records of the parent's post-state (and, where the row needs it, the block's own post-state)
  and the header's `missBitmap` or whole `extraData`; it expects the bitmap the client derives
  and whether the block is valid. The rejected rows are exactly those the table marks reject.
- `candidate.json` (26 vectors): the candidate usability, valid key, valid set and fallback rows
  of `rules/vectors/4.3.md` (rows 3a.a to 3a.i, 4.b, 4.c, 8.a to 8.k, 8b.b, 8b.e and 16.c). A
  vector gives H, the minimum total stake and fallback key list that H's anchor (and its
  parent's) proves, and the candidate snapshot of each block from H on. In 16.c each later
  block also gives the threshold its own anchor proves. Each vector expects the set that
  signs two blocks later, as `candidate` or `fallback` and its members. Keys are named: `C<s>` is
  the key of a range record's seat s, `F<n>` a fallback key.

Rows that do not map to exactly one vector:

- 4.c has three vectors, one per invalid key form it lists.
- 8.d (129 members) has none: a snapshot holds exactly 128 seat records, so a candidate read from
  it has at most 128 members.
- 8.k's vector uses powers whose 64-bit wrapping sum is 1, not 8.j's powers, whose sum wraps to
  0, so the two rows do not share one input.
- 8b.e states a seat limit `n_max`, which the client never reads.
- 3a.i's words are those of 3a.a with a larger total: a vector gives only the words H's
  post-state holds, so it cannot say which call stored them, and neither can the client.

Edit these two files by hand, keeping every cited row covered, and update `specCommit` with the
specification revision they then follow.

From `packages/taiko-client-rs`, run:

```sh
cargo test -p abci --test etna_conformance -- --nocapture
```
