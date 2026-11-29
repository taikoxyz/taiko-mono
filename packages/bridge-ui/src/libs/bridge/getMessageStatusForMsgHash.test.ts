/**
 * A bridge with the processed-ID bitmap leaves a delivered message reading NEW in `messageStatus`
 * and answers for it through `getMessageStatus`, which a bridge that predates it cannot answer.
 *
 * How that failure looks depends on the node, so the read does not interpret it. Until a bridge
 * has answered `getMessageStatus` once, any failure falls back to `messageStatus`; after that,
 * every failure rejects. These cases go through a real viem client over a scripted provider, so
 * the failures are the errors the app sees and not ones built by hand.
 */
import {
  type Address,
  ContractFunctionExecutionError,
  createPublicClient,
  custom,
  decodeAbiParameters,
  encodeAbiParameters,
  encodeErrorResult,
  type Hash,
  type Hex,
  HttpRequestError,
  keccak256,
  toFunctionSelector,
} from 'viem';
import { vi } from 'vitest';

/** What eth_call answers, by the selector it was called with: a result, a JSON-RPC error, or a failed request */
type Answer = { result: Hex } | { error: { code: number; message: string; data?: unknown } } | { failure: Error };
let answers: Record<string, Answer> = {};
/** Every eth_call the provider was sent, in order */
let calls: { to: string; data: Hex }[] = [];

const client = createPublicClient({
  // No retries: a transport failure is the answer under test, not something to wait out
  transport: custom(
    {
      request: async ({ method, params }: { method: string; params?: unknown }) => {
        if (method !== 'eth_call') throw { code: -32601, message: 'Method not found' };
        const [call] = params as [{ to: string; data: Hex }];
        calls.push(call);
        const answer = answers[call.data.slice(0, 10)];
        // A bridge that does not have the function: a bare revert
        if (!answer) throw { code: 3, message: 'execution reverted', data: '0x' };
        if ('failure' in answer) throw answer.failure;
        if ('error' in answer) throw answer.error;
        return answer.result;
      },
    },
    { retryCount: 0 },
  ),
});

/** The app's readContract, minus wagmi's chain routing: recorded, then sent to the one viem client */
const readContract = vi.fn((_config: unknown, params: Record<string, unknown>) =>
  client.readContract(Object.fromEntries(Object.entries(params).filter(([key]) => key !== 'chainId')) as never),
);
vi.mock('@wagmi/core', () => ({
  readContract: (config: unknown, params: Record<string, unknown>) => readContract(config, params),
}));
vi.mock('$libs/wagmi', () => ({ config: {} }));
/** The app's debug logger: silent unless a developer switches its namespace on */
const trace = vi.hoisted(() => vi.fn());
vi.mock('$libs/util/logger', () => ({ getLogger: () => trace }));
vi.mock('$bridgeConfig', () => ({
  routingContractsMap: {
    // Chain 1 hosts two bridges, one per source chain, so that a bridge is more than its chain
    1: {
      167000: { bridgeAddress: '0xd60247c6848b7ca29eddf63aa924e53db6ddd8ec' },
      42: { bridgeAddress: '0x4200000000000000000000000000000000000042' },
    },
    167000: { 1: { bridgeAddress: '0x1670000000000000000000000000000000000001' } },
    // ...and a bridge is more than its address: chain 5 has one at the address chain 1 uses
    5: { 167000: { bridgeAddress: '0xd60247c6848b7ca29eddf63aa924e53db6ddd8ec' } },
  },
}));

import { ConfigError } from '$libs/error';

import { getMessageStatusForMsgHash, resetMessageStatusMemory } from './getMessageStatusForMsgHash';
import { type Message, MessageStatus } from './types';

/**
 * `IBridge.Message`, written out rather than taken from the app's ABI: the generated ABI cannot
 * vouch for the local `getMessageStatus` fragment yet, so the checks below must not lean on it
 */
