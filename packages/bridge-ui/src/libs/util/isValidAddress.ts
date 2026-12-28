import { type Address, checksumAddress } from 'viem';

// Not viem's isAddress: strict and non-strict calls share one cache there, so its answer
// depends on whether another caller has already looked up the same address.
export function isValidAddress(address: string): boolean {
  if (!/^0x[0-9a-fA-F]{40}$/.test(address)) return false;
  return address === address.toLowerCase() || address === checksumAddress(address as Address);
}
