import { readContract } from '@wagmi/core';
import { type Address, BaseError, getAddress, UserRejectedRequestError, zeroAddress } from 'viem';

import {
  ClaimQuotaVerdict,
  getClaimQuotaVerdict,
  isClaimRefusedByQuota,
  isOutOfQuotaAboveMax,
  QUOTA_READ_TIMEOUT_MS,
} from '$libs/bridge/checkQuota';
import { type BridgeTransaction, MessageStatus } from '$libs/bridge/types';
import { QuotaReadTimeoutError } from '$libs/error';
import { TokenType } from '$libs/token/types';

import { ALICE } from '../../../tests/mocks/addresses';
import { MOCK_MESSAGE_L2_L1, mockErc20InvocationData } from '../../../tests/mocks/messages';
import { claimWithQuotaGuard, showQuotaToastForClaimError } from './quota';

vi.mock('$libs/bridge/checkQuota', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/bridge/checkQuota')>()),
  isClaimRefusedByQuota: vi.fn(),
  getClaimQuotaVerdict: vi.fn(),
  isOutOfQuotaAboveMax: vi.fn(),
}));
// For the tests that run the real check against mocked destination reads
vi.mock('@wagmi/core');
vi.mock('$libs/wagmi', () => ({ config: {} }));
vi.mock('$libs/token/getTokenAddresses', () => ({ getTokenAddresses: vi.fn() }));
vi.mock('$bridgeConfig', () => ({
  routingContractsMap: {
    1: {
      21: {
        bridgeAddress: '0x1000010000000000000000000000000000000001',
        erc20VaultAddress: '0x1000010000000000000000000000000000000002',
        quotaManagerAddress: '0x1000010000000000000000000000000000000006',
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

describe('claimWithQuotaGuard', () => {
  beforeEach(() => {
    vi.mocked(getClaimQuotaVerdict).mockReset();
  });

  it('shows the quota toast and skips submitting when quota is exhausted', async () => {
    vi.mocked(getClaimQuotaVerdict).mockResolvedValue(ClaimQuotaVerdict.REFUSED);
    const claim = vi.fn();
    const showQuotaReachedToast = vi.fn();
    const setClaiming = vi.fn();

    await claimWithQuotaGuard({
      bridgeTx: bridgeTx(),
      claim,
      setClaiming,
      showQuotaReachedToast,
    });

    expect(setClaiming).toHaveBeenNthCalledWith(1, true);
    expect(setClaiming).toHaveBeenNthCalledWith(2, false);
    expect(showQuotaReachedToast).toHaveBeenCalledOnce();
    expect(claim).not.toHaveBeenCalled();
  });

  it('submits the claim when quota is available', async () => {
    vi.mocked(getClaimQuotaVerdict).mockResolvedValue(ClaimQuotaVerdict.ALLOWED);
    const claim = vi.fn().mockResolvedValue(undefined);
    const showQuotaReachedToast = vi.fn();
    const setClaiming = vi.fn();

    await claimWithQuotaGuard({
      bridgeTx: bridgeTx(),
      claim,
      setClaiming,
      showQuotaReachedToast,
    });

    expect(setClaiming).toHaveBeenCalledOnce();
    expect(setClaiming).toHaveBeenCalledWith(true);
    expect(showQuotaReachedToast).not.toHaveBeenCalled();
    expect(claim).toHaveBeenCalledOnce();
  });

  it('continues to submit when the proactive quota read fails', async () => {
    const quotaError = new Error('quota rpc unavailable');
    vi.mocked(getClaimQuotaVerdict).mockRejectedValue(quotaError);
    const claim = vi.fn().mockResolvedValue(undefined);
    const onQuotaCheckError = vi.fn();

    await claimWithQuotaGuard({
      bridgeTx: bridgeTx(),
      claim,
      setClaiming: vi.fn(),
      showQuotaReachedToast: vi.fn(),
      onQuotaCheckError,
    });

    expect(onQuotaCheckError).toHaveBeenCalledWith(quotaError);
    expect(claim).toHaveBeenCalledOnce();
  });

  describe('above the maximum quota', () => {
    const guardAboveMax = async (options: { aboveMaxAcknowledged?: boolean; offersWarning?: boolean } = {}) => {
      vi.mocked(getClaimQuotaVerdict).mockResolvedValue(ClaimQuotaVerdict.ABOVE_MAX);
      const claim = vi.fn().mockResolvedValue(undefined);
      const setClaiming = vi.fn();
      const showQuotaReachedToast = vi.fn();
      const showQuotaAboveMaxToast = vi.fn();
      await claimWithQuotaGuard({
        bridgeTx: bridgeTx(),
        claim,
        setClaiming,
        showQuotaReachedToast,
        showQuotaAboveMaxToast: options.offersWarning === false ? undefined : showQuotaAboveMaxToast,
        aboveMaxAcknowledged: options.aboveMaxAcknowledged,
      });
      return { claim, setClaiming, showQuotaReachedToast, showQuotaAboveMaxToast };
    };

    it('warns first and sends nothing', async () => {
      const { claim, setClaiming, showQuotaReachedToast, showQuotaAboveMaxToast } = await guardAboveMax();

      expect(showQuotaAboveMaxToast).toHaveBeenCalledOnce();
      expect(showQuotaReachedToast).not.toHaveBeenCalled();
      expect(claim).not.toHaveBeenCalled();
      expect(setClaiming).toHaveBeenLastCalledWith(false);
    });

    it('submits once the user proceeds past the warning', async () => {
      const { claim, showQuotaAboveMaxToast } = await guardAboveMax({ aboveMaxAcknowledged: true });

      expect(showQuotaAboveMaxToast).not.toHaveBeenCalled();
      expect(claim).toHaveBeenCalledOnce();
    });

    it('is refused like any other shortfall by a dialog that offers no warning', async () => {
      const { claim, showQuotaReachedToast } = await guardAboveMax({
        offersWarning: false,
        aboveMaxAcknowledged: true,
      });

      expect(showQuotaReachedToast).toHaveBeenCalledOnce();
      expect(claim).not.toHaveBeenCalled();
    });
  });

  describe('refused above the maximum quota', () => {
    const guardRefusedAboveMax = async (offersExplanation = true) => {
      vi.mocked(getClaimQuotaVerdict).mockResolvedValue(ClaimQuotaVerdict.REFUSED_ABOVE_MAX);
      const claim = vi.fn().mockResolvedValue(undefined);
      const showQuotaReachedToast = vi.fn();
      const showQuotaRefusedAboveMaxToast = vi.fn();
      await claimWithQuotaGuard({
        bridgeTx: bridgeTx(),
        claim,
        setClaiming: vi.fn(),
        showQuotaReachedToast,
        // A warning seen for a first claim never lets a refusal through
        aboveMaxAcknowledged: true,
        showQuotaRefusedAboveMaxToast: offersExplanation ? showQuotaRefusedAboveMaxToast : undefined,
      });
      return { claim, showQuotaReachedToast, showQuotaRefusedAboveMaxToast };
    };

    it('explains that no refill lifts it, rather than asking the user to wait', async () => {
      const { claim, showQuotaReachedToast, showQuotaRefusedAboveMaxToast } = await guardRefusedAboveMax();

      expect(showQuotaRefusedAboveMaxToast).toHaveBeenCalledOnce();
      expect(showQuotaReachedToast).not.toHaveBeenCalled();
      expect(claim).not.toHaveBeenCalled();
    });

    it('is still refused by a dialog that offers no explanation', async () => {
      const { claim, showQuotaReachedToast } = await guardRefusedAboveMax(false);

      expect(showQuotaReachedToast).toHaveBeenCalledOnce();
      expect(claim).not.toHaveBeenCalled();
    });
  });
});

describe('showQuotaToastForClaimError', () => {
  beforeEach(() => {
    vi.mocked(isClaimRefusedByQuota).mockReset();
    vi.mocked(isOutOfQuotaAboveMax).mockReset().mockResolvedValue(false);
  });

  it('surfaces directly decoded quota errors without guessing from the quota', async () => {
    const showQuotaReachedToast = vi.fn();
    const quotaError = { cause: { data: { errorName: 'QM_OUT_OF_QUOTA' } } };

    await expect(showQuotaToastForClaimError(quotaError, bridgeTx(), { showQuotaReachedToast })).resolves.toBe(true);

    expect(showQuotaReachedToast).toHaveBeenCalledOnce();
    expect(isClaimRefusedByQuota).not.toHaveBeenCalled();
  });

  describe('a quota error from the contract', () => {
    const quotaError = { cause: { data: { errorName: 'QM_OUT_OF_QUOTA' } } };
    const explain = async () => {
      const deps = {
        showQuotaReachedToast: vi.fn(),
        onQuotaCheckError: vi.fn(),
        showQuotaRefusedAboveMaxToast: vi.fn(),
        showQuotaExceededToast: vi.fn(),
      };
      await expect(showQuotaToastForClaimError(quotaError, bridgeTx(), deps)).resolves.toBe(true);
      return deps;
    };

    it('says no refill delivers a claim above the maximum', async () => {
      vi.mocked(isOutOfQuotaAboveMax).mockResolvedValue(true);

      const { showQuotaRefusedAboveMaxToast, showQuotaReachedToast } = await explain();

      expect(showQuotaRefusedAboveMaxToast).toHaveBeenCalledOnce();
      expect(showQuotaReachedToast).not.toHaveBeenCalled();
    });

    it('asks the user to wait only for a claim within the maximum', async () => {
      const { showQuotaReachedToast, showQuotaRefusedAboveMaxToast, showQuotaExceededToast } = await explain();

      expect(showQuotaReachedToast).toHaveBeenCalledOnce();
      expect(showQuotaRefusedAboveMaxToast).not.toHaveBeenCalled();
      expect(showQuotaExceededToast).not.toHaveBeenCalled();
    });

    it('promises no refill when the maximum cannot be read', async () => {
      const readError = new QuotaReadTimeoutError('slow');
      vi.mocked(isOutOfQuotaAboveMax).mockRejectedValue(readError);

      const { showQuotaExceededToast, showQuotaReachedToast, onQuotaCheckError } = await explain();

      expect(showQuotaExceededToast).toHaveBeenCalledOnce();
      expect(showQuotaReachedToast).not.toHaveBeenCalled();
      expect(onQuotaCheckError).toHaveBeenCalledWith(readError);
    });
  });

  it('surfaces wrapped retry failures when quota is currently exhausted', async () => {
    vi.mocked(isClaimRefusedByQuota).mockResolvedValue(true);
    const showQuotaReachedToast = vi.fn();
    const retryError = { cause: { data: { errorName: 'B_RETRY_FAILED' } } };

    await expect(showQuotaToastForClaimError(retryError, bridgeTx(), { showQuotaReachedToast })).resolves.toBe(true);

    expect(showQuotaReachedToast).toHaveBeenCalledOnce();
  });

  it('never reports a wallet rejection as a quota failure', async () => {
    // A final retry the quota cannot deliver, turned down at the wallet: the rejection is the answer
    vi.mocked(isClaimRefusedByQuota).mockResolvedValue(true);
    const showQuotaReachedToast = vi.fn();
    const rejection = new UserRejectedRequestError(new Error('rejected'));

    await expect(showQuotaToastForClaimError(rejection, bridgeTx(), { showQuotaReachedToast })).resolves.toBe(false);
    await expect(
      showQuotaToastForClaimError(new BaseError('wrapped', { cause: rejection }), bridgeTx(), {
        showQuotaReachedToast,
      }),
    ).resolves.toBe(false);

    expect(showQuotaReachedToast).not.toHaveBeenCalled();
    expect(isClaimRefusedByQuota).not.toHaveBeenCalled();
  });

  it('does not explain a failed final retry from the quota as it stands now', async () => {
    // A final retry is sent whatever the quota holds, so a read now says nothing about the failure
    vi.mocked(isClaimRefusedByQuota).mockResolvedValue(true);
    const showQuotaReachedToast = vi.fn();
    const final = { lastAttempt: true };

    await expect(
      showQuotaToastForClaimError(new Error('insufficient funds'), bridgeTx(), { showQuotaReachedToast }, final),
    ).resolves.toBe(false);
    expect(isClaimRefusedByQuota).not.toHaveBeenCalled();
    expect(showQuotaReachedToast).not.toHaveBeenCalled();

    // The contract's verdict that the delivery failed again, recall being disabled, is still
    // explained by the quota as it stands
    const retryFailed = { cause: { data: { errorName: 'B_RETRY_FAILED' } } };
    await expect(showQuotaToastForClaimError(retryFailed, bridgeTx(), { showQuotaReachedToast }, final)).resolves.toBe(
      true,
    );
    expect(isClaimRefusedByQuota).toHaveBeenCalledOnce();
    showQuotaReachedToast.mockClear();

    // What the simulation itself put down to the quota still says so
    const quotaError = { cause: { data: { errorName: 'QM_OUT_OF_QUOTA' } } };
    await expect(showQuotaToastForClaimError(quotaError, bridgeTx(), { showQuotaReachedToast }, final)).resolves.toBe(
      true,
    );
    expect(showQuotaReachedToast).toHaveBeenCalledOnce();
  });

  it('returns false for non-quota errors when quota is available', async () => {
    vi.mocked(isClaimRefusedByQuota).mockResolvedValue(false);
    const showQuotaReachedToast = vi.fn();

    await expect(
      showQuotaToastForClaimError(new Error('different error'), bridgeTx(), { showQuotaReachedToast }),
    ).resolves.toBe(false);

    expect(showQuotaReachedToast).not.toHaveBeenCalled();
  });
});

describe('claimWithQuotaGuard against the destination quota', () => {
  const L1_ERC20_VAULT = '0x1000010000000000000000000000000000000002';
  const L2_TOKEN = getAddress('0x0000000000000000000000000000000000000b0b');
  const L1_BRIDGED = getAddress('0x0000000000000000000000000000000000000b1d');

  // The quota available on chain 1 for each key; every quota here is configured at 1000
  const mockDestination = (available: Record<Address, bigint>, bridged: Address = zeroAddress, max = 1_000n) =>
    vi.mocked(readContract).mockImplementation((async (
      _config: unknown,
      { functionName, args }: { functionName: string; args: readonly unknown[] },
    ) => {
      if (functionName === 'tokenQuota') return [0, max, 0n];
      if (functionName === 'availableQuota') return available[args[0] as Address] ?? 1_000n;
      if (functionName === 'canonicalToBridged') return bridged;
      throw new Error(`unexpected read: ${functionName}`);
    }) as never);

  // A withdrawal of 100 wei with a 5 wei processing fee
  const ethTx = (overrides: Partial<BridgeTransaction> = {}) =>
    bridgeTx({
      tokenType: TokenType.ETH,
      symbol: 'ETH',
      canonicalTokenAddress: undefined,
      processingFee: 5n,
      message: { ...MOCK_MESSAGE_L2_L1, value: 100n, fee: 5n, gasLimit: 1_000_000 },
      ...overrides,
    });

  const guard = async (tx: BridgeTransaction, lastAttempt?: boolean, aboveMaxAcknowledged?: boolean) => {
    const claim = vi.fn().mockResolvedValue(undefined);
    const showQuotaReachedToast = vi.fn();
    const showQuotaAboveMaxToast = vi.fn();
    const showQuotaRefusedAboveMaxToast = vi.fn();
    await claimWithQuotaGuard({
      bridgeTx: tx,
      claim,
      setClaiming: vi.fn(),
      showQuotaReachedToast,
      lastAttempt,
      showQuotaAboveMaxToast,
      aboveMaxAcknowledged,
      showQuotaRefusedAboveMaxToast,
    });
    return { claim, showQuotaReachedToast, showQuotaAboveMaxToast, showQuotaRefusedAboveMaxToast };
  };

  // A withdrawal of 100 units of a token canonical on chain 21, minted on chain 1 as L1_BRIDGED
  const erc20Tx = (overrides: Partial<BridgeTransaction> = {}) =>
    bridgeTx({
      canonicalTokenAddress: L2_TOKEN,
      message: {
        ...MOCK_MESSAGE_L2_L1,
        to: L1_ERC20_VAULT,
        data: mockErc20InvocationData({ chainId: 21, addr: L2_TOKEN, amount: 100n }),
      },
      ...overrides,
    });

  beforeEach(async () => {
    const actual = await vi.importActual<typeof import('$libs/bridge/checkQuota')>('$libs/bridge/checkQuota');
    vi.mocked(isClaimRefusedByQuota).mockReset().mockImplementation(actual.isClaimRefusedByQuota);
    vi.mocked(getClaimQuotaVerdict).mockReset().mockImplementation(actual.getClaimQuotaVerdict);
    vi.mocked(isOutOfQuotaAboveMax).mockReset().mockImplementation(actual.isOutOfQuotaAboveMax);
    vi.mocked(readContract).mockReset();
  });

  it('leaves an Ether claim whose value plus fee does not fit to the contract simulation', async () => {
    // A recipient contract that cannot accept the value yet leaves the message RETRIABLE, debiting
    // only the fee; when the value would be delivered, the simulation reverts with QM_OUT_OF_QUOTA
    mockDestination({ [zeroAddress]: 100n });

    const { claim, showQuotaReachedToast } = await guard(ethTx());

    expect(showQuotaReachedToast).not.toHaveBeenCalled();
    expect(claim).toHaveBeenCalledOnce();
  });

  it('lets a first Ether claim above the maximum reach simulation, then says no refill delivers it', async () => {
    // The reviewer's case: 100 wei and a 5 wei fee against a full quota of 99. The fee fits, and a
    // recipient that cannot take the value would leave the message RETRIABLE, so it is sent
    mockDestination({ [zeroAddress]: 99n }, zeroAddress, 99n);

    const { claim } = await guard(ethTx());
    expect(claim).toHaveBeenCalledOnce();

    // Delivered, it would debit 105: the simulation refuses it
    const showQuotaReachedToast = vi.fn();
    const showQuotaRefusedAboveMaxToast = vi.fn();
    const quotaError = { cause: { data: { errorName: 'QM_OUT_OF_QUOTA' } } };
    await expect(
      showQuotaToastForClaimError(quotaError, ethTx(), { showQuotaReachedToast, showQuotaRefusedAboveMaxToast }),
    ).resolves.toBe(true);
    expect(showQuotaRefusedAboveMaxToast).toHaveBeenCalledOnce();
    expect(showQuotaReachedToast).not.toHaveBeenCalled();
  });

  it('stops an Ether claim whose fee alone does not fit', async () => {
    mockDestination({ [zeroAddress]: 4n });

    const { claim, showQuotaReachedToast } = await guard(ethTx());

    expect(showQuotaReachedToast).toHaveBeenCalledOnce();
    expect(claim).not.toHaveBeenCalled();
  });

  it('lets a retry through when only the fee does not fit, since retryMessage debits the value alone', async () => {
    mockDestination({ [zeroAddress]: 104n });

    const { claim, showQuotaReachedToast } = await guard(ethTx({ msgStatus: MessageStatus.RETRIABLE }));

    expect(showQuotaReachedToast).not.toHaveBeenCalled();
    expect(claim).toHaveBeenCalledOnce();
  });

  it('stops an ERC20 claim against the quota of the bridged token the vault mints on the destination', async () => {
    // Plenty is left under the canonical address; the bridged token's quota is what runs out
    mockDestination({ [L2_TOKEN]: 1_000n, [L1_BRIDGED]: 99n }, L1_BRIDGED);

    const { claim, showQuotaReachedToast } = await guard(erc20Tx());

    expect(showQuotaReachedToast).toHaveBeenCalledOnce();
    expect(claim).not.toHaveBeenCalled();
  });

  it('warns of a first ERC20 claim above the maximum, then lets the owner proceed toward recall', async () => {
    // 100 units with a zero gas limit, which only the owner can process, against a cap of 99
    mockDestination({ [L1_BRIDGED]: 99n }, L1_BRIDGED, 99n);
    const tx = erc20Tx({ message: { ...erc20Tx().message!, fee: 0n, gasLimit: 0 } });

    const first = await guard(tx);
    expect(first.showQuotaAboveMaxToast).toHaveBeenCalledOnce();
    expect(first.claim).not.toHaveBeenCalled();

    const proceeding = await guard(tx, false, true);
    expect(proceeding.showQuotaReachedToast).not.toHaveBeenCalled();
    expect(proceeding.claim).toHaveBeenCalledOnce();
  });

  it('does not put a failed claim above the maximum down to a quota that will refill', async () => {
    // The vault's shortfall never fails the claim transaction, so a failure has another cause,
    // and waiting for the quota would not help
    mockDestination({ [L1_BRIDGED]: 99n }, L1_BRIDGED, 99n);
    const tx = erc20Tx({ message: { ...erc20Tx().message!, fee: 0n, gasLimit: 0 } });
    const showQuotaReachedToast = vi.fn();

    await expect(
      showQuotaToastForClaimError(new Error('insufficient funds for gas'), tx, { showQuotaReachedToast }),
    ).resolves.toBe(false);
    expect(showQuotaReachedToast).not.toHaveBeenCalled();
  });

  it('keeps a first ERC20 claim the quota will cover once refilled waiting, warned or not', async () => {
    mockDestination({ [L1_BRIDGED]: 99n }, L1_BRIDGED, 1_000n);

    const { claim, showQuotaReachedToast, showQuotaAboveMaxToast } = await guard(erc20Tx(), false, true);

    expect(showQuotaReachedToast).toHaveBeenCalledOnce();
    expect(showQuotaAboveMaxToast).not.toHaveBeenCalled();
    expect(claim).not.toHaveBeenCalled();
  });

  it('lets a final retry reach the contract simulation when the quota cannot deliver', async () => {
    // With recall enabled the final retry marks the message FAILED, so it can be recalled
    mockDestination({ [L1_BRIDGED]: 99n }, L1_BRIDGED);
    const retry = erc20Tx({ msgStatus: MessageStatus.RETRIABLE });

    const final = await guard(retry, true);
    expect(final.showQuotaReachedToast).not.toHaveBeenCalled();
    expect(final.claim).toHaveBeenCalledOnce();

    const ordinary = await guard(retry);
    expect(ordinary.showQuotaReachedToast).toHaveBeenCalledOnce();
    expect(ordinary.claim).not.toHaveBeenCalled();
  });

  it('points an ordinary retry above the maximum to the final retry, and never puts a failed one down to a refill', async () => {
    // Where a first claim above the maximum, once warned, leaves the message
    mockDestination({ [L1_BRIDGED]: 99n }, L1_BRIDGED, 99n);
    const retry = erc20Tx({ msgStatus: MessageStatus.RETRIABLE });

    const ordinary = await guard(retry);
    expect(ordinary.showQuotaRefusedAboveMaxToast).toHaveBeenCalledOnce();
    expect(ordinary.showQuotaReachedToast).not.toHaveBeenCalled();
    expect(ordinary.claim).not.toHaveBeenCalled();

    const final = await guard(retry, true);
    expect(final.claim).toHaveBeenCalledOnce();
    // With recall disabled the final retry reverts, which no refill would change
    const showQuotaReachedToast = vi.fn();
    const retryFailed = { cause: { data: { errorName: 'B_RETRY_FAILED' } } };
    await expect(showQuotaToastForClaimError(retryFailed, retry, { showQuotaReachedToast })).resolves.toBe(false);
    expect(showQuotaReachedToast).not.toHaveBeenCalled();
  });

  describe('when the destination never answers', () => {
    beforeEach(() => vi.useFakeTimers());
    afterEach(() => vi.useRealTimers());

    it('gives up the check at the deadline and submits the claim', async () => {
      // A claim charged a 1 wei fee: availableQuota answers at once, the maximum never arrives
      vi.mocked(readContract).mockImplementation((async (
        _config: unknown,
        { functionName }: { functionName: string },
      ) => (functionName === 'availableQuota' ? 100n : new Promise(() => {}))) as never);
      const claim = vi.fn().mockResolvedValue(undefined);
      const onQuotaCheckError = vi.fn();

      const guarded = claimWithQuotaGuard({
        bridgeTx: ethTx({ message: { ...MOCK_MESSAGE_L2_L1, value: 1n, fee: 1n, gasLimit: 1_000_000 } }),
        claim,
        setClaiming: vi.fn(),
        showQuotaReachedToast: vi.fn(),
        onQuotaCheckError,
      });
      await vi.advanceTimersByTimeAsync(QUOTA_READ_TIMEOUT_MS - 1);
      expect(claim).not.toHaveBeenCalled();

      await vi.advanceTimersByTimeAsync(1);
      await guarded;

      expect(claim).toHaveBeenCalledOnce();
      expect(onQuotaCheckError.mock.calls[0][0]).toBeInstanceOf(QuotaReadTimeoutError);
    });
  });
});
