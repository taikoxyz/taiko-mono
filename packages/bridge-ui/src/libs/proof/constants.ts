export const MAX_CHECKPOINT_SEARCH_BLOCKS = 10000n;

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

// EtnaSignalService resolves an Etna L2 timestamp to its EIP-4788 root here. ISignalService, which
// the generated signalServiceAbi follows, does not declare it.
export const signalServiceGetStateRootAbi = [
  {
    type: 'function',
    name: 'getStateRoot',
    inputs: [{ name: '_id', type: 'uint64' }],
    outputs: [{ name: 'stateRoot_', type: 'bytes32' }],
    stateMutability: 'view',
  },
] as const;
