/**
 * A stored transaction's destination status is read from the bridge on every load.
 *
 * Storage holds the transaction as it was sent and nothing that was learned about it since. That
 * matters when the answer changes backwards: the bridge reports DONE for a message while another
 * message occupies its ID, and NEW again once that ID is cleared. An open page only finds out by
 * loading the list again, so a load must not hand back the DONE it read the time before.
 */
import { getPublicClient, readContract } from '@wagmi/core';
import { type Address, encodeAbiParameters, getAbiItem, type Hash, keccak256 } from 'viem';
import { vi } from 'vitest';

// The manual mock at __mocks__/@wagmi/core.ts does not stub waitForTransactionReceipt, and an
// automocked export is undefined rather than a spy, so it is supplied here
const waitForTransactionReceipt = vi.hoisted(() => vi.fn());
vi.mock('@wagmi/core', async () => ({
  ...(await vi.importActual<Record<string, unknown>>('../../../__mocks__/@wagmi/core')),
  waitForTransactionReceipt,
}));
vi.mock('$bridgeConfig');
vi.mock('$libs/chain', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/chain')>()),
  isSupportedChain: () => true,
}));

import { bridgeAbi } from '$abi';
import { type BridgeTransaction, type Message, MessageStatus } from '$libs/bridge/types';
import { TokenType } from '$libs/token/types';

import { BridgeTxService } from './BridgeTxService';

const ADDRESS = '0x1111111111111111111111111111111111111111' as Address;
const SRC_TX_HASH = '0x00000000000000000000000000000000000000000000000000000000000000a1' as Hash;

/** A minimal in-memory Storage, so the round trip through JSON is the real one */
const createStorage = (): Storage => {
  const map = new Map<string, string>();
  return {
    getItem: (key: string) => map.get(key) ?? null,
    setItem: (key: string, value: string) => void map.set(key, value),
    removeItem: (key: string) => void map.delete(key),
    clear: () => map.clear(),
    key: (index: number) => Array.from(map.keys())[index] ?? null,
    get length() {
      return map.size;
    },
  } as Storage;
};

// The routing map mock knows the 1 <-> 2 pair
const message: Message = {
  id: 7n,
  fee: 0n,
  gasLimit: 0,
  from: ADDRESS,
  srcChainId: 1n,
  srcOwner: ADDRESS,
  destChainId: 2n,
  destOwner: ADDRESS,
  to: ADDRESS,
  value: 1_000_000_000_000_000_000n,
  data: '0x',
};
/** The hash the source bridge gives that message, as its MessageSent log carries it */
const msgHash = keccak256(
  encodeAbiParameters(
    [{ type: 'string' }, getAbiItem({ abi: bridgeAbi, name: 'hashMessage' }).inputs[0]],
    ['TAIKO_MESSAGE', message],
  ),
);

/** The transaction as the bridge form records it: no message, no hash, no status of its own to trust */
const recorded = {
  srcTxHash: SRC_TX_HASH,
  from: ADDRESS,
  amount: 1_000_000_000_000_000_000n,
  symbol: 'ETH',
  decimals: 18,
  srcChainId: 1n,
  destChainId: 2n,
  tokenType: TokenType.ETH,
  msgStatus: MessageStatus.NEW,
  processingFee: 0n,
} as BridgeTransaction;

describe('BridgeTxService destination status', () => {
  it('is read again on every load, so a transfer that was DONE can come back NEW', async () => {
    // Given: a mined transaction whose message the destination bridge answers DONE for
    const service = new BridgeTxService(createStorage());
    service.addTxByAddress(ADDRESS, recorded);
    waitForTransactionReceipt.mockResolvedValue({ blockNumber: 100n });
    vi.mocked(getPublicClient).mockReturnValue({
      getContractEvents: vi.fn().mockResolvedValue([{ transactionHash: SRC_TX_HASH, args: { msgHash, message } }]),
    } as never);
    vi.mocked(readContract).mockResolvedValueOnce(MessageStatus.DONE as never);

    const [open] = await service.getAllTxByAddress(ADDRESS);
    expect(open.msgStatus).toBe(MessageStatus.DONE);

    // When: the ID is cleared on the destination, and the list is loaded again
    vi.mocked(readContract).mockResolvedValueOnce(MessageStatus.NEW as never);
    const [refreshed] = await service.getAllTxByAddress(ADDRESS);

    // Then: the row carries the new answer, and everything a claim needs
    expect(refreshed.msgStatus).toBe(MessageStatus.NEW);
    expect(refreshed.msgHash).toBe(msgHash);
    expect(refreshed.message).toEqual(message);
    expect(refreshed.blockNumber).toBe('0x64');
    expect(readContract).toHaveBeenCalledTimes(2);
    expect(readContract).toHaveBeenLastCalledWith(
      expect.anything(),
      expect.objectContaining({ chainId: 2, functionName: 'getMessageStatus', args: [message] }),
    );
  });
});
