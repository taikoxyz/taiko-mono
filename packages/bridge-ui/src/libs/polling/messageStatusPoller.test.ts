/**
 * The emitter and interval maps are keyed by `msgHash`. Reviews have repeatedly read that
 * as an `undefined` bucket shared by every un-enhanced local transaction; it is not, because
 * a missing `msgHash` is refused before either map is touched. This pins that ordering so
 * the guard cannot be removed without the maps' key becoming a real question again.
 */
import {
  ContractFunctionExecutionError,
  ContractFunctionRevertedError,
  encodeAbiParameters,
  getAbiItem,
  keccak256,
} from 'viem';

import { bridgeAbi } from '$abi';
import { BridgeTxPollingError } from '$libs/error';
import { MOCK_MESSAGE_L1_L2 } from '$mocks';

const messageStatusRead = vi.hoisted(() => vi.fn());
// What the destination bridge answers for the message itself, where the row carries one
const getMessageStatusRead = vi.hoisted(() => vi.fn());
// The manual mock at __mocks__/@wagmi/core.ts does not stub getTransactionReceipt, and an
// automocked export is undefined rather than a spy, so it is supplied here
const getTransactionReceiptMock = vi.hoisted(() => vi.fn());

vi.mock('@wagmi/core', async () => ({
  ...(await vi.importActual<Record<string, unknown>>('../../../__mocks__/@wagmi/core')),
  getTransactionReceipt: getTransactionReceiptMock,
  // The destination bridge is read through the status read every caller shares
  readContract: (_config: unknown, { functionName, args }: { functionName: string; args: unknown[] }) =>
    functionName === 'getMessageStatus' ? getMessageStatusRead(args) : messageStatusRead(args),
}));
vi.mock('$bridgeConfig');
vi.mock('viem', async (importOriginal) => ({
  ...(await importOriginal<typeof import('viem')>()),
  createPublicClient: () => ({}),
  getContract: () => ({ read: { messageStatus: messageStatusRead } }),
}));

import { type BridgeTransaction, MessageStatus } from '$libs/bridge';

import { resetMessageStatusMemory } from '../bridge/getMessageStatusForMsgHash';
import { PollingEvent, startPolling } from './messageStatusPoller';

const tx = (overrides: Partial<BridgeTransaction> = {}) =>
  ({
    srcTxHash: '0xtx',
    srcChainId: BigInt(1),
    destChainId: BigInt(2),
    msgHash: '0xmsg',
    ...overrides,
  }) as unknown as BridgeTransaction;

/**
 * A message and the hash a bridge computes for it, as an enhanced row carries them: the bridge is
 * only asked about a message that hashes to the row's msgHash
 */
const sent = (id: bigint) => {
  const message = { ...MOCK_MESSAGE_L1_L2, destChainId: BigInt(2), id };
  const msgHash = keccak256(
    encodeAbiParameters(
      [{ type: 'string' }, getAbiItem({ abi: bridgeAbi, name: 'hashMessage' }).inputs[0]],
      ['TAIKO_MESSAGE', message],
    ),
  );
  return { message, msgHash };
};

// Which bridges have answered getMessageStatus is remembered in the status read's module
beforeEach(() => resetMessageStatusMemory());

