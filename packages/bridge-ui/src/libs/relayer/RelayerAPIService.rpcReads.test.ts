import { createConfig } from '@wagmi/core';
import axios from 'axios';
import {
  type Address,
  type Chain,
  custom,
  decodeFunctionData,
  encodeAbiParameters,
  encodeEventTopics,
  encodeFunctionResult,
  getAbiItem,
  type Hash,
  type Hex,
  keccak256,
  multicall3Abi,
  numberToHex,
  pad,
} from 'viem';

import { bridgeAbi, signalServiceAbi } from '$abi';
import { type Message, MessageStatus } from '$libs/bridge';

import { RelayerAPIService } from './RelayerAPIService';

const L1 = 1;
const L2 = 167000;
const LOCAL_L1 = 32382;
const LOCAL_L2 = 167001;
const USER = '0xD23D1e189ecFAb978c8573e7708Ed603cAaa1f47';
const BRIDGE = '0x1670000000000000000000000000000000000001';
const SIGNAL_SERVICE = '0x1670000000000000000000000000000000000005';

const rpc = vi.hoisted(() => ({
  config: undefined as unknown,
  request: vi.fn<(chainId: number, request: { method: string; params: unknown }) => unknown>(),
}));

vi.unmock('@wagmi/core');
vi.mock('axios');
vi.mock('@web3modal/wagmi');
vi.mock('$libs/wagmi', () => ({
  get config() {
    return rpc.config;
  },
}));
vi.mock('$libs/chain', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/chain')>()),
  isSupportedChain: () => true,
}));
vi.mock('$bridgeConfig', () => {
  const route = {
    bridgeAddress: '0x1670000000000000000000000000000000000001',
    signalServiceAddress: '0x1670000000000000000000000000000000000005',
  };
  return {
    routingContractsMap: {
      1: { 167000: route },
      167000: { 1: route },
      32382: { 167001: route },
      167001: { 32382: route },
    },
  };
});

const hashOf = (id: number) => pad(numberToHex(id), { size: 32 });
const statusOf = (msgHash: Hash) => (BigInt(msgHash) % 2n === 0n ? MessageStatus.DONE : MessageStatus.NEW);

const chainOf = (id: number): Chain => ({
  id,
  name: `chain ${id}`,
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [`https://chain-${id}.example`] } },
});

const answerStatus = (data: Hex): Hex => {
  const { args } = decodeFunctionData({ abi: bridgeAbi, data });
  const [msgHash] = args as [Hash];
  return encodeFunctionResult({ abi: bridgeAbi, functionName: 'messageStatus', result: statusOf(msgHash) });
};

const reorgedOut = new Set<Hash>();

const answerSignal = (data: Hex): Hex => {
  const { args } = decodeFunctionData({ abi: signalServiceAbi, data });
  const [, msgHash] = args as [Address, Hash];
  return encodeAbiParameters([{ type: 'bool' }], [!reorgedOut.has(msgHash)]);
};

const answerCall = ({ to, data }: { to: Address; data: Hex }): Hex => {
  if (to === SIGNAL_SERVICE) return answerSignal(data);
  if (to === BRIDGE) return answerStatus(data);
  const { functionName, args } = decodeFunctionData({ abi: multicall3Abi, data });
  if (functionName !== 'aggregate3') throw new Error(`unexpected ${functionName}`);
  return encodeAbiParameters(multicall3Abi[0].outputs, [
    args[0].map(({ target, callData }) => ({ success: true, returnData: answerCall({ to: target, data: callData }) })),
  ]);
};

const answer = (_chainId: number, { method, params }: { method: string; params: unknown }): unknown => {
  if (method === 'eth_getTransactionReceipt') return null;
  if (method === 'eth_call') return answerCall((params as [{ to: Address; data: Hex }])[0]);
  throw new Error(`unexpected ${method}`);
};

const sentHash = (message: Message) =>
  keccak256(
    encodeAbiParameters(
      [{ type: 'string' }, getAbiItem({ abi: bridgeAbi, name: 'hashMessage' }).inputs[0]],
      ['TAIKO_MESSAGE', message],
    ),
  );

