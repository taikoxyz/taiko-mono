import { type Address, zeroAddress } from 'viem';

import { testERC20Tokens } from './tokens';

/**
 * @dev The symbol to show for a bridged ERC20: the configured token list's symbol when the
 *      canonical token is in it, otherwise the symbol the bridge message carries.
 *
 *      A message's symbol is not always the token's own. When a bridged token travels back to
 *      its canonical chain, the vault fills the message from the CanonicalERC20 record it stored
 *      when the bridged token was registered, and nothing refreshes that record. Taiko mainnet's
 *      L2 ERC20Vault registered bridged TAIKO under the symbol "TKO", so every Taiko -> Ethereum
 *      TAIKO transfer carries "TKO" while the token itself reports "TAIKO". The relayer indexes
 *      whatever the message says, so the stale symbol reaches this UI from both the relayer row
 *      and the receipt.
 *
 *      Matched on a chain-qualified deployment only: the same address can host unrelated tokens
 *      on different chains.
 *
 * @param canonicalTokenAddress The canonical token's address, as the message names it
 * @param chainIds The chains the canonical token may be deployed on
 * @param fallbackSymbol The symbol the message carries
 * @return symbol_ The configured symbol, or fallbackSymbol when no configured token matches
 */
export function getConfiguredTokenSymbol(
  canonicalTokenAddress: Maybe<Address>,
  chainIds: Array<number | bigint>,
  fallbackSymbol: string,
): string {
  if (!canonicalTokenAddress || canonicalTokenAddress === zeroAddress) return fallbackSymbol;

  const address = canonicalTokenAddress.toLowerCase();
  const match = testERC20Tokens.find((token) =>
    chainIds.some((chainId) => token.addresses?.[String(chainId)]?.toLowerCase() === address),
  );

  return match?.symbol || fallbackSymbol;
}
