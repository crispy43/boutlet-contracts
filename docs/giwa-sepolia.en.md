# GIWA Sepolia Deployment Reference

[한국어](giwa-sepolia.md) · **English**

GIWA Sepolia uses chain ID `91342`. The Facilitator's x402 requests use `giwa-sepolia` as the network name. Check that the RPC endpoint or Explorer is on the same network before looking up addresses, receipts, or events. [GIWA network documentation](https://docs.giwa.io/get-started/connect-to-giwa)

The contract guide describes each contract's fund flows and state transitions and includes a Router read example and ABI links. [Smart contract guide](../README.en.md)

## Deployed addresses and contract roles

Boutlet deployed the following contracts to GIWA Sepolia. The proxy linkage and source verification status reflect the GIWA Explorer records checked on November 27, 2026.

| Contract                                   | Role                                                                                                                                                                                 | GIWA Explorer                                                                                                                                  | Source verification |
| ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------- | ------------------- |
| `CurationVaultV3`                          | Registers the Router for each payment asset and manages curation principal and revenue allocation for each post.                                                                     |                                                                                                                                                |                     |
| `RevenueRouterProxy`                       | ERC-1967 proxy that receives x402 settlement calls. It delegates execution to the implementation and retains initialized ownership, treasury, and settlement state in proxy storage. | [0xb4156225e9c81cE07Da46Db2B7e463cB3d424d5b](https://sepolia-explorer.giwa.io/address/0xb4156225e9c81cE07Da46Db2B7e463cB3d424d5b?tab=contract) | Verified            |
| `RevenueRouterV2` (current implementation) | Verifies payment authorizations and purchase identifiers, then distributes funds to the creator, Curation Vault, and Treasury.                                                       | [0x0745a9cd88bb031c983746e7ba1d90223827f1a5](https://sepolia-explorer.giwa.io/address/0x0745a9cd88bb031c983746e7ba1d90223827f1a5?tab=contract) | Verified            |
| `ServiceEscrow`                            | Holds each service order's funds. Once the applicable conditions are met, it releases funds through the Router or returns the full amount to the original payer.                     | [0xd5ea8952aeb77bb4e2d0bd38b313b330f7db308c](https://sepolia-explorer.giwa.io/address/0xd5ea8952aeb77bb4e2d0bd38b313b330f7db308c?tab=contract) | Verified            |

### Reading through the proxy

The proxy runs the implementation via `delegatecall`. The code comes from `RevenueRouterV2` and executes at the `RevenueRouterProxy` address against the proxy's storage. For post payments, the proxy registered for the payment asset is the x402 `payTo` address and the `to` address in the signed token authorization. Service deposits use `ServiceEscrow` as the recipient. Use the Router proxy address to match `settle` calls and `Settled` logs, and use the implementation ABI for calls and event decoding. [Proxy source](../contracts/RevenueRouterProxy.sol) · [Router source](../contracts/RevenueRouterV2.sol) · [Router ABI](../abi/RevenueRouterV2.json)

At the time of the check, `RevenueRouterProxy` pointed to the `RevenueRouterV2` implementation shown above. To check the linkage later, read the implementation address on the Explorer or read the proxy's ERC-1967 implementation slot. The slot is `bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)`. For transactions before an upgrade, check which implementation the proxy pointed to at the transaction's block.

## Read calls and transaction logs

| Check                       | Read function or event                                                   | What to verify                                                                                                                                            |
| --------------------------- | ------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Router proxy                | `token()`, `vault()`, `VERSION()`, `REVENUE_POLICY()`                    | Verify that the payment asset and Vault match the expected configuration. The Router in this repository uses `2` for both its version and revenue policy. |
| Vault                       | `routerForToken(token)`, `routers(router)`, `paymentAssetConfigs(token)` | Check that the proxy is registered as the Router for the token and that the token configuration is active.                                                |
| Service escrow              | `token()`, `router()`, and the Router's `serviceEscrows(escrow)`         | Check that escrow and the Router use the same payment token and that the Router allows this escrow to release funds.                                      |
| Post payment transaction    | `Settled` from the Router proxy                                          | Match the emitting address, `purchaseId`, `checkoutId`, payer, token, and amount in the receipt against the request.                                      |
| Service deposit transaction | Escrow's `Deposited` and `getOrder(orderId)`                             | Match the deposit log against the order ID, slice ID, and original payment terms. Read the current order state separately with `getOrder`.                |

If the Explorer provides a proxy read interface, call these functions against the proxy address. When querying via RPC, use the proxy address with the implementation ABI as well. [Vault ABI](../abi/CurationVaultV3.json) · [Escrow ABI](../abi/ServiceEscrow.json) · [Escrow order states](../README.en.md#order-states-and-caller-permissions)

## Deploying a new testnet instance

To deploy a fresh testnet instance, copy the environment template into a local file and fill in the deployment values. The deployer needs GIWA Sepolia ETH. Keep the deployer key in a local environment file or secret store. [Environment template](../.env.example)

```sh
cp .env.example .env
yarn deploy:revenue:giwa
```

| Variable                                                              | Purpose                                                                                      |
| --------------------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| `GIWA_RPC_URL`, `GIWA_DEPLOYER_PRIVATE_KEY`                           | Testnet RPC and the local key used to sign deployment transactions                           |
| `GIWA_CHAIN_ID`, `GIWA_CHAIN_TYPE`                                    | Network settings. Defaults are `91342` and `op`.                                             |
| `TUSDC_ADDRESS`                                                       | Address of the test token used for EIP-3009 payments and curation principal                  |
| `CURATION_SIGNER_ADDRESS`                                             | Public address that signs staking authorizations                                             |
| `TREASURY_ADDRESS`, `FACILITATOR_ADDRESS`                             | Protocol revenue recipient and the caller permitted to submit post settlements to the Router |
| `VAULT_OWNER_ADDRESS`, `ROUTER_OWNER_ADDRESS`, `ESCROW_OWNER_ADDRESS` | Optional addresses to propose as the respective contract owners                              |
| `MIN_STAKE_ATOMIC`, `MAX_STAKE_PER_POSITION_ATOMIC`                   | Per-position limits in atomic token units. Defaults are `1000000` and `100000000`.           |
| `WITHDRAWAL_COOLDOWN_SECONDS`                                         | Delay before a curation withdrawal. Defaults to `86400` seconds.                             |

The deployment script creates `CurationVaultV3`, then deploys a `RevenueRouterV2` implementation with the token and Vault addresses. It sets Router ownership and Treasury during proxy construction, registers the token and proxy in the Vault, and enables post settlement for the Facilitator. `ServiceEscrow` uses the proxy as its release path. The script pauses escrow deposits and releases before registering the escrow in the Router. [Deployment script](../scripts/deploy-revenue.ts)

To enable escrow, the owner assigns roles to the operators and opens deposits and releases once ready. If a new owner was proposed, that account calls `acceptOwnership()` to complete the transfer. Applications use the Router **proxy** address from the deployment output for settlement calls. [Escrow states and permissions](../README.en.md#order-states-and-caller-permissions)

Use the local simulation to check the deployment sequence with a mock payment token.

```sh
yarn hardhat run --build-profile production scripts/deploy-revenue.ts --network hardhatOp
```

## Building locally and verifying deployed source

Compile the contracts with the following commands from the repository root. `boutlet-contracts` uses Hardhat `3.9.1` and Solidity `0.8.28`, pinned as an npm dependency. Both the default and production build profiles enable the optimizer and set `runs: 200`. [Contracts package](../package.json) · [Hardhat configuration](../hardhat.config.ts)

```sh
corepack yarn install --immutable
corepack yarn build
```

Compilation writes its results to `artifacts/`. Use the ABIs in `abi/` to reproduce contract calls and event decoding. Verification requires the compiler input and constructor arguments from the deployment that created the address.

1. Locate the deployment transaction and the source and dependency versions used for it. Check the exact compiler version, optimizer settings, EVM target, and metadata settings.
2. Use the table below to check the constructor arguments in each address's deployment input. Proxy initialization uses the Treasury and initial owner from that deployment.
3. Check the Explorer's source verification result for each address and the implementation linked to the proxy. Solidity records source contents and file paths in its metadata. Even changing a comment can produce bytecode that differs from the deployment. Use the original compiler input for verification. [GIWA Hardhat verification guide](https://docs.giwa.io/giwa-chain/en/get-started/smart-contract/develop/hardhat)

| Contract             | Constructor argument order in the deployment transaction            |
| -------------------- | ------------------------------------------------------------------- |
| `CurationVaultV3`    | Curation signer, initial owner, withdrawal cooldown in seconds      |
| `RevenueRouterV2`    | Payment token, Vault                                                |
| `RevenueRouterProxy` | Router implementation, encoded `initialize(treasury, initialOwner)` |
| `ServiceEscrow`      | Payment token, Router proxy, initial owner                          |