const messageOf = (id: number, srcChainId: number, destChainId: number): Message => ({
  id: BigInt(id),
  fee: 0n,
  gasLimit: 0,
  from: USER,
  srcChainId: BigInt(srcChainId),
  srcOwner: USER,
  destChainId: BigInt(destChainId),
  destOwner: USER,
  to: USER,
  value: 1n,
  data: '0x',
});

const receiptWith = (transactionHash: Hash, message: Message) => ({
  transactionHash,
  blockNumber: '0x1',
  status: '0x1',
  logs: [
    {
      address: BRIDGE,
      topics: encodeEventTopics({ abi: bridgeAbi, eventName: 'MessageSent', args: { msgHash: sentHash(message) } }),
      data: encodeAbiParameters([getAbiItem({ abi: bridgeAbi, name: 'hashMessage' }).inputs[0]], [message]),
      blockNumber: '0x1',
      logIndex: '0x0',
      transactionHash,
      transactionIndex: '0x0',
    },
  ],
});

const row = (id: number, srcChainId: number, destChainId: number, msgHash?: Hash) => ({
  id,
  name: 'MessageSent',
  data: {
    Message: {
      Id: id,
      Fee: 0,
      GasLimit: 0,
      From: USER,
      SrcChainId: srcChainId,
      SrcOwner: USER,
      DestChainId: destChainId,
      DestOwner: USER,
      To: USER,
      Value: 1,
      Data: '',
    },
    Raw: { address: BRIDGE, transactionHash: hashOf(id), blockNumber: '0x1' },
  },
  status: 0,
  eventType: 0,
  chainID: srcChainId,
  destChainID: destChainId,
  amount: '1',
  msgHash: msgHash ?? sentHash(messageOf(id, srcChainId, destChainId)),
  messageOwner: USER,
  event: 'MessageSent',
});

const load = async (items: ReturnType<typeof row>[]) => {
  vi.mocked(axios, true).get.mockResolvedValue({ status: 200, data: { page: 0, size: 500, items } });
  return new RelayerAPIService('http://relayer.example').getAllBridgeTransactionByAddress(USER, { page: 0, size: 500 });
};

const callsTo = (chainId: number) =>
  rpc.request.mock.calls.filter(([id, { method }]) => id === chainId && method === 'eth_call').length;

const rows = (count: number, srcChainId: number, destChainId: number, from = 1) =>
  Array.from({ length: count }, (_, i) => row(from + i, srcChainId, destChainId));

