/**
 * GIWA Sepolia — CurationVault + UUPS RevenueRouter deployment.
 *
 * Deployment order:
 *   1. CurationVault (router is intentionally unset)
 *   2. RevenueRouter implementation (immutable USDC + vault)
 *   3. RevenueRouterProxy + atomic RevenueRouter.initialize(...)
 *   4. CurationVault.initializeRouter(proxy) — one-time link
 *   5. Allow the facilitator through the proxy
 *   6. Start two-step ownership transfers to the configured multisigs
 *
 * Required env:
 *   TUSDC_ADDRESS
 *   CURATION_SIGNER_ADDRESS
 *   TREASURY_ADDRESS
 *   FACILITATOR_ADDRESS (or FACILITATOR_PRIVATE_KEY)
 *
 * Recommended multisig env:
 *   VAULT_OWNER_ADDRESS
 *   ROUTER_OWNER_ADDRESS
 *
 * Optional economic params (atomic USDC / seconds):
 *   MIN_STAKE_ATOMIC                 default 1_000_000 (1 USDC)
 *   MAX_STAKE_PER_POSITION_ATOMIC    default 100_000_000 (100 USDC)
 *   WITHDRAWAL_COOLDOWN_SECONDS      default 86400 (24 hours)
 */

import { network } from 'hardhat';
import { type Address, encodeFunctionData, type Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';

const { viem, networkName } = await network.create();
const [deployer] = await viem.getWalletClients();
const publicClient = await viem.getPublicClient();
const deployerAddress = deployer.account.address;

const ZERO_ADDRESS = '0x0000000000000000000000000000000000000000' as Address;
const ZERO_KEY =
  '0x0000000000000000000000000000000000000000000000000000000000000000' as Hex;

function requiredAddress(name: string): Address {
  const value = process.env[name] as Address | undefined;
  if (!value || value.toLowerCase() === ZERO_ADDRESS) {
    throw new Error(`${name} must be set to a non-zero address`);
  }
  return value;
}

function bigintEnv(name: string, fallback: string): bigint {
  const value = process.env[name] ?? fallback;
  if (!/^\d+$/.test(value)) throw new Error(`${name} must be an unsigned integer`);
  return BigInt(value);
}

function resolveFacilitatorAddress(): Address {
  const explicit = process.env.FACILITATOR_ADDRESS as Address | undefined;
  if (explicit && explicit.toLowerCase() !== ZERO_ADDRESS) return explicit;

  const privateKey = process.env.FACILITATOR_PRIVATE_KEY as Hex | undefined;
  if (!privateKey || privateKey === ZERO_KEY) {
    throw new Error('FACILITATOR_ADDRESS or FACILITATOR_PRIVATE_KEY must be set');
  }
  return privateKeyToAccount(privateKey).address;
}

async function writeAndWait(hashPromise: Promise<Hex>, label: string) {
  const hash = await hashPromise;
  const receipt = await publicClient.waitForTransactionReceipt({ hash });
  if (receipt.status !== 'success') throw new Error(`${label} reverted: ${hash}`);
  console.log(`  ✓ ${label} (${hash.slice(0, 10)}…)`);
  return receipt;
}

const usdcAddress = requiredAddress('TUSDC_ADDRESS');
const curationSigner = requiredAddress('CURATION_SIGNER_ADDRESS');
const treasury = requiredAddress('TREASURY_ADDRESS');
const facilitatorAddress = resolveFacilitatorAddress();

const usdcCode = await publicClient.getCode({ address: usdcAddress });
if (!usdcCode || usdcCode === '0x') {
  throw new Error(
    [
      `TUSDC_ADDRESS has no contract code on network "${networkName}": ${usdcAddress}`,
      'For local deployment, keep `yarn contracts:node:local` running,',
      'run `yarn contracts:deploy:usdc:local`, update TUSDC_ADDRESS, and retry.',
    ].join('\n'),
  );
}

const finalVaultOwner = (process.env.VAULT_OWNER_ADDRESS ?? deployerAddress) as Address;
const finalRouterOwner = (process.env.ROUTER_OWNER_ADDRESS ?? deployerAddress) as Address;

const minStake = bigintEnv('MIN_STAKE_ATOMIC', '1000000');
const maxStakePerPosition = bigintEnv('MAX_STAKE_PER_POSITION_ATOMIC', '100000000');
const withdrawalCooldown = bigintEnv('WITHDRAWAL_COOLDOWN_SECONDS', '86400');

// Deploy with the deployer as temporary owner so all one-time wiring is atomic
// within this script. Ownership transfer to multisigs starts after verification.
const vault = await viem.deployContract('CurationVault', [
  usdcAddress,
  curationSigner,
  deployerAddress,
  minStake,
  maxStakePerPosition,
  withdrawalCooldown,
]);
console.log('CurationVault:', vault.address);

const routerImplementation = await viem.deployContract('RevenueRouter', [
  usdcAddress,
  vault.address,
]);
console.log('RevenueRouter implementation:', routerImplementation.address);

const initializationData = encodeFunctionData({
  abi: routerImplementation.abi,
  functionName: 'initialize',
  args: [treasury, deployerAddress],
});
const routerProxy = await viem.deployContract('RevenueRouterProxy', [
  routerImplementation.address,
  initializationData,
]);
const router = await viem.getContractAt('RevenueRouter', routerProxy.address);
console.log('RevenueRouter proxy:', router.address);

await writeAndWait(
  vault.write.initializeRouter([router.address]),
  'vault.initializeRouter',
);
await writeAndWait(
  router.write.setFacilitator([facilitatorAddress, true]),
  'router.setFacilitator',
);

await new Promise((resolve) => setTimeout(resolve, 10000));

const [
  vaultVersion,
  vaultUsdc,
  vaultRouter,
  routerUsdc,
  routerVault,
  routerTreasury,
  routerOwner,
  facilitatorAllowed,
] = await Promise.all([
  vault.read.VERSION(),
  vault.read.usdc(),
  vault.read.router(),
  router.read.usdc(),
  router.read.vault(),
  router.read.treasury(),
  router.read.owner(),
  router.read.facilitators([facilitatorAddress]),
]);

if (
  vaultVersion !== 2n ||
  vaultUsdc.toLowerCase() !== usdcAddress.toLowerCase() ||
  vaultRouter.toLowerCase() !== router.address.toLowerCase() ||
  routerUsdc.toLowerCase() !== usdcAddress.toLowerCase() ||
  routerVault.toLowerCase() !== vault.address.toLowerCase() ||
  routerTreasury.toLowerCase() !== treasury.toLowerCase() ||
  routerOwner.toLowerCase() !== deployerAddress.toLowerCase() ||
  !facilitatorAllowed
) {
  throw new Error('post-deploy proxy/configuration check failed');
}

if (finalVaultOwner.toLowerCase() !== deployerAddress.toLowerCase()) {
  await writeAndWait(
    vault.write.transferOwnership([finalVaultOwner]),
    'vault.transferOwnership (pending)',
  );
  console.log('  ! Final vault multisig must call acceptOwnership()');
}

if (finalRouterOwner.toLowerCase() !== deployerAddress.toLowerCase()) {
  await writeAndWait(
    router.write.transferOwnership([finalRouterOwner]),
    'router.transferOwnership (pending)',
  );
  console.log('  ! Final router multisig must call acceptOwnership()');
}

console.log('Post-deploy checks passed ✓');
console.log('\n--- application configuration ---');
console.log(`CURATION_VAULT_ADDRESS=${vault.address}`);
console.log(`ROUTER_ADDRESS=${router.address}`);
console.log(`ROUTER_IMPLEMENTATION_ADDRESS=${routerImplementation.address}`);
console.log(`TUSDC_ADDRESS=${usdcAddress}`);
console.log(`CURATION_SIGNER_ADDRESS=${curationSigner}`);
console.log(`TREASURY_ADDRESS=${treasury}`);
console.log(`FACILITATOR_ADDRESS=${facilitatorAddress}`);
