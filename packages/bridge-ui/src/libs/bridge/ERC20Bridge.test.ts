/**
 * The ERC20 send path signs as the wallet it was given, on the chain it was given, and
 * builds the vault call from its arguments alone - not from the connector's current
 * account or the bridge form's stores.
 *
 * Which vault entrypoint it calls is the plan's decision: a standing allowance goes through
 * `sendToken`, an EIP-2612 token through `sendTokenWithPermit`, everything else through
 * `sendTokenWithPermit2` - each with the same operation, wallet, chain and value.
 */
import {
  type Abi,
  type Address,
  ContractFunctionExecutionError,
  ContractFunctionRevertedError,
  decodeFunctionData,
  encodeErrorResult,
  encodeEventTopics,
  type Hex,
  InternalRpcError,
  InvalidInputRpcError,
  MethodNotFoundRpcError,
  MethodNotSupportedRpcError,
  ProviderDisconnectedError,
  ResourceUnavailableRpcError,
  UnknownRpcError,
  UserRejectedRequestError,
  type WalletClient,
} from 'viem';
import { vi } from 'vitest';

import { erc20Abi, erc20VaultAbi } from '$abi';
import {
  BatchUnconfirmedError,
  BatchUnmatchedError,
  BatchUnsupportedError,
  InsufficientAllowanceError,
  PermitBridgeError,
  SendERC20Error,
  SendPlanChangedError,
} from '$libs/error';
import { ALICE, BOB, L1_CHAIN_ID, L2_CHAIN_ID } from '$mocks';

const readContract = vi.fn();
const simulateContract = vi.fn();
const writeContract = vi.fn();
vi.mock('@wagmi/core', () => ({
  readContract: (...args: unknown[]) => readContract(...args),
  simulateContract: (...args: unknown[]) => simulateContract(...args),
  writeContract: (...args: unknown[]) => writeContract(...args),
  getBytecode: vi.fn(),
  getPublicClient: vi.fn(),
}));
vi.mock('$libs/wagmi', () => ({ config: {} }));
vi.mock('$bridgeConfig');
vi.mock('viem', async (importOriginal) => ({
  ...(await importOriginal<typeof import('viem')>()),
  getContract: ({ address }: { address: Address }) => ({ address }),
}));
const estimateMessageGasLimit = vi.fn();
vi.mock('./estimateMessageGasLimit', () => ({
  estimateMessageGasLimitWithMinimum: (...args: unknown[]) => estimateMessageGasLimit(...args),
}));
vi.mock('$libs/util/checkForPausedContracts', () => ({ isBridgePaused: vi.fn().mockResolvedValue(false) }));
vi.mock('$libs/util/getConnectedWallet', () => ({
  getConnectedWallet: vi.fn().mockResolvedValue({ chain: { id: 1 } }),
}));
// The plan and the signers, scripted per test: what they do is pinned in their own tests.
// The failure classification stays real, so what rules a flow out is what the bridge does
const planErc20Send = vi.fn();
const signPermit = vi.fn();
const signPermit2Transfer = vi.fn();
const markPermitUnusable = vi.fn();
vi.mock('./permit', async (importOriginal) => ({
  ...(await importOriginal<typeof import('./permit')>()),
  planErc20Send: (...args: unknown[]) => planErc20Send(...args),
  signPermit: (...args: unknown[]) => signPermit(...args),
  signPermit2Transfer: (...args: unknown[]) => signPermit2Transfer(...args),
  markPermitUnusable: (...args: unknown[]) => markPermitUnusable(...args),
}));

import { destOwnerAddress, gasLimitZero } from '$components/Bridge/state';

import { resetAtomicBatchSupport, supportsAtomicBatch } from './atomicSend';
import { ERC20Bridge } from './ERC20Bridge';
import { permit2SignatureErrorsAbi, TypedDataSigningError } from './permit';

