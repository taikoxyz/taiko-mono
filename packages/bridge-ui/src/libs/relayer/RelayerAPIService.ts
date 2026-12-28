import { getTransactionReceipt, readContracts } from '@wagmi/core';
import axios from 'axios';
import { Buffer } from 'buffer';
import {
  type Abi,
  type Address,
  decodeAbiParameters,
  decodeEventLog,
  decodeFunctionData,
  encodeAbiParameters,
  getAbiItem,
  getAddress,
  type Hash,
  type Hex,
  keccak256,
  numberToHex,
  type TransactionReceipt,
} from 'viem';

import { bridgeAbi, signalServiceAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { apiService } from '$config';
import { type BridgeTransaction, type Message, MessageStatus } from '$libs/bridge';
import { bridgeTxKey } from '$libs/bridge/bridgeTxIdentity';
import {
  erc20InvocationParameters,
  erc721InvocationParameters,
  erc1155InvocationParameters,
  onMessageInvocationAbi,
} from '$libs/bridge/vaultInvocation';
import { isSupportedChain } from '$libs/chain';
import { TokenType } from '$libs/token';
import { getConfiguredTokenSymbol } from '$libs/token/configuredTokenSymbol';
import { getLogger } from '$libs/util/logger';
import { config } from '$libs/wagmi';

import {
  type APIRequestParams,
  type APIResponse,
  type APIResponseTransaction,
  type FailedBridgeTx,
  type Fee,
  type FeeType,
  type GetAllByAddressResponse,
  type PaginationInfo,
  type PaginationParams,
  type ProcessingFeeApiResponse,
  type RelayerBlockInfo,
  RelayerEventType,
} from './types';

const log = getLogger('RelayerAPIService');

// The same address on every chain that has it. Listed here: Ethereum, Hoodi, Taiko and Taiko Hoodi.
const MULTICALL3_ADDRESS = '0xcA11bde05977b3631167028862bE2a173976CA11';
const MULTICALL3_CHAIN_IDS = new Set([1, 560048, 167000, 167013]);
const MULTICALL3_CALLDATA_BYTES = 4096;
const RECEIPTS_AT_ONCE = 50;

type ContractRead = { address: Address; abi: Abi; chainId: number; functionName: string; args: readonly unknown[] };

/**
 * @dev Reads the contracts of a whole page together. One eth_call per row made a long history
 *      hundreds of calls at once, enough for the RPC gateway to refuse some of them.
 */
const _readTogether = (contracts: ContractRead[]) => {
  const hasMulticall3 = contracts.every(({ chainId }) => MULTICALL3_CHAIN_IDS.has(chainId));

  // Without an address wagmi reads each contract on its own, which is what a local chain needs
  return readContracts(config, {
    contracts,
    batchSize: MULTICALL3_CALLDATA_BYTES,
    ...(hasMulticall3 && { multicallAddress: MULTICALL3_ADDRESS }),
  });
};

/**
 * @dev Runs the task for at most RECEIPTS_AT_ONCE items at a time, because an RPC limit can refuse
 *      part of a larger burst of receipt reads. The results keep the order of the items.
 */
const _inReceiptGroups = async <T, R>(items: T[], task: (item: T) => Promise<R>): Promise<R[]> => {
  const results: R[] = [];
  for (let i = 0; i < items.length; i += RECEIPTS_AT_ONCE) {
    results.push(...(await Promise.all(items.slice(i, i + RECEIPTS_AT_ONCE).map(task))));
  }
  return results;
};

/**
 * @dev Whether a relayer row pairs a message with its own hash, computed as Bridge.hashMessage does.
 */
const _matchesHash = (message: Message, msgHash: Hash): boolean => {
  const [messageParameter] = getAbiItem({ abi: bridgeAbi, name: 'hashMessage' }).inputs;
  try {
    const encoded = encodeAbiParameters([{ type: 'string' }, messageParameter], ['TAIKO_MESSAGE', message]);
    return keccak256(encoded) === msgHash?.toLowerCase();
  } catch (error) {
    log('Could not hash the relayer message', { error, msgHash });
    return false;
  }
};

const relayerMessageIntegerFields = ['Fee', 'Value', 'Id', 'SrcChainId', 'DestChainId', 'amount', 'fee'];
// The whole numeric token is matched, not just its leading digits. These fields come off Go
// floats, so a value large enough to need this rewrite is exactly the one likely to arrive in
// exponent form - 18.5 ETH is written `1.85e19` - and quoting only the digits before the point
// produces `"1".85e19`, invalid JSON that takes the whole response down with it. Whether a token
// denotes an integer is `asIntegerDigits`' decision; `amount` and `fee` are not guaranteed whole,
// and a genuine fraction is left exactly as it was.
const relayerMessageNumberPattern = new RegExp(
  `("(${relayerMessageIntegerFields.join('|')})"\\s*:\\s*)(-?\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?)`,
  'g',
);
// A uint256 tops out at 78 digits, so a longer expansion is not a bridge value. Bounds the
// string an absurd exponent could ask this to allocate; the token is left alone instead.
const MAX_RELAYER_INTEGER_DIGITS = 100;
type DecodedBridgeMessage = Omit<Message, 'gasLimit'> & { gasLimit: bigint | number };
type BridgeTransactionAssetDetails = {
  amount: bigint;
  tokenType: TokenType;
  canonicalTokenAddress?: Address;
  symbol: string;
  decimals?: number;
};

/**
 * Expands a JSON number token to the integer it denotes, in digits, and returns null when it
 * denotes anything else - a fraction, or a magnitude no bridge value has.
 *
 * Textual throughout: routing the token through a JS number is the precision loss this whole
 * rewrite exists to avoid.
 */
function asIntegerDigits(token: string): string | null {
  const parts = /^(-?)(\d+)(?:\.(\d+))?(?:[eE]([+-]?\d+))?$/.exec(token);
  if (!parts) return null;

  const [, sign, integerPart, fractionPart = '', exponentPart] = parts;
  const exponent = exponentPart ? Number(exponentPart) : 0;
  if (!Number.isSafeInteger(exponent)) return null;

  const digits = integerPart + fractionPart;
  // Where the decimal point lands once the exponent is applied, which is also the digit length
  // of the result whenever the token has to be padded
  const pointIndex = integerPart.length + exponent;
  if (pointIndex <= 0) return null; // `5e-2` and friends are below one, so not an integer
  if (pointIndex > MAX_RELAYER_INTEGER_DIGITS) return null;

  let whole: string;
  if (pointIndex >= digits.length) {
    whole = digits + '0'.repeat(pointIndex - digits.length);
  } else {
    if (/[1-9]/.test(digits.slice(pointIndex))) return null; // `1.5` stays a fraction
    whole = digits.slice(0, pointIndex);
  }

  // BigInt would accept leading zeros, but the relayer states some of these amounts twice - once
  // as a number and once as a string - and a normalized form keeps the two comparable
  return sign + whole.replace(/^0+(?=\d)/, '');
}

export function preserveMessageIntegerPrecision(rawResponse: string): string {
  return rawResponse.replace(relayerMessageNumberPattern, (match, prefix: string, _field: string, token: string) => {
    const digits = asIntegerDigits(token);
    return digits === null ? match : `${prefix}"${digits}"`;
  });
}

export function parseRelayerApiResponse(rawResponse: string): APIResponse {
  return JSON.parse(preserveMessageIntegerPrecision(rawResponse));
}

export function parseApiBigInt(value: unknown): bigint {
  if (typeof value === 'bigint' || typeof value === 'string') {
    return BigInt(value);
  }
  if (typeof value === 'number') {
    if (!Number.isSafeInteger(value)) {
      throw new TypeError('Unsafe integer value from relayer API');
    }
    return BigInt(value);
  }
  throw new TypeError('Invalid integer value from relayer API');
}

export class RelayerAPIService {
  constructor(baseUrl: string) {
    log('relayer service instantiated');
    // There is a chance that by accident the env var
    // does (or does not) have trailing slash for
    // this baseURL. Normalize it, preventing errors
    this.baseUrl = baseUrl.replace(/\/$/, '');
  }

  //Todo: duplicate code in BridgeTxService
  private static async _getTransactionReceipt(chainId: number, hash: Hash) {
    try {
      return await getTransactionReceipt(config, { chainId, hash });
    } catch (error) {
      // "Not mined yet" and "the RPC call failed" used to collapse into the same null, which hid
      // the second one completely: the row rendered with no receipt, isTransactionProcessable
      // returned false so it could never be claimed, and nothing counted it. Batching made that
      // worse, since one rate-limited request now carries the receipt reads of up to 50 rows.
      //
      // Compared by name rather than instanceof: this monorepo carries three viem copies, and an
      // error thrown from a different one would silently fail an identity check - turning every
      // unmined transaction into a counted failure.
      if ((error as Error)?.name === 'TransactionReceiptNotFoundError') {
        log(`Transaction ${hash} is not mined yet`);
        return null;
      }

      // A real read failure belongs to the caller's counter, not to a silent null.
      log(`Error getting transaction receipt for ${hash}: ${error}`);
      throw error;
    }
  }

  /**
   * @dev Drops rows the relayer repeated and rows for routes this UI does not serve.
   *
   *      Keyed by message, not by transaction. One transaction can emit several
   *      MessageSent events - a batching wallet, a contract that bridges twice - and each
   *      is a separately claimable row. Keying on the transaction hash dropped every one
   *      after the first here, before the message-level dedupe downstream could see them.
   *
   * @param items The rows one relayer page returned
   * @return filtered_ The rows worth transforming
   */
  private static _filterDuplicateAndWrongBridge(items: APIResponseTransaction[]): APIResponseTransaction[] {
    const uniqueMessages = new Set<string>();
    const filteredItems: APIResponseTransaction[] = [];
    for (const item of items) {
      const { Message, Raw } = item.data || {};

      // If no data is present, we skip this item
      if (!Message || !Raw) {
        continue;
      }

      const { DestChainId: destChainId, SrcChainId: srcChainId } = Message;
      // The relayer can return rows for routes this UI is not configured for. Index defensively so a
      // single unknown pair cannot throw and take the whole transaction list down with it.
      const bridgeAddress = routingContractsMap[Number(srcChainId)]?.[Number(destChainId)]?.bridgeAddress;
      const { transactionHash, address } = Raw;
      // The message hash when the relayer gave us one, the transaction hash otherwise
      const identity = bridgeTxKey({ msgHash: item.msgHash, srcTxHash: transactionHash });

      // Check all conditions
      const isTransactionHashPresent = Boolean(transactionHash);
      const isAddressPresent = Boolean(address);
      const isUniqueHash = !uniqueMessages.has(identity);
      const isCorrectBridgeAddress = address?.toLowerCase() === bridgeAddress?.toLowerCase();
      const areChainsSupported = isSupportedChain(Number(destChainId)) && isSupportedChain(Number(srcChainId));

      // All these conditions must be true
      const satisfiesAllConditions = [
        isTransactionHashPresent,
        isAddressPresent,
        isUniqueHash,
        isCorrectBridgeAddress,
        areChainsSupported,
      ].every(Boolean);

      // Invalid rows must not consume the identity and hide a later valid duplicate.
      if (satisfiesAllConditions) {
        uniqueMessages.add(identity);
        filteredItems.push(item);
      }
    }
    return filteredItems;
  }

  /**
   * Recovers the authoritative (msgHash, message) pair for a bridge transaction by decoding the
   * `MessageSent` logs of its source receipt. The relayer can pair a msgHash with a message body from a
   * different transaction; the pair inside a single log is consistent by construction, so the receipt wins.
   *
   * Returns undefined when the route is unknown or no log belongs to the user. Returns null when several
   * logs belong to the user and none can be tied back to the relayer row, because that row is unsafe to use.
   */
  private static _getBridgeMessageFromReceipt({
    receipt,
    srcChainId,
    destChainId,
    userAddress,
    currentMsgHash,
    currentMessageId,
  }: {
    receipt: TransactionReceipt;
    srcChainId: number;
    destChainId: number;
    userAddress: Address;
    currentMsgHash?: Hash;
    currentMessageId?: bigint;
  }) {
    const bridgeAddress = routingContractsMap[srcChainId]?.[destChainId]?.bridgeAddress;

    if (!bridgeAddress) return;

    const user = getAddress(userAddress);
    const candidates: { msgHash: Hash; message: Message }[] = [];

    for (const receiptLog of receipt.logs) {
      if (receiptLog.address.toLowerCase() !== bridgeAddress.toLowerCase()) continue;

      try {
        const decodedLog = decodeEventLog({
          abi: bridgeAbi,
          data: receiptLog.data,
          topics: receiptLog.topics,
        });

        if (decodedLog.eventName !== 'MessageSent') continue;

        const { msgHash, message } = decodedLog.args as {
          msgHash?: Hash;
          message?: DecodedBridgeMessage;
        };

        if (!msgHash || !message) continue;

        // `gasLimit` is uint32 today, which viem decodes as a number, so this guard is inert. It is kept so a
        // future widening of the ABI field surfaces as a skipped log rather than a silently truncated value.
        const gasLimit = Number(message.gasLimit);
        if (!Number.isSafeInteger(gasLimit)) {
          log('Decoded bridge message has unsafe gas limit', {
            gasLimit: message.gasLimit,
            txHash: receipt.transactionHash,
          });
          continue;
        }

        const normalizedMessage: Message = { ...message, gasLimit };
        const senderMatch = getAddress(normalizedMessage.srcOwner) === user;
        const receiverMatch = getAddress(normalizedMessage.destOwner) === user;

        if (senderMatch || receiverMatch) {
          candidates.push({ msgHash, message: normalizedMessage });
        }
      } catch (error) {
        log('Error decoding bridge receipt log', { error, txHash: receipt.transactionHash });
      }
    }

    const exactMatch = currentMsgHash
      ? candidates.find((candidate) => candidate.msgHash.toLowerCase() === currentMsgHash.toLowerCase())
      : undefined;
    if (exactMatch) return exactMatch;

    if (candidates.length === 1) return candidates[0];

    if (candidates.length > 1) {
      // The msgHash tied us to nothing, so fall back to the message id as a secondary key. It is only usable
      // when it singles out one log; anything else stays ambiguous.
      const idMatches =
        currentMessageId === undefined
          ? []
          : candidates.filter((candidate) => candidate.message.id === currentMessageId);

      if (idMatches.length === 1) return idMatches[0];

      console.warn('Multiple bridge receipt messages matched user without matching relayer msgHash', {
        txHash: receipt.transactionHash,
        currentMsgHash,
        currentMessageId,
      });
      return null;
    }
  }

  private static _getAssetDetailsFromMessage(message: Message): BridgeTransactionAssetDetails {
    const fallbackDetails: BridgeTransactionAssetDetails = {
      amount: message.value,
      tokenType: TokenType.ETH,
      canonicalTokenAddress: undefined,
      symbol: 'ETH',
      decimals: 18,
    };

    if (message.data === '0x') return fallbackDetails;

    const destinationRoute = routingContractsMap[Number(message.destChainId)]?.[Number(message.srcChainId)];
    if (!destinationRoute) return fallbackDetails;

    try {
      const decodedInvocation = decodeFunctionData({
        abi: onMessageInvocationAbi,
        data: message.data,
      });
      const invocationData = decodedInvocation.args[0];

      if (
        destinationRoute.erc20VaultAddress &&
        message.to.toLowerCase() === destinationRoute.erc20VaultAddress.toLowerCase()
      ) {
        const [canonicalToken, , , amount] = decodeAbiParameters(erc20InvocationParameters, invocationData);
        return {
          amount,
          tokenType: TokenType.ERC20,
          canonicalTokenAddress: canonicalToken.addr,
          symbol: getConfiguredTokenSymbol(canonicalToken.addr, canonicalToken.chainId, canonicalToken.symbol),
          decimals: canonicalToken.decimals,
        };
      }

      if (
        destinationRoute.erc721VaultAddress &&
        message.to.toLowerCase() === destinationRoute.erc721VaultAddress.toLowerCase()
      ) {
        const [canonicalToken] = decodeAbiParameters(erc721InvocationParameters, invocationData);
        return {
          amount: 1n,
          tokenType: TokenType.ERC721,
          canonicalTokenAddress: canonicalToken.addr,
          symbol: canonicalToken.symbol,
          decimals: undefined,
        };
      }

      if (
        destinationRoute.erc1155VaultAddress &&
        message.to.toLowerCase() === destinationRoute.erc1155VaultAddress.toLowerCase()
      ) {
        const [canonicalToken, , , , amounts] = decodeAbiParameters(erc1155InvocationParameters, invocationData);
        return {
          amount: amounts.reduce((total, amount) => total + amount, 0n),
          tokenType: TokenType.ERC1155,
          canonicalTokenAddress: canonicalToken.addr,
          symbol: canonicalToken.symbol,
          decimals: undefined,
        };
      }
    } catch (error) {
      log('Error decoding bridge message asset details', { error, messageId: message.id });
    }

    return fallbackDetails;
  }

  /**
   * @dev The rows whose message the source chain has sent, exactly as the relayer describes it. The
   *      hash alone does not prove that: a reorg leaves rows behind whose transaction ended up
   *      sending another message.
   *
   * @return sent The rows that the source chain confirms
   * @return unread The rows that it could not be asked about
   */
  private static async _findSentMessages(bridgeTxs: BridgeTransaction[]) {
    const reads = bridgeTxs.flatMap((bridgeTx) => {
      const { message, msgHash } = bridgeTx;
      const srcChainId = Number(bridgeTx.srcChainId);
      const route = routingContractsMap[srcChainId]?.[Number(bridgeTx.destChainId)];
      if (!route || !message || !_matchesHash(message, msgHash)) return [];

      const contract: ContractRead = {
        address: route.signalServiceAddress,
        abi: signalServiceAbi,
        chainId: srcChainId,
        functionName: 'isSignalSent',
        args: [route.bridgeAddress, msgHash],
      };
      return [{ bridgeTx, contract }];
    });

    const results = await _readTogether(reads.map(({ contract }) => contract));
    const rowsWhere = (matches: (read: (typeof results)[number]) => boolean) =>
      new Set(reads.filter((_, index) => matches(results[index])).map(({ bridgeTx }) => bridgeTx));

    return {
      sent: rowsWhere(({ result }) => result === true),
      unread: rowsWhere(({ status }) => status === 'failure'),
    };
  }

  private static async _readMessageStatuses(bridgeTxs: BridgeTransaction[]) {
    const reads = bridgeTxs.flatMap((bridgeTx) => {
      const { msgHash } = bridgeTx;
      const srcChainId = Number(bridgeTx.srcChainId);
      const destChainId = Number(bridgeTx.destChainId);
      const address = routingContractsMap[destChainId]?.[srcChainId]?.bridgeAddress;

      if (!address) {
        // The transaction is dropped here, so warn rather than debug-log: a route that silently
        // disappears from the config would otherwise erase transactions with no trace.
        console.warn('No bridge route configured for message status', { msgHash, srcChainId, destChainId });
        return [];
      }

      const contract: ContractRead = {
        address,
        abi: bridgeAbi,
        chainId: destChainId,
        functionName: 'messageStatus',
        args: [msgHash],
      };
      return [{ bridgeTx, contract }];
    });

    const results = await _readTogether(reads.map(({ contract }) => contract));
    return reads.map(({ bridgeTx }, index) => ({ bridgeTx, read: results[index] }));
  }

  private readonly baseUrl: string;

  async getTransactionsFromAPI(params: APIRequestParams): Promise<APIResponse> {
    const requestURL = `${this.baseUrl}/events`;

    try {
      log('Fetching events from API with params', params);

      const response = await axios.get<APIResponse | string>(requestURL, {
        params,
        timeout: apiService.timeout,
        transformResponse: [(data) => data],
      });

      if (!response || response.status >= 400) throw response;

      const data = typeof response.data === 'string' ? parseRelayerApiResponse(response.data) : response.data;

      log('Events form API', data);

      return data;
    } catch (error) {
      console.error(error);
      throw new Error('could not fetch transactions from API', {
        cause: error,
      });
    }
  }

  async getAllBridgeTransactionByAddress(
    address: Address,
    paginationParams: PaginationParams,
    chainId?: number,
  ): Promise<GetAllByAddressResponse> {
    let params;
    if (chainId) {
      params = {
        address,
        chainID: chainId,
        event: 'MessageSent',
        ...paginationParams,
      };
    } else {
      params = {
        address,
        event: 'MessageSent',
        ...paginationParams,
      };
    }

    const apiTxs: APIResponse = await this.getTransactionsFromAPI(params);

    const { page, size, total, total_pages, first, last, max_page } = apiTxs;

    // TODO: we cannot rely on these values, because the API might return duplicates
    //       and we need to filter them out in the Frontend side. We should fix this
    //       in the API side.
    const paginationInfo: PaginationInfo = {
      page,
      size,
      total,
      total_pages,
      first,
      last,
      max_page,
    };

    if (!apiTxs.items || apiTxs.items.length === 0) {
      return { txs: [], paginationInfo, failedTxs: [] };
    }

    // Only a thrown row is a load failure. _enhanceTransaction also returns undefined for four
    // legitimate filters (not this user's transaction, ambiguous receipt, no msgHash, no
    // configured route); those rows are deliberately not shown, so counting them would report a
    // loss that never happened.
    // Hashes, not a tally: the caller merges these across pages and relayers, where the same
    // transaction can appear more than once and can even succeed elsewhere.
    const failedTxs: FailedBridgeTx[] = [];

    const items = RelayerAPIService._filterDuplicateAndWrongBridge(apiTxs.items);

    const txs: BridgeTransaction[] = items
      .map((tx: APIResponseTransaction) => {
        try {
          return RelayerAPIService._transformTransaction(tx);
        } catch (error) {
          // Counted, not just logged. Whether a row fell over on its own fields or on an
          // on-chain read is the relayer's distinction, not the user's: either way this is a
          // message they have and this list does not show, which is what the count is for.
          // The identifiers are read off the raw row, so they survive the transform that did
          // not. A row carrying neither is unreconcilable against the finished list, so it is
          // left to the log rather than counted against a hash nothing can match.
          const srcTxHash = tx.data?.Raw?.transactionHash;
          if (tx.msgHash || srcTxHash) failedTxs.push({ msgHash: tx.msgHash, srcTxHash });
          log('Skipping malformed relayer transaction', { error, tx });
          return null;
        }
      })
      .filter((tx): tx is BridgeTransaction => tx !== null);

    const skipFailed = ({ msgHash, srcTxHash }: BridgeTransaction, error: unknown) => {
      failedTxs.push({ msgHash, srcTxHash });
      log('Skipping transaction that failed to enhance', { error, srcTxHash });
    };

    const { sent, unread } = await RelayerAPIService._findSentMessages(txs);

    const enhancedTxs = await _inReceiptGroups(txs, async (bridgeTx) => {
      if (!bridgeTx) return;
      try {
        const needsReceipt = !sent.has(bridgeTx) && !unread.has(bridgeTx);
        return await RelayerAPIService._enhanceTransaction(bridgeTx, address, needsReceipt);
      } catch (error) {
        // One failing RPC read must not reject the surrounding Promise.all and wipe the list
        skipFailed(bridgeTx, error);
        return;
      }
    });

    const withReceipts = enhancedTxs.filter((tx): tx is BridgeTransaction => Boolean(tx)); // Removes undefined values

    const statuses = await RelayerAPIService._readMessageStatuses(withReceipts);

    // One refused read leaves many rows unconfirmed. Any status other than NEW proves that the message
    // was sent, so only the NEW ones need a receipt.
    const unconfirmed = statuses.filter(
      ({ bridgeTx, read }) => unread.has(bridgeTx) && read.result === MessageStatus.NEW,
    );
    const dropped = new Set<BridgeTransaction>();
    await _inReceiptGroups(unconfirmed, async ({ bridgeTx }) => {
      const { msgHash } = bridgeTx;
      try {
        const row = await RelayerAPIService._enhanceTransaction(bridgeTx, address, true);
        if (row?.msgHash.toLowerCase() === msgHash.toLowerCase()) return;
        // The status above belongs to the message that the receipt replaced
        if (row) skipFailed(row, 'the receipt holds another message');
      } catch (error) {
        skipFailed(bridgeTx, error);
      }
      dropped.add(bridgeTx);
    });

    const enhanced: BridgeTransaction[] = [];
    for (const { bridgeTx, read } of statuses) {
      if (dropped.has(bridgeTx)) continue;
      if (read.status === 'failure') {
        skipFailed(bridgeTx, read.error);
        continue;
      }
      bridgeTx.msgStatus = read.result as MessageStatus;
      bridgeTx.status = read.result as MessageStatus;
      enhanced.push(bridgeTx);
    }

    // A second dedupe, now that each row carries the message hash its receipt log proves.
    // Both are needed and neither subsumes the other: the filter above cannot tell a
    // relayer row whose msgHash is corrupt from a genuine second message, because the
    // corrupt hash is a hash like any other; enhancement resolves it to the log the
    // transaction actually emitted, and only then are the two rows visibly the same one.
    const seenMessages = new Set<string>();
    const bridgeTxs = enhanced.filter((bridgeTx) => {
      const identity = bridgeTxKey(bridgeTx);
      if (seenMessages.has(identity)) {
        log('Dropping a relayer row the receipt resolved onto an already-seen message', identity);
        return false;
      }
      seenMessages.add(identity);
      return true;
    });

    // Spreading to preserve original txs in case of array mutation
    log('Enhanced transactions', [...bridgeTxs]);

    return { txs: bridgeTxs, paginationInfo, failedTxs };
  }

  /**
   * @dev The claim transaction of a claimed message, from the relayer's status rows.
   *
   *      The relayer's own claim writes a status row carrying only the transaction hash, and
   *      the API's per-message lookup takes that row and gives up on it, so every message the
   *      relayer claimed arrives with neither claimer nor claim hash. The rows themselves are
   *      still served under event=MessageStatusChanged, filed under the message's sender and
   *      not under its recipient - which is why the caller names the sender, not the account
   *      whose history is on screen.
   *
   * @param srcOwner The message's sender, whose name the status rows are filed under
   * @param msgHash The message
   * @return claimTxHash_ The claim transaction, or undefined when no claimed status row exists
   */
  async getClaimTxHash(srcOwner: Address, msgHash: Hash): Promise<Hash | undefined> {
    const response = await this.getTransactionsFromAPI({
      address: srcOwner,
      event: 'MessageStatusChanged',
      msgHash: msgHash.toLowerCase(),
      page: 0,
      size: 20,
    });
    const claimed = (response.items ?? []).filter(
      (row) => row.status === MessageStatus.DONE && row.data?.Raw?.transactionHash,
    );
    // The indexed log over the relayer's stub, though both carry the hash
    const row = claimed.find((candidate) => candidate.data.Raw.transactionIndex) ?? claimed[0];
    return row ? (row.data.Raw.transactionHash as Hash) : undefined;
  }

  private static _transformTransaction(tx: APIResponseTransaction): BridgeTransaction {
    {
      let data: string | Hex = tx.data.Message.Data;
      if (data === '') {
        data = '0x' as Hex;
      } else if (data !== '0x') {
        const buffer = Buffer.from(data, 'base64');
        data = `0x${buffer.toString('hex')}`;
      }

      const tokenType: TokenType = _eventToTokenType(tx.eventType);

      const relayerFee = tx.fee ? parseApiBigInt(tx.fee) : undefined;
      const messageFee = parseApiBigInt(tx.data.Message.Fee);
      const messageValue = parseApiBigInt(tx.data.Message.Value);
      const messageId = parseApiBigInt(tx.data.Message.Id);
      const srcChainId = parseApiBigInt(tx.data.Message.SrcChainId);
      const destChainId = parseApiBigInt(tx.data.Message.DestChainId);

      const symbol =
        tokenType === TokenType.ERC20
          ? _getRelayerRowErc20Symbol(data as Hex, tx.canonicalTokenSymbol, tx.msgHash)
          : tx.canonicalTokenSymbol;

      const transformedTx = {
        status: tx.status,
        amount: BigInt(tx.amount),
        symbol: symbol || 'ETH',
        // The relayer nils canonicalToken for ETH rows and the Go field is a plain uint8,
        // so every ETH transaction arrives as decimals 0. The correct 18 is otherwise only
        // applied later from the source-chain receipt, and that fetch is allowed to fail -
        // a row that keeps 0 renders one ETH as 1000000000000000000
        decimals: tokenType === TokenType.ETH ? 18 : tx.canonicalTokenDecimals,
        srcTxHash: tx.data.Raw.transactionHash,
        destTxHash: tx.processedTxHash,
        from: getAddress(tx.messageOwner),
        srcChainId,
        destChainId,
        msgHash: tx.msgHash,
        tokenType: tokenType,
        blockNumber: tx.data.Raw.blockNumber,
        canonicalTokenAddress: tx.canonicalTokenAddress,
        processingFee: messageFee,
        claimedBy: tx.claimedBy ? getAddress(tx.claimedBy) : undefined,
        // A relayer that has not claimed the message reports zero here, so zero means "no
        // relayer has been paid yet" rather than "the fee was zero" - undefined says that
        // without inviting a reader to treat it as a settled amount. Both consumers render
        // it as `formatEther(fee ?? 0n)`, so nothing downstream tells the two apart.
        fee: relayerFee && relayerFee !== BigInt(0) ? relayerFee : undefined,
        message: {
          id: messageId,
          to: getAddress(tx.data.Message.To),
          destOwner: getAddress(tx.data.Message.DestOwner),
          data: data as Hex,
          srcOwner: getAddress(tx.data.Message.SrcOwner),
          from: getAddress(tx.data.Message.From),
          gasLimit: tx.data.Message.GasLimit,
          value: messageValue,
          srcChainId,
          destChainId,
          fee: messageFee,
        },
      } satisfies BridgeTransaction;

      return transformedTx;
    }
  }

  private static async _enhanceTransaction(
    bridgeTx: BridgeTransaction,
    address: Address,
    needsReceipt: boolean,
  ): Promise<BridgeTransaction | undefined> {
    {
      const senderMatch = getAddress(bridgeTx.from) === getAddress(address);
      const receiverMatch = bridgeTx.message && getAddress(bridgeTx.message.destOwner) === getAddress(address);

      if (!senderMatch && !receiverMatch) return;

      // Only a claim needs the exact block, so isTransactionProcessable reads the receipt for it
      if (bridgeTx.message && !needsReceipt) {
        return Object.assign(bridgeTx, RelayerAPIService._getAssetDetailsFromMessage(bridgeTx.message));
      }

      const { destChainId, srcChainId, srcTxHash } = bridgeTx;

      // Returns the transaction receipt for hash or null
      // if the transaction has not been mined.
      const receipt = await RelayerAPIService._getTransactionReceipt(Number(srcChainId), srcTxHash);

      // TODO: do we want to show these transactions?
      if (!receipt || receipt === null) {
        log('Transaction not mined yet', { srcTxHash, srcChainId });
      }

      bridgeTx.receipt = receipt as TransactionReceipt;

      if (receipt) {
        bridgeTx.blockNumber = numberToHex(receipt.blockNumber);

        const receiptMessage = RelayerAPIService._getBridgeMessageFromReceipt({
          receipt,
          srcChainId: Number(srcChainId),
          destChainId: Number(destChainId),
          userAddress: address,
          currentMsgHash: bridgeTx.msgHash,
          currentMessageId: bridgeTx.message?.id,
        });

        // A successful receipt with several user messages disproves the relayer pair without identifying a
        // safe replacement. Do not expose that unrelated pair to status checks or claim actions.
        if (receiptMessage === null) return;

        if (receiptMessage) {
          const msgHashChanged = bridgeTx.msgHash?.toLowerCase() !== receiptMessage.msgHash.toLowerCase();

          if (msgHashChanged) {
            // This is the signal that the relayer paired a msgHash with a foreign message body. Warn rather
            // than debug-log so the rate of this corruption is observable in production.
            console.warn('Relayer transaction data differs from receipt log', {
              srcTxHash,
              relayerMsgHash: bridgeTx.msgHash,
              receiptMsgHash: receiptMessage.msgHash,
            });
          }

          bridgeTx.msgHash = receiptMessage.msgHash;
          bridgeTx.message = receiptMessage.message;
          bridgeTx.processingFee = receiptMessage.message.fee;
          bridgeTx.srcChainId = receiptMessage.message.srcChainId;
          bridgeTx.destChainId = receiptMessage.message.destChainId;

          Object.assign(bridgeTx, RelayerAPIService._getAssetDetailsFromMessage(receiptMessage.message));

          if (msgHashChanged) {
            // The row we started from described a different message, so everything keyed to the old msgHash
            // is about that other message and cannot be trusted here. Drop it and let the on-chain status
            // read below repopulate what matters.
            bridgeTx.destTxHash = undefined;
            bridgeTx.claimedBy = undefined;
            bridgeTx.fee = undefined;
          }
        }
      }

      if (!bridgeTx.msgHash) return; //todo: handle this case

      return bridgeTx;
    }
  }

  async getBlockInfo(): Promise<Record<number, RelayerBlockInfo>> {
    const requestURL = `${this.baseUrl}/blockInfo`;
    const blockInfoRecord: Record<number, RelayerBlockInfo> = {};

    try {
      const response = await axios.get<{ data: RelayerBlockInfo[] }>(requestURL);

      if (response.status >= 400) throw response;

      const { data } = response;

      if (data?.data.length > 0) {
        data.data.forEach((blockInfo: RelayerBlockInfo) => (blockInfoRecord[blockInfo.chainID] = blockInfo));
      }
    } catch (error) {
      console.error(error);
      throw new Error('Failed to fetch block info', { cause: error });
    }

    return blockInfoRecord;
  }

  async getSpecificBlockInfo({
    // eslint-disable-next-line @typescript-eslint/no-unused-vars
    srcChainId,
    // eslint-disable-next-line @typescript-eslint/no-unused-vars
    destChainId,
  }: {
    srcChainId: number;
    destChainId: number;
  }): Promise<Record<number, RelayerBlockInfo>> {
    throw new Error('Not implemented');
  }

  async recommendedProcessingFees({
    typeFilter,
    destChainIDFilter,
  }: {
    typeFilter?: FeeType;
    destChainIDFilter?: number;
  }): Promise<Fee[]> {
    const requestURL = `${this.baseUrl}/recommendedProcessingFees`;

    try {
      const response = await axios.get<ProcessingFeeApiResponse>(requestURL);

      if (response.status >= 400) throw new Error('HTTP error', { cause: response });

      let { fees } = response.data;

      if (typeFilter) {
        fees = fees.filter((fee) => fee.type === typeFilter);
      }

      if (destChainIDFilter !== undefined) {
        fees = fees.filter((fee) => fee.destChainID === destChainIDFilter);
      }

      return fees;
    } catch (error) {
      console.error(error);
      throw new Error('Failed to fetch recommended processing fees', {
        cause: error instanceof Error ? error : undefined,
      });
    }
  }
}

/**
 * @dev The symbol to show for an ERC20 relayer row. The row names the canonical token's address
 *      but not its chain, and the same address can be an unrelated token on the other end of the
 *      transfer, so the canonical token is read from the message's ERC20 vault invocation and
 *      matched on the chain that names.
 * @param data The row's message data, as hex
 * @param relayerSymbol The symbol the relayer indexed from the message
 * @param msgHash The row's message hash, for logging
 * @return symbol_ The configured symbol, or relayerSymbol when no configured token matches or
 *         the message data cannot be decoded
 */
const _getRelayerRowErc20Symbol = (data: Hex, relayerSymbol: string, msgHash: Hash): string => {
  try {
    const { args } = decodeFunctionData({ abi: onMessageInvocationAbi, data });
    const [canonicalToken] = decodeAbiParameters(erc20InvocationParameters, args[0]);
    return getConfiguredTokenSymbol(canonicalToken.addr, canonicalToken.chainId, relayerSymbol);
  } catch (error) {
    log('Error decoding relayer row canonical token', { error, msgHash });
    return relayerSymbol;
  }
};

const _eventToTokenType = (eventType: RelayerEventType): TokenType => {
  switch (eventType) {
    case RelayerEventType.ERC20:
      return TokenType.ERC20;
    case RelayerEventType.ERC721:
      return TokenType.ERC721;
    case RelayerEventType.ERC1155:
      return TokenType.ERC1155;
    default:
      return TokenType.ETH;
  }
};
