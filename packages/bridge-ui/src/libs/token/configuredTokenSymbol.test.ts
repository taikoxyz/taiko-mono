/**
 * The symbol a bridge message carries can be stale: Taiko mainnet's L2 ERC20Vault registered
 * bridged TAIKO under "TKO", so every Taiko -> Ethereum TAIKO transfer arrives labelled "TKO".
 * The configured token list is the UI's own record of what a token is called.
 */
vi.mock('$customToken', async () => {
  const { TokenType } = await import('./types');
  return {
    customToken: [
      {
        name: 'Taiko Token',
        symbol: 'TAIKO',
        decimals: 18,
        type: TokenType.ERC20,
        addresses: {
          1: '0x10dea67478c5F8C5E2D90e5E9B26dBe60c54d800',
          167000: '0xA9d23408b9bA935c230493c40C73824Df71A0975',
        },
      },
      {
        name: 'Some NFT',
        symbol: 'NFT',
        type: TokenType.ERC721,
        addresses: { 1: '0x0000000000000000000000000000000000000721' },
      },
    ],
  };
});

import { getConfiguredTokenSymbol } from './configuredTokenSymbol';

const L1_TAIKO = '0x10dea67478c5F8C5E2D90e5E9B26dBe60c54d800';

describe('getConfiguredTokenSymbol', () => {
  test('replaces a stale message symbol with the configured one', () => {
    expect(getConfiguredTokenSymbol(L1_TAIKO, [1], 'TKO')).toBe('TAIKO');
  });

  test('matches the address case-insensitively and accepts bigint chain ids', () => {
    expect(getConfiguredTokenSymbol(L1_TAIKO.toLowerCase() as `0x${string}`, [167000n, 1n], 'TKO')).toBe('TAIKO');
  });

  test('does not match the address on a chain the token is not configured on', () => {
    // The same address can host an unrelated token elsewhere
    expect(getConfiguredTokenSymbol(L1_TAIKO, [2], 'OTHER')).toBe('OTHER');
  });

  test('keeps the message symbol for an unconfigured token', () => {
    expect(getConfiguredTokenSymbol('0x00000000000000000000000000000000000000C1', [1], 'USDC')).toBe('USDC');
  });

  test('ignores configured NFTs', () => {
    expect(getConfiguredTokenSymbol('0x0000000000000000000000000000000000000721', [1], 'MSG')).toBe('MSG');
  });

  test('keeps the message symbol when there is no canonical address', () => {
    expect(getConfiguredTokenSymbol(undefined, [1], 'ETH')).toBe('ETH');
    expect(getConfiguredTokenSymbol('0x0000000000000000000000000000000000000000', [1], '')).toBe('');
  });
});