const TOKEN = '0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599' as Address;
const VAULT = '0x0000000000000000000000000000000000000456' as Address;
const OTHER = '0x0000000000000000000000000000000000000999' as Address;
const PERMIT2 = '0x000000000022D473030F116dDEE9F6B43aC78BA3' as Address;
const DOMAIN = { name: 'Token', version: '1', chainId: L1_CHAIN_ID, verifyingContract: TOKEN };
const R = `0x${'11'.repeat(32)}` as Hex;
const S = `0x${'22'.repeat(32)}` as Hex;
const wallet = { account: { address: ALICE }, chain: { id: L1_CHAIN_ID } } as unknown as WalletClient;
const args = {
  to: BOB as Address,
  wallet,
  srcChainId: L1_CHAIN_ID,
  destChainId: L2_CHAIN_ID,
  fee: BigInt(1000),
  amount: BigInt(5),
  token: TOKEN,
  tokenVaultAddress: VAULT,
  isTokenAlreadyDeployed: true,
  tokenObject: { type: 'ERC20', symbol: 'USDC', decimals: 6, addresses: {} },
};

const sentOp = () => simulateContract.mock.calls[0][1].args[0];
const simulated = () => simulateContract.mock.calls[0][1];

/** A revert the way viem reports it from simulateContract, decoded against the ABI it was called with */
const revertedWith = (abi: Abi, errorName: string) =>
  new ContractFunctionExecutionError(
    new ContractFunctionRevertedError({ abi, data: encodeErrorResult({ abi, errorName }), functionName: 'send' }),
    { abi, functionName: 'send' },
  );

beforeEach(() => {
  vi.clearAllMocks();
  // A standing allowance covers the amount, so the send reaches the plain vault call
  planErc20Send.mockResolvedValue({ method: 'sendToken' });
  estimateMessageGasLimit.mockResolvedValue({ gasLimit: 1_000_000, minGasLimit: 100_000 });
  simulateContract.mockResolvedValue({ request: { simulated: true } });
  writeContract.mockResolvedValue('0xtx');
  // The form holds values the arguments do not, so any read of it shows up in what gets sent
  destOwnerAddress.set(OTHER);
  gasLimitZero.set(true);
});

describe('ERC20Bridge.bridge', () => {
  it('simulates and writes as the wallet it was given, on the source chain', async () => {
    await new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never);

    expect(simulateContract).toHaveBeenCalledWith(
      expect.anything(),
      expect.objectContaining({
        functionName: 'sendToken',
        account: wallet.account,
        chainId: L1_CHAIN_ID,
        value: BigInt(1000),
      }),
    );
    expect(writeContract).toHaveBeenCalledWith(expect.anything(), { simulated: true });
  });

  it('takes the destination owner and the gas option from its arguments, never from the form', async () => {
    await new ERC20Bridge({} as never).bridge({ ...args, destOwner: ALICE, gasLimitZero: false } as never);

    const op = sentOp();
    expect(op.destOwner).toBe(ALICE);
    expect(op.gasLimit).toBe(1_000_000);
    expect(op.fee).toBe(BigInt(1000));
  });

  it('plans the send from its arguments: the signing account, the source chain, the token, the vault, the amount', async () => {
    await new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never);

    expect(planErc20Send).toHaveBeenCalledWith({
      chainId: L1_CHAIN_ID,
      token: TOKEN,
      owner: ALICE,
      wallet,
      vault: VAULT,
      amount: BigInt(5),
      resetsAllowance: false,
    });
  });

  it('never silently replaces a reviewed batch with a signature request', async () => {
    planErc20Send.mockResolvedValue({ method: 'permit', domain: DOMAIN });
    await expect(
      new ERC20Bridge({} as never).bridge({ ...args, atomicReviewed: true } as never),
    ).rejects.toBeInstanceOf(SendPlanChangedError);
    expect(signPermit).not.toHaveBeenCalled();
    expect(writeContract).not.toHaveBeenCalled();
  });

  it('refuses to send while the plan still asks for an approval', async () => {
    planErc20Send.mockResolvedValue({
      method: 'approve',
      spender: VAULT,
      amount: BigInt(5),
      currentAllowance: 0n,
      target: 'vault',
    });

    await expect(new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never)).rejects.toBeInstanceOf(
      InsufficientAllowanceError,
    );
    expect(simulateContract).not.toHaveBeenCalled();
  });
});

