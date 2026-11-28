import assert from 'node:assert/strict';

import { network } from 'hardhat';
import {
  type Address,
  encodeFunctionData,
  getAddress,
  type Hex,
  isAddress,
  parseAbi,
  zeroAddress,
} from 'viem';

const GIWA_SEPOLIA_CHAIN_ID = 91342;
const SECONDS_PER_DAY = 86_400n;
const MAX_UINT128 = (1n << 128n) - 1n;

function addressEnv(name: string, fallback?: Address): Address {
  const value = process.env[name]?.trim() || fallback;
  if (!value || !isAddress(value) || value.toLowerCase() === zeroAddress)
    throw new Error(`${name} must be a valid non-zero address`);
  return getAddress(value);
}

function integerEnv(name: string, fallback: bigint) {
  const value = process.env[name]?.trim();
  if (!value) return fallback;
  if (!/^\d+$/.test(value)) throw new Error(`${name} must be an unsigned integer`);
  return BigInt(value);
}

const { viem, networkName, networkConfig } = await network.create();
const simulated = networkName === 'hardhatOp' && networkConfig.type === 'edr-simulated';
if (!simulated && (networkName !== 'giwaSepolia' || networkConfig.type !== 'http'))
  throw new Error('Choose giwaSepolia for deployment or hardhatOp for local simulation');

const publicClient = await viem.getPublicClient();
const chainId = await publicClient.getChainId();
if (!simulated && chainId !== GIWA_SEPOLIA_CHAIN_ID)
  throw new Error(
    `Expected GIWA Sepolia chain ID ${GIWA_SEPOLIA_CHAIN_ID}, received ${chainId}`,
  );

const [deployer, localSigner, localTreasury, localFacilitator] =
  await viem.getWalletClients();
if (!deployer) throw new Error('A deployer account is required');
const deployerAddress = getAddress(deployer.account.address);

const curationSigner = addressEnv(
  'CURATION_SIGNER_ADDRESS',
  simulated ? localSigner?.account.address : undefined,
);
const treasury = addressEnv(
  'TREASURY_ADDRESS',
  simulated ? localTreasury?.account.address : undefined,
);
const facilitator = addressEnv(
  'FACILITATOR_ADDRESS',
  simulated ? localFacilitator?.account.address : undefined,
);
const vaultOwner = addressEnv('VAULT_OWNER_ADDRESS', deployerAddress);
const routerOwner = addressEnv('ROUTER_OWNER_ADDRESS', deployerAddress);
const escrowOwner = addressEnv('ESCROW_OWNER_ADDRESS', deployerAddress);

const minStake = integerEnv('MIN_STAKE_ATOMIC', 1_000_000n);
const maxStake = integerEnv('MAX_STAKE_PER_POSITION_ATOMIC', 100_000_000n);
const cooldown = integerEnv('WITHDRAWAL_COOLDOWN_SECONDS', SECONDS_PER_DAY);
if (minStake === 0n || minStake > maxStake || maxStake > MAX_UINT128)
  throw new Error('Stake bounds must satisfy 0 < minimum <= maximum <= uint128 max');
if (cooldown < 3_600n || cooldown > 30n * SECONDS_PER_DAY)
  throw new Error('Withdrawal cooldown must be between 1 hour and 30 days');

console.log(`Network: ${networkName} (${chainId})`);
// 로컬 배포 경로에서도 실제 운영 계약과 같은 연결 순서를 검증한다.
const token = simulated
  ? (await viem.deployContract('MockPaymentAsset', ['Mock USD Coin', 'mUSDC', 6])).address
  : addressEnv('TUSDC_ADDRESS');
const code = await publicClient.getCode({ address: token });
if (!code || code === '0x')
  throw new Error('TUSDC_ADDRESS must point to a token contract');
const decimals = await publicClient.readContract({
  address: token,
  abi: parseAbi(['function decimals() view returns (uint8)']),
  functionName: 'decimals',
});
assert.equal(decimals, 6, 'The deployment expects a six-decimal test USDC token');

async function writeAndWait(transaction: Promise<Hex>, label: string) {
  const hash = await transaction;
  const receipt = await publicClient.waitForTransactionReceipt({ hash });
  if (receipt.status !== 'success') throw new Error(`${label} reverted: ${hash}`);
  console.log(`${label}: ${hash}`);
}

// 새 계약은 배포자가 연결을 완료한 뒤 필요에 따라 차기 소유자에게 넘긴다.
const vault = await viem.deployContract('CurationVaultV3', [
  curationSigner,
  deployerAddress,
  cooldown,
]);
console.log(`CurationVaultV3: ${vault.address}`);

const implementation = await viem.deployContract('RevenueRouterV2', [
  token,
  vault.address,
]);
console.log(`RevenueRouterV2: ${implementation.address}`);
const proxy = await viem.deployContract('RevenueRouterProxy', [
  implementation.address,
  encodeFunctionData({
    abi: implementation.abi,
    functionName: 'initialize',
    args: [treasury, deployerAddress],
  }),
]);
const router = await viem.getContractAt('RevenueRouterV2', proxy.address);
console.log(`RevenueRouterProxy: ${router.address}`);

