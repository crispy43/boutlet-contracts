# GIWA Sepolia 배포 참조

**한국어** · [English](giwa-sepolia.en.md)

GIWA Sepolia의 체인 ID는 `91342`입니다. Facilitator의 x402 요청에서 사용하는 네트워크 이름은 `giwa-sepolia`입니다. RPC나 Explorer에서 주소, 영수증, 이벤트를 조회하기 전에 같은 네트워크에 연결했는지 확인합니다. [GIWA 네트워크 문서](https://docs.giwa.io/get-started/connect-to-giwa)

스마트계약별 자금 흐름과 상태 전이, Router 읽기 예제와 ABI는 계약 가이드에서 확인할 수 있습니다. [스마트 계약 가이드](../README.md)

## 배포 주소와 계약 역할

아래 주소는 Boutlet의 GIWA Sepolia에 배포된 계약입니다. 표의 프록시 연결과 소스 검증 상태는 2026년 11월 27일 GIWA Explorer에서 조회한 값입니다.

| 컨트랙트                      | 역할                                                                                                                                     | GIWA Explorer                                                                                                                                  | 소스 검증 |
| ----------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- | --------- |
| `CurationVaultV3`             | 결제 자산별 Router를 등록하고 포스트별 큐레이션 원금과 수익 배분 상태를 관리합니다.                                                      |                                                                                                                                                |           |
| `RevenueRouterProxy`          | x402 정산 요청을 받는 ERC-1967 프록시입니다. 구현체로 호출을 위임하고 초기화된 소유권, treasury, 정산 상태를 프록시 저장소에 유지합니다. | [0xb4156225e9c81cE07Da46Db2B7e463cB3d424d5b](https://sepolia-explorer.giwa.io/address/0xb4156225e9c81cE07Da46Db2B7e463cB3d424d5b?tab=contract) | 검증 완료 |
| `RevenueRouterV2` 현재 구현체 | 결제 승인과 구매 식별자를 검증하고, 수취한 금액을 창작자·큐레이션 Vault·treasury에 배분하는 로직을 담습니다.                             | [0x0745a9cd88bb031c983746e7ba1d90223827f1a5](https://sepolia-explorer.giwa.io/address/0x0745a9cd88bb031c983746e7ba1d90223827f1a5?tab=contract) | 검증 완료 |
| `ServiceEscrow`               | 주문별 서비스 대금을 보관합니다. 입금이 완료된 주문은 조건 충족 후 Router를 통해 지급하거나 원래 결제자에게 전액 환불합니다.             | [0xd5ea8952aeb77bb4e2d0bd38b313b330f7db308c](https://sepolia-explorer.giwa.io/address/0xd5ea8952aeb77bb4e2d0bd38b313b330f7db308c?tab=contract) | 검증 완료 |

### 프록시 주소로 읽는 이유

프록시는 `delegatecall`로 구현체 코드를 실행합니다. 실행 코드는 `RevenueRouterV2`에서 가져오고, 계약 주소와 상태 저장소는 `RevenueRouterProxy`의 것을 사용합니다. 포스트 결제에서는 x402의 `payTo`와 토큰 승인에 서명하는 `to`에 결제 자산에 연결된 프록시 주소를 지정합니다. 서비스 입금의 수취 주소는 `ServiceEscrow`입니다. `settle` 호출과 `Settled` 이벤트 로그는 Router 프록시 주소를 기준으로 대조합니다. 함수 호출과 이벤트 디코딩에는 구현체 ABI를 사용합니다. [프록시 소스](../contracts/RevenueRouterProxy.sol) · [Router 소스](../contracts/RevenueRouterV2.sol) · [Router ABI](../abi/RevenueRouterV2.json)

조회 시점에 `RevenueRouterProxy`는 표의 `RevenueRouterV2` 구현체에 연결되어 있었습니다. 이후 연결을 확인하려면 Explorer의 구현체 주소나 프록시의 ERC-1967 구현체 슬롯을 읽습니다. 슬롯은 `bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)`로 계산할 수 있습니다. 업그레이드 전 거래를 조사할 때는 해당 블록 기준의 연결을 확인합니다.

## 읽기 호출과 거래 로그로 확인할 항목

| 확인 대상        | 읽기 함수 또는 이벤트                                                    | 확인하는 값                                                                                                        |
| ---------------- | ------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------ |
| Router 프록시    | `token()`, `vault()`, `VERSION()`, `REVENUE_POLICY()`                    | 결제 자산과 Vault가 요청한 구성과 일치하는지 확인합니다. 공유본의 Router는 버전과 수익 정책 값이 각각 `2`입니다.   |
| Vault            | `routerForToken(token)`, `routers(router)`, `paymentAssetConfigs(token)` | 해당 토큰의 Router로 프록시가 등록됐는지와 토큰 설정이 활성화됐는지 확인합니다.                                    |
| 서비스 에스크로  | `token()`, `router()`, Router의 `serviceEscrows(escrow)`                 | 에스크로와 Router가 같은 결제 토큰을 사용하는지와 Router가 에스크로를 지급 경로로 허용하는지 확인합니다.           |
| 포스트 결제 거래 | Router 프록시의 `Settled`                                                | 영수증에서 이벤트를 발생시킨 주소와 `purchaseId`, `checkoutId`, 결제자, 토큰, 금액이 요청과 일치하는지 확인합니다. |
| 서비스 입금 거래 | 에스크로의 `Deposited`, `getOrder(orderId)`                              | 입금 로그를 주문·슬라이스 식별자와 원래 결제 조건에 대조합니다. 현재 주문 상태는 `getOrder`에서 따로 읽습니다.     |

Explorer에서 프록시 읽기 화면을 사용할 수 있으면 프록시 주소에서 위 함수를 호출합니다. RPC에서 읽는 경우에도 프록시 주소와 구현체 ABI를 함께 사용합니다. [Vault ABI](../abi/CurationVaultV3.json) · [에스크로 ABI](../abi/ServiceEscrow.json) · [에스크로 주문 상태](../README.md#주문-상태와-호출-권한)

## 테스트넷에 신규 배포

새 테스트넷 구성을 배포할 때는 공개 설정 예시를 로컬 환경 파일로 복사하고 실제 값을 입력합니다. 배포 계정에는 GIWA Sepolia ETH가 필요합니다. 배포용 개인 키는 로컬 환경 파일이나 비밀 저장소에 보관합니다. [환경 변수 예시](../.env.example)

```sh
cp .env.example .env
yarn deploy:revenue:giwa
```

| 환경 변수                                                             | 용도                                                                                             |
| --------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| `GIWA_RPC_URL`, `GIWA_DEPLOYER_PRIVATE_KEY`                           | 테스트넷 RPC와 배포 트랜잭션 서명에 사용할 로컬 개인 키                                          |
| `GIWA_CHAIN_ID`, `GIWA_CHAIN_TYPE`                                    | 네트워크 설정 기본값은 각각 `91342`, `op`입니다.                                                 |
| `TUSDC_ADDRESS`                                                       | EIP-3009 결제와 큐레이션 원금에 사용할 테스트 토큰 주소                                          |
| `CURATION_SIGNER_ADDRESS`                                             | 큐레이션 스테이킹 권한에 서명하는 공개 주소                                                      |
| `TREASURY_ADDRESS`, `FACILITATOR_ADDRESS`                             | 프로토콜 수익을 받는 주소와 Router 포스트 결제를 제출할 주소                                     |
| `VAULT_OWNER_ADDRESS`, `ROUTER_OWNER_ADDRESS`, `ESCROW_OWNER_ADDRESS` | 선택 사항. 각 계약의 소유권을 인수할 주소                                                        |
| `MIN_STAKE_ATOMIC`, `MAX_STAKE_PER_POSITION_ATOMIC`                   | 테스트 토큰의 최소 단위로 나타낸 포지션별 원금 한도. 기본값은 각각 `1000000`, `100000000`입니다. |
| `WITHDRAWAL_COOLDOWN_SECONDS`                                         | 큐레이션 출금 대기 시간입니다. 기본값은 `86400`초입니다.                                         |

배포 스크립트는 `CurationVaultV3`를 만들고, 테스트 토큰과 Vault를 연결한 `RevenueRouterV2` 구현체를 배포합니다. 프록시 생성 트랜잭션에서 Router 소유권과 Treasury를 설정합니다. 이후 Vault에 테스트 토큰과 Router 프록시를 등록하고 Facilitator의 포스트 정산 권한을 설정합니다. `ServiceEscrow`는 프록시를 지급 경로로 사용하며, 배포한 뒤에는 입금과 지급을 모두 일시정지한 상태에서 Router에 등록합니다. [배포 스크립트](../scripts/deploy-revenue.ts)

에스크로를 사용할 때는 소유자가 운영 계정별 역할을 지정하고, 준비를 마친 뒤 입금과 지급을 엽니다. 별도 소유자를 지정했다면 그 계정에서 `acceptOwnership()`을 호출해 인수를 완료합니다. 애플리케이션에서 정산을 호출할 때는 배포 결과의 Router **프록시** 주소를 사용합니다. [에스크로 상태와 권한](../README.md#주문-상태와-호출-권한)

로컬 시뮬레이션으로 배포 순서를 검증할 수도 있습니다. 이 실행은 mock 결제 토큰을 사용합니다.

```sh
yarn hardhat run --build-profile production scripts/deploy-revenue.ts --network hardhatOp
```

## 로컬 빌드와 배포 소스 검증

저장소 루트에서 아래 명령으로 계약을 컴파일합니다. `boutlet-contracts`는 Hardhat `3.9.1`과 npm 패키지에 고정된 Solidity `0.8.28`을 사용합니다. 기본·운영 빌드 프로필 모두 optimizer를 활성화하고 `runs: 200`으로 설정합니다. [계약 패키지](../package.json) · [Hardhat 설정](../hardhat.config.ts)

```sh
corepack yarn install --immutable
corepack yarn build
```

컴파일 결과는 `artifacts/`에 생성됩니다. `abi/`에 포함된 ABI로 계약 호출과 이벤트 디코딩을 재현할 수 있습니다. 배포 소스 검증에는 해당 주소를 만든 배포의 컴파일 입력과 생성자 인자가 필요합니다.

1. 주소별 배포 트랜잭션과 배포 당시의 소스 및 의존성 버전을 찾습니다. 컴파일러의 정확한 버전, optimizer, EVM 대상, 메타데이터 설정도 함께 대조합니다.
2. 아래 표를 기준으로 주소별 배포 입력에서 생성자 인자를 확인합니다. 프록시 초기화에는 배포 시의 Treasury와 최초 소유자를 사용합니다.
3. 각 주소의 Explorer 소스 검증 결과와 프록시에 연결된 구현체 주소를 확인합니다. Solidity는 소스 내용과 파일 경로를 메타데이터에 반영하므로, 주석만 달라져도 배포 당시 입력과 다른 바이트코드가 생성될 수 있습니다. 검증에는 배포 당시 원본 빌드 입력을 사용합니다. [GIWA Hardhat 검증 문서](https://docs.giwa.io/giwa-chain/en/get-started/smart-contract/develop/hardhat)

| 계약                 | 배포 트랜잭션의 생성자 인자 순서                                  |
| -------------------- | ----------------------------------------------------------------- |
| `CurationVaultV3`    | 큐레이션 서명자, 최초 소유자, 출금 대기 시간(초)                  |
| `RevenueRouterV2`    | 결제 토큰, Vault                                                  |
| `RevenueRouterProxy` | Router 구현체, `initialize(treasury, initialOwner)`의 인코딩 결과 |
| `ServiceEscrow`      | 결제 토큰, Router 프록시, 최초 소유자                             |
