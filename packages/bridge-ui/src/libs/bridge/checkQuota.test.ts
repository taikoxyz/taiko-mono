import { setImmediate as realSetImmediate } from 'node:timers';

import { readContract } from '@wagmi/core';
import {
  type Abi,
  type Address,
  decodeFunctionResult,
  encodeAbiParameters,
  getAddress,
  parseAbiParameters,
  zeroAddress,
} from 'viem';

import { QuotaReadTimeoutError } from '$libs/error';
import { getTokenAddresses } from '$libs/token/getTokenAddresses';
import { type Token, TokenType } from '$libs/token/types';

import { ALICE } from '../../tests/mocks/addresses';
import { MOCK_MESSAGE_L2_L1, mockErc20InvocationData } from '../../tests/mocks/messages';
import {
  ClaimQuotaVerdict,
  getClaimQuotaVerdict,
  getMaxAmountWithinQuota,
  getQuotaLimits,
  getQuotaStatus,
  isClaimRefusedByQuota,
  isOutOfQuotaAboveMax,
  isQuotaWarningWorse,
  QUOTA_READ_TIMEOUT_MS,
  QuotaStatus,
} from './checkQuota';
import { type BridgeTransaction, MessageStatus } from './types';

vi.mock('@wagmi/core');
vi.mock('$libs/wagmi', () => ({ config: {} }));
vi.mock('$libs/token/getTokenAddresses', () => ({ getTokenAddresses: vi.fn() }));
vi.mock('$bridgeConfig', () => ({
  routingContractsMap: {
    1: {
      21: {
        bridgeAddress: '0x1000010000000000000000000000000000000001',
        erc20VaultAddress: '0x1000010000000000000000000000000000000002',
        erc721VaultAddress: '0x1000010000000000000000000000000000000003',
        erc1155VaultAddress: '0x1000010000000000000000000000000000000004',
        signalServiceAddress: '0x1000010000000000000000000000000000000005',
        quotaManagerAddress: '0x1000010000000000000000000000000000000006',
      },
    },
    21: {
      1: {
        bridgeAddress: '0x2000010000000000000000000000000000000001',
        erc20VaultAddress: '0x2000010000000000000000000000000000000002',
        erc721VaultAddress: '0x2000010000000000000000000000000000000003',
        erc1155VaultAddress: '0x2000010000000000000000000000000000000004',
        signalServiceAddress: '0x2000010000000000000000000000000000000005',
      },
    },
    // Routes deployed without a quota manager: the contracts skip quota while it is the zero address
    5: {
      21: {
        bridgeAddress: '0x5000010000000000000000000000000000000001',
        erc20VaultAddress: '0x5000010000000000000000000000000000000002',
        quotaManagerAddress: '0x0000000000000000000000000000000000000000',
      },
    },
    6: {
      21: {
        bridgeAddress: '0x6000010000000000000000000000000000000001',
        erc20VaultAddress: '0x6000010000000000000000000000000000000002',
        quotaManagerAddress: '',
      },
    },
  },
}));

const TOKEN = '0xA0b86991c6218b36c1d19d4a2e9eb0ce3606eb48';

function bridgeTx(overrides: Partial<BridgeTransaction> = {}): BridgeTransaction {
  return {
    srcTxHash: zeroAddress,
    msgHash: zeroAddress,
    processingFee: 0n,
    from: ALICE,
    amount: 100n,
    symbol: 'USDC',
    srcChainId: 21n,
    destChainId: 1n,
    tokenType: TokenType.ERC20,
    canonicalTokenAddress: TOKEN,
    message: MOCK_MESSAGE_L2_L1,
    ...overrides,
  };
}

