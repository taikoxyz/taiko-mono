/**
 * A bridge with the processed-ID bitmap leaves a delivered message reading NEW in `messageStatus`
 * and answers for it through `getMessageStatus`, which a bridge that predates it reverts. What
 * tells that revert from an RPC that could not be reached is the shape viem gives the error, so
 * these cases go through a real viem client over a scripted provider: what is pinned is the error
 * the app sees, not one built by hand.
 */
import {
  type Address,
  ContractFunctionExecutionError,
  createPublicClient,
  custom,
  decodeAbiParameters,
  encodeAbiParameters,
  type Hash,
  type Hex,
  HttpRequestError,
  keccak256,
  toFunctionSelector,
} from 'viem';
import { vi } from 'vitest';

/** What eth_call answers, by the selector it was called with: a result, a JSON-RPC error, or a failed request */
type Answer = { result: Hex } | { error: { code: number; message: string; data?: Hex } } | { failure: Error };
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
    1: { 167000: { bridgeAddress: '0xd60247c6848b7ca29eddf63aa924e53db6ddd8ec' } },
    167000: { 1: { bridgeAddress: '0x1670000000000000000000000000000000000001' } },
  },
}));

import { getMessageStatusForMsgHash } from './getMessageStatusForMsgHash';
import { type Message, MessageStatus } from './types';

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

/**
 * `IBridge.Message`, written out rather than taken from the app's ABI: the generated ABI cannot
 * vouch for the local `getMessageStatus` fragment yet, so the check below must not lean on it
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

const GET_MESSAGE_STATUS = '0x03dfc609';
const MESSAGE_STATUS = toFunctionSelector('messageStatus(bytes32)');

const STATUSES = ['NEW', 'RETRIABLE', 'DONE', 'FAILED', 'RECALLED'] as const;

const statusAnswer = (status: MessageStatus): Answer => ({
  result: encodeAbiParameters([{ type: 'uint8' }], [status]),
});

/** How a bridge that predates `getMessageStatus` answers it: the contract refused the call */
const missingFunction: Record<string, Answer> = {
  'a revert with no data, as most nodes report it': { error: { code: 3, message: 'execution reverted', data: '0x' } },
  'a revert carrying no data field at all': { error: { code: 3, message: 'execution reverted' } },
  'a bare revert under the generic server error code': { error: { code: -32000, message: 'execution reverted' } },
  'a gateway relaying a revert under its own code': { error: { code: -32603, message: 'execution reverted' } },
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

let warn: ReturnType<typeof vi.spyOn>;

beforeEach(() => {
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
    expect(calls.map(({ data }) => data.slice(0, 10))).toEqual([GET_MESSAGE_STATUS]);
    expect(warn).not.toHaveBeenCalled();
  });

  for (const [how, row] of Object.entries(mismatches)) {
    it(`reads messageStatus alone, and says so, for ${how}`, async () => {
      // The bridge would answer DONE for the message it was handed, which is not this row's
      answers = {
        [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE),
        [MESSAGE_STATUS]: statusAnswer(MessageStatus.RETRIABLE),
      };

      expect(await getMessageStatusForMsgHash({ ...row, srcChainId, destChainId })).toBe(MessageStatus.RETRIABLE);

      expect(calls.map(({ data }) => data.slice(0, 10))).toEqual([MESSAGE_STATUS]);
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

  it('asks the destination bridge about the very message the hash was computed from', async () => {
    answers = { [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE) };

    await read();

    const [{ to, data }] = calls;
    expect(to.toLowerCase()).toBe(destBridge);
    expect(data.slice(0, 10)).toBe(GET_MESSAGE_STATUS);
    // The bridge hashes the struct it is handed. One field in the wrong place or of the wrong type
    // and it answers for a message that does not exist, which reads NEW
    const [received] = decodeAbiParameters([MESSAGE_STRUCT], `0x${data.slice(10)}`);
    expect(keccak256(encodeAbiParameters([{ type: 'string' }, MESSAGE_STRUCT], ['TAIKO_MESSAGE', received]))).toBe(
      msgHash,
    );
  });

  it.each(STATUSES)('returns messageStatus (%s) from a bridge without getMessageStatus', async (recorded) => {
    const status = MessageStatus[recorded];
    answers = { [MESSAGE_STATUS]: statusAnswer(status) };

    expect(await read()).toBe(status);

    expect(calls.map(({ data }) => data.slice(0, 10))).toEqual([GET_MESSAGE_STATUS, MESSAGE_STATUS]);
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

  for (const [how, answer] of Object.entries(missingFunction)) {
    it(`falls back to messageStatus when getMessageStatus meets ${how}`, async () => {
      answers = { [GET_MESSAGE_STATUS]: answer, [MESSAGE_STATUS]: statusAnswer(MessageStatus.RETRIABLE) };

      expect(await read()).toBe(MessageStatus.RETRIABLE);
    });
  }

  it('traces the fallback through the debug logger, and keeps it off the console', async () => {
    // Until the bridge is upgraded the fallback is every read of every row, on every poll tick
    answers = { [MESSAGE_STATUS]: statusAnswer(MessageStatus.NEW) };

    await read();

    expect(trace).toHaveBeenCalledOnce();
    expect(trace).toHaveBeenCalledWith(
      expect.stringContaining('getMessageStatus reverted'),
      expect.objectContaining({ msgHash, destChainId, error: expect.any(ContractFunctionExecutionError) }),
    );
    expect(warn).not.toHaveBeenCalled();
  });

  for (const [how, answer] of Object.entries(transportFailures)) {
    it(`rejects without falling back when getMessageStatus meets ${how}`, async () => {
      // Falling back here could report a delivered message as NEW and offer it for claiming
      answers = { [GET_MESSAGE_STATUS]: answer, [MESSAGE_STATUS]: statusAnswer(MessageStatus.NEW) };

      await expect(read()).rejects.toBeInstanceOf(ContractFunctionExecutionError);
      expect(calls).toHaveLength(1);
      expect(trace).not.toHaveBeenCalled();
    });

    it(`rejects when the fallback messageStatus read meets ${how}`, async () => {
      answers = { [MESSAGE_STATUS]: answer };

      await expect(read()).rejects.toBeInstanceOf(ContractFunctionExecutionError);
      expect(calls).toHaveLength(2);
    });
  }

  it('does not excuse a messageStatus read the contract refused', async () => {
    // Only `getMessageStatus` may be missing. A bridge that cannot answer `messageStatus` either is
    // not one whose messages are NEW
    await expect(read()).rejects.toBeInstanceOf(ContractFunctionExecutionError);
    expect(calls).toHaveLength(2);
  });

  it.each([undefined, null])('reads messageStatus alone for a row that carries no message (%s)', async (absent) => {
    answers = {
      [GET_MESSAGE_STATUS]: statusAnswer(MessageStatus.DONE),
      [MESSAGE_STATUS]: statusAnswer(MessageStatus.RETRIABLE),
    };

    expect(await getMessageStatusForMsgHash({ msgHash, message: absent, srcChainId, destChainId })).toBe(
      MessageStatus.RETRIABLE,
    );
    expect(calls.map(({ data }) => data.slice(0, 10))).toEqual([MESSAGE_STATUS]);
    expect(warn).not.toHaveBeenCalled();
  });
});
