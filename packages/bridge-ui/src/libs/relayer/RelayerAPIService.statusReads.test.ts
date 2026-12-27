import { createConfig } from '@wagmi/core';
import axios from 'axios';
import {
  type Address,
  type Chain,
  custom,
  decodeFunctionData,
  encodeAbiParameters,
  encodeFunctionResult,
  type Hash,
  type Hex,
  multicall3Abi,
  numberToHex,
  pad,
} from 'viem';

import { bridgeAbi } from '$abi';
import { MessageStatus } from '$libs/bridge';

import { RelayerAPIService } from './RelayerAPIService';

const L1 = 1;
const L2 = 167000;
const LOCAL_L1 = 32382;
const LOCAL_L2 = 167001;
const USER = '0xD23D1e189ecFAb978c8573e7708Ed603cAaa1f47';
const BRIDGE = '0x1670000000000000000000000000000000000001';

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
  const route = { bridgeAddress: '0x1670000000000000000000000000000000000001' };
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

const answerCall = ({ to, data }: { to: Address; data: Hex }): Hex => {
  if (to.toLowerCase() === BRIDGE.toLowerCase()) return answerStatus(data);
  const { args } = decodeFunctionData({ abi: multicall3Abi, data });
  return encodeAbiParameters(multicall3Abi[0].outputs, [
    args[0].map(({ callData }) => ({ success: true, returnData: answerStatus(callData) })),
  ]);
};

const answer = (_chainId: number, { method, params }: { method: string; params: unknown }): unknown => {
  if (method === 'eth_getTransactionReceipt') return null;
  if (method === 'eth_call') return answerCall((params as [{ to: Address; data: Hex }])[0]);
  throw new Error(`unexpected ${method}`);
};

const row = (id: number, srcChainId: number, destChainId: number) => ({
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
  msgHash: hashOf(id),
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

describe('reading the message statuses of a history page', () => {
  beforeEach(() => {
    rpc.request.mockReset().mockImplementation(answer);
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

  it('reads each status on its own on a chain without Multicall3', async () => {
    const { txs, failedTxs } = await load(rows(3, LOCAL_L1, LOCAL_L2));

    expect(failedTxs).toEqual([]);
    expect(txs.map(({ msgHash, msgStatus }) => [msgHash, msgStatus])).toEqual(
      [1, 2, 3].map((id) => [hashOf(id), statusOf(hashOf(id))]),
    );
    expect(callsTo(LOCAL_L2)).toBe(3);
  });

  it('counts the rows of a refused call as failed and keeps the others', async () => {
    let refused = false;
    rpc.request.mockImplementation((chainId, request) => {
      if (request.method === 'eth_call' && !refused) {
        refused = true;
        throw new Error('rate limited');
      }
      return answer(chainId, request);
    });

    const { txs, failedTxs } = await load(rows(100, L1, L2));

    expect(failedTxs.length).toBeGreaterThan(0);
    expect(txs.length).toBeGreaterThan(0);
    expect(txs.length + failedTxs.length).toBe(100);
  });
});
