/**
 * The claim UI keys off this answer, so "the destination chain has not synced this block yet"
 * and "we could not find out" must not be the same value. They used to both be `false`, which
 * is why the zero-fee manual claim entry was offered on transactions whose claim BridgeProver
 * was certain to reject.
 */
import { getPublicClient, getTransactionReceipt, readContract } from '@wagmi/core';
import { concat, keccak256, numberToHex, stringToHex, zeroHash } from 'viem';
import { beforeEach, describe, expect, it, vi } from 'vitest';

vi.mock('@wagmi/core', () => ({ getPublicClient: vi.fn(), getTransactionReceipt: vi.fn(), readContract: vi.fn() }));
vi.mock('$libs/chain', () => ({ isL2Chain: (chainId: number) => chainId === 2 }));
vi.mock('$libs/wagmi', () => ({ config: {} }));

import { isTransactionProcessable } from './isTransactionProcessable';
import { type BridgeTransaction, MessageStatus } from './types';

// 10867665 - the block a message was sent in, in the shape a relayer row carries it
const SENT_AT = '0xa5d3d1';

const l2ToL1 = (overrides: Partial<BridgeTransaction> = {}) =>
  ({
    srcChainId: 2n,
    destChainId: 1n,
    msgStatus: MessageStatus.NEW,
    message: { id: 1n },
    blockNumber: SENT_AT,
    ...overrides,
  }) as unknown as BridgeTransaction;

const l1ToL2 = (overrides: Partial<BridgeTransaction> = {}) =>
  ({
    srcChainId: 1n,
    destChainId: 2n,
    msgStatus: MessageStatus.NEW,
    message: { id: 1n },
    blockNumber: SENT_AT,
    ...overrides,
  }) as unknown as BridgeTransaction;

/** A destination-chain client whose last CheckpointSaved names `checkpoint` */
const clientWithCheckpoints = (checkpoints: bigint[]) => ({
  getBlockNumber: vi.fn().mockResolvedValue(25_889_060n),
  getContractEvents: vi.fn().mockResolvedValue(checkpoints.map((blockNumber) => ({ args: { blockNumber } }))),
});

const clientWithUnzenHead = () => ({
  getBlock: vi.fn().mockResolvedValue({ parentBeaconBlockRoot: zeroHash, extraData: '0x6400000000dde0' }),
});

const clientWithEtnaHead = (anchor: bigint) => ({
  getBlock: vi.fn().mockResolvedValue({
    parentBeaconBlockRoot: keccak256(stringToHex('L1_STATE_ROOT')),
    extraData: concat([
      '0x64',
      numberToHex(1, { size: 6 }),
      numberToHex(anchor, { size: 6 }),
      numberToHex(0, { size: 16 }),
    ]),
    timestamp: 1_797_640_000n,
  }),
});

beforeEach(() => {
  vi.mocked(getPublicClient).mockReset();
  vi.mocked(readContract).mockReset();
  vi.mocked(getTransactionReceipt)
    .mockReset()
    .mockResolvedValue({ blockNumber: BigInt(SENT_AT) } as never);
});