const MESSAGE_STRUCT = {
  type: 'tuple',
  components: [
    { name: 'id', type: 'uint64' },
    { name: 'fee', type: 'uint64' },
    { name: 'gasLimit', type: 'uint32' },
    { name: 'from', type: 'address' },
    { name: 'srcChainId', type: 'uint64' },
    { name: 'srcOwner', type: 'address' },
    { name: 'destChainId', type: 'uint64' },
    { name: 'destOwner', type: 'address' },
    { name: 'to', type: 'address' },
    { name: 'value', type: 'uint256' },
    { name: 'data', type: 'bytes' },
  ],
} as const;

/** The hash a bridge computes for a message, as `Bridge.hashMessage` does */
const hashOf = (sent: Message) =>
  keccak256(encodeAbiParameters([{ type: 'string' }, MESSAGE_STRUCT], ['TAIKO_MESSAGE', sent]));

// A message and the hash its source bridge gave it, so that what is sent can be checked against
// what a bridge would compute from it
const OWNER: Address = '0xD23D1e189ecFAb978c8573e7708Ed603cAaa1f47';
const message: Message = {
  id: 6268n,
  fee: 467_106_403_297_320n,
  gasLimit: 806657,
  from: OWNER,
  srcChainId: 167000n,
  srcOwner: OWNER,
  destChainId: 1n,
  destOwner: OWNER,
  to: OWNER,
  value: 185_000_000_000_000_000n,
  data: '0x',
};
const msgHash: Hash = '0x144e93c8e2bb7d5cef8baea0c11a88cd8d1771d63905b4c9574e54ac57756273';
const srcChainId = 167000;
const destChainId = 1;
const destBridge = '0xd60247c6848b7ca29eddf63aa924e53db6ddd8ec';

const GET_MESSAGE_STATUS = '0x03dfc609';
const MESSAGE_STATUS = toFunctionSelector('messageStatus(bytes32)');

const STATUSES = ['NEW', 'RETRIABLE', 'DONE', 'FAILED', 'RECALLED'] as const;

const statusAnswer = (status: MessageStatus): Answer => ({
  result: encodeAbiParameters([{ type: 'uint8' }], [status]),
});

const ERROR_STRING = encodeErrorResult({
  abi: [{ type: 'error', name: 'Error', inputs: [{ name: 'message', type: 'string' }] }],
  errorName: 'Error',
  args: ['not today'],
});
const PANIC = encodeErrorResult({
  abi: [{ type: 'error', name: 'Panic', inputs: [{ name: 'code', type: 'uint256' }] }],
  errorName: 'Panic',
  args: [0x11n],
});
/** One of the bridge's own custom errors. The `getMessageStatus` fragment does not declare it */
const CUSTOM_ERROR = toFunctionSelector('B_INVALID_STATUS()');

/** Every way the `getMessageStatus` read is known to fail, whatever it means */
const failures: Record<string, Answer> = {
  // A revert with no data, in the shapes nodes give it. The first two are what the bridges deployed
  // today answer with, on Ethereum and on Taiko
  'a revert with no data, as most nodes report it': { error: { code: 3, message: 'execution reverted', data: '0x' } },
  'a revert carrying no data field at all': { error: { code: 3, message: 'execution reverted' } },
  'a revert whose data is an empty string': { error: { code: 3, message: 'execution reverted', data: '' } },
  'a revert whose data is null, which viem cannot read': {
    error: { code: 3, message: 'execution reverted', data: null },
  },
  'a bare revert under the generic server error code': { error: { code: -32000, message: 'execution reverted' } },
  'a revert with no data under the generic server error code': {
    error: { code: -32000, message: 'execution reverted', data: '0x' },
  },
  'a revert with null data under the generic server error code': {
    error: { code: -32000, message: 'execution reverted', data: null },
  },
  'a revert whose empty data the node wraps in an object': {
    error: { code: -32000, message: 'execution reverted', data: { data: '0x' } },
  },
  'a gateway relaying a revert under its own code': { error: { code: -32603, message: 'execution reverted' } },
  'a call that returned no data at all': { result: '0x' },
  // Reverts as nodes word them when they do not say "execution reverted"
  'a VM execution error': { error: { code: -32015, message: 'VM execution error.' } },
  'a VM execution error with data': { error: { code: -32015, message: 'VM execution error.', data: 'Reverted 0x' } },
  'a revert reported as "Reverted"': { error: { code: -32000, message: 'Reverted' } },
  'a revert reported as "revert"': { error: { code: -32000, message: 'revert' } },
  'a revert reported as "Transaction reverted"': { error: { code: -32003, message: 'Transaction reverted' } },
  // A revert that carries data
  'an Error(string)': { error: { code: 3, message: 'execution reverted: not today', data: ERROR_STRING } },
  'a custom error': { error: { code: 3, message: 'execution reverted', data: CUSTOM_ERROR } },
  'a panic': { error: { code: 3, message: 'execution reverted', data: PANIC } },
  'an Error(string) under the generic server error code': {
    error: { code: -32000, message: 'execution reverted: not today', data: ERROR_STRING },
  },
  'a custom error under the generic server error code': {
    error: { code: -32000, message: 'execution reverted', data: CUSTOM_ERROR },
  },
  'a custom error a gateway relays under its own code': {
    error: { code: -32603, message: 'execution reverted', data: CUSTOM_ERROR },
  },
  'a custom error whose data the node wraps in an object': {
    error: { code: -32000, message: 'execution reverted', data: { data: CUSTOM_ERROR } },
  },
};