describe('isClaimRefusedByQuota', () => {
  const QUOTA_MANAGER = '0x1000010000000000000000000000000000000006';
  const L1_ERC20_VAULT = '0x1000010000000000000000000000000000000002';
  // Checksummed, as addresses decoded from a message are
  const L1_USDC = getAddress(TOKEN);
  const L2_TOKEN = getAddress('0x0000000000000000000000000000000000000b0b');
  const L1_BRIDGED = getAddress('0x0000000000000000000000000000000000000b1d');

  // The destination reads a claim can make: the quota manager's two, and the vault's bridged token
  const mockReads = ({
    quota = 1_000n,
    available,
    bridged = zeroAddress,
  }: {
    quota?: bigint;
    available: bigint;
    bridged?: Address;
  }) =>
    vi.mocked(readContract).mockImplementation((async (
      _config: unknown,
      { functionName }: { functionName: string },
    ) => {
      if (functionName === 'tokenQuota') return [0, quota, 0n];
      if (functionName === 'availableQuota') return available;
      if (functionName === 'canonicalToBridged') return bridged;
      throw new Error(`unexpected read: ${functionName}`);
    }) as never);

  const quotaReadsOf = (token: Address) =>
    vi
      .mocked(readContract)
      .mock.calls.filter(([, { functionName, args }]) => functionName === 'availableQuota' && args?.[0] === token);

  // A withdrawal from chain 21 to chain 1 of 100 units of the ERC20 whose canonical token is given
  const erc20Claim = (canonical: { chainId: number; addr: Address }, fee = 0n) =>
    bridgeTx({
      canonicalTokenAddress: canonical.addr,
      processingFee: fee,
      message: {
        ...MOCK_MESSAGE_L2_L1,
        to: L1_ERC20_VAULT,
        fee,
        gasLimit: fee ? 1_000_000 : 0,
        data: mockErc20InvocationData({ ...canonical, amount: 100n }),
      },
    });

  // A withdrawal of `value` wei, 100 unless given, from chain 21 to chain 1
  const ethClaim = (fee: bigint, overrides: Partial<BridgeTransaction> = {}, value = 100n) =>
    bridgeTx({
      tokenType: TokenType.ETH,
      symbol: 'ETH',
      canonicalTokenAddress: undefined,
      amount: value,
      processingFee: fee,
      message: { ...MOCK_MESSAGE_L2_L1, value, fee, gasLimit: fee ? 1_000_000 : 0 },
      ...overrides,
    });

  beforeEach(() => {
    vi.mocked(readContract).mockReset();
  });

  it('blocks an ERC20 claim above the quota available for its canonical token on the canonical chain', async () => {
    mockReads({ available: 99n });

    await expect(isClaimRefusedByQuota(erc20Claim({ chainId: 1, addr: L1_USDC }))).resolves.toBe(true);
    expect(readContract).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({
        address: QUOTA_MANAGER,
        chainId: 1,
        functionName: 'availableQuota',
        args: [L1_USDC, 0n],
      }),
    );
    expect(readContract).not.toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({ functionName: 'canonicalToBridged' }),
    );
  });

  it('allows an ERC20 claim that fits the available quota', async () => {
    mockReads({ available: 100n });

    await expect(isClaimRefusedByQuota(erc20Claim({ chainId: 1, addr: L1_USDC }))).resolves.toBe(false);
  });

  it('meters an ERC20 claim under the bridged token the vault mints on the destination', async () => {
    mockReads({ available: 99n, bridged: L1_BRIDGED });

    await expect(isClaimRefusedByQuota(erc20Claim({ chainId: 21, addr: L2_TOKEN }))).resolves.toBe(true);
    expect(readContract).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({
        address: L1_ERC20_VAULT,
        chainId: 1,
        functionName: 'canonicalToBridged',
        args: [21n, L2_TOKEN],
      }),
    );
    expect(quotaReadsOf(L1_BRIDGED)).toHaveLength(1);
    // The canonical address belongs to the source chain: nothing is metered under it here
    expect(quotaReadsOf(L2_TOKEN)).toHaveLength(0);
  });

  it('applies no quota to an ERC20 whose bridged token is not yet deployed on the destination', async () => {
    mockReads({ available: 0n, bridged: zeroAddress });

    await expect(isClaimRefusedByQuota(erc20Claim({ chainId: 21, addr: L2_TOKEN }))).resolves.toBe(false);
    expect(readContract).toHaveBeenCalledOnce();
  });

  it('does not count the processing fee against an ERC20 quota', async () => {
    mockReads({ available: 100n });

    await expect(isClaimRefusedByQuota(erc20Claim({ chainId: 1, addr: L1_USDC }, 5n))).resolves.toBe(false);
  });

  it('meters the amount the message carries, which a transfer fee may have made smaller than entered', async () => {
    mockReads({ available: 99n, bridged: L1_BRIDGED });
    // 100 entered on the canonical chain; the source vault received, and sent, 98
    const tx = erc20Claim({ chainId: 21, addr: L2_TOKEN });
    tx.message = { ...tx.message!, data: mockErc20InvocationData({ chainId: 21, addr: L2_TOKEN, amount: 98n }) };

    await expect(isClaimRefusedByQuota(tx)).resolves.toBe(false);
  });

  it('leaves an Ether claim whose value plus fee does not fit to the contract simulation', async () => {
    // Bridge.processMessage debits value plus fee only once the message call succeeds; a recipient
    // contract that cannot accept the value yet leaves the message RETRIABLE for the fee alone
    mockReads({ available: 100n });

    await expect(isClaimRefusedByQuota(ethClaim(5n))).resolves.toBe(false);
    expect(readContract).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({ address: QUOTA_MANAGER, chainId: 1, args: [zeroAddress, 0n] }),
    );
  });

  it('blocks an Ether claim whose fee alone does not fit, as processMessage debits it either way', async () => {
    mockReads({ available: 4n });
    await expect(isClaimRefusedByQuota(ethClaim(5n))).resolves.toBe(true);

    mockReads({ available: 5n });
    await expect(isClaimRefusedByQuota(ethClaim(5n))).resolves.toBe(false);
  });

  it('counts the fee of an Ether claim that delivers nothing', async () => {
    mockReads({ available: 4n });

    await expect(isClaimRefusedByQuota(ethClaim(5n, {}, 0n))).resolves.toBe(true);
  });

  it('counts only the value when retrying, as Bridge.retryMessage debits no fee', async () => {
    mockReads({ available: 100n });
    await expect(isClaimRefusedByQuota(ethClaim(5n, { msgStatus: MessageStatus.RETRIABLE }))).resolves.toBe(false);
    await expect(isClaimRefusedByQuota(ethClaim(5n, { status: MessageStatus.RETRIABLE }))).resolves.toBe(false);

    mockReads({ available: 99n });
    await expect(isClaimRefusedByQuota(ethClaim(5n, { msgStatus: MessageStatus.RETRIABLE }))).resolves.toBe(true);

    // A retry of a message that delivers nothing is charged nothing
    mockReads({ available: 4n });
    await expect(isClaimRefusedByQuota(ethClaim(5n, { msgStatus: MessageStatus.RETRIABLE }, 0n))).resolves.toBe(false);
  });

  it('reads no quota for a claim charged nothing, which always fits', async () => {
    mockReads({ available: 0n });

    // A first Ether claim with no fee: only the value can be debited, and simulation checks that
    await expect(getClaimQuotaVerdict(ethClaim(0n))).resolves.toBe(ClaimQuotaVerdict.ALLOWED);
    expect(readContract).not.toHaveBeenCalled();
  });

  it('leaves a final retry to the contract simulation, which can still end the message for recall', async () => {
    // retryMessage with _isLastAttempt marks a message whose delivery fails FAILED when recall is
    // enabled, debiting nothing, so the owner can recall it on the source chain
    mockReads({ available: 99n, bridged: L1_BRIDGED });
    const retry = { ...erc20Claim({ chainId: 21, addr: L2_TOKEN }), msgStatus: MessageStatus.RETRIABLE };

    await expect(isClaimRefusedByQuota(retry, { lastAttempt: true })).resolves.toBe(false);
    expect(readContract).not.toHaveBeenCalled();

    // An ordinary retry can only revert, so the quota still stops it
    await expect(isClaimRefusedByQuota(retry)).resolves.toBe(true);
  });

  describe('after the contract refused a claim for the quota', () => {
    // Bridge debits only Ether: value plus fee for a first claim that delivers, the value for a retry
    it('tells a first Ether claim above the maximum from one a refill will deliver', async () => {
      // The reviewer's case: 100 wei and a 5 wei fee against a full quota of 99
      mockReads({ quota: 99n, available: 99n });
      await expect(isOutOfQuotaAboveMax(ethClaim(5n))).resolves.toBe(true);

      mockReads({ quota: 105n, available: 99n });
      await expect(isOutOfQuotaAboveMax(ethClaim(5n))).resolves.toBe(false);
    });

    it('counts only the value of a retry', async () => {
      mockReads({ quota: 100n, available: 0n });
      await expect(isOutOfQuotaAboveMax(ethClaim(5n, { msgStatus: MessageStatus.RETRIABLE }))).resolves.toBe(false);

      mockReads({ quota: 99n, available: 0n });
      await expect(isOutOfQuotaAboveMax(ethClaim(5n, { msgStatus: MessageStatus.RETRIABLE }))).resolves.toBe(true);
    });

    it('reads the Ether quota for an ERC20 message, whose token quota never reverts the claim', async () => {
      mockReads({ quota: 4n, available: 0n });
      await expect(isOutOfQuotaAboveMax(erc20Claim({ chainId: 1, addr: L1_USDC }, 5n))).resolves.toBe(true);
      expect(readContract).toHaveBeenCalledWith(
        expect.anything(),
        expect.objectContaining({ functionName: 'tokenQuota', args: [zeroAddress] }),
      );

      mockReads({ quota: 5n, available: 0n });
      await expect(isOutOfQuotaAboveMax(erc20Claim({ chainId: 1, addr: L1_USDC }, 5n))).resolves.toBe(false);
    });

    it('finds nothing above the maximum where Ether is not rate-limited or the route has no quota manager', async () => {
      mockReads({ quota: 0n, available: 0n });
      await expect(isOutOfQuotaAboveMax(ethClaim(5n))).resolves.toBe(false);

      vi.mocked(readContract).mockClear();
      await expect(isOutOfQuotaAboveMax(ethClaim(5n, { srcChainId: 1n, destChainId: 21n }))).resolves.toBe(false);
      expect(readContract).not.toHaveBeenCalled();
    });
  });

  describe('the verdict before sending', () => {
    // The reviewer's case: 100 units, a zero gas limit, and a cap of 99 on the destination's
    // bridged token, which no refill ever lifts
    const firstClaim = () => erc20Claim({ chainId: 21, addr: L2_TOKEN });

    it('warns of a first ERC20 claim above the maximum, which the owner may take toward recall', async () => {
      // The vault's quota refusal fails only the delivery: the message becomes RETRIABLE without
      // debiting the token's quota, and a final retry then marks it FAILED for recall
      mockReads({ quota: 99n, available: 99n, bridged: L1_BRIDGED });

      await expect(getClaimQuotaVerdict(firstClaim())).resolves.toBe(ClaimQuotaVerdict.ABOVE_MAX);
      // Nor does it explain a failed claim: that shortfall never fails the transaction, and no
      // refill would lift it
      await expect(isClaimRefusedByQuota(firstClaim())).resolves.toBe(false);
    });

    it('refuses a first ERC20 claim the quota will cover once it refills', async () => {
      mockReads({ quota: 1_000n, available: 99n, bridged: L1_BRIDGED });

      await expect(getClaimQuotaVerdict(firstClaim())).resolves.toBe(ClaimQuotaVerdict.REFUSED);
    });

    it('refuses an ordinary retry above the maximum, which can only revert, as no refill lifts it', async () => {
      mockReads({ quota: 99n, available: 99n, bridged: L1_BRIDGED });
      const retry = { ...firstClaim(), msgStatus: MessageStatus.RETRIABLE };

      await expect(getClaimQuotaVerdict(retry)).resolves.toBe(ClaimQuotaVerdict.REFUSED_ABOVE_MAX);
      // Nor does it explain a failed final retry as a wait for the quota
      await expect(isClaimRefusedByQuota(retry)).resolves.toBe(false);
    });

    it('refuses a first Ether claim whose fee is above the maximum, as every outcome debits it', async () => {
      mockReads({ quota: 4n, available: 4n });

      await expect(getClaimQuotaVerdict(ethClaim(5n))).resolves.toBe(ClaimQuotaVerdict.REFUSED_ABOVE_MAX);
    });

    it('refuses a retry up to the maximum as one that waits for the refill', async () => {
      mockReads({ quota: 100n, available: 99n, bridged: L1_BRIDGED });
      const retry = { ...firstClaim(), msgStatus: MessageStatus.RETRIABLE };

      await expect(getClaimQuotaVerdict(retry)).resolves.toBe(ClaimQuotaVerdict.REFUSED);
      await expect(isClaimRefusedByQuota(retry)).resolves.toBe(true);
    });

    it('allows what fits, and a final retry without reading', async () => {
      mockReads({ quota: 1_000n, available: 100n, bridged: L1_BRIDGED });
      await expect(getClaimQuotaVerdict(firstClaim())).resolves.toBe(ClaimQuotaVerdict.ALLOWED);

      vi.mocked(readContract).mockClear();
      await expect(
        getClaimQuotaVerdict({ ...firstClaim(), msgStatus: MessageStatus.RETRIABLE }, { lastAttempt: true }),
      ).resolves.toBe(ClaimQuotaVerdict.ALLOWED);
      expect(readContract).not.toHaveBeenCalled();
    });
  });

  describe('a check that never answers', () => {
    beforeEach(() => vi.useFakeTimers());
    afterEach(() => vi.useRealTimers());

    const stall = (stalled: string, { available = 1_000n, bridged = L1_BRIDGED } = {}) =>
      vi.mocked(readContract).mockImplementation((async (
        _config: unknown,
        { functionName }: { functionName: string },
      ) => {
        if (functionName === stalled) return new Promise(() => {});
        if (functionName === 'tokenQuota') return [0, 1_000n, 0n];
        if (functionName === 'availableQuota') return available;
        if (functionName === 'canonicalToBridged') return bridged;
        throw new Error(`unexpected read: ${functionName}`);
      }) as never);

    it('gives up a stalled quota read at the deadline', async () => {
      // availableQuota answers at once; the maximum it is checked against never arrives
      stall('tokenQuota');

      const check = isClaimRefusedByQuota(ethClaim(1n, {}, 1n));
      const outcome = expect(check).rejects.toBeInstanceOf(QuotaReadTimeoutError);
      await vi.advanceTimersByTimeAsync(QUOTA_READ_TIMEOUT_MS);

      await outcome;
    });

    it('gives up a stalled read of the maximum after a quota refusal at the same deadline', async () => {
      stall('tokenQuota');

      const check = isOutOfQuotaAboveMax(ethClaim(5n));
      const outcome = expect(check).rejects.toBeInstanceOf(QuotaReadTimeoutError);
      await vi.advanceTimersByTimeAsync(QUOTA_READ_TIMEOUT_MS);

      await outcome;
    });

    it('gives up a stalled resolution of the destination token at the same deadline', async () => {
      stall('canonicalToBridged');

      const check = isClaimRefusedByQuota(erc20Claim({ chainId: 21, addr: L2_TOKEN }));
      const outcome = expect(check).rejects.toBeInstanceOf(QuotaReadTimeoutError);
      await vi.advanceTimersByTimeAsync(QUOTA_READ_TIMEOUT_MS);

      await outcome;
      expect(quotaReadsOf(L1_BRIDGED)).toHaveLength(0);
    });

    it('answers normally before the deadline, leaving nothing scheduled', async () => {
      stall('none', { available: 99n });

      await expect(isClaimRefusedByQuota(erc20Claim({ chainId: 21, addr: L2_TOKEN }))).resolves.toBe(true);
      expect(vi.getTimerCount()).toBe(0);
    });
  });

  it('treats a zero quota as unlimited', async () => {
    mockReads({ quota: 0n, available: 2n ** 256n - 1n });

    await expect(isClaimRefusedByQuota(ethClaim(5n))).resolves.toBe(false);
  });

  it('reads nothing on a route without a quota manager', async () => {
    await expect(isClaimRefusedByQuota(ethClaim(5n, { srcChainId: 1n, destChainId: 21n }))).resolves.toBe(false);
    expect(readContract).not.toHaveBeenCalled();
  });

  it('reads nothing on a route whose quota manager is the zero address or empty', async () => {
    for (const destChainId of [5n, 6n]) {
      await expect(isClaimRefusedByQuota(ethClaim(5n, { destChainId }))).resolves.toBe(false);
      await expect(
        isClaimRefusedByQuota({ ...erc20Claim({ chainId: 21, addr: L2_TOKEN }), destChainId }),
      ).resolves.toBe(false);
    }
    expect(readContract).not.toHaveBeenCalled();
  });

  it('applies no quota to NFTs', async () => {
    await expect(isClaimRefusedByQuota(bridgeTx({ tokenType: TokenType.ERC721 }))).resolves.toBe(false);
    expect(readContract).not.toHaveBeenCalled();
  });

  it('checks nothing for an ERC20 claim without its message, which cannot be claimed', async () => {
    await expect(isClaimRefusedByQuota(bridgeTx({ message: undefined }))).resolves.toBe(false);
    expect(readContract).not.toHaveBeenCalled();
  });
});