describe('isTransactionProcessable', () => {
  it('is true once the message has left NEW, without reading any chain', async () => {
    await expect(isTransactionProcessable(l2ToL1({ msgStatus: MessageStatus.DONE }))).resolves.toBe(true);
    expect(getPublicClient).not.toHaveBeenCalled();
  });

  it('is false when there is no message body to claim', async () => {
    // Not an unknown: every claim path throws on a missing message, so no entry may be offered
    await expect(isTransactionProcessable(l2ToL1({ message: undefined }))).resolves.toBe(false);
  });

  it('is false when the transaction carries no source block to prove against', async () => {
    // Settled, not unknown: BridgeProver rejects a row with no blockNumber outright, so no chain
    // state can turn it into a working claim and no action may be offered on it
    await expect(isTransactionProcessable(l2ToL1({ blockNumber: undefined }))).resolves.toBe(false);
  });

  it('is false when the source block is in a shape BigInt cannot read', async () => {
    await expect(isTransactionProcessable(l2ToL1({ blockNumber: 'not a number' as never }))).resolves.toBe(false);
  });

  describe('when a reorg moved the message to another block after the relayer saved it', () => {
    const syncedTo = (blockNumber: bigint) =>
      vi.mocked(getPublicClient).mockReturnValue(clientWithCheckpoints([blockNumber]) as never);
    const minedIn = (blockNumber: bigint) =>
      vi.mocked(getTransactionReceipt).mockResolvedValue({ blockNumber } as never);

    it('is false until the destination has synced the later block', async () => {
      const bridgeTx = l2ToL1({ blockNumber: numberToHex(100) });
      minedIn(102n);

      syncedTo(101n);
      await expect(isTransactionProcessable(bridgeTx)).resolves.toBe(false);

      syncedTo(102n);
      await expect(isTransactionProcessable(bridgeTx)).resolves.toBe(true);
    });

    it('is true as soon as the destination has synced the earlier block', async () => {
      minedIn(100n);
      syncedTo(101n);

      await expect(isTransactionProcessable(l2ToL1({ blockNumber: numberToHex(102) }))).resolves.toBe(true);
    });
  });

  it('reads the receipt of a message once', async () => {
    vi.mocked(getPublicClient).mockReturnValue(clientWithCheckpoints([10_868_490n]) as never);
    const bridgeTx = l2ToL1();

    await isTransactionProcessable(bridgeTx);
    await isTransactionProcessable(bridgeTx);

    expect(getTransactionReceipt).toHaveBeenCalledTimes(1);
  });

  it('is null while the receipt cannot be read, and settles once it can', async () => {
    vi.mocked(getPublicClient).mockReturnValue(clientWithCheckpoints([10_868_490n]) as never);
    vi.mocked(getTransactionReceipt).mockRejectedValueOnce(new Error('rate limited'));
    const bridgeTx = l2ToL1();

    await expect(isTransactionProcessable(bridgeTx)).resolves.toBe(null);
    await expect(isTransactionProcessable(bridgeTx)).resolves.toBe(true);
  });

  describe('L2 to L1', () => {
    it('is false when the latest checkpoint is behind the block the message was sent in', async () => {
      vi.mocked(getPublicClient).mockReturnValue(clientWithCheckpoints([10_866_581n, 10_867_539n]) as never);

      await expect(isTransactionProcessable(l2ToL1())).resolves.toBe(false);
    });

    it('is true once a checkpoint covers the block the message was sent in', async () => {
      vi.mocked(getPublicClient).mockReturnValue(clientWithCheckpoints([10_867_539n, 10_868_490n]) as never);

      await expect(isTransactionProcessable(l2ToL1())).resolves.toBe(true);
    });

    it('is null when the search window holds no checkpoint at all', async () => {
      vi.mocked(getPublicClient).mockReturnValue(clientWithCheckpoints([]) as never);

      await expect(isTransactionProcessable(l2ToL1())).resolves.toBe(null);
    });

    it('is null when the checkpoint read fails', async () => {
      const client = clientWithCheckpoints([]);
      client.getContractEvents.mockRejectedValue(new Error('rate limited'));
      vi.mocked(getPublicClient).mockReturnValue(client as never);

      await expect(isTransactionProcessable(l2ToL1())).resolves.toBe(null);
    });

    it('is null when there is no client for the destination chain', async () => {
      vi.mocked(getPublicClient).mockReturnValue(undefined as never);

      await expect(isTransactionProcessable(l2ToL1())).resolves.toBe(null);
    });

    it('does not read a height off the receipt that BridgeProver would not read', async () => {
      // BridgeProver proves against bridgeTx.blockNumber alone, so answering from the receipt
      // would clear a row it then rejects with `Block number is not defined`. Both producers of a
      // receipt already copy its height into blockNumber, so nothing is lost by refusing here.
      vi.mocked(getPublicClient).mockReturnValue(clientWithCheckpoints([10_867_539n]) as never);

      await expect(
        isTransactionProcessable(l2ToL1({ blockNumber: undefined, receipt: { blockNumber: 10_000_000n } as never })),
      ).resolves.toBe(false);
    });
  });

  describe('L1 to L2', () => {
    it('compares against the anchor block the destination chain has reached', async () => {
      vi.mocked(getPublicClient).mockReturnValue(clientWithUnzenHead() as never);

      vi.mocked(readContract).mockResolvedValue({ anchorBlockNumber: 10_867_539n } as never);
      await expect(isTransactionProcessable(l1ToL2())).resolves.toBe(false);

      vi.mocked(readContract).mockResolvedValue({ anchorBlockNumber: 10_867_665n } as never);
      await expect(isTransactionProcessable(l1ToL2())).resolves.toBe(true);
    });

    it('is null when the anchor read fails', async () => {
      vi.mocked(getPublicClient).mockReturnValue(clientWithUnzenHead() as never);
      vi.mocked(readContract).mockRejectedValue(new Error('rate limited'));

      await expect(isTransactionProcessable(l1ToL2())).resolves.toBe(null);
    });

    it('is false while the Etna header is anchored below the block the message was sent in', async () => {
      vi.mocked(getPublicClient).mockReturnValue(clientWithEtnaHead(10_867_664n) as never);

      await expect(isTransactionProcessable(l1ToL2())).resolves.toBe(false);
    });

    it('is true once the Etna header is anchored at the block the message was sent in', async () => {
      vi.mocked(getPublicClient).mockReturnValue(clientWithEtnaHead(10_867_665n) as never);

      await expect(isTransactionProcessable(l1ToL2())).resolves.toBe(true);
      expect(readContract).not.toHaveBeenCalled();
    });
  });
});
