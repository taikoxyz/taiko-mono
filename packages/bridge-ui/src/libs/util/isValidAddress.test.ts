import { getAddress } from 'viem';

import { isValidAddress } from './isValidAddress';

const CHECKSUMMED = '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed';

// Each order test needs its own address, because viem remembers the addresses it has seen.
const WRONG_CHECKSUM_1 = '0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed';
const WRONG_CHECKSUM_2 = '0x5aaeb6053F3E94C9b9A09f33669435E7Ef1BeAed';

describe('isValidAddress', () => {
  it('accepts lowercase and checksummed addresses', () => {
    expect(isValidAddress(CHECKSUMMED)).toBe(true);
    expect(isValidAddress(CHECKSUMMED.toLowerCase())).toBe(true);
    // Uppercase is the correct checksum of this address
    expect(isValidAddress('0x52908400098527886E0F7030069857D2E4169EE7')).toBe(true);
  });

  it('rejects malformed addresses', () => {
    expect(isValidAddress('')).toBe(false);
    expect(isValidAddress(CHECKSUMMED.slice(2))).toBe(false);
    expect(isValidAddress(CHECKSUMMED.slice(0, -1))).toBe(false);
    expect(isValidAddress(`${CHECKSUMMED}0`)).toBe(false);
    expect(isValidAddress(`${CHECKSUMMED.slice(0, -1)}g`)).toBe(false);
  });

  it('rejects a wrong checksum after viem has accepted the address', () => {
    expect(getAddress(WRONG_CHECKSUM_1)).toBe(CHECKSUMMED);

    expect(isValidAddress(WRONG_CHECKSUM_1)).toBe(false);
  });

  it('does not make viem refuse an address that it rejected', () => {
    expect(isValidAddress(WRONG_CHECKSUM_2)).toBe(false);

    expect(getAddress(WRONG_CHECKSUM_2)).toBe(CHECKSUMMED);
  });
});
