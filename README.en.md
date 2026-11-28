# Boutlet Contracts

[한국어](README.md) · **English**

The public Solidity contracts provide on-chain settlement for Boutlet’s paid content and paid services. Payments for paid post sections collect tokens and distribute revenue in one transaction. Paid services first hold the payment in escrow, then release or refund it according to result readiness and the order state. Both flows use the same Router and Curation Vault for revenue distribution. [GIWA Sepolia deployment reference](docs/giwa-sepolia.en.md)

## Contents

- [Contracts and fund flows](#contracts-and-fund-flows)
- [Post payments and the Router](#post-payments-and-the-router)
- [Curation staking and the Vault](#curation-staking-and-the-vault)
- [Paid service escrow](#paid-service-escrow)
- [On-chain review](#on-chain-review)
- [Build, tests, and ABIs](#build-tests-and-abis)
- [Deployment and verification](#deployment-and-verification)
- [Mainnet plans](#mainnet-plans)
- [License](#license)

## Contracts and fund flows

| Contract             | Deployment type     | Responsibility                                                                                                                                           | Source and ABI                                                                          | GIWA Sepolia Explorer                                                                                        |
| -------------------- | ------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| `RevenueRouterProxy` | ERC-1967 proxy      | Router address for payments and service releases. Stores ownership, role settings, and settlement records and delegates execution to the implementation. | [Solidity](contracts/RevenueRouterProxy.sol) · [Proxy ABI](abi/RevenueRouterProxy.json) | [Verified](https://sepolia-explorer.giwa.io/address/0xb4156225e9c81cE07Da46Db2B7e463cB3d424d5b?tab=contract) |
| `RevenueRouterV2`    | UUPS implementation | Verifies post payment authorizations and service release requests and distributes their funds to the creator or seller, Vault, and Treasury.             | [Solidity](contracts/RevenueRouterV2.sol) · [Router ABI](abi/RevenueRouterV2.json)      | [Verified](https://sepolia-explorer.giwa.io/address/0x0745a9cd88bb031c983746e7ba1d90223827f1a5?tab=contract) |
| `CurationVaultV3`    | Standalone contract | Holds the principal of curation positions and manages rewards and withdrawals by payment asset.                                                          | [Solidity](contracts/CurationVaultV3.sol) · [Vault ABI](abi/CurationVaultV3.json)       |                                                                                                              |
| `ServiceEscrow`      | Standalone contract | Records the payment amount and result readiness for each order. Releases funds through the Router once conditions are met or refunds the original payer. | [Solidity](contracts/ServiceEscrow.sol) · [Escrow ABI](abi/ServiceEscrow.json)          | [Verified](https://sepolia-explorer.giwa.io/address/0xd5ea8952aeb77bb4e2d0bd38b313b330f7db308c?tab=contract) |

```mermaid
flowchart LR
    Wallet["Buyer wallet"] -->|Signed payment authorization| Server["Server"]
    Server -->|Signature and issued terms| F["Facilitator relayer"]
    F -->|Settle post payment| Router["RevenueRouterProxy"]
    F -->|Deposit service payment| Escrow["ServiceEscrow"]
    Escrow -->|Release via settleEscrow| Router
    Escrow -->|Refund| Wallet
    Router -.->|delegatecall| Impl["RevenueRouterV2"]
    Router -->|Creator or seller share| Author["Creator or seller"]
    Router -->|Curation share| Vault["CurationVaultV3"]
    Router -->|Protocol share| Treasury["Treasury"]
    Curator["Curator"] -->|Stake authorized principal| Vault
    Vault -->|Claim rewards and withdraw principal| Curator
```

The Router fixes its payment token and Vault when the implementation is deployed. The Vault registers a Router proxy for each payment token, tracks the staked principal for each post, and accounts for rewards by payment token. The ServiceEscrow constructor checks that it uses the same payment token as the Router. [Router constructor](contracts/RevenueRouterV2.sol) · [Vault Router registration](contracts/CurationVaultV3.sol) · [ServiceEscrow constructor](contracts/ServiceEscrow.sol)

Server manages access to posts and service execution state. It matches verified on-chain transactions and events against the issued purchase or order and updates the state exposed to WebApp.

## Post payments and the Router

Use the `RevenueRouterProxy` address for payment calls and event queries. This ERC-1967 proxy delegates execution to the `RevenueRouterV2` implementation and stores ownership, authorized Facilitators, Treasury, and purchase state in proxy storage. The implementation constructor fixes the payment token and Vault and disables direct initialization. The proxy constructor receives the encoded `initialize(treasury, initialOwner)` call to set ownership and Treasury in the same transaction. [Proxy source](contracts/RevenueRouterProxy.sol) · [Router source](contracts/RevenueRouterV2.sol)

```mermaid
sequenceDiagram
    participant W as Buyer wallet
    participant S as Server
    participant F as Facilitator relayer
    participant R as Router proxy
    participant T as Payment token
    participant V as CurationVaultV3
    S->>W: Provide post, purchase, checkout, and payment terms
    W->>S: Sign ReceiveWithAuthorization
    S->>F: Forward the signature and purchase terms
    F->>R: settle
    R->>R: Check caller permissions, validity window, purchase ID, and nonce
    R->>V: consumeCheckoutId
    R->>T: Receive funds at the proxy via receiveWithAuthorization
    R->>T: Transfer the creator share
    R->>V: Record the curation share via notifyRevenue
    opt Curation share is greater than zero
        V->>T: Pull the authorized curation share into the Vault
    end
    R->>T: Transfer the Treasury share
    R-->>F: Emit Settled in the settlement transaction
    F-->>S: Return the transaction hash and payer
```

### Payment authorization and replay protection

The wallet signs EIP-3009 `ReceiveWithAuthorization` under the payment token's EIP-712 domain. The signature specifies the Router proxy as the recipient in `to`. The `settlementNonce` binds the chain ID, proxy, token, `postId`, `paywallKey`, `purchaseId`, `checkoutId`, creator, payer, amount, and validity window. On a `settle` call from an authorized Facilitator, the Router recomputes the nonce and checks that the block timestamp is between `validAfter` and `validBefore`. If the Vault has a registered creator, the Router checks the payment request against that address.

| Contract      | Check                                                                                                        |
| ------------- | ------------------------------------------------------------------------------------------------------------ |
| Payment token | Verifies the EIP-3009 signature and consumes the token authorization nonce once.                             |
| Router proxy  | Prevents reuse of a purchase ID on that Router through `usedPurchaseIds`.                                    |
| Vault         | Prevents reuse of a checkout ID across payment assets connected to the same Vault through `usedCheckoutIds`. |

After receiving the tokens, the Router checks that the payer and Router balance changes match the signed amount. It also checks the balance changes of the Router and each recipient for the creator and Treasury transfers. If a check or transfer fails, the entire transaction reverts, including the records that mark the purchase and checkout IDs as used.

### Revenue distribution and receipts

Amounts use the payment token's smallest unit. The Router rounds down the creator's 90% share and the Vault's 7% share separately and sends the rest to the Treasury. For a payment of 101 units, the creator receives 90, the Vault receives 7, and the Treasury receives 4. Through `notifyRevenue`, the Vault allocates the curation share as rewards or adds it to the reserve based on the current active weight.

The `Settled` event records the post, paid section, purchase, and checkout identifiers, payer, token, creator, payment amount, and individual shares. `curationActive` indicates whether staking was active at settlement. Server matches the event emitted by the proxy against its stored purchase and updates content access. [Router ABI](abi/RevenueRouterV2.json) · [Settlement events](docs/giwa-sepolia.en.md#read-calls-and-transaction-logs)

### Configuration changes and upgrades

Activate the payment token in the Vault before registering its Router proxy. The Router owner grants submission permission with `setFacilitator`. To change the Treasury, the owner nominates an address with `beginTreasuryTransfer`, then the nominated address calls `acceptTreasury`. While the Router is paused via `pause`, post settlements and service releases stop. `setServiceReleasePaused` controls service releases independently.

The Router owner authorizes UUPS upgrades. The new implementation's payment token, Vault, and `REVENUE_POLICY` must match the existing values. Check the new implementation's storage layout before deployment as well. The deployment reference lists the current proxy and implementation addresses. [Deployment reference](docs/giwa-sepolia.en.md)

## Curation staking and the Vault

`CurationVaultV3` holds staked principal per post and tracks Router revenue by payment asset. Settlement or the first stake registers the creator's address. The first successful stake fixes the principal token and the minimum and maximum amounts per position for that post. The same post-level staking weights are used to distribute rewards across multiple payment tokens. [Vault contract](contracts/CurationVaultV3.sol) · [Vault ABI](abi/CurationVaultV3.json)

| State                         | Read key                                        | Fields to inspect                                                                                |
| ----------------------------- | ----------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| Post pool                     | `pools(postId)`                                 | Creator, principal token, active weight, total principal, and latest sequence number             |
| Staking position              | `positions(postId, curator)`                    | Principal, weight, sequence number, withdrawal availability, and status                          |
| Reward pool per payment token | `rewardPools(postId, rewardToken)`              | Cumulative reward index, queued reserve, amount being streamed, and totals allocated and claimed |
| Curator rewards               | `rewardPositions(postId, rewardToken, curator)` | Last accounted index, rounding remainder, and rewards available to claim                         |

The Vault registers one active Router per payment asset. `notifyRevenue` checks that the asset is active and the caller is its registered Router. A deployment can register up to eight payment assets. This also bounds how many reward tokens each post can iterate through during staking and withdrawal. [Payment assets and Router registration](contracts/CurationVaultV3.sol#L186-L215)

### Staking authorization and weights

1. The curation authorizer signs the `postId`, creator, curator wallet, principal token, amount, expiry, and nonce using EIP-712. The Vault matches the caller to the curator and verifies that the nonce is unused. The expiry can be up to one day after the current block timestamp.
2. The curator sets an ERC-20 allowance and calls `stake`, or submits an EIP-2612 signature with `stakeWithPermit`. After the permit call, the Vault checks that the allowance covers the principal. It checks the balance changes on both sides of the principal transfer.
3. After exiting a position, a curator who stakes again receives the next sequence number for the post. The weight assigned when a position opens remains fixed while it is active. [Staking entry points and checks](contracts/CurationVaultV3.sol#L290-L358)

```text
priorityBps(sequence) = 10,000 + floor(10,000 / sequence)
weight = floor(amount × priorityBps(sequence) / 10,000)
```

For equal principal amounts, the first three positions receive weight multipliers of 2, 1.5, and 1.3333, respectively. An allocation depends on the position's share of the total active weight. [Weight calculation](contracts/CurationVaultV3.sol#L243-L246)

### Revenue allocation and reserve release

```mermaid
flowchart TD
    Revenue["Router deposits the curation share"] --> Weight{"Is there active weight?"}
    Weight -->|Yes| Index["Add new revenue to the cumulative reward index"]
    Weight -->|No| Queue["Add to the queued reserve"]
    Queue --> Stake["Staking becomes active"]
    Stake --> Stream["Release the reserve over seven days of active time"]
    Stream --> Index
    Stream -.->|Pause at zero active weight and preserve remaining time| Stake
    Index --> Claim["Calculate the claim from the position weight and index difference"]
```

When active weight exists, the Vault allocates new revenue immediately using the current weights. Funds received without active positions accumulate in `queuedReserve`. Once a stake becomes active, the reserve streams over seven days of active time. The remaining time stays fixed at zero active weight. When active weight returns, streaming resumes for the remaining duration. Later deposits queued in reserve start a separate seven-day period after the current one ends. [Revenue deposits and reserve release](contracts/CurationVaultV3.sol#L369-L470)

`accRewardPerWeight` is the cumulative reward index per unit of weight in a reward pool. The Vault calculates it at `1e27` precision and carries remainders into subsequent calculations. Each new position starts at the current index. The claimable amount is based on the position's weight multiplied by the index difference since then. `pendingReward` and `previewRewardPool` calculate previews that include the amount streamable as of the read time. [Reward previews](contracts/CurationVaultV3.sol#L253-L288) · [Index updates](contracts/CurationVaultV3.sol#L543-L555)

### Reward claims and principal withdrawals

| Call                                                                    | Behavior                                                                                                                                                                           |
| ----------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `claim(postId, rewardToken)` / `claimFor(postId, curator, rewardToken)` | Calculates rewards in the specified token and pays the curator. With `claimFor`, the curator still receives the funds.                                                             |
| `requestExit(postId)`                                                   | Records rewards earned while active, removes the position weight from the pool, and moves the position to `WITHDRAWING`. The position stops earning new allocations at this point. |
| `finalizeExit(postId)`                                                  | Returns principal and clears the position after the withdrawal delay set at deployment. Recorded rewards remain claimable.                                                         |
| `emergencyExit(postId)`                                                 | Returns principal immediately from an active or withdrawing position while the Vault is paused. It records an active position's rewards before returning principal.                |

Use `Staked`, `RevenueNotified`, `RevenueAllocated`, `Claimed`, `ExitRequested`, `Exited`, and `EmergencyExited` to trace positions and token movements. The Vault accounts separately for the principal owed (`totalPrincipalLiability`) and reward balance (`totalRewardReserve`) of each token. The external token recovery function excludes every token ever registered as a principal or payment asset. [Claims and withdrawals](contracts/CurationVaultV3.sol#L477-L541) · [Token recovery restrictions](contracts/CurationVaultV3.sol#L227-L234)

## Paid service escrow

`ServiceEscrow` holds payment assets for service orders and releases them after the result is delivered or refunds the original payer. The constructor fixes the payment token and Router. It also checks the Router's token address, service extension version `1`, and revenue policy `2`. [ServiceEscrow source](contracts/ServiceEscrow.sol) · [ABI](abi/ServiceEscrow.json)

### Order terms and deposits

- `DepositTerms` contains the order, execution slice, and curation anchor post identifiers (`orderId`, `sliceId`, `anchorPostId`), the order terms hash (`termsHash`), payer, seller, and Treasury addresses, the amount, and the refund window. If the Vault has a creator registered for the anchor post, it must match the seller.
- The buyer signs the payment token's EIP-3009 `ReceiveWithAuthorization`, naming the escrow address as the recipient. `depositNonce` binds the chain ID, escrow, token, Router, and Vault addresses, the full order terms, and the signature validity window into one hash. A refund window of `0` defaults to seven days in both the hash and the stored order. Explicit windows use whole days and range from three to seven days.
- A caller holding the `DEPOSITOR` role submits the buyer's signature. The contract checks that the order ID is unused, the block timestamp is within the signature's validity window, and the signature nonce matches the same terms. After calling the token, it checks that the payer and escrow balances changed by exactly the order amount. Once funded, the order enters `FUNDED` with `stateNonce` set to `1`, and escrow adds the held amount to `totalLiability`.

### Order states and caller permissions

`getOrder(orderId)` returns one of four states, `NONE`, `FUNDED`, `RELEASED`, or `REFUNDED`. Result readiness, the refund window, holds, and release preparation are fields on a `FUNDED` order. While the payment screen shows deposit confirmation in progress, the Facilitator is waiting for the receipt and matching deposit event to reach the required confirmation depth. The screen can also show payment and result progress from Server. [Deposit events](docs/giwa-sepolia.en.md#read-calls-and-transaction-logs)

```mermaid
stateDiagram-v2
    state "Before deposit · NONE" as Unfunded
    state "Funds held · FUNDED" as Funded
    state "Funds released · RELEASED" as Released
    state "Full refund · REFUNDED" as Refunded
    [*] --> Unfunded
    Unfunded --> Funded: deposit · Validate payment authorization
    Funded --> Funded: Record result, change hold, prepare release
    Funded --> Released: executeSettlement · Release conditions met
    Funded --> Refunded: refund · Refund approved
```

| Operation       | Caller and conditions                                                                                                                                                                                        | Events to inspect           |
| --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------- |
| Deposit         | A `DEPOSITOR` calls `deposit`. The payment token moves into escrow and the contract records the amount held for the order.                                                                                   | `Deposited`                 |
| Record result   | A `RESULT_RECORDER` calls `markResultReady` to record the result hash once. The contract uses the current block timestamp to set the refund deadline.                                                        | `ResultReady`               |
| Change hold     | A `GUARDIAN` calls `setHold`. The contract cancels any prepared operation and updates the hold flag and `stateNonce`.                                                                                        | `HoldSet`                   |
| Prepare release | After the refund window closes, a `SETTLER` calls `prepareSettlement` to record an operation ID, settlement terms hash (`economicHash`), and execution expiry. Preparation fails while the order is on hold. | `SettlementPrepared`        |
| Release         | A `SETTLER` calls `executeSettlement` once both the safety and preparation delays have elapsed. Router distribution and the order's `RELEASED` state take effect in the same transaction.                    | `EscrowSettled`, `Released` |
| Refund          | A `REFUNDER` calls `refund` on a `FUNDED` order. The contract cancels any prepared operation and returns the full amount to the original payer without fees.                                                 | `Refunded`                  |

### Release timing and retries

Deposits and releases use separate pause flags. The owner or a `GUARDIAN` can pause either flow, and the owner can resume it. Preparing or executing a release checks both the order's hold status and the release pause flag.

- `refundUntil` is the result-recording block timestamp plus the order's refund window. A release can execute from one hour after `refundUntil`, and `executeSettlement` also requires one hour to elapse after `preparedAt`. The prepared operation's `validUntil` must be more than one hour and at most one day after preparation. Execution must occur before expiry.
- Recording a result, changing a hold, preparing or executing a release, and refunding all use the latest `stateNonce`. If preparation expires, read `getOrder` and `operations`, cancel the prepared operation with an authorized `setHold` call, then prepare with a new operation ID. Lifting a hold still requires a new operation ID and an updated nonce for the next preparation. Refunds also require an unused operation ID and an expiry after execution time and at most one day later.
- At release, escrow approves the Router to spend only the order amount. The Router verifies the registered escrow and operation ID and consumes the release identifier tied to the order and execution slice in the Vault. It distributes funds to the seller and Treasury fixed at deposit and to the Vault. Escrow then resets its token allowance. State changes, funds, and logs are committed in one transaction. [Router `settleEscrow`](contracts/RevenueRouterV2.sol)
- Service policy determines valid refund reasons and timing. The contract allows a `REFUNDER` to refund even while the order is on hold. It checks the `FUNDED` state, operation validity, and exact amount returned to the original payer. After release or refund, it deducts the amount from `totalLiability`.

## On-chain review

GIWA Sepolia uses chain ID `91342`. Use the deployment reference for contract addresses and Explorer verification status. Read the Router at the **proxy address** using the ABI in `RevenueRouterV2.json`. The same ABI decodes settlement events emitted by the proxy. [Deployment addresses and source verification status](docs/giwa-sepolia.en.md) · [GIWA network documentation](https://docs.giwa.io/get-started/connect-to-giwa)

| Check               | Read functions or events                                                                                                 | What to match                                                                                                                                        |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| Router linkage      | `VERSION()`, `REVENUE_POLICY()`, `token()`, `vault()`                                                                    | In the shared source, the version and revenue policy are both `2`. Match the payment asset and Vault addresses against the deployment configuration. |
| Vault registration  | `routerForToken(token)`, `paymentAssetConfigs(token)`, `routers(router)`                                                 | Check that the token is active and that its Router proxy is registered.                                                                              |
| Service integration | `ServiceEscrow.token()`, `router()`, and the Router's `serviceEscrows(escrow)`                                           | Check that escrow and the Router use the same token and that the Router allows the escrow to release funds.                                          |
| Pause flags         | Router's `paused()` and `serviceReleasePaused()`, Vault's `paused()`, escrow's `depositsPaused()` and `releasesPaused()` | Check post payments, Vault staking, escrow deposits, and escrow releases separately.                                                                 |
| Transaction tracing | Proxy's `Settled` and `EscrowSettled`, escrow's `Deposited`, `Released`, and `Refunded`                                  | Compare the emitter, purchase or order ID, payer, and amount with the original request. Read the current order state via `getOrder(orderId)`.        |

### Router read example

Run the example from the repository root after installing dependencies. Set `ROUTER_PROXY` to the `RevenueRouterProxy` address from the deployment reference. The example reads the chain ID and public proxy values through a public RPC endpoint. [GIWA Sepolia address table](docs/giwa-sepolia.en.md#deployed-addresses-and-contract-roles)

```sh
ROUTER_PROXY=0xb4156225e9c81cE07Da46Db2B7e463cB3d424d5b node --input-type=module <<'JS'
import { readFile } from 'node:fs/promises';
import { createPublicClient, getAddress, http } from 'viem';
import { giwaSepolia } from 'viem/chains';

const abi = JSON.parse(
  await readFile('abi/RevenueRouterV2.json', 'utf8'),
);
const address = getAddress(process.env.ROUTER_PROXY);
const client = createPublicClient({
  chain: giwaSepolia,
  transport: http('https://sepolia-rpc.giwa.io'),
});
const chainId = await client.getChainId();
if (chainId !== giwaSepolia.id) throw new Error('Unexpected chain ID');

const [version, policy, vault] = await Promise.all(
  ['VERSION', 'REVENUE_POLICY', 'vault'].map((functionName) =>
    client.readContract({ address, abi, functionName }),
  ),
);
console.log({
  chainId,
  version: version.toString(),
  revenuePolicy: policy.toString(),
  vault,
});
JS
```

## Build, tests, and ABIs

Use Node.js 22.13.0 or later, Corepack, and Yarn 4.9.2. Hardhat 3.9.1 uses Solidity 0.8.28 with the optimizer enabled at 200 runs in both build profiles. [Package](package.json) · [Hardhat configuration](hardhat.config.ts)

```sh
git clone https://github.com/Boutlet/contracts.git
cd contracts
corepack enable
yarn install --immutable
yarn check
```

Run individual checks with `yarn build`, `yarn typecheck`, `yarn test`, or `yarn test:solidity`. Hardhat writes build artifacts to `artifacts/`. Each contract artifact contains its generated ABI in the `abi` field. The [ABI directory](abi/) includes public call and event interfaces for all four contracts.

## Deployment and verification

The documented addresses are on [GIWA Sepolia](docs/giwa-sepolia.en.md#deployed-addresses-and-contract-roles). Refer to the deployment guide for local preparation, role assignments, and explorer verification. Verify the Router proxy and implementation separately using the compiler input and constructor arguments from their respective deployments. [Deployment guide](docs/giwa-sepolia.en.md#building-locally-and-verifying-deployed-source)

## Mainnet plans

After Phase 4, the mainnet plan is to let sellers set a Curation Vault revenue share of 0–10% for their own products.

## License

The contracts are published under the [MIT License](LICENSE).