describe('getQuotaStatus', () => {
  // X = 40 available now, Y = 100 once fully refilled
  const limits = { available: 40n, max: 100n, exactAmount: true };
  const erc20 = { tokenType: TokenType.ERC20, fee: 0n, gasLimitZero: false, limits };
  const eth = { ...erc20, tokenType: TokenType.ETH, fee: 5n };

  it.each([
    [0n, QuotaStatus.OK],
    [39n, QuotaStatus.OK],
    // consumeQuota reverts only when the available quota is below the amount
    [40n, QuotaStatus.OK],
    [41n, QuotaStatus.EXCEEDS_AVAILABLE],
    // Claimable once the quota has fully refilled
    [100n, QuotaStatus.EXCEEDS_AVAILABLE],
    [101n, QuotaStatus.EXCEEDS_MAX],
  ])('classifies an amount of %s against X=40, Y=100 as %s', (amount, expected) => {
    expect(getQuotaStatus({ ...erc20, amount })).toBe(expected);
  });

  it('reports OK when no quota applies', () => {
    expect(getQuotaStatus({ ...erc20, amount: 10n ** 30n, limits: null })).toBe(QuotaStatus.OK);
  });

  it('counts the processing fee against the Ether quota, as Bridge.processMessage does', () => {
    expect(getQuotaStatus({ ...eth, amount: 35n })).toBe(QuotaStatus.OK);
    expect(getQuotaStatus({ ...eth, amount: 36n })).toBe(QuotaStatus.EXCEEDS_AVAILABLE);
    expect(getQuotaStatus({ ...eth, amount: 95n })).toBe(QuotaStatus.EXCEEDS_AVAILABLE);
    expect(getQuotaStatus({ ...eth, amount: 96n })).toBe(QuotaStatus.EXCEEDS_MAX);
  });

  it('ignores the fee of a zero gas limit message, which carries none', () => {
    expect(getQuotaStatus({ ...eth, gasLimitZero: true, amount: 100n })).toBe(QuotaStatus.EXCEEDS_AVAILABLE);
  });

  it('warns, rather than refuses, above the maximum when a transfer fee could lower the amount metered', () => {
    // The source vault holds a canonical token and sends what it received, not what was asked for
    const metersReceived = { ...erc20, limits: { ...limits, exactAmount: false } };
    expect(getQuotaStatus({ ...metersReceived, amount: 101n })).toBe(QuotaStatus.MAY_EXCEED_MAX);
    expect(getQuotaStatus({ ...metersReceived, amount: 100n })).toBe(QuotaStatus.EXCEEDS_AVAILABLE);
    expect(getQuotaStatus({ ...metersReceived, amount: 40n })).toBe(QuotaStatus.OK);
  });

  it('does not count the processing fee against an ERC20 quota', () => {
    expect(getQuotaStatus({ ...erc20, fee: 5n, amount: 100n })).toBe(QuotaStatus.EXCEEDS_AVAILABLE);
  });
});

