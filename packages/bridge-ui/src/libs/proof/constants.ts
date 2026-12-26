// The public L1 RPC rejects eth_getLogs over more than 5,000 blocks, counting both ends of the range
export const MAX_CHECKPOINT_SEARCH_BLOCKS = 4999n;

export const anchorGetBlockStateAbi = [
  {
    type: 'function',
    name: 'getBlockState',
    inputs: [],
    outputs: [
      {
        type: 'tuple',
        components: [
          { name: 'anchorBlockNumber', type: 'uint48' },
          { name: 'ancestorsHash', type: 'bytes32' },
        ],
      },
    ],
    stateMutability: 'view',
  },
  {
    type: 'function',
    name: 'checkpointStore',
    inputs: [],
    outputs: [{ name: '', type: 'address' }],
    stateMutability: 'view',
  },
] as const;

export const signalServiceGetStateRootAbi = [
  {
    type: 'function',
    name: 'getStateRoot',
    inputs: [{ name: '_id', type: 'uint64' }],
    outputs: [{ name: 'stateRoot_', type: 'bytes32' }],
    stateMutability: 'view',
  },
] as const;
