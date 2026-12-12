# Bridge UI

This package contains the Bridge UI built with svelte and wagmi

- [Bridge UI](#bridge-ui)
  - [Development setup](#development-setup)
    - [Set up environment variables](#set-up-environment-variables)
    - [Set up configurations](#set-up-configurations)
      - [Optional flags](#optional-flags)
      - [Atomic ERC20 bridging](#atomic-erc20-bridging)
      - [Bridge recall availability](#bridge-recall-availability)
      - [Regenerate contract ABIs](#regenerate-contract-abis)
    - [Start a development server:](#start-a-development-server)
  - [Building](#building)

## Development setup

Install all dependencies with

```bash
pnpm install
```

### Set up environment variables

```bash
cp .env.example .env
```

Then update environment variables in .env

```bash
source .env
```

### Set up configurations

**High-level flow:**

1. Prepare .json config files
2. Export as base64 to .env
3. build/serve creates typescript configs for the app

<br/>

**Detailed process**

These are the additional configuration files that have to be filled in:

| Name                                    | Description                                                                              |
| --------------------------------------- | ---------------------------------------------------------------------------------------- |
| **/config/configuredBridges.json**      | Defines the chains that are connected via taiko bridges and lists the contract addresses |
| **/config/configuredChains.json**       | Defines some metadata for the chains, such as name, icons, explorer URL, etc.            |
| **/config/configuredRelayer.json**      | If chains have a relayer, the URL and the chain IDs it covers are entered here           |
| **/config/configuredEventIndexer.json** | NFT Indexer we can query to help with importing NFTs                                     |
| **/config/configuredCustomTokens.json** | Defines a list of tokens that should be available in the token dropdowns                 |

---

<br>

To get started, open your terminal in `/packages/bridge-ui/`

1. Copy the config examples
   ```bash
   cp config/sample/configuredBridges.example config/configuredBridges.json
   cp config/sample/configuredChains.example config/configuredChains.json
   cp config/sample/configuredRelayer.example config/configuredRelayer.json
   cp config/sample/configuredCustomTokens.example config/configuredCustomTokens.json
   cp config/sample/configuredEventIndexer.example config/configuredEventIndexer.json
   ```
2. Change or fill in all the information that will be used by the bridge UI inside these files.

3. As the configurations are not committed directly, they will be loaded from the .env. <br>For that they need to be encoded and appended to the .env file:

   ```bash
   pnpm export:config
   ```

   This command exports the json as base64 string to your .env file

4. Now whenever a build is triggered it will generate the config files based on the .env file in `src/generated/`
   <br>**Note: In the** `config/schemas` **folder are schemas that will validate the correct json format and report any errors in your initial json configurations, so check the log output for any errors!**
   <br>

**Beware**, that if you make changes to the json files, you need to export them to the .env again via script.
<br>

#### Optional flags

```bash
pnpm export:config --<env> --<version>
```

You can store multiple configs in subfolders, currently the script accepts:
`--a5`, `--a6` for version and `--dev`, `--prod` for env

The folder structure should look like this then:

```
config/
|-- dev/
|   |-- a5/
|   |-- a6/
|-- prod/
|   |-- a5/
|   |-- a6/
```

More could be configured manually in `scripts/exportJsonToEnv.js`
<br>

#### Atomic ERC20 bridging

`PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED` is not limited to frame transactions. Once set to
`true`, every wallet that reports EIP-5792 atomic support on the source chain takes the
batch path, on L1 and L2 alike. That already includes EIP-7702 and ERC-4337 smart
accounts, as well as wallets that use EIP-8141 frames. Turning it on changes the flow
for existing smart-account users.

Leave it `false` until the flow has been exercised end to end on a test network with
an atomic-capable wallet. That run does not need to wait for frame transactions. It
should also confirm that the wallet accepts the app's own batch `id`: a wallet that
refuses the request for it is moved to the approval flows for the session, and batching
never engages for it. Only the exact value `true` enables batching. When unset or
disabled, the UI skips wallet capability checks and uses the existing ERC20 approval
and permit flows.

When enabled, the UI still spends a sufficient vault allowance directly. Otherwise,
it batches approval and bridging only if the wallet reports atomic support on the
source chain. The wallet chooses how to execute the batch. A wallet that then refuses
the batch is not asked again for the session, and the approval flows take over. A
batch the wallet has not settled after the usual wait is followed in the background
and added to the transaction history once it confirms. Expect this for multisig
accounts such as Safe, which keep the batch pending until the co-signers sign. Apply
changes to the deployment's runtime environment and reload the page.

#### Bridge recall availability

`PUBLIC_BRIDGE_RECALL_ENABLED` enables recall detection when unset, empty after trimming,
or set to `true` (case-insensitive, with surrounding whitespace ignored). Any other nonempty
value disables Release and final retries in the UI; ordinary retries remain available.
This is a public runtime environment variable, read when a page loads. Apply environment
changes to the deployment and reload existing tabs.

When enabled, the UI reads `recallEnabled()` from the bridge proxies. Release requires the
source bridge to support recalls; a final retry requires both bridges, so it remains safe
while the two chains upgrade separately. Legacy bridges without the getter retain their
existing behaviour after a successful `paused()` read confirms a responsive contract.
Missing-getter detection accepts empty reverts across RPC clients, including Besu's
`Execution reverted` and older geth's `-32000` response without revert data.
Generic internal errors (`-32603`) remain unknown, even if their message says execution reverted.
RPC failures leave recall availability unknown and do not enable recalls. The flag cannot
override a bridge reporting `recallEnabled() == false`. Capability is rechecked before
requesting a signature. If a selected final retry becomes unavailable or cannot be verified,
submission stops with an explanation; the user can go back and explicitly choose an ordinary
retry. Returning from Review preserves the selected retry type while capabilities are checked.
Background refreshes retain the last known answer after transient failures. Concurrent UI
reads of the same bridge share one request, without caching completed results. Click-time
and transaction checks bypass those shared reads and require fresh availability.
Cross-chain reads are not atomic: capabilities can still change
while a wallet request or transaction is pending. Operators can disable these actions
before starting a rollout; existing tabs must reload to pick up the environment change.

#### Regenerate contract ABIs

Regenerate contract ABIs with `pnpm generate:abi`. This builds the protocol's `shared`
profile using its configured compiler and EVM version, then regenerates all registered
ABIs (including `QuotaManager`) through `wagmi.config.ts`.

### Start a development server:

```bash
pnpm dev

# or start the server and open the app in a new browser tab
pnpm dev -- --open

# if you want to expose the IP to your network you can use this flag
pnpm dev --host

```

## Building

To create a production version of your app:

```bash
pnpm run build
```

You can preview the production build with `pnpm run preview`.

To deploy your app, you may need to install an [adapter](https://kit.svelte.dev/docs/adapters) for your target environment.
