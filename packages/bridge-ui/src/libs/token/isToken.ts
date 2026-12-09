import type { NFT, Token } from './types';

// The selection starts out null and is filled in by the token dropdown after the form mounts
export const isToken = (token: Maybe<Token | NFT>): token is Token => {
  return !!token && (token as Token).decimals !== undefined;
};