describe('the RPC reads of a history page', () => {
  beforeEach(() => {
    rpc.request.mockReset().mockImplementation(answer);
    reorgedOut.clear();
    const chains = [L1, L2, LOCAL_L1, LOCAL_L2].map(chainOf) as [Chain, ...Chain[]];
    rpc.config = createConfig({
      chains,
      transports: Object.fromEntries(
        chains.map(({ id }) => [
          id,
          custom({ request: async (request) => rpc.request(id, request) }, { retryCount: 0 }),
        ]),
      ),
    });
  });

  it('reads a full page with a few calls and gives every row its own status', async () => {
    const { txs, failedTxs } = await load([...rows(250, L1, L2), ...rows(250, L2, L1, 1001)]);

    expect(failedTxs).toEqual([]);
    expect(txs).toHaveLength(500);
    for (const tx of txs) expect(tx.msgStatus).toBe(statusOf(tx.msgHash));
    expect(callsTo(L1)).toBeLessThanOrEqual(10);
    expect(callsTo(L2)).toBeLessThanOrEqual(10);
  });

  it('reads a receipt only for a row that the source chain does not confirm', async () => {
    const mismatched = row(9, L2, L1, hashOf(9));
    const stale = row(10, L2, L1);
    reorgedOut.add(stale.msgHash);

    const { txs, failedTxs } = await load([...rows(3, L2, L1), mismatched, stale]);

    expect(failedTxs).toEqual([]);
    expect(txs).toHaveLength(5);
    expect(txs[0].blockNumber).toBe('0x1');
    const receipts = rpc.request.mock.calls.filter(([, { method }]) => method === 'eth_getTransactionReceipt');
    expect(receipts.map(([, { params }]) => params)).toEqual([[hashOf(9)], [hashOf(10)]]);
  });

  it('keeps every row, in order, when a reorg replaced more messages than the source chain answers at once', async () => {
    const items = rows(150, L2, L1);
    const replaced = items.filter((_, index) => index % 5 !== 0);
    for (const { msgHash } of replaced) reorgedOut.add(msgHash);
    const replacementOf = (srcTxHash: Hash) => messageOf(1000 + Number(srcTxHash), L2, L1);
    let open = 0;
    rpc.request.mockImplementation(async (chainId, request) => {
      if (request.method !== 'eth_getTransactionReceipt') return answer(chainId, request);
      if (open === 50) throw new Error('rate limited');
      open++;
      await new Promise((resolve) => setTimeout(resolve));
      open--;
      const [srcTxHash] = request.params as [Hash];
      return receiptWith(srcTxHash, replacementOf(srcTxHash));
    });

    const { txs, failedTxs } = await load(items);

    expect(replaced).toHaveLength(120);
    expect(failedTxs).toEqual([]);
    expect(txs.map(({ msgHash }) => msgHash)).toEqual(
      items.map((item) =>
        replaced.includes(item) ? sentHash(replacementOf(item.data.Raw.transactionHash)) : item.msgHash,
      ),
    );
  });

  it('reads each status on its own on a chain without Multicall3', async () => {
    const { txs, failedTxs } = await load(rows(3, LOCAL_L1, LOCAL_L2));

    expect(failedTxs).toEqual([]);
    expect(txs).toHaveLength(3);
    for (const tx of txs) expect(tx.msgStatus).toBe(statusOf(tx.msgHash));
    expect(callsTo(LOCAL_L2)).toBe(3);
  });

  const refuseFirstCallTo = (refusedChainId: number) => {
    let refused = false;
    rpc.request.mockImplementation((chainId, request) => {
      if (chainId === refusedChainId && request.method === 'eth_call' && !refused) {
        refused = true;
        throw new Error('rate limited');
      }
      return answer(chainId, request);
    });
  };

  it('counts the rows of a refused status read as failed and keeps the others', async () => {
    refuseFirstCallTo(L2);

    const { txs, failedTxs } = await load(rows(200, L1, L2));

    expect(failedTxs.length).toBeGreaterThan(0);
    expect(txs.length).toBeGreaterThan(0);
    expect(txs.length + failedTxs.length).toBe(200);
  });

  describe('when the source chain refuses to confirm the messages', () => {
    const refuseConfirmations = (receiptOf: (hash: Hash) => unknown = () => null) =>
      rpc.request.mockImplementation((chainId, request) => {
        if (chainId === L2 && request.method === 'eth_call') throw new Error('rate limited');
        if (request.method === 'eth_getTransactionReceipt') return receiptOf((request.params as [Hash])[0]);
        return answer(chainId, request);
      });

    it('loses no row and reads receipts only for unclaimed messages, 50 at a time', async () => {
      let open = 0;
      let mostOpen = 0;
      const read: Hash[] = [];
      refuseConfirmations(async (hash) => {
        read.push(hash);
        mostOpen = Math.max(mostOpen, ++open);
        await new Promise((resolve) => setTimeout(resolve));
        open--;
        return null;
      });
      const items = rows(200, L2, L1);
      const unclaimed = items.filter(({ msgHash }) => statusOf(msgHash) === MessageStatus.NEW);

      const { txs, failedTxs } = await load(items);

      expect(failedTxs).toEqual([]);
      expect(txs).toHaveLength(200);
      expect(unclaimed.length).toBeGreaterThan(50);
      expect(read).toEqual(unclaimed.map(({ data }) => data.Raw.transactionHash));
      expect(mostOpen).toBe(50);
    });

    it('does not show the row of a message that a reorg replaced', async () => {
      const [replaced] = rows(20, L2, L1).filter(({ msgHash }) => statusOf(msgHash) === MessageStatus.NEW);
      const message = messageOf(500, L2, L1);
      refuseConfirmations((hash) => receiptWith(hash, message));

      const { txs, failedTxs } = await load([replaced]);

      expect(txs).toEqual([]);
      expect(failedTxs).toEqual([{ msgHash: sentHash(message), srcTxHash: replaced.data.Raw.transactionHash }]);
    });
  });
});