describe('isQuotaWarningWorse', () => {
  const { OK, EXCEEDS_AVAILABLE, MAY_EXCEED_MAX, EXCEEDS_MAX } = QuotaStatus;

  it('treats a warning as worse only when it is new or more severe than the one shown', () => {
    expect(isQuotaWarningWorse(EXCEEDS_AVAILABLE, OK)).toBe(true);
    expect(isQuotaWarningWorse(MAY_EXCEED_MAX, EXCEEDS_AVAILABLE)).toBe(true);
    expect(isQuotaWarningWorse(EXCEEDS_MAX, MAY_EXCEED_MAX)).toBe(true);

    expect(isQuotaWarningWorse(OK, OK)).toBe(false);
    expect(isQuotaWarningWorse(EXCEEDS_AVAILABLE, EXCEEDS_AVAILABLE)).toBe(false);
    expect(isQuotaWarningWorse(EXCEEDS_AVAILABLE, MAY_EXCEED_MAX)).toBe(false);
    expect(isQuotaWarningWorse(OK, EXCEEDS_AVAILABLE)).toBe(false);
  });
});

describe('getMaxAmountWithinQuota', () => {
  const limits = { available: 40n, max: 100n, exactAmount: true };

  it('is the maximum quota for an ERC20', () => {
    expect(getMaxAmountWithinQuota({ tokenType: TokenType.ERC20, fee: 5n, gasLimitZero: false, limits })).toBe(100n);
  });

  it('leaves room for the processing fee for Ether', () => {
    expect(getMaxAmountWithinQuota({ tokenType: TokenType.ETH, fee: 5n, gasLimitZero: false, limits })).toBe(95n);
    expect(getMaxAmountWithinQuota({ tokenType: TokenType.ETH, fee: 5n, gasLimitZero: true, limits })).toBe(100n);
  });

  it('never goes below zero', () => {
    expect(getMaxAmountWithinQuota({ tokenType: TokenType.ETH, fee: 500n, gasLimitZero: false, limits })).toBe(0n);
  });

  it('is null when no quota applies', () => {
    expect(getMaxAmountWithinQuota({ tokenType: TokenType.ERC20, fee: 0n, gasLimitZero: false, limits: null })).toBe(
      null,
    );
  });
});