describe('ERC20Bridge.bridge with a signature', () => {
  it('consumes an EIP-2612 permit signed for the vault, over the amount being sent', async () => {
    planErc20Send.mockResolvedValue({ method: 'permit', domain: DOMAIN });
    signPermit.mockResolvedValue({ deadline: BigInt(1234), v: 28, r: R, s: S });

    await new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never);

    expect(signPermit).toHaveBeenCalledWith({
      wallet,
      domain: DOMAIN,
      token: TOKEN,
      spender: VAULT,
      amount: BigInt(5),
    });
    expect(simulated()).toMatchObject({
      address: VAULT,
      functionName: 'sendTokenWithPermit',
      account: wallet.account,
      chainId: L1_CHAIN_ID,
      value: BigInt(1000),
    });
    const [op, deadline, v, r, s] = simulated().args;
    expect(op).toMatchObject({ token: TOKEN, amount: BigInt(5), to: BOB });
    expect([deadline, v, r, s]).toEqual([BigInt(1234), 28, R, S]);
    expect(writeContract).toHaveBeenCalledWith(expect.anything(), { simulated: true });
  });

  it('pulls through Permit2 with a transfer signed for the vault', async () => {
    planErc20Send.mockResolvedValue({ method: 'permit2', permit2: PERMIT2 });
    signPermit2Transfer.mockResolvedValue({ nonce: BigInt(77), deadline: BigInt(1234), signature: '0xsig' });

    await new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never);

    expect(signPermit2Transfer).toHaveBeenCalledWith({
      wallet,
      chainId: L1_CHAIN_ID,
      permit2: PERMIT2,
      token: TOKEN,
      spender: VAULT,
      amount: BigInt(5),
    });
    expect(simulated()).toMatchObject({
      functionName: 'sendTokenWithPermit2',
      account: wallet.account,
      chainId: L1_CHAIN_ID,
      value: BigInt(1000),
    });
    const [op, nonce, deadline, signature] = simulated().args;
    expect(op).toMatchObject({ token: TOKEN, amount: BigInt(5) });
    expect([nonce, deadline, signature]).toEqual([BigInt(77), BigInt(1234), '0xsig']);
  });

  it('rules the permit flow out when the vault finds no allowance behind the signature, and says so', async () => {
    // A token whose permit verifies something other than the standard message passes the
    // probes and reverts in the vault; from here on the plan offers the next flow
    planErc20Send.mockResolvedValue({ method: 'permit', domain: DOMAIN });
    signPermit.mockResolvedValue({ deadline: BigInt(1234), v: 28, r: R, s: S });
    simulateContract.mockRejectedValue(revertedWith(erc20VaultAbi, 'VAULT_PERMIT_NO_ALLOWANCE'));

    await expect(new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never)).rejects.toBeInstanceOf(
      PermitBridgeError,
    );
    expect(markPermitUnusable).toHaveBeenCalledWith(L1_CHAIN_ID, TOKEN, ALICE, 'permit');
    expect(markPermitUnusable).toHaveBeenCalledTimes(1);
  });

  it('rules the Permit2 flow out when Permit2 refuses the signature', async () => {
    planErc20Send.mockResolvedValue({ method: 'permit2', permit2: PERMIT2 });
    signPermit2Transfer.mockResolvedValue({ nonce: BigInt(77), deadline: BigInt(1234), signature: '0xsig' });
    // Permit2's error data reaches viem unchanged through the vault; it decodes by name only
    // because the send is simulated against the vault ABI with Permit2's errors alongside
    const sendAbi = [...erc20VaultAbi, ...permit2SignatureErrorsAbi];
    simulateContract.mockRejectedValue(revertedWith(sendAbi, 'InvalidSigner'));

    await expect(new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never)).rejects.toBeInstanceOf(
      PermitBridgeError,
    );
    expect(markPermitUnusable).toHaveBeenCalledWith(L1_CHAIN_ID, TOKEN, ALICE, 'permit2');
    expect((simulated().abi as Abi).some((item) => item.type === 'error' && item.name === 'InvalidSigner')).toBe(true);
  });

  it('rules both signed flows out for a wallet that cannot sign typed data', async () => {
    planErc20Send.mockResolvedValue({ method: 'permit', domain: DOMAIN });
    signPermit.mockRejectedValue(
      new TypedDataSigningError(new MethodNotSupportedRpcError(new Error('eth_signTypedData_v4 is not available'))),
    );

    await expect(new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never)).rejects.toBeInstanceOf(
      PermitBridgeError,
    );
    expect(markPermitUnusable).toHaveBeenCalledWith(L1_CHAIN_ID, TOKEN, ALICE, 'permit');
    expect(markPermitUnusable).toHaveBeenCalledWith(L1_CHAIN_ID, TOKEN, ALICE, 'permit2');
  });

  it('keeps a signed flow open on a failure a retry may fix, reporting it as the plain failure', async () => {
    planErc20Send.mockResolvedValue({ method: 'permit', domain: DOMAIN });
    signPermit.mockResolvedValue({ deadline: BigInt(1234), v: 28, r: R, s: S });
    const bridge = () => new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never);

    // The RPC, not the chain
    simulateContract.mockRejectedValueOnce(new Error('rpc rate limited'));
    await expect(bridge()).rejects.toBeInstanceOf(SendERC20Error);
    // A revert a plain send fails on too
    simulateContract.mockRejectedValueOnce(revertedWith(erc20VaultAbi, 'VAULT_INVALID_TO_ADDR'));
    await expect(bridge()).rejects.toBeInstanceOf(SendERC20Error);
    // Missing gas money, after a simulation that passed
    simulateContract.mockResolvedValueOnce({ request: { simulated: true } });
    writeContract.mockRejectedValueOnce(new Error('insufficient funds for gas * price + value'));
    await expect(bridge()).rejects.toBeInstanceOf(SendERC20Error);

    expect(markPermitUnusable).not.toHaveBeenCalled();
  });

  it('reports a declined signature prompt as a rejection, not as a flow that does not work', async () => {
    planErc20Send.mockResolvedValue({ method: 'permit2', permit2: PERMIT2 });
    signPermit2Transfer.mockRejectedValue(new UserRejectedRequestError(new Error('User rejected the request.')));

    await expect(new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never)).rejects.toBeInstanceOf(
      UserRejectedRequestError,
    );
    expect(markPermitUnusable).not.toHaveBeenCalled();
    expect(simulateContract).not.toHaveBeenCalled();
  });

  it('keeps the plain failure for a plain send', async () => {
    simulateContract.mockRejectedValue(new Error('boom'));

    await expect(new ERC20Bridge({} as never).bridge({ ...args, gasLimitZero: false } as never)).rejects.toBeInstanceOf(
      SendERC20Error,
    );
    expect(markPermitUnusable).not.toHaveBeenCalled();
  });
});