await writeAndWait(
  vault.write.setStakeAsset([token, true, minStake, maxStake]),
  'vault.setStakeAsset',
);
await writeAndWait(vault.write.setPaymentAsset([token, true]), 'vault.setPaymentAsset');
await writeAndWait(vault.write.setRouter([router.address, true]), 'vault.setRouter');
await writeAndWait(
  router.write.setFacilitator([facilitator, true]),
  'router.setFacilitator',
);

const escrow = await viem.deployContract('ServiceEscrow', [
  token,
  router.address,
  deployerAddress,
]);
console.log(`ServiceEscrow: ${escrow.address}`);
// 서비스 대금은 운영 역할과 환불 흐름을 별도로 검토한 후 받을 수 있게 한다.
await writeAndWait(escrow.write.setPaused([true, true]), 'escrow.setPaused');
await writeAndWait(
  router.write.setServiceEscrow([escrow.address, true]),
  'router.setServiceEscrow',
);

const [
  vaultVersion,
  vaultPolicy,
  stakeConfig,
  paymentEnabled,
  registeredRouter,
  actualSigner,
  actualCooldown,
] = await Promise.all([
  vault.read.VERSION(),
  vault.read.REVENUE_POLICY(),
  vault.read.stakeAssetConfigs([token]),
  vault.read.paymentAssetConfigs([token]),
  vault.read.routerForToken([token]),
  vault.read.curationSigner(),
  vault.read.withdrawalCooldown(),
]);
assert.equal(vaultVersion, 3n, 'Vault version');
assert.equal(vaultPolicy, 2n, 'Vault revenue policy');
assert.deepEqual(stakeConfig, [true, minStake, maxStake], 'Vault stake configuration');
assert.equal(paymentEnabled, true, 'Vault payment token enabled');
assert.equal(
  getAddress(registeredRouter),
  getAddress(router.address),
  'Vault Router proxy',
);
assert.equal(getAddress(actualSigner), curationSigner, 'Vault curation signer');
assert.equal(actualCooldown, cooldown, 'Vault withdrawal cooldown');

const [
  routerVersion,
  routerPolicy,
  routerToken,
  routerVault,
  actualTreasury,
  facilitatorAllowed,
  escrowAllowed,
] = await Promise.all([
  router.read.VERSION(),
  router.read.REVENUE_POLICY(),
  router.read.token(),
  router.read.vault(),
  router.read.treasury(),
  router.read.facilitators([facilitator]),
  router.read.serviceEscrows([escrow.address]),
]);
assert.equal(routerVersion, 2n, 'Router version');
assert.equal(routerPolicy, vaultPolicy, 'Router revenue policy');
assert.equal(getAddress(routerToken), getAddress(token), 'Router payment token');
assert.equal(getAddress(routerVault), getAddress(vault.address), 'Router Vault');
assert.equal(getAddress(actualTreasury), treasury, 'Router Treasury');
assert.equal(facilitatorAllowed, true, 'Router facilitator allowed');
assert.equal(escrowAllowed, true, 'Router escrow allowed');

const [escrowVersion, escrowToken, escrowRouter, depositsPaused, releasesPaused] =
  await Promise.all([
    escrow.read.VERSION(),
    escrow.read.token(),
    escrow.read.router(),
    escrow.read.depositsPaused(),
    escrow.read.releasesPaused(),
  ]);
assert.equal(escrowVersion, 1n, 'Escrow version');
assert.equal(getAddress(escrowToken), getAddress(token), 'Escrow payment token');
assert.equal(getAddress(escrowRouter), getAddress(router.address), 'Escrow Router proxy');
assert.equal(depositsPaused, true, 'Escrow deposits paused');
assert.equal(releasesPaused, true, 'Escrow releases paused');

async function handoffOwnership(
  label: string,
  nextOwner: Address,
  owner: () => Promise<Address>,
  transfer: (recipient: Address) => Promise<Hex>,
  pendingOwner: () => Promise<Address>,
) {
  assert.equal(getAddress(await owner()), deployerAddress, `${label} initial owner`);
  if (nextOwner === deployerAddress) return;
  await writeAndWait(transfer(nextOwner), `${label}.transferOwnership`);
  assert.equal(getAddress(await pendingOwner()), nextOwner, `${label} pending owner`);
  console.log(`${label} pending owner ${nextOwner} must call acceptOwnership()`);
}

await handoffOwnership(
  'vault',
  vaultOwner,
  () => vault.read.owner(),
  (recipient) => vault.write.transferOwnership([recipient]),
  () => vault.read.pendingOwner(),
);
await handoffOwnership(
  'router',
  routerOwner,
  () => router.read.owner(),
  (recipient) => router.write.transferOwnership([recipient]),
  () => router.read.pendingOwner(),
);
await handoffOwnership(
  'escrow',
  escrowOwner,
  () => escrow.read.owner(),
  (recipient) => escrow.write.transferOwnership([recipient]),
  () => escrow.read.pendingOwner(),
);

console.log(`Test USDC: ${token}`);
console.log('Deployment checks passed. Service escrow deposits and releases are paused.');