describe('startPolling', () => {
  it('refuses a transaction with no message hash', () => {
    expect(() => startPolling(tx({ msgHash: undefined }))).toThrow(BridgeTxPollingError);
  });

  it('refuses before it can key anything by an absent hash', () => {
    // Two un-enhanced transactions would share one emitter and one interval if either
    // reached the maps. Neither does: both are refused on the way in
    expect(() => startPolling(tx({ srcTxHash: '0xa', msgHash: undefined }))).toThrow(BridgeTxPollingError);
    expect(() => startPolling(tx({ srcTxHash: '0xb', msgHash: undefined }))).toThrow(BridgeTxPollingError);
  });

  it('gives two messages from one transaction their own pollers', () => {
    const first = startPolling(tx({ srcTxHash: '0xtx', msgHash: '0xmsgA' }), false);
    const second = startPolling(tx({ srcTxHash: '0xtx', msgHash: '0xmsgB' }), false);

    // Keyed by transaction, the second call returned the first's emitter and the second
    // message was never polled
    expect(first?.emitter).not.toBe(second?.emitter);

    first?.destroy({});
    second?.destroy({});
  });

  it('shares one poller between two subscribers of the same message', () => {
    const first = startPolling(tx({ msgHash: '0xshared' }), false);
    const second = startPolling(tx({ msgHash: '0xshared' }), false);

    expect(first?.emitter).toBe(second?.emitter);

    first?.destroy({});
  });

  it('stops polling a completed message even when the source receipt cannot be read', async () => {
    // The DONE check used to sit after the receipt read, so a source RPC that could not
    // serve the receipt threw past it into the catch that deliberately keeps the interval
    // alive: every tick re-read DONE, re-emitted it and never stopped, for a message that
    // was already finalised.
    vi.useFakeTimers();
    messageStatusRead.mockResolvedValue(MessageStatus.DONE);
    getTransactionReceiptMock.mockRejectedValue(new Error('source rpc down'));

    const polling = startPolling(tx({ msgHash: '0xdone', blockNumber: undefined }));
    const onStatus = vi.fn();
    polling?.emitter.on(PollingEvent.STATUS, onStatus);

    // The first run is deferred to the next tick so listeners can attach first
    await vi.advanceTimersByTimeAsync(1);
    expect(onStatus).toHaveBeenCalledWith(MessageStatus.DONE);

    // Several intervals later there must have been no second read of a finalised message
    await vi.advanceTimersByTimeAsync(20_000 * 3);
    expect(onStatus).toHaveBeenCalledTimes(1);

    polling?.destroy({});
    vi.useRealTimers();
  });

  it('refuses a transaction whose destination has no route back to its source', () => {
    // 3 -> 2 is configured and 2 -> 3 is not. The status read would resolve the missing route on
    // every tick and only ever log it, so the row would never learn that it cannot be polled
    expect(() => startPolling(tx({ srcChainId: BigInt(3), destChainId: BigInt(2), msgHash: '0xnoroute' }))).toThrow(
      'missing destination bridge route',
    );
  });

  it('refuses a transaction whose source has no route to its destination', () => {
    // The mirror image: 3 -> 2 is configured, so a message from 2 has a destination bridge on 3,
    // and no source bridge to ask whether it was recalled
    expect(() => startPolling(tx({ srcChainId: BigInt(2), destChainId: BigInt(3), msgHash: '0xnosource' }))).toThrow(
      'missing source bridge route',
    );
  });

  it('polls by hash alone a row whose message is not the one its hash belongs to', async () => {
    // The bridge answers for whatever message it is handed. Here that would be DONE, for a message
    // other than the one this row is about
    vi.useFakeTimers();
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    messageStatusRead.mockReset().mockResolvedValue(MessageStatus.RETRIABLE);
    getMessageStatusRead.mockReset().mockResolvedValue(MessageStatus.DONE);

    const { message } = sent(BigInt(6));
    const { msgHash } = sent(BigInt(60));
    const polling = startPolling(tx({ msgHash, message, blockNumber: '0x1' }));
    const onStatus = vi.fn();
    polling?.emitter.on(PollingEvent.STATUS, onStatus);

    await vi.advanceTimersByTimeAsync(1);
    expect(getMessageStatusRead).not.toHaveBeenCalled();
    expect(messageStatusRead).toHaveBeenCalledWith([msgHash]);
    expect(onStatus).toHaveBeenCalledExactlyOnceWith(MessageStatus.RETRIABLE);
    expect(warn).toHaveBeenCalledOnce();

    polling?.destroy({});
    warn.mockRestore();
    vi.useRealTimers();
  });

  it('reports a message the bridge delivered through its processed-ID bitmap as DONE, and stops', async () => {
    // Such a message has no `messageStatus` entry and reads NEW forever. Polled by hash alone it
    // was offered for claiming on every tick, for as long as the row stayed mounted.
    vi.useFakeTimers();
    messageStatusRead.mockReset().mockResolvedValue(MessageStatus.NEW);
    getMessageStatusRead.mockReset().mockResolvedValue(MessageStatus.DONE);

    const { message, msgHash } = sent(BigInt(7));
    const polling = startPolling(tx({ msgHash, message, blockNumber: '0x1' }));
    const onStatus = vi.fn();
    polling?.emitter.on(PollingEvent.STATUS, onStatus);

    await vi.advanceTimersByTimeAsync(1);
    expect(getMessageStatusRead).toHaveBeenCalledWith([message]);
    expect(messageStatusRead).not.toHaveBeenCalled();
    expect(onStatus).toHaveBeenCalledWith(MessageStatus.DONE);

    await vi.advanceTimersByTimeAsync(20_000 * 3);
    expect(onStatus).toHaveBeenCalledTimes(1);

    polling?.destroy({});
    vi.useRealTimers();
  });

  it('polls a bridge that predates getMessageStatus by message hash', async () => {
    vi.useFakeTimers();
    messageStatusRead.mockReset().mockResolvedValue(MessageStatus.RETRIABLE);
    getMessageStatusRead.mockReset().mockRejectedValue(
      new ContractFunctionExecutionError(
        new ContractFunctionRevertedError({
          abi: [],
          functionName: 'getMessageStatus',
          message: 'execution reverted',
        }),
        { abi: [], functionName: 'getMessageStatus' },
      ),
    );

    const { message, msgHash } = sent(BigInt(8));
    const polling = startPolling(tx({ msgHash, message, blockNumber: '0x1' }));
    const onStatus = vi.fn();
    polling?.emitter.on(PollingEvent.STATUS, onStatus);

    await vi.advanceTimersByTimeAsync(1);
    expect(getMessageStatusRead).toHaveBeenCalledWith([message]);
    expect(messageStatusRead).toHaveBeenCalledWith([msgHash]);
    expect(onStatus).toHaveBeenCalledExactlyOnceWith(MessageStatus.RETRIABLE);

    polling?.destroy({});
    vi.useRealTimers();
  });

  it('reports nothing when a bridge that has answered cannot be read, and asks again on the next tick', async () => {
    // Once the bridge has answered `getMessageStatus` it has the function, and by hash it reads NEW
    // for a message it delivered. Falling back to `messageStatus` for a failed read would put a
    // claim button on that message.
    vi.useFakeTimers();
    messageStatusRead.mockReset().mockResolvedValue(MessageStatus.NEW);
    getMessageStatusRead
      .mockReset()
      .mockResolvedValueOnce(MessageStatus.NEW)
      .mockRejectedValueOnce(new Error('destination rpc down'))
      .mockResolvedValue(MessageStatus.DONE);

    const { message, msgHash } = sent(BigInt(9));
    const polling = startPolling(tx({ msgHash, message, blockNumber: '0x1' }));
    const onStatus = vi.fn();
    polling?.emitter.on(PollingEvent.STATUS, onStatus);

    await vi.advanceTimersByTimeAsync(1);
    expect(onStatus).toHaveBeenCalledExactlyOnceWith(MessageStatus.NEW);

    await vi.advanceTimersByTimeAsync(20_000);
    expect(getMessageStatusRead).toHaveBeenCalledTimes(2);
    expect(messageStatusRead).not.toHaveBeenCalled();
    expect(onStatus).toHaveBeenCalledTimes(1);

    await vi.advanceTimersByTimeAsync(20_000);
    expect(onStatus).toHaveBeenLastCalledWith(MessageStatus.DONE);
    expect(onStatus).toHaveBeenCalledTimes(2);

    polling?.destroy({});
    vi.useRealTimers();
  });

  it('polls again a message it stopped polling as DONE, once a reloaded row reads NEW', async () => {
    // The bridge answers DONE for a message while another message occupies its ID, and NEW again
    // once that ID is cleared. A poller that stopped on DONE never learns of it; the row a reload
    // of the list brings back has to get a poller of its own, for the same message hash
    vi.useFakeTimers();
    messageStatusRead.mockReset();
    getMessageStatusRead.mockReset().mockResolvedValue(MessageStatus.DONE);
    const { message, msgHash } = sent(BigInt(10));

    const stopped = startPolling(tx({ msgHash, message, msgStatus: MessageStatus.NEW, blockNumber: '0x1' }));
    const onStopped = vi.fn();
    stopped?.emitter.on(PollingEvent.STATUS, onStopped);
    await vi.advanceTimersByTimeAsync(20_000 * 2);
    expect(onStopped).toHaveBeenCalledExactlyOnceWith(MessageStatus.DONE);

    // A row loaded while the bridge still answers DONE is not polled at all
    expect(startPolling(tx({ msgHash, message, msgStatus: MessageStatus.DONE }))).toBeUndefined();

    getMessageStatusRead.mockResolvedValue(MessageStatus.NEW);
    const reloaded = startPolling(tx({ msgHash, message, msgStatus: MessageStatus.NEW, blockNumber: '0x1' }));
    const onReloaded = vi.fn();
    reloaded?.emitter.on(PollingEvent.STATUS, onReloaded);

    expect(reloaded?.emitter).toBeDefined();
    expect(reloaded?.emitter).not.toBe(stopped?.emitter);
    await vi.advanceTimersByTimeAsync(1);
    expect(onReloaded).toHaveBeenCalledExactlyOnceWith(MessageStatus.NEW);
    // ...and it keeps polling, so the claim that follows is seen
    getMessageStatusRead.mockResolvedValue(MessageStatus.DONE);
    await vi.advanceTimersByTimeAsync(20_000);
    expect(onReloaded).toHaveBeenLastCalledWith(MessageStatus.DONE);
    expect(onStopped).toHaveBeenCalledTimes(1);

    vi.useRealTimers();
  });
});