describe('getQuotaLimits', () => {
  const QUOTA_MANAGER = '0x1000010000000000000000000000000000000006';
  const L1_USDC = '0xA0b86991c6218b36c1d19d4a2e9eb0ce3606eb48';
  const L2_TOKEN = '0x0000000000000000000000000000000000000b0b';
  const L1_BRIDGED = '0x0000000000000000000000000000000000000b1d';

  const eth = { type: TokenType.ETH, symbol: 'ETH', name: 'Ether', decimals: 18, addresses: {} } as Token;
  const usdc = {
    type: TokenType.ERC20,
    symbol: 'USDC',
    name: 'USD Coin',
    decimals: 6,
    addresses: { 1: L1_USDC, 21: L2_TOKEN },
  } as Token;

  // A withdrawal: sent from chain 21, claimed on chain 1, whose route has a quota manager
  const withdrawal = { srcChainId: 21, destChainId: 1 };

  const mockQuota = (quota: bigint, available: bigint) =>
    vi
      .mocked(readContract)
      .mockImplementation((async (_config: unknown, { functionName }: { functionName: string }) =>
        functionName === 'tokenQuota' ? [0, quota, 0n] : available) as never);

  beforeEach(() => {
    vi.mocked(readContract).mockReset();
    vi.mocked(getTokenAddresses).mockReset();
  });

  it('reads the maximum from the bytes QuotaManager returns, decoded through the ABI the UI ships', async () => {
    // tokenQuota is the public getter of `struct Quota { uint48 updatedAt; uint104 quota; uint104 available; }`.
    // Each field holds a different value, so a reordered or reshaped ABI reads the wrong one, and a
    // decoding into an object rather than a tuple throws
    const returned: Record<string, `0x${string}`> = {
      tokenQuota: encodeAbiParameters(parseAbiParameters('uint48, uint104, uint104'), [1_700_000_000, 100n, 7n]),
      availableQuota: encodeAbiParameters(parseAbiParameters('uint256'), [40n]),
    };
    vi.mocked(readContract).mockImplementation((async (
      _config: unknown,
      { abi, functionName }: { abi: Abi; functionName: string },
    ) => decodeFunctionResult({ abi, functionName, data: returned[functionName] })) as never);

    await expect(getQuotaLimits({ token: eth, ...withdrawal })).resolves.toEqual({
      available: 40n,
      max: 100n,
      exactAmount: true,
    });
  });

  it('reads the Ether quota under the zero address on the destination chain', async () => {
    mockQuota(100n, 40n);

    await expect(getQuotaLimits({ token: eth, ...withdrawal })).resolves.toEqual({
      available: 40n,
      max: 100n,
      exactAmount: true,
    });
    for (const functionName of ['tokenQuota', 'availableQuota']) {
      expect(readContract).toHaveBeenCalledWith(
        expect.anything(),
        expect.objectContaining({ address: QUOTA_MANAGER, chainId: 1, functionName }),
      );
    }
    expect(readContract).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({ functionName: 'availableQuota', args: [zeroAddress, 0n] }),
    );
    expect(getTokenAddresses).not.toHaveBeenCalled();
  });

  it('reads an ERC20 quota under its canonical address when the destination is its canonical chain', async () => {
    vi.mocked(getTokenAddresses).mockResolvedValue({
      canonical: { chainId: 1, address: L1_USDC },
      bridged: { chainId: 21, address: L2_TOKEN },
    });
    mockQuota(100n, 40n);

    await expect(getQuotaLimits({ token: usdc, ...withdrawal })).resolves.toEqual({
      available: 40n,
      max: 100n,
      exactAmount: true,
    });
    expect(readContract).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({ functionName: 'tokenQuota', args: [L1_USDC] }),
    );
  });

  it('reads an ERC20 quota under the bridged token the vault mints on the destination', async () => {
    vi.mocked(getTokenAddresses).mockResolvedValue({
      canonical: { chainId: 21, address: L2_TOKEN },
      bridged: { chainId: 1, address: L1_BRIDGED },
    });
    mockQuota(100n, 40n);

    // The source chain is canonical, so its vault sends what it received after any transfer fee
    await expect(getQuotaLimits({ token: usdc, ...withdrawal })).resolves.toEqual({
      available: 40n,
      max: 100n,
      exactAmount: false,
    });
    expect(readContract).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({ functionName: 'tokenQuota', args: [L1_BRIDGED] }),
    );
  });

  it('applies no quota to a token not yet deployed on the destination', async () => {
    vi.mocked(getTokenAddresses).mockResolvedValue({ canonical: { chainId: 21, address: L2_TOKEN }, bridged: null });

    await expect(getQuotaLimits({ token: usdc, ...withdrawal })).resolves.toBeNull();
    expect(readContract).not.toHaveBeenCalled();
  });

  it('treats a zero quota as unlimited', async () => {
    mockQuota(0n, 2n ** 256n - 1n);

    await expect(getQuotaLimits({ token: eth, ...withdrawal })).resolves.toBeNull();
  });

  it('never reports more available than the maximum', async () => {
    mockQuota(100n, 120n);

    await expect(getQuotaLimits({ token: eth, ...withdrawal })).resolves.toEqual({
      available: 100n,
      max: 100n,
      exactAmount: true,
    });
  });

  it('reads nothing on a route without a quota manager', async () => {
    await expect(getQuotaLimits({ token: usdc, srcChainId: 1, destChainId: 21 })).resolves.toBeNull();
    expect(getTokenAddresses).not.toHaveBeenCalled();
    expect(readContract).not.toHaveBeenCalled();
  });

  it('reads nothing on a route whose quota manager is the zero address or empty', async () => {
    for (const destChainId of [5, 6]) {
      await expect(getQuotaLimits({ token: eth, srcChainId: 21, destChainId })).resolves.toBeNull();
      await expect(getQuotaLimits({ token: usdc, srcChainId: 21, destChainId })).resolves.toBeNull();
    }
    expect(getTokenAddresses).not.toHaveBeenCalled();
    expect(readContract).not.toHaveBeenCalled();
  });

  describe('a lookup that never answers', () => {
    // viem's request timeout ends when the response headers arrive; a body that stalls after
    // them leaves the read pending, and the amount form and Bridge button wait on it
    beforeEach(() => vi.useFakeTimers());
    afterEach(() => vi.useRealTimers());

    it('gives up a stalled quota read at the deadline', async () => {
      vi.mocked(readContract).mockReturnValue(new Promise(() => {}) as never);

      const lookup = getQuotaLimits({ token: eth, ...withdrawal });
      const outcome = expect(lookup).rejects.toBeInstanceOf(QuotaReadTimeoutError);
      await vi.advanceTimersByTimeAsync(QUOTA_READ_TIMEOUT_MS);

      await outcome;
    });

    it('gives up a stalled token resolution at the same deadline', async () => {
      vi.mocked(getTokenAddresses).mockReturnValue(new Promise(() => {}));

      const lookup = getQuotaLimits({ token: usdc, ...withdrawal });
      const outcome = expect(lookup).rejects.toBeInstanceOf(QuotaReadTimeoutError);
      await vi.advanceTimersByTimeAsync(QUOTA_READ_TIMEOUT_MS);

      await outcome;
      expect(readContract).not.toHaveBeenCalled();
    });

    it('leaves no unhandled rejection when a read it gave up on fails later', async () => {
      // Promise.race subscribes to the lookup, so its late failure is handled and dropped. Vitest
      // fails the run on an unhandled rejection
      vi.mocked(readContract).mockImplementation(
        () =>
          new Promise((_, reject) =>
            setTimeout(() => reject(new Error('late RPC failure')), QUOTA_READ_TIMEOUT_MS + 1_000),
          ) as never,
      );
      const unhandled = vi.fn();
      process.on('unhandledRejection', unhandled);

      try {
        const lookup = getQuotaLimits({ token: eth, ...withdrawal });
        const outcome = expect(lookup).rejects.toBeInstanceOf(QuotaReadTimeoutError);
        await vi.advanceTimersByTimeAsync(QUOTA_READ_TIMEOUT_MS);
        await outcome;

        await vi.advanceTimersByTimeAsync(1_000);
        // Unhandled rejections are reported once the microtask queue drains; the fake timers
        // replace only the global setImmediate
        await new Promise((resolve) => realSetImmediate(resolve));
        expect(unhandled).not.toHaveBeenCalled();
      } finally {
        process.off('unhandledRejection', unhandled);
      }
    });

    it('answers normally before the deadline', async () => {
      mockQuota(100n, 40n);

      await expect(getQuotaLimits({ token: eth, ...withdrawal })).resolves.toEqual({
        available: 40n,
        max: 100n,
        exactAmount: true,
      });
      // Nothing is left scheduled to fire after the lookup settled
      expect(vi.getTimerCount()).toBe(0);
    });
  });

  it('applies no quota to NFTs', async () => {
    await expect(getQuotaLimits({ token: { ...usdc, type: TokenType.ERC721 }, ...withdrawal })).resolves.toBeNull();
    expect(readContract).not.toHaveBeenCalled();
  });
});