/** The ways a read fails that say nothing about the contract */
const transportFailures: Record<string, Answer> = {
  "a gateway's internal error": { error: { code: -32603, message: 'Internal error' } },
  'a rate limit': { error: { code: -32005, message: 'rate limited' } },
  'a node without the block': { error: { code: -32000, message: 'header not found' } },
  'an HTTP error': { failure: new HttpRequestError({ url: 'https://rpc.test.invalid', status: 503 }) },
  'a request that never reached the RPC': { failure: new TypeError('fetch failed') },
};

/** Rows whose message is not the one their hash was computed from */
const mismatches: Record<string, { message: Message; msgHash: Hash }> = {
  'a hash that belongs to another message': {
    message,
    msgHash: '0x8165263c4ab44098b8e0a4a44204163ac766a14adb97a9087df98489ba53d110',
  },
  'a body with another ID': { message: { ...message, id: message.id + 1n }, msgHash },
  'a body with another fee': { message: { ...message, fee: 0n }, msgHash },
  'a body with other calldata': { message: { ...message, data: '0x00' }, msgHash },
  'a body with a field missing': { message: { ...message, to: undefined } as unknown as Message, msgHash },
  'a body whose integers were left as text': {
    message: { ...message, value: 'not a number' } as unknown as Message,
    msgHash,
  },
};

const read = () => getMessageStatusForMsgHash({ msgHash, message, srcChainId, destChainId });

const selectorsCalled = () => calls.map(({ data }) => data.slice(0, 10));

/** Has the bridge answer `getMessageStatus` once, and starts the record of calls afresh */
const afterTheBridgeHasAnswered = async () => {
  answers = { [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.NEW) };
  await read();
  answers = {};
  calls = [];
  readContract.mockClear();
  trace.mockClear();
};

let warn: ReturnType<typeof vi.spyOn>;

beforeEach(() => {
  // What bridges have answered, and which mismatches were reported, live in the module
  resetMessageStatusMemory();
  answers = {};
  calls = [];
  readContract.mockClear();
  trace.mockClear();
  warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
});

afterEach(() => {
  warn.mockRestore();
});

