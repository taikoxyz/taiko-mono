/**
 * The claim UI keys off this answer, so "the destination chain has not synced this block yet"
 * and "we could not find out" must not be the same value. They used to both be `false`, which
 * is why the zero-fee manual claim entry was offered on transactions whose claim BridgeProver
 * was certain to reject.
 */
import { getPublicClient, readContract } from '@wagmi/core';
import { encodeAbiParameters, getAbiItem, keccak256 } from 'viem';
import { beforeEach, describe, expect, it, vi } from 'vitest';

vi.mock('$libs/chain', () => ({ isL2Chain: (chainId: number) => chainId === 2 }));
vi.mock('$libs/wagmi', () => ({ config: {} }));

import { bridgeAbi } from '$abi';

import { isTransactionProcessable } from './isTransactionProcessable';
import { type BridgeTransaction, type Message, MessageStatus } from './types';

// 10867665 - the block a message was sent in, in the shape a relayer row carries it
const SENT_AT = '0xa5d3d1';

const OWNER = '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266';

/** A message and the hash its source bridge gives it, as a row carries the two */
const sent = (srcChainId: bigint, destChainId: bigint) => {
  const message: Message = {
    id: 1n,
    fee: 0n,
    gasLimit: 0,
    from: OWNER,
    srcChainId,
    srcOwner: OWNER,
    destChainId,
    destOwner: OWNER,
    to: OWNER,
    value: 0n,
    data: '0x',
  };
  const msgHash = keccak256(
    encodeAbiParameters(
      [{ type: 'string' }, getAbiItem({ abi: bridgeAbi, name: 'hashMessage' }).inputs[0]],
      ['TAIKO_MESSAGE', message],
    ),
  );
  return { message, msgHash };
};

const l2ToL1 = (overrides: Partial<BridgeTransaction> = {}) =>
  ({
    srcChainId: 2n,
    destChainId: 1n,
    msgStatus: MessageStatus.NEW,
    ...sent(2n, 1n),
    blockNumber: SENT_AT,
    ...overrides,
  }) as unknown as BridgeTransaction;

const l1ToL2 = (overrides: Partial<BridgeTransaction> = {}) =>
  ({
    srcChainId: 1n,
    destChainId: 2n,
    msgStatus: MessageStatus.NEW,
    ...sent(1n, 2n),
    blockNumber: SENT_AT,
    ...overrides,
  }) as unknown as BridgeTransaction;

/** A destination-chain client whose last CheckpointSaved names `checkpoint` */
const clientWithCheckpoints = (checkpoints: bigint[]) => ({
  getBlockNumber: vi.fn().mockResolvedValue(25_889_060n),
  getContractEvents: vi.fn().mockResolvedValue(checkpoints.map((blockNumber) => ({ args: { blockNumber } }))),
});

beforeEach(() => {
  vi.mocked(getPublicClient).mockReset();
  vi.mocked(readContract).mockReset();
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

  describe('a message that is not the one its hash belongs to', () => {
    // A relayer row keeps the relayer's own body when no receipt log was there to replace it.
    // The bridge hashes whatever a claim sends, so a claim with this body can only be refused
    const { message } = sent(2n, 1n);
    const notItsMessage = {
      'a body with one field changed': { message: { ...message, fee: message.fee + 1n } },
      'a hash that belongs to another message': { msgHash: sent(1n, 2n).msgHash },
      'a body that cannot be encoded': { message: { id: 1n } as never },
    };

    for (const [how, overrides] of Object.entries(notItsMessage)) {
      it(`is false while it reads NEW, for ${how}, without reading any chain`, async () => {
        // Settled, not unknown: its NEW was read by hash alone, where a message the bridge has
        // delivered through its processed-ID bitmap reads NEW as well. No claim may be offered on it
        vi.mocked(getPublicClient).mockReturnValue(clientWithCheckpoints([10_868_490n]) as never);

        await expect(isTransactionProcessable(l2ToL1(overrides))).resolves.toBe(false);
        expect(getPublicClient).not.toHaveBeenCalled();
      });
    }

    it('is still true once the message has left NEW: a status recorded under the hash is its own', async () => {
      // The row then shows that status. A DONE read by hash is true whatever body the row carries
      await expect(
        isTransactionProcessable(l2ToL1({ ...notItsMessage['a body with one field changed'], msgStatus: 2 })),
      ).resolves.toBe(true);
    });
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
      vi.mocked(readContract).mockResolvedValue({ anchorBlockNumber: 10_867_539n } as never);
      await expect(isTransactionProcessable(l1ToL2())).resolves.toBe(false);

      vi.mocked(readContract).mockResolvedValue({ anchorBlockNumber: 10_867_665n } as never);
      await expect(isTransactionProcessable(l1ToL2())).resolves.toBe(true);
    });

    it('is null when the anchor read fails', async () => {
      vi.mocked(readContract).mockRejectedValue(new Error('rate limited'));

      await expect(isTransactionProcessable(l1ToL2())).resolves.toBe(null);
    });
  });
});