describe('atomic ERC20 bridge', () => {
  const id = '0xbadc0de';
  const txHash = `0x${'11'.repeat(32)}` as Hex;
  const topics = encodeEventTopics({
    abi: erc20VaultAbi,
    eventName: 'TokenSent',
    args: { msgHash: R, from: ALICE, to: BOB },
  });
  const receipt = { status: '0x1', transactionHash: txHash, logs: [{ address: VAULT, topics }] };
  const approval = { ...receipt, transactionHash: S, logs: [] };
  const confirmed = { id, chainId: '0x1', status: 200, atomic: true, receipts: [receipt] };
  const request = vi.fn();
  const send = (reset = false, chain = { id: L1_CHAIN_ID }) => {
    planErc20Send.mockResolvedValue({ method: 'atomic', reset });
    return new ERC20Bridge({} as never).bridge({
      ...args,
      wallet: { ...wallet, chain, request },
      gasLimitZero: false,
    } as never);
  };
  /** A wallet error the way viem surfaces a code it has no class for: the wallet's own error is the cause */
  const coded = (code: number, message: string) => new UnknownRpcError(Object.assign(new Error(message), { code }));

  beforeEach(() => {
    request.mockReset();
    resetAtomicBatchSupport();
  });
  afterEach(() => vi.useRealTimers());

  it('batches the exact approval and ordinary vault call, then tracks the vault receipt', async () => {
    vi.useFakeTimers();
    request
      .mockResolvedValueOnce({ id })
      .mockResolvedValueOnce({ ...confirmed, status: 100, receipts: [] })
      .mockResolvedValueOnce({ ...confirmed, receipts: [approval, receipt] });
    const result = send();
    await vi.advanceTimersByTimeAsync(2000);
    expect(await result).toBe(txHash);

    const [batch] = request.mock.calls[0][0].params;
    expect(request.mock.calls[0]).toEqual([{ method: 'wallet_sendCalls', params: [batch] }, { retryCount: 0 }]);
    expect(batch).toMatchObject({ from: ALICE, chainId: '0x1', version: '2.0.0', atomicRequired: true });
    // The app's own batch ID, unique per send
    expect(batch.id).toMatch(/^0x[0-9a-f]{64}$/);
    expect(batch.calls).toHaveLength(2);
    const [approve, bridge] = batch.calls;
    expect(approve.to).toBe(TOKEN);
    expect(decodeFunctionData({ abi: erc20Abi, data: approve.data })).toEqual({
      functionName: 'approve',
      args: [VAULT, 5n],
    });
    expect(bridge).toMatchObject({ to: VAULT, value: '0x3e8' });
    expect(decodeFunctionData({ abi: erc20VaultAbi, data: bridge.data })).toMatchObject({
      functionName: 'sendToken',
      args: [
        {
          amount: 5n,
          token: TOKEN,
          destOwner: BOB,
          to: BOB,
          fee: 1000n,
          gasLimit: 1000000,
          destChainId: BigInt(L2_CHAIN_ID),
        },
      ],
    });
    expect(request).toHaveBeenLastCalledWith({ method: 'wallet_getCallsStatus', params: [id] });
    expect(signPermit).not.toHaveBeenCalled();
    expect(signPermit2Transfer).not.toHaveBeenCalled();
    expect(writeContract).not.toHaveBeenCalled();
  });

  it('resets a partial allowance inside the same atomic group', async () => {
    request.mockResolvedValueOnce({ id }).mockResolvedValueOnce(confirmed);
    expect(await send(true)).toBe(txHash);
    const { calls } = request.mock.calls[0][0].params[0];
    expect(calls).toHaveLength(3);
    expect(decodeFunctionData({ abi: erc20Abi, data: calls[0].data })).toEqual({
      functionName: 'approve',
      args: [VAULT, 0n],
    });
    expect(decodeFunctionData({ abi: erc20Abi, data: calls[1].data })).toEqual({
      functionName: 'approve',
      args: [VAULT, 5n],
    });
  });

  it('accepts an ID returned on its own, as earlier EIP-5792 drafts did', async () => {
    request.mockResolvedValueOnce(id).mockResolvedValueOnce(confirmed);
    expect(await send()).toBe(txHash);
    expect(request).toHaveBeenLastCalledWith({ method: 'wallet_getCallsStatus', params: [id] });
  });

  it('sends its own batch ID, and follows it when the wallet returns none', async () => {
    request.mockResolvedValueOnce({}).mockResolvedValueOnce({ ...confirmed, id: undefined });
    expect(await send()).toBe(txHash);
    const [{ id: own }] = request.mock.calls[0][0].params;
    expect(request).toHaveBeenLastCalledWith({ method: 'wallet_getCallsStatus', params: [own] });
  });

  it('names the source chain in the request, whatever chain the client reports', async () => {
    // The client's chain is the one asked for, not the wallet's, so it is not checked:
    // EIP-5792 binds the wallet to the chain the request names
    request.mockResolvedValueOnce({ id }).mockResolvedValueOnce(confirmed);
    expect(await send(false, { id: L2_CHAIN_ID })).toBe(txHash);
    expect(request.mock.calls[0][0].params[0].chainId).toBe('0x1');
  });

  it.each([
    [400, []],
    [422, undefined],
    // A complete revert, with the receipt to show for it
    [500, [{ ...approval, status: '0x0' }]],
  ])('reports a batch that left nothing on chain (%s) as failed, without a fallback', async (status, receipts) => {
    request.mockResolvedValueOnce({ id }).mockResolvedValueOnce({ ...confirmed, status, receipts });
    await expect(send()).rejects.toBeInstanceOf(SendERC20Error);
    expect(writeContract).not.toHaveBeenCalled();
  });

  it.each([300, 700, 0, 'PENDING', 'CONFIRMED', '0xc8', undefined])(
    'keeps following a batch whose status is outside EIP-5792 (%s), and keeps the batch',
    async (status) => {
      vi.useFakeTimers();
      request.mockResolvedValueOnce({ id }).mockResolvedValue({ ...confirmed, status, receipts: [] });
      const result = send().catch((e) => e);
      await vi.advanceTimersByTimeAsync(92000);
      const error = await result;
      // Not settled, so not "nothing more will be learned" either
      expect(error).toBeInstanceOf(BatchUnconfirmedError);
      expect(error).not.toBeInstanceOf(BatchUnmatchedError);
      expect(error.batch).toMatchObject({ id });
    },
  );

  it.each([
    { atomic: false },
    { status: 202 },
    { status: 600 },
    { status: 500 },
    { status: 600, receipts: [{ ...approval, status: '0x0' }, receipt] },
    // An older draft's status, with the log
    { status: 'CONFIRMED' },
    // How a wallet folds per-frame statuses into one is unspecified: the log is the proof
    { receipts: [{ ...receipt, status: '0x0' }] },
    { receipts: [{ ...receipt, status: undefined }] },
    { chainId: '0x01' },
    { id: id.toUpperCase().replace('0X', '0x') },
    { id: undefined, chainId: undefined, atomic: undefined },
  ])(
    'takes the vault transfer from the receipt carrying its log, whatever else is reported (%#)',
    async (overrides) => {
      request.mockResolvedValueOnce({ id }).mockResolvedValueOnce({ ...confirmed, ...overrides });
      expect(await send()).toBe(txHash);
    },
  );

  it.each([
    { id: '0xother' },
    { chainId: '0x2' },
    { status: 600, receipts: [approval] },
    { status: 503, receipts: [] },
    // A complete revert with nothing to show for it is not taken at its word
    { status: 500, receipts: [] },
    { status: 500, receipts: undefined },
    { receipts: undefined },
    { receipts: [] },
    { receipts: [{ ...receipt, logs: undefined }] },
    { receipts: [{ ...receipt, logs: [{ address: OTHER, topics }] }] },
    { receipts: [{ ...receipt, transactionHash: 'invalid' }] },
    // Whatever a wallet answers with is read, never thrown on
    { receipts: {} },
    { receipts: [null] },
    { receipts: [{ ...receipt, logs: [null, { address: 'not an address', topics }] }] },
    { receipts: [{ ...receipt, logs: [{ address: VAULT, topics: 'not a list' }] }] },
  ])('does not treat ambiguous receipts as a successful bridge (%#)', async (overrides) => {
    request.mockResolvedValueOnce({ id }).mockResolvedValueOnce({ ...confirmed, ...overrides });
    const error = await send().catch((e) => e);
    // Final, and not "may still confirm": nothing more will be learned by asking again
    expect(error).toBeInstanceOf(BatchUnmatchedError);
    expect(error.batch).toBeUndefined();
    expect(request).toHaveBeenCalledTimes(2);
    expect(writeContract).not.toHaveBeenCalled();
  });

  it.each([
    ['atomicity not supported', coded(5760, 'Atomicity not supported')],
    ['unsupported non-optional capability', coded(5700, 'Unsupported capability')],
    ['unsupported chain', coded(5710, 'Unsupported chain id')],
    ['bundle too large', coded(5740, 'Bundle too large')],
    ['upgrade rejected', coded(5750, 'Atomic-ready wallet rejected upgrade')],
    ['unsupported method', coded(4200, 'Unsupported method')],
    ['method not found', new MethodNotFoundRpcError(new Error('wallet_sendCalls'))],
    ['method not supported', new MethodNotSupportedRpcError(new Error('wallet_sendCalls'))],
  ])('rules batching out for the session when the wallet cannot batch: %s', async (_, refusal) => {
    request.mockRejectedValueOnce(refusal);
    await expect(send()).rejects.toBeInstanceOf(BatchUnsupportedError);
    expect(request).toHaveBeenCalledTimes(1);
    expect(writeContract).not.toHaveBeenCalled();

    // The next plan falls through to the approval flows without asking the wallet again
    const ask = vi.fn().mockResolvedValue({ '0x1': { atomic: { status: 'supported' } } });
    expect(await supportsAtomicBatch(ALICE, L1_CHAIN_ID, { ...wallet, request: ask } as never)).toBe(false);
    expect(ask).not.toHaveBeenCalled();
  });

  it.each([
    ['execution reverted', coded(3, 'execution reverted')],
    // Generic errors count only when they report the wallet's simulation of a revert
    ['a reverting simulation (-32000)', new InvalidInputRpcError(new Error('execution reverted: VAULT_PAUSED'))],
    ['a reverting simulation (-32603)', new InternalRpcError(new Error('Execution reverted'))],
    ['a reverting simulation (-32002)', new ResourceUnavailableRpcError(new Error('execution reverted'))],
    ['unauthorized', coded(4100, 'Unauthorized')],
  ])('reports a refused batch (%s) as a plain failure, never as an unknown outcome', async (_, refusal) => {
    request.mockRejectedValueOnce(refusal);
    await expect(send()).rejects.toBeInstanceOf(SendERC20Error);
    expect(request).toHaveBeenCalledTimes(1);

    // A retry may fix it, so batching stays available
    const ask = vi.fn().mockResolvedValue({ '0x1': { atomic: { status: 'supported' } } });
    expect(await supportsAtomicBatch(ALICE, L1_CHAIN_ID, { ...wallet, request: ask } as never)).toBe(true);
  });

  it.each([
    ['a lost response', new Error('connection lost')],
    ['a disconnect', new ProviderDisconnectedError(new Error('disconnected'))],
    ['an SDK error code', coded(8000, 'Request expired')],
    // May follow a broadcast
    ['an internal error', new InternalRpcError(new Error('internal'))],
    ['a server error', new InvalidInputRpcError(new Error('upstream unavailable'))],
    // go-ethereum answers a request that timed out with -32002, also after the pool took it
    ['a node timeout', new ResourceUnavailableRpcError(new Error('request timed out'))],
    // The ID is generated for this request, so a wallet that knows it already holds the batch
    ['a duplicate ID', coded(5720, 'Duplicate ID')],
  ])('never resubmits on %s or marks a permit unusable, and keeps its own batch ID', async (_, lost) => {
    request.mockRejectedValueOnce(lost);
    const error = await send().catch((e) => e);
    expect(error).toBeInstanceOf(BatchUnconfirmedError);
    // The wallet must keep the app's ID, so the batch can be followed even without its answer
    expect(error.batch).toMatchObject({ id: request.mock.calls[0][0].params[0].id, chainId: L1_CHAIN_ID });
    expect(request).toHaveBeenCalledTimes(1);
    expect(writeContract).not.toHaveBeenCalled();
    expect(markPermitUnusable).not.toHaveBeenCalled();
  });

  it('distinguishes rejected status reads from a rejected submission, and keeps the batch', async () => {
    vi.useFakeTimers();
    request.mockResolvedValueOnce({ id }).mockRejectedValue(new UserRejectedRequestError(new Error('declined')));
    const result = send().catch((e) => e);
    await vi.advanceTimersByTimeAsync(4000);
    const error = await result;
    expect(error).toBeInstanceOf(BatchUnconfirmedError);
    expect(error.batch).toMatchObject({ id, chainId: L1_CHAIN_ID, vault: VAULT, from: ALICE, to: BOB });
    // Three reads in a row failed. The batch is never sent again
    expect(request).toHaveBeenCalledTimes(4);
  });

  it('rides out a status read that fails in passing, or comes back empty', async () => {
    vi.useFakeTimers();
    request
      .mockResolvedValueOnce({ id })
      .mockRejectedValueOnce(new Error('rate limited'))
      .mockResolvedValueOnce(null)
      .mockResolvedValueOnce(confirmed);
    const result = send();
    await vi.advanceTimersByTimeAsync(4000);
    expect(await result).toBe(txHash);
    expect(request).toHaveBeenCalledTimes(4);
  });

  it('honors a rejected wallet request', async () => {
    request.mockRejectedValueOnce(new UserRejectedRequestError(new Error('declined')));
    await expect(send()).rejects.toBeInstanceOf(UserRejectedRequestError);
    expect(request).toHaveBeenCalledTimes(1);
  });

  it('bounds a stalled receipt wait without retrying the transfer, and keeps the batch', async () => {
    vi.useFakeTimers();
    request.mockResolvedValueOnce({ id }).mockReturnValueOnce(new Promise(() => {}));
    const result = send().catch((e) => e);
    await vi.advanceTimersByTimeAsync(90000);
    const error = await result;
    expect(error).toBeInstanceOf(BatchUnconfirmedError);
    expect(error.batch).toMatchObject({ id, chainId: L1_CHAIN_ID });
    expect(request).toHaveBeenCalledTimes(2);
  });

  it('keeps the batch when the wallet still reports it pending after the wait', async () => {
    vi.useFakeTimers();
    request.mockResolvedValueOnce({ id }).mockResolvedValue({ ...confirmed, status: 100, receipts: [] });
    const result = send().catch((e) => e);
    await vi.advanceTimersByTimeAsync(92000);
    const error = await result;
    expect(error).toBeInstanceOf(BatchUnconfirmedError);
    expect(error.batch).toMatchObject({ id });
    expect(request.mock.calls.filter(([{ method }]) => method === 'wallet_sendCalls')).toHaveLength(1);
  });
});