describe('getMessageStatusForMsgHash', () => {
  it.each(STATUSES)('returns what getMessageStatus answers (%s), in one call', async (answered) => {
    const status = MessageStatus[answered];
    // `messageStatus` would say otherwise, if it were asked
    const byHash = status === MessageStatus.NEW ? MessageStatus.RETRIABLE : MessageStatus.NEW;
    answers = { [GET_MESSAGE_STATUS]: statusAnswer(status), [MESSAGE_STATUS]: statusAnswer(byHash) };

    expect(await read()).toBe(status);

    expect(calls).toHaveLength(1);
    expect(readContract).toHaveBeenCalledOnce();
    expect(readContract).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({
        address: destBridge,
        chainId: destChainId,
        functionName: 'getMessageStatus',
        args: [message],
      }),
    );
    expect(warn).not.toHaveBeenCalled();
    expect(trace).not.toHaveBeenCalled();
  });

  it('asks getMessageStatus whatever case the hash is written in', async () => {
    answers = { [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE) };

    const upperCased = `0x${msgHash.slice(2).toUpperCase()}` as Hash;
    expect(await getMessageStatusForMsgHash({ msgHash: upperCased, message, srcChainId, destChainId })).toBe(
      MessageStatus.DONE,
    );
    expect(selectorsCalled()).toEqual([GET_MESSAGE_STATUS]);
    expect(warn).not.toHaveBeenCalled();
  });

  it('asks the destination bridge about the very message the hash was computed from', async () => {
    answers = { [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE) };

    await read();

    const [{ to, data }] = calls;
    expect(to.toLowerCase()).toBe(destBridge);
    expect(data.slice(0, 10)).toBe(GET_MESSAGE_STATUS);
    // The bridge hashes the struct it is handed. One field in the wrong place or of the wrong type
    // and it answers for a message that does not exist, which reads NEW
    const [received] = decodeAbiParameters([MESSAGE_STRUCT], `0x${data.slice(10)}`);
    expect(hashOf(received as Message)).toBe(msgHash);
  });

  describe('on a bridge that has not answered getMessageStatus yet', () => {
    it.each(STATUSES)('returns messageStatus (%s) from a bridge without the function', async (recorded) => {
      const status = MessageStatus[recorded];
      answers = { [MESSAGE_STATUS]: statusAnswer(status) };

      expect(await read()).toBe(status);

      expect(selectorsCalled()).toEqual([GET_MESSAGE_STATUS, MESSAGE_STATUS]);
      expect(calls[1].to.toLowerCase()).toBe(destBridge);
      expect(readContract).toHaveBeenLastCalledWith(
        expect.anything(),
        expect.objectContaining({
          address: destBridge,
          chainId: destChainId,
          functionName: 'messageStatus',
          args: [msgHash],
        }),
      );
    });

    for (const [how, answer] of Object.entries({ ...failures, ...transportFailures })) {
      it(`reads messageStatus instead when getMessageStatus meets ${how}`, async () => {
        // The bridge may predate the function, and then `messageStatus` is the authoritative read.
        // Nothing in the failure is relied on to say so
        answers = { [GET_MESSAGE_STATUS]: answer, [MESSAGE_STATUS]: statusAnswer(MessageStatus.RETRIABLE) };

        expect(await read()).toBe(MessageStatus.RETRIABLE);
        expect(selectorsCalled()).toEqual([GET_MESSAGE_STATUS, MESSAGE_STATUS]);
      });
    }

    for (const [how, answer] of Object.entries(transportFailures)) {
      it(`rejects when both reads meet ${how}`, async () => {
        // An RPC that is really down fails the fallback as well, and that is what is reported
        answers = { [GET_MESSAGE_STATUS]: answer, [MESSAGE_STATUS]: answer };

        await expect(read()).rejects.toBeInstanceOf(ContractFunctionExecutionError);
        expect(selectorsCalled()).toEqual([GET_MESSAGE_STATUS, MESSAGE_STATUS]);
      });
    }

    it('does not excuse a messageStatus read the contract refused', async () => {
      // Only `getMessageStatus` may be missing. A bridge that cannot answer `messageStatus` either is
      // not one whose messages are NEW
      await expect(read()).rejects.toBeInstanceOf(ContractFunctionExecutionError);
      expect(calls).toHaveLength(2);
    });

    it('traces the fallback through the debug logger, and keeps it off the console', async () => {
      // Until the bridge is upgraded the fallback is every read of every row, on every poll tick
      answers = { [MESSAGE_STATUS]: statusAnswer(MessageStatus.NEW) };

      await read();

      expect(trace).toHaveBeenCalledOnce();
      expect(trace).toHaveBeenCalledWith(
        expect.stringContaining('getMessageStatus failed'),
        expect.objectContaining({ msgHash, destChainId, error: expect.any(ContractFunctionExecutionError) }),
      );
      expect(warn).not.toHaveBeenCalled();
    });

    it('asks getMessageStatus again on the next read: a failure settles nothing', async () => {
      answers = { [MESSAGE_STATUS]: statusAnswer(MessageStatus.NEW) };
      expect(await read()).toBe(MessageStatus.NEW);

      // The upgrade lands, or the next request reaches a node that has it
      answers = { [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE), [MESSAGE_STATUS]: statusAnswer(0) };
      expect(await read()).toBe(MessageStatus.DONE);

      expect(selectorsCalled()).toEqual([GET_MESSAGE_STATUS, MESSAGE_STATUS, GET_MESSAGE_STATUS]);
    });
  });

  describe('on a bridge that has answered getMessageStatus', () => {
    for (const [how, answer] of Object.entries({ ...failures, ...transportFailures })) {
      it(`rejects without reading messageStatus when getMessageStatus meets ${how}`, async () => {
        await afterTheBridgeHasAnswered();
        // The bridge has the function, so its `messageStatus` reads NEW for a message it delivered.
        // Falling back would offer that message for claiming
        answers = { [GET_MESSAGE_STATUS]: answer, [MESSAGE_STATUS]: statusAnswer(MessageStatus.NEW) };

        await expect(read()).rejects.toThrow();
        expect(selectorsCalled()).toEqual([GET_MESSAGE_STATUS]);
        expect(trace).not.toHaveBeenCalled();
      });
    }

    it('keeps rejecting, read after read, until the bridge answers again', async () => {
      await afterTheBridgeHasAnswered();
      answers = { [MESSAGE_STATUS]: statusAnswer(MessageStatus.NEW) };

      await expect(read()).rejects.toBeInstanceOf(ContractFunctionExecutionError);
      await expect(read()).rejects.toBeInstanceOf(ContractFunctionExecutionError);

      answers = { [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE) };
      expect(await read()).toBe(MessageStatus.DONE);
      expect(selectorsCalled()).toEqual([GET_MESSAGE_STATUS, GET_MESSAGE_STATUS, GET_MESSAGE_STATUS]);
    });

    it.each([
      [
        'another bridge on the same chain',
        { message: { ...message, srcChainId: 42n }, srcChainId: 42, destChainId: 1 },
        '0x4200000000000000000000000000000000000042',
      ],
      [
        'a bridge on another chain',
        { message: { ...message, srcChainId: 1n, destChainId: 167000n }, srcChainId: 1, destChainId: 167000 },
        '0x1670000000000000000000000000000000000001',
      ],
      [
        'a bridge at the same address on another chain',
        { message: { ...message, destChainId: 5n }, srcChainId: 167000, destChainId: 5 },
        '0xd60247c6848b7ca29eddf63aa924e53db6ddd8ec',
      ],
    ])('says nothing about %s, which still falls back', async (_which, route, otherBridge) => {
      await afterTheBridgeHasAnswered();
      answers = { [MESSAGE_STATUS]: statusAnswer(MessageStatus.RETRIABLE) };

      // The bridge that answered is held to it
      await expect(read()).rejects.toBeInstanceOf(ContractFunctionExecutionError);
      calls = [];

      // The other one has answered nothing yet
      expect(await getMessageStatusForMsgHash({ ...route, msgHash: hashOf(route.message) })).toBe(
        MessageStatus.RETRIABLE,
      );
      expect(selectorsCalled()).toEqual([GET_MESSAGE_STATUS, MESSAGE_STATUS]);
      expect(calls.map(({ to }) => to.toLowerCase())).toEqual([otherBridge, otherBridge]);
    });
  });

  describe('for a message that is not the one its hash belongs to', () => {
    for (const [how, row] of Object.entries(mismatches)) {
      it(`reads messageStatus alone, and says so, for ${how}`, async () => {
        // The bridge would answer DONE for the message it was handed, which is not this row's
        answers = {
          [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE),
          [MESSAGE_STATUS]: statusAnswer(MessageStatus.RETRIABLE),
        };

        expect(await getMessageStatusForMsgHash({ ...row, srcChainId, destChainId })).toBe(MessageStatus.RETRIABLE);

        expect(selectorsCalled()).toEqual([MESSAGE_STATUS]);
        expect(readContract).toHaveBeenCalledOnce();
        expect(readContract).toHaveBeenCalledWith(
          expect.anything(),
          expect.objectContaining({ functionName: 'messageStatus', args: [row.msgHash] }),
        );
        expect(warn).toHaveBeenCalledOnce();
        expect(warn).toHaveBeenCalledWith(expect.stringContaining('does not hash to its msgHash'), {
          msgHash: row.msgHash,
          message: row.message,
        });
      });
    }

    it('returns the NEW that messageStatus reads, which is all the hash alone can say', async () => {
      // Not a claimable NEW: nothing recorded under a hash is also what a delivered message reads.
      // `isTransactionProcessable` is what keeps a claim from being offered on it
      answers = { [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE), [MESSAGE_STATUS]: statusAnswer(0) };
      const row = mismatches['a body with another fee'];

      expect(await getMessageStatusForMsgHash({ ...row, srcChainId, destChainId })).toBe(MessageStatus.NEW);
      expect(selectorsCalled()).toEqual([MESSAGE_STATUS]);
    });

    it('reads by hash on a bridge that has answered getMessageStatus too', async () => {
      await afterTheBridgeHasAnswered();
      answers = { [MESSAGE_STATUS]: statusAnswer(MessageStatus.FAILED) };
      const row = mismatches['a body with another fee'];

      expect(await getMessageStatusForMsgHash({ ...row, srcChainId, destChainId })).toBe(MessageStatus.FAILED);
      expect(selectorsCalled()).toEqual([MESSAGE_STATUS]);
    });

    it('says so once per message hash, however often the row is read', async () => {
      // The poller reads every row again on each tick
      answers = { [MESSAGE_STATUS]: statusAnswer(MessageStatus.RETRIABLE) };
      const row = mismatches['a body with another fee'];
      const other = mismatches['a hash that belongs to another message'];

      await getMessageStatusForMsgHash({ ...row, srcChainId, destChainId });
      await getMessageStatusForMsgHash({ ...row, srcChainId, destChainId });
      await getMessageStatusForMsgHash({
        ...row,
        msgHash: `0x${row.msgHash.slice(2).toUpperCase()}`,
        srcChainId,
        destChainId,
      });
      expect(warn).toHaveBeenCalledTimes(1);

      await getMessageStatusForMsgHash({ ...other, srcChainId, destChainId });
      expect(warn).toHaveBeenCalledTimes(2);
      expect(calls).toHaveLength(4);
    });
  });

  it.each([undefined, null])('reads messageStatus alone for a row that carries no message (%s)', async (absent) => {
    answers = {
      [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE),
      [MESSAGE_STATUS]: statusAnswer(MessageStatus.RETRIABLE),
    };

    expect(await getMessageStatusForMsgHash({ msgHash, message: absent, srcChainId, destChainId })).toBe(
      MessageStatus.RETRIABLE,
    );
    expect(selectorsCalled()).toEqual([MESSAGE_STATUS]);
    expect(warn).not.toHaveBeenCalled();
  });

  it.each([
    ['to a destination the configuration does not know', { srcChainId, destChainId: 424242 }],
    ['from a source the destination has no bridge for', { srcChainId: 424242, destChainId }],
  ])('rejects with a ConfigError, reading nothing, for a route %s', async (_which, route) => {
    const promise = getMessageStatusForMsgHash({ msgHash, message, ...route });

    await expect(promise).rejects.toBeInstanceOf(ConfigError);
    await expect(promise).rejects.toThrow(
      `No destination bridge configured for the route from chain ${route.srcChainId} to chain ${route.destChainId}`,
    );
    expect(calls).toHaveLength(0);
  });
});
