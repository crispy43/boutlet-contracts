# Boutlet Contracts

Public Solidity contracts for Boutlet's onchain paywall settlement and curation
revenue system.

The system accepts USDC payments authorized with EIP-3009, routes each payment
between the creator, active curators, and the protocol treasury, and lets
curators stake USDC on posts using server-authorized EIP-712 messages.

> **Testnet notice**
>
> The deployment documented below is on GIWA Sepolia and uses test USDC. The
> contracts are provided as-is under the MIT License. Publication and explorer
> verification do not constitute a security audit.

## Contents

- [Architecture](#architecture)
- [Revenue distribution](#revenue-distribution)
- [Contracts](#contracts)
- [GIWA Sepolia deployment](#giwa-sepolia-deployment)
- [Requirements and installation](#requirements-and-installation)
- [Environment variables](#environment-variables)
- [Build and test](#build-and-test)
- [Deploy](#deploy)
- [Verify deployed contracts](#verify-deployed-contracts)
- [Security and administration](#security-and-administration)
- [License](#license)

## Architecture

```mermaid
flowchart LR
    Payer["Payer\nEIP-3009 authorization"] -->|USDC payment| Proxy["RevenueRouterProxy\nERC-1967 proxy"]
    Facilitator["Authorized facilitator"] -->|settle| Proxy
    Proxy -. delegatecall .-> Router["RevenueRouter\nUUPS implementation"]
    Router -->|90% or 97%| Creator[Creator]
    Router -->|3%| Treasury[Treasury]
    Router -->|7% when curation is active| Vault["CurationVault"]
    Curator[Curator] -->|authorized USDC stake| Vault
    Vault -->|claim / exit| Curator
```

`RevenueRouterProxy` is the stable application-facing address. It delegates to
the UUPS-compatible `RevenueRouter` implementation. `CurationVault` is not
upgradeable and is connected to exactly one router proxy after deployment.

Settlement and staking are deliberately separated:

- A facilitator submits an EIP-3009 USDC authorization to `RevenueRouter`.
- The router binds the authorization to the chain, router, token, post,
  paywall, purchase, creator, payer, amount, and validity window.
- When a post has an active curation position, the router sends the curator
  share to `CurationVault` for weighted distribution.
- Curator positions require an EIP-712 authorization from the configured
  curation signer. This prevents unauthorized actors from taking an early
  sequence position.

## Revenue distribution

| Curation state | Creator | Curators | Treasury |
| --- | ---: | ---: | ---: |
| No active curation | 97% | 0% | 3% |
| Active curation | 90% | 7% | 3% |

Curator reward weight favors earlier positions and remains fixed for the life
of a position:

```text
priorityBps(sequence) = 10,000 + floor(10,000 / sequence)
```

For example, sequence 1 receives a 2.0x multiplier, sequence 2 receives 1.5x,
and later positions converge toward 1.0x. A position that requests exit stops
earning new rewards immediately and can withdraw principal after the configured
cooldown.

## Contracts

| Contract | Upgradeability | Responsibility |
| --- | --- | --- |
| [`CurationVault.sol`](./contracts/CurationVault.sol) | Non-upgradeable | Holds curator principal, registers posts with the first authorized stake, accounts for weighted rewards, and manages claims and exits. |
| [`RevenueRouter.sol`](./contracts/RevenueRouter.sol) | UUPS implementation | Validates settlements, consumes EIP-3009 authorizations, prevents purchase replay, and distributes revenue. |
| [`RevenueRouterProxy.sol`](./contracts/RevenueRouterProxy.sol) | ERC-1967 proxy | Stable router address and storage. The constructor atomically calls `RevenueRouter.initialize`. |
| [`MockEIP3009USDC.sol`](./contracts/mocks/MockEIP3009USDC.sol) | Test only | Local EIP-2612/EIP-3009 token used by the Solidity test suite. |

The integration and security behavior is covered by
[`RevenueSystem.t.sol`](./contracts/RevenueSystem.t.sol), including proxy
initialization, upgrades, settlement replay protection, creator binding,
staking authorization, permits, reward accounting, cooldowns, pause behavior,
and token recovery restrictions.

## GIWA Sepolia deployment

Deployment information below was last updated on **2026-07-29**.

### Network

| Property | Value |
| --- | --- |
| Network | GIWA Sepolia |
| Chain ID | `91342` |
| Chain type | OP Stack L2 |
| Native currency | ETH |
| RPC | `https://sepolia-rpc.giwa.io` |
| Explorer | [sepolia-explorer.giwa.io](https://sepolia-explorer.giwa.io) |

### Deployed contracts

| Component | Address | Notes |
| --- | --- | --- |
| CurationVault | [`0x2c3B7B9CE2c02116E99ADABBcA4bb4d8c21d6939`](https://sepolia-explorer.giwa.io/address/0x2c3B7B9CE2c02116E99ADABBcA4bb4d8c21d6939) | Non-upgradeable vault, version 2 |
| RevenueRouter proxy | [`0x29583413730b9aE9D7b044c1248013249B6E475C`](https://sepolia-explorer.giwa.io/address/0x29583413730b9aE9D7b044c1248013249B6E475C) | **Use this address for application integration** |
| RevenueRouter implementation | [`0x24f3b3821d4F81B0A0829AAe3634e1906Df375BD`](https://sepolia-explorer.giwa.io/address/0x24f3b3821d4F81B0A0829AAe3634e1906Df375BD) | UUPS implementation behind the proxy |
| Test USDC | [`0xcb186a74921d821210d60edee0423bd11e90c3ec`](https://sepolia-explorer.giwa.io/address/0xcb186a74921d821210d60edee0423bd11e90c3ec) | 6-decimal EIP-3009-compatible test token |

### Deployment-time configuration

These values are public onchain configuration. Administrative values may change
after deployment; query the contracts for the current state.

| Role or setting | Value |
| --- | --- |
| Curation signer | [`0x44eb56E4E00e2B42630d1Ca37279D01525E6Ec83`](https://sepolia-explorer.giwa.io/address/0x44eb56E4E00e2B42630d1Ca37279D01525E6Ec83) |
| Treasury | [`0xe39858a45A53ff096fB388E065EA80F750d3B2f5`](https://sepolia-explorer.giwa.io/address/0xe39858a45A53ff096fB388E065EA80F750d3B2f5) |
| Facilitator | [`0x422D9eB0E330caB70b93C6BaD1fc64FD593D9166`](https://sepolia-explorer.giwa.io/address/0x422D9eB0E330caB70b93C6BaD1fc64FD593D9166) |
| Deployment/initial owner | [`0x5b06bF93d278B9A27735521E7e08ad6A8911130D`](https://sepolia-explorer.giwa.io/address/0x5b06bF93d278B9A27735521E7e08ad6A8911130D) |
| Minimum stake | `1,000,000` atomic USDC (`1 USDC`) |
| Maximum stake per position | `100,000,000` atomic USDC (`100 USDC`) |
| Withdrawal cooldown | `86,400` seconds (`24 hours`) |

## Requirements and installation

### Prerequisites

- Node.js 22 or newer
- Corepack
- Yarn 4.9.2, selected through the repository's `packageManager` field
- `jq` only when preparing Standard JSON files for manual explorer verification
- GIWA Sepolia ETH for deployment transactions

Clone and install:

```bash
git clone https://github.com/crispy43/boutlet-contracts.git
cd boutlet-contracts
corepack enable
yarn install --immutable
```

Run the complete local check after installation:

```bash
yarn check
```

## Environment variables

Create a local environment file:

```bash
cp .env.example .env
```

Never commit `.env` or any private key. Environment files are ignored by Git,
except for the public `.env.example` template.

### Network and deployer

| Variable | Required | Description |
| --- | --- | --- |
| `GIWA_RPC_URL` | Yes | GIWA Sepolia JSON-RPC URL. Default: `https://sepolia-rpc.giwa.io`. |
| `GIWA_CHAIN_ID` | No | Expected chain ID. Default: `91342`. |
| `GIWA_CHAIN_TYPE` | No | Hardhat chain type. Use `op` for GIWA Sepolia. |
| `GIWA_DEPLOYER_PRIVATE_KEY` | Deployment only | Private key that funds and submits deployment/configuration transactions. Never publish a real value. |

### Contract configuration

| Variable | Required | Description |
| --- | --- | --- |
| `TUSDC_ADDRESS` | Yes | EIP-3009-compatible USDC contract. The deploy script rejects an address with no bytecode. |
| `CURATION_SIGNER_ADDRESS` | Yes | EOA or ERC-1271 signer that authorizes curator positions through EIP-712 signatures. |
| `TREASURY_ADDRESS` | Yes | Recipient of the 3% protocol share. |
| `FACILITATOR_ADDRESS` | One of the facilitator options | Address allowed to call `RevenueRouter.settle`. Preferred when only the public address is required. |
| `FACILITATOR_PRIVATE_KEY` | One of the facilitator options | Alternative from which the deploy script derives the facilitator address. Avoid this option unless the secret is already required locally. |
| `VAULT_OWNER_ADDRESS` | No | Final owner proposed through `CurationVault.transferOwnership`. If omitted, the deployer remains owner. |
| `ROUTER_OWNER_ADDRESS` | No | Final owner proposed through the proxy's `RevenueRouter.transferOwnership`. If omitted, the deployer remains owner. |

`FACILITATOR_ADDRESS` takes precedence when both facilitator variables are set.

> **Zero-address warning:** the deploy script treats `VAULT_OWNER_ADDRESS` and
> `ROUTER_OWNER_ADDRESS` as configured whenever the variables exist. If you do
> not want to transfer ownership, remove or comment out those lines instead of
> leaving them set to `0x0000000000000000000000000000000000000000`.

### Economic parameters

Values are unsigned integers in atomic USDC units or seconds.

| Variable | Default | Constraint or meaning |
| --- | ---: | --- |
| `MIN_STAKE_ATOMIC` | `1000000` | Must be greater than zero and no greater than the maximum stake. |
| `MAX_STAKE_PER_POSITION_ATOMIC` | `100000000` | Must fit in `uint128`. |
| `WITHDRAWAL_COOLDOWN_SECONDS` | `86400` | Must be between 1 hour and 30 days. |

## Build and test

```bash
# Compile with the default profile
yarn build

# Type-check TypeScript
yarn typecheck

# Run all configured Hardhat tests
yarn test

# Run Solidity tests explicitly
yarn test:solidity

# Build, type-check, and test
yarn check
```

The Hardhat configuration contains two Solidity profiles:

| Profile | Solidity | Optimizer | Intended use |
| --- | --- | --- | --- |
| `default` | `0.8.28` | Disabled | Tests, the included deployment script, and reproduction of the documented GIWA Sepolia deployment |
| `production` | `0.8.28` | Enabled, 200 runs | Future optimized deployments when explicitly selected |

The documented deployed bytecode was compiled with the `default` profile. Do
not use the `production` profile when attempting to reproduce or verify those
addresses.

## Deploy

Populate `.env`, fund the deployer with GIWA Sepolia ETH, and run:

```bash
yarn deploy:revenue:giwa
```

The script explicitly uses `--build-profile default` and performs the following
steps:

1. Deploy `CurationVault` with the deployer as temporary owner.
2. Deploy the `RevenueRouter` implementation with immutable USDC and vault
   addresses.
3. Deploy `RevenueRouterProxy` and atomically delegatecall
   `RevenueRouter.initialize(treasury, deployer)` in its constructor.
4. Permanently connect `CurationVault` to the router proxy.
5. Allow the configured facilitator through the proxy.
6. Read all critical configuration back from the chain.
7. Start optional two-step ownership transfers.
8. Print application-facing addresses.

If either owner is transferred, the target account or multisig must separately
call `acceptOwnership()` to complete the two-step process. Until acceptance,
the previous owner remains active.

Applications must set `ROUTER_ADDRESS` to the **proxy**, not to the
implementation:

```text
CURATION_VAULT_ADDRESS=<new vault address>
ROUTER_ADDRESS=<new proxy address>
ROUTER_IMPLEMENTATION_ADDRESS=<new implementation address>
```

## Verify deployed contracts

### Reproducible compiler settings

The documented GIWA Sepolia deployment uses:

| Setting | Value |
| --- | --- |
| Compiler | `v0.8.28+commit.7893614a` |
| Hardhat build profile | `default` |
| Optimizer | Disabled |
| EVM version | `cancun` |
| viaIR | Disabled |
| OpenZeppelin Contracts | `5.6.1` |
| License | MIT |

The local creation bytecode produced by these locked dependencies and settings
matches the three deployment transactions.

### Verify with Hardhat

No Blockscout API key is required. The network and explorer are configured in
[`hardhat.config.ts`](./hardhat.config.ts).

#### CurationVault

```bash
yarn hardhat verify blockscout \
  --network giwaSepolia \
  --build-profile default \
  --contract contracts/CurationVault.sol:CurationVault \
  0x2c3B7B9CE2c02116E99ADABBcA4bb4d8c21d6939 \
  0xcb186a74921d821210d60edee0423bd11e90c3ec \
  0x44eb56E4E00e2B42630d1Ca37279D01525E6Ec83 \
  0x5b06bF93d278B9A27735521E7e08ad6A8911130D \
  1000000 \
  100000000 \
  86400
```

#### RevenueRouter implementation

```bash
yarn hardhat verify blockscout \
  --network giwaSepolia \
  --build-profile default \
  --contract contracts/RevenueRouter.sol:RevenueRouter \
  0x24f3b3821d4F81B0A0829AAe3634e1906Df375BD \
  0xcb186a74921d821210d60edee0423bd11e90c3ec \
  0x2c3B7B9CE2c02116E99ADABBcA4bb4d8c21d6939
```

#### RevenueRouterProxy

```bash
yarn hardhat verify blockscout \
  --network giwaSepolia \
  --build-profile default \
  --contract contracts/RevenueRouterProxy.sol:RevenueRouterProxy \
  0x29583413730b9aE9D7b044c1248013249B6E475C \
  0x24f3b3821d4F81B0A0829AAe3634e1906Df375BD \
  0x485cc955000000000000000000000000e39858a45A53ff096fB388E065EA80F750d3B2f50000000000000000000000005b06bF93d278B9A27735521E7e08ad6A8911130D
```

The final proxy constructor argument is the ABI encoding of:

```solidity
RevenueRouter.initialize(
    0xe39858a45A53ff096fB388E065EA80F750d3B2f5, // treasury
    0x5b06bF93d278B9A27735521E7e08ad6A8911130D  // initial owner
)
```

If the explorer returns `403 Forbidden` from its legacy `/api` endpoint, use
the Standard JSON Web UI workflow below. A 403 at this stage is an explorer or
edge-network response, not a constructor argument mismatch.

### Verify with the GIWA Explorer Web UI

First compile with the deployment-matching profile:

```bash
yarn build --build-profile default
```

Hardhat build-info files contain a wrapper around the Solidity Standard JSON
input. Extract only the `.input` object; do not upload the complete build-info
file.

```bash
# CurationVault
CURATION_BUILD_INFO_ID=$(jq -r '.buildInfoId' artifacts/contracts/CurationVault.sol/CurationVault.json)
jq '.input' "artifacts/build-info/${CURATION_BUILD_INFO_ID}.json" > /tmp/CurationVault.standard-input.json

# RevenueRouter implementation
ROUTER_BUILD_INFO_ID=$(jq -r '.buildInfoId' artifacts/contracts/RevenueRouter.sol/RevenueRouter.json)
jq '.input' "artifacts/build-info/${ROUTER_BUILD_INFO_ID}.json" > /tmp/RevenueRouter.standard-input.json

# RevenueRouterProxy
PROXY_BUILD_INFO_ID=$(jq -r '.buildInfoId' artifacts/contracts/RevenueRouterProxy.sol/RevenueRouterProxy.json)
jq '.input' "artifacts/build-info/${PROXY_BUILD_INFO_ID}.json" > /tmp/RevenueRouterProxy.standard-input.json
```

Open each verification page:

1. [CurationVault verification](https://sepolia-explorer.giwa.io/address/0x2c3B7B9CE2c02116E99ADABBcA4bb4d8c21d6939/contract-verification)
2. [RevenueRouter implementation verification](https://sepolia-explorer.giwa.io/address/0x24f3b3821d4F81B0A0829AAe3634e1906Df375BD/contract-verification)
3. [RevenueRouterProxy verification](https://sepolia-explorer.giwa.io/address/0x29583413730b9aE9D7b044c1248013249B6E475C/contract-verification)

For each contract:

1. Select **MIT License**.
2. Select **Solidity (Standard JSON input)**.
3. Select compiler **v0.8.28+commit.7893614a**.
4. Upload the corresponding `/tmp/*.standard-input.json` file.
5. Select automatic constructor argument detection if the option is shown.
6. Click **Verify & publish**.

Optimizer and EVM version fields may be hidden for Standard JSON verification;
their values are already embedded in the uploaded JSON. If the UI shows them,
use optimizer disabled and EVM version `cancun`.

If a contract-name field is shown, use the fully qualified name from the
Standard JSON source map:

| Contract | Fully qualified name |
| --- | --- |
| CurationVault | `project/contracts/CurationVault.sol:CurationVault` |
| RevenueRouter | `project/contracts/RevenueRouter.sol:RevenueRouter` |
| RevenueRouterProxy | `project/contracts/RevenueRouterProxy.sol:RevenueRouterProxy` |

Verify the implementation before the proxy so the explorer can display the
implementation ABI through the already detected EIP-1967 relationship.

## Security and administration

- `RevenueRouter` uses UUPS upgrades. Only the proxy owner can authorize an
  upgrade.
- A new router implementation is accepted only when its immutable USDC and
  vault addresses match the current configuration.
- The implementation constructor disables initializers. The proxy is
  initialized atomically during construction.
- `CurationVault.initializeRouter` can succeed only once and checks both USDC
  and vault configuration on the proposed router.
- Ownership transfers use OpenZeppelin `Ownable2Step` and require acceptance by
  the pending owner.
- Treasury changes use a separate two-step process through
  `beginTreasuryTransfer` and `acceptTreasury`.
- Settlement purchase IDs and stake authorization nonces are single-use.
- Pausing the router blocks settlement. Pausing the vault blocks new stakes but
  still allows claims and provides an emergency exit path for principal.
- Governance cannot recover the configured staking token from `CurationVault`.
- The router should normally retain no payment balance after a successful
  settlement.

Before a production deployment, obtain an independent security audit, use
multisig owners, rehearse upgrade and emergency procedures, and verify every
deployed implementation and proxy.

## License

This project is licensed under the [MIT License](./LICENSE).
