import { createRequire } from 'node:module';
import { resolve } from 'node:path';

import hardhatToolboxViemPlugin from '@nomicfoundation/hardhat-toolbox-viem';
import { config as dotenvConfig } from 'dotenv';
import { configVariable, defineConfig } from 'hardhat/config';

dotenvConfig({ path: resolve(import.meta.dirname, '.env') });

const require = createRequire(import.meta.url);
// 배포와 검증에 사용한 컴파일러 설정을 로컬 빌드에도 적용한다.
const compiler = {
  version: '0.8.28',
  path: require.resolve('solc/soljson.js'),
  settings: {
    optimizer: { enabled: true, runs: 200 },
    outputSelection: { '*': { '*': ['storageLayout'] } },
  },
};

const giwaChainId = Number(process.env.GIWA_CHAIN_ID ?? '91342');
const giwaChainType = process.env.GIWA_CHAIN_TYPE === 'l1' ? 'l1' : 'op';

export default defineConfig({
  plugins: [hardhatToolboxViemPlugin],

  solidity: {
    profiles: {
      default: { compilers: [compiler] },
      production: { compilers: [compiler] },
    },
  },

  networks: {
    hardhatMainnet: {
      type: 'edr-simulated',
      chainType: 'l1',
    },

    hardhatOp: {
      type: 'edr-simulated',
      chainType: 'op',
    },

    giwaSepolia: {
      type: 'http',
      chainType: giwaChainType,
      url: configVariable('GIWA_RPC_URL'),
      chainId: giwaChainId,
      accounts: [configVariable('GIWA_DEPLOYER_PRIVATE_KEY')],
    },
  },

  chainDescriptors: {
    91342: {
      name: 'GIWA Sepolia',
      blockExplorers: {
        blockscout: {
          name: 'GIWA Sepolia Explorer',
          url: 'https://sepolia-explorer.giwa.io',
          apiUrl: 'https://sepolia-explorer.giwa.io/api',
        },
      },
    },
  },

  verify: {
    blockscout: {
      enabled: true,
    },
    etherscan: {
      enabled: false,
    },
    sourcify: {
      enabled: false,
    },
  },
});
