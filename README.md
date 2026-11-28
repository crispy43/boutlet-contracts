# Boutlet 스마트 계약

**한국어** · [English](README.en.md)

Boutlet의 유료 콘텐츠와 유료 서비스를 온체인에서 정산하는 공개 Solidity 계약입니다. 포스트 유료 구간 결제는 토큰 수취와 수익 배분을 한 트랜잭션에서 처리합니다. 유료 서비스는 먼저 에스크로에 결제 금액을 보관하고, 결과 준비와 주문 상태에 따라 지급하거나 환불합니다. 두 경로의 수익 배분은 같은 Router와 큐레이션 Vault를 사용합니다. [GIWA Sepolia 배포 참조](docs/giwa-sepolia.md)

## 목차

- [계약 구성과 자금 흐름](#계약-구성과-자금-흐름)
- [포스트 유료 결제와 Router](#포스트-유료-결제와-router)
- [큐레이션 스테이킹과 Vault](#큐레이션-스테이킹과-vault)
- [유료 서비스 에스크로](#유료-서비스-에스크로)
- [온체인 검토 순서](#온체인-검토-순서)
- [빌드와 테스트 및 ABI](#빌드와-테스트-및-abi)
- [배포 및 검증](#배포-및-검증)
- [메인넷 계획](#메인넷-계획)
- [라이선스](#라이선스)

## 계약 구성과 자금 흐름

| 계약                 | 배포 형태       | 책임                                                                                                                             | 소스와 ABI                                                                               | GIWA Sepolia Explorer                                                                                         |
| -------------------- | --------------- | -------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| `RevenueRouterProxy` | ERC-1967 프록시 | 결제와 서비스 지급에 사용하는 Router 주소입니다. 소유권, 역할 설정과 정산 기록을 저장하고 구현체에 실행을 위임합니다.            | [Solidity](contracts/RevenueRouterProxy.sol) · [프록시 ABI](abi/RevenueRouterProxy.json) | [검증 완료](https://sepolia-explorer.giwa.io/address/0xb4156225e9c81cE07Da46Db2B7e463cB3d424d5b?tab=contract) |
| `RevenueRouterV2`    | UUPS 구현체     | 포스트 결제 권한과 서비스 지급 요청을 검증하고 작성자 또는 판매자, Vault, Treasury에 배분합니다.                                 | [Solidity](contracts/RevenueRouterV2.sol) · [Router ABI](abi/RevenueRouterV2.json)       | [검증 완료](https://sepolia-explorer.giwa.io/address/0x0745a9cd88bb031c983746e7ba1d90223827f1a5?tab=contract) |
| `CurationVaultV3`    | 독립 계약       | 큐레이션 포지션의 원금을 보관하고 결제 자산별 보상과 출금을 관리합니다.                                                          | [Solidity](contracts/CurationVaultV3.sol) · [Vault ABI](abi/CurationVaultV3.json)        |                                                                                                               |
| `ServiceEscrow`      | 독립 계약       | 주문별 결제 금액과 결과 준비 상태를 기록합니다. 지급 조건이 충족되면 Router를 통해 정산하고, 환불 시 원래 결제자에게 반환합니다. | [Solidity](contracts/ServiceEscrow.sol) · [에스크로 ABI](abi/ServiceEscrow.json)         | [검증 완료](https://sepolia-explorer.giwa.io/address/0xd5ea8952aeb77bb4e2d0bd38b313b330f7db308c?tab=contract) |

```mermaid
flowchart LR
    Wallet["구매자 지갑"] -->|결제 승인 서명| Server["Server"]
    Server -->|서명과 발급 조건| F["Facilitator 릴레이어"]
    F -->|포스트 결제 settle| Router["RevenueRouterProxy"]
    F -->|서비스 결제 deposit| Escrow["ServiceEscrow"]
    Escrow -->|지급 실행 settleEscrow| Router
    Escrow -->|환불| Wallet
    Router -.->|delegatecall| Impl["RevenueRouterV2"]
    Router -->|작성자 또는 판매자 몫| Author["작성자·판매자"]
    Router -->|큐레이션 몫| Vault["CurationVaultV3"]
    Router -->|프로토콜 몫| Treasury["Treasury"]
    Curator["큐레이터"] -->|승인된 원금 스테이킹| Vault
    Vault -->|보상 청구와 원금 출금| Curator
```

Router는 구현체를 만들 때 결제 토큰과 Vault를 고정합니다. Vault는 결제 토큰별 Router 프록시를 등록하고, 포스트별 스테이킹 원금과 결제 토큰별 보상 잔액을 집계합니다. ServiceEscrow는 생성자에서 Router와 같은 결제 토큰을 사용하도록 확인합니다. [Router 생성자](contracts/RevenueRouterV2.sol) · [Vault의 Router 등록](contracts/CurationVaultV3.sol) · [ServiceEscrow 생성자](contracts/ServiceEscrow.sol)

포스트 접근권과 서비스 실행 상태는 Server가 관리합니다. Server는 체인에서 확인한 거래와 이벤트를 발급 당시 구매 또는 주문에 대조하고, WebApp에 제공할 상태를 갱신합니다.

## 포스트 유료 결제와 Router

결제 호출과 이벤트 조회에는 `RevenueRouterProxy` 주소를 사용합니다. 이 ERC-1967 프록시는 `RevenueRouterV2` 구현체로 실행을 위임하고 소유권, 허용한 Facilitator, Treasury, 구매 처리 상태를 프록시 저장소에 유지합니다. 구현체 생성자는 결제 토큰과 Vault를 고정하고 직접 초기화를 잠급니다. 프록시를 생성할 때 `initialize(treasury, initialOwner)`를 인코딩한 데이터를 전달해 소유권과 Treasury를 같은 트랜잭션에서 설정합니다. [프록시 소스](contracts/RevenueRouterProxy.sol) · [Router 소스](contracts/RevenueRouterV2.sol)

```mermaid
sequenceDiagram
    participant W as 구매자 지갑
    participant S as Server
    participant F as Facilitator 릴레이어
    participant R as Router 프록시
    participant T as 결제 토큰
    participant V as CurationVaultV3
    S->>W: 포스트, 구매, 체크아웃과 결제 조건 제공
    W->>S: ReceiveWithAuthorization 서명
    S->>F: 서명과 구매 조건 전달
    F->>R: settle
    R->>R: 호출 권한, 유효 시간, 구매 ID와 nonce 대조
    R->>V: consumeCheckoutId
    R->>T: receiveWithAuthorization으로 프록시에 수취
    R->>T: 작성자 몫 전송
    R->>V: notifyRevenue로 큐레이션 몫 기록
    opt 큐레이션 몫이 0보다 큼
        V->>T: 허용된 큐레이션 몫을 Vault로 수취
    end
    R->>T: Treasury 몫 전송
    R-->>F: 정산 트랜잭션에 Settled 기록
    F-->>S: 거래 해시와 결제자 반환
```

### 결제 권한과 재사용 방지

지갑은 결제 토큰의 EIP-712 도메인에서 EIP-3009 `ReceiveWithAuthorization`에 서명합니다. 서명의 수취인 `to`에는 Router 프록시를 지정합니다. `settlementNonce`는 체인 ID, 프록시, 토큰, `postId`, `paywallKey`, `purchaseId`, `checkoutId`, 작성자, 결제자, 금액과 유효 시간을 한 값으로 묶습니다. Router는 허용된 Facilitator의 `settle` 호출에서 같은 nonce를 계산하고, 블록 시각이 `validAfter`와 `validBefore` 사이인지 확인합니다. Vault에 작성자가 등록돼 있으면 결제 요청의 작성자 주소와 대조합니다.

| 확인 지점     | 확인하는 값                                                                           |
| ------------- | ------------------------------------------------------------------------------------- |
| 결제 토큰     | EIP-3009 서명을 확인하고 토큰의 승인 nonce를 한 번 소비합니다.                        |
| Router 프록시 | `usedPurchaseIds`로 해당 Router의 구매 ID 재사용을 차단합니다.                        |
| Vault         | `usedCheckoutIds`로 같은 Vault에 연결된 결제 자산 간 체크아웃 ID 재사용을 차단합니다. |

Router는 토큰을 받은 뒤 결제자와 Router의 잔액 변동이 서명 금액과 일치하는지 확인합니다. 작성자와 Treasury에게 보내는 몫도 수취인과 Router의 잔액 변동을 대조합니다. 검증이나 자금 이동이 실패하면 구매·체크아웃 ID 사용 기록을 포함한 해당 트랜잭션 전체가 되돌아갑니다.

### 수익 배분과 영수증

금액은 결제 토큰의 최소 단위로 계산합니다. Router는 작성자 몫 90%와 Vault 몫 7%를 각각 내림하고, 원래 금액에서 두 몫을 뺀 나머지를 Treasury에 보냅니다. 배분 식에 101을 넣으면 작성자 90, Vault 7, Treasury 4가 됩니다. `notifyRevenue`는 현재 활성 가중치에 따라 Vault에서 큐레이션 몫을 보상으로 배정하거나 적립합니다.

`Settled` 이벤트는 포스트·유료 구간·구매·체크아웃 식별자, 결제자, 토큰, 작성자, 결제 금액과 각 배분액을 기록합니다. `curationActive`는 정산할 때 활성 스테이킹이 있었는지 보여 줍니다. Server는 프록시에서 나온 이 이벤트를 저장된 구매와 대조해 콘텐츠 접근권에 반영합니다. [Router ABI](abi/RevenueRouterV2.json) · [정산 이벤트 확인](docs/giwa-sepolia.md#읽기-호출과-거래-로그로-확인할-항목)

### 설정 변경과 업그레이드

Vault에는 결제 토큰을 활성화한 뒤 해당 토큰의 Router 프록시를 등록합니다. Router 소유자는 `setFacilitator`로 제출 권한을 부여합니다. Treasury를 교체할 때는 소유자가 `beginTreasuryTransfer`로 후보 주소를 지정하고, 후보 주소가 `acceptTreasury`를 호출합니다. `pause` 상태에서는 포스트 정산과 서비스 대금 지급을 중지하며, `setServiceReleasePaused`는 서비스 대금 지급만 따로 제어합니다.

UUPS 업그레이드는 Router 소유자가 승인합니다. 새 구현체의 결제 토큰, Vault, `REVENUE_POLICY`가 기존 값과 일치해야 하며, 배포 전에는 새 구현체의 저장소 레이아웃도 대조합니다. 현재 프록시와 구현체 주소는 배포 문서에서 확인할 수 있습니다. [배포 참조](docs/giwa-sepolia.md)

## 큐레이션 스테이킹과 Vault

`CurationVaultV3`는 포스트별 스테이킹 원금을 보관하고, Router가 전달한 수익을 결제 자산별로 집계합니다. 정산이나 첫 스테이킹에서 작성자 주소를 등록합니다. 첫 스테이킹이 성공하면 해당 포스트의 원금 토큰과 포지션별 최소·최대 금액을 고정합니다. 한 포스트의 스테이킹 가중치를 여러 결제 토큰의 보상 배분에 사용합니다. [Vault 계약](contracts/CurationVaultV3.sol) · [Vault ABI](abi/CurationVaultV3.json)

| 상태                | 조회 키                                         | 확인할 값                                                   |
| ------------------- | ----------------------------------------------- | ----------------------------------------------------------- |
| 포스트 풀           | `pools(postId)`                                 | 작성자, 원금 토큰, 활성 가중치, 전체 원금, 마지막 순번      |
| 스테이킹 포지션     | `positions(postId, curator)`                    | 원금, 가중치와 순번, 출금 가능 시각, 상태                   |
| 결제 토큰별 보상 풀 | `rewardPools(postId, rewardToken)`              | 누적 보상 지수, 대기 적립금, 방출 중인 금액, 배정·청구 합계 |
| 큐레이터별 보상     | `rewardPositions(postId, rewardToken, curator)` | 마지막 반영 지수, 반올림 잔여분, 청구 대기 보상             |

Vault는 결제 자산별로 현재 사용 가능한 Router 하나를 등록합니다. `notifyRevenue`는 해당 결제 자산이 활성화돼 있고 호출자가 등록된 Router인지 확인합니다. 한 배포에서 등록할 수 있는 결제 자산은 최대 8종입니다. 따라서 스테이킹과 출금에서 순회하는 포스트별 보상 토큰 수도 제한됩니다. [결제 자산과 Router 등록](contracts/CurationVaultV3.sol#L186-L215)

### 스테이킹 승인과 가중치

1. 큐레이션 승인자는 EIP-712로 `postId`, 작성자, 큐레이터 지갑, 원금 토큰, 금액, 만료 시각, nonce를 서명합니다. Vault는 호출자를 큐레이터로 대조하고, 사용 이력이 없는 nonce인지 확인합니다. 만료 시각은 현재 블록 시각부터 최대 하루까지 허용합니다.
2. 큐레이터는 ERC-20 allowance를 설정해 `stake`를 호출하거나, EIP-2612 서명을 함께 전달해 `stakeWithPermit`을 호출합니다. Permit 호출 후 allowance가 원금을 충당하는지 확인합니다. Vault는 원금 이체 전후의 양쪽 잔액 차이를 검증합니다.
3. 기존 포지션을 종료한 뒤 다시 스테이킹하면 포스트의 다음 순번을 받습니다. 포지션을 만들 때 확정한 가중치는 활성 기간에 유지됩니다. [스테이킹 진입점과 검증](contracts/CurationVaultV3.sol#L290-L358)

```text
priorityBps(sequence) = 10,000 + floor(10,000 / sequence)
weight = floor(amount × priorityBps(sequence) / 10,000)
```

원금이 같으면 첫 번째 포지션이 2배, 두 번째가 1.5배, 세 번째가 1.3333배의 계수로 가중치를 받습니다. 배분액은 해당 포지션 가중치가 전체 활성 가중치에서 차지하는 비율로 계산합니다. [가중치 계산](contracts/CurationVaultV3.sol#L243-L246)

### 수익 배분과 적립금 방출

```mermaid
flowchart TD
    Revenue["Router의 큐레이터 몫 입금"] --> Weight{"활성 가중치가 있는가?"}
    Weight -->|예| Index["신규 수익을 누적 보상 지수에 반영"]
    Weight -->|아니요| Queue["대기 적립금에 합산"]
    Queue --> Stake["활성 스테이킹이 생김"]
    Stake --> Stream["활성 시간 7일에 걸쳐 적립금 방출"]
    Stream --> Index
    Stream -.->|활성 가중치가 0이면 중지하고 남은 시간 유지| Stake
    Index --> Claim["포지션 가중치와 지수 차이로 청구액 계산"]
```

활성 가중치가 있으면 신규 수익을 현재 가중치 기준으로 즉시 배정합니다. 활성 포지션 없이 들어온 금액은 `queuedReserve`에 합산합니다. 첫 활성 스테이킹부터 해당 적립금을 활성 시간 7일에 걸쳐 방출합니다. 활성 가중치가 0인 동안에는 진행 중인 방출의 남은 시간이 줄어들지 않습니다. 다시 활성 가중치가 생기면 남은 구간을 이어서 방출하고, 이후 쌓인 대기 금액은 현재 구간이 끝난 뒤 별도의 7일 구간으로 시작합니다. [수익 입금과 적립금 방출](contracts/CurationVaultV3.sol#L369-L470)

`accRewardPerWeight`는 보상 풀마다 가중치 1단위에 배정된 보상의 누적 지수입니다. Vault는 `1e27` 정밀도로 지수를 계산하고 단계별 나머지를 다음 계산에 반영합니다. 새 포지션은 현재 지수를 시작점으로 저장합니다. 청구액은 포지션 가중치에 그 뒤의 지수 차이를 곱해 산정하며, `pendingReward`와 `previewRewardPool`은 조회 시점에 방출될 금액을 반영해 미리 계산합니다. [보상 미리보기](contracts/CurationVaultV3.sol#L253-L288) · [지수 반영](contracts/CurationVaultV3.sol#L543-L555)

### 보상 청구와 원금 출금

| 호출                                                                    | 처리                                                                                                                                     |
| ----------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `claim(postId, rewardToken)` / `claimFor(postId, curator, rewardToken)` | 해당 토큰의 보상을 계산해 큐레이터에게 지급합니다. `claimFor`도 수취인은 큐레이터입니다.                                                 |
| `requestExit(postId)`                                                   | 활성 상태에서 누적한 보상을 먼저 기록합니다. 가중치를 풀에서 빼고 `WITHDRAWING` 상태로 전환합니다. 이때부터 신규 수익 배분에서 빠집니다. |
| `finalizeExit(postId)`                                                  | 계약 생성 때 설정한 출금 대기 시간이 지나면 원금을 반환하고 포지션을 지웁니다. 기록된 보상은 이후에도 청구할 수 있습니다.                |
| `emergencyExit(postId)`                                                 | Vault가 일시정지된 동안 활성 또는 출금 대기 포지션의 원금을 즉시 반환합니다. 활성 포지션의 보상은 반환 전에 기록합니다.                  |

`Staked`, `RevenueNotified`, `RevenueAllocated`, `Claimed`, `ExitRequested`, `Exited`, `EmergencyExited` 이벤트로 포지션과 자산 이동을 추적할 수 있습니다. Vault는 토큰별 원금 반환 의무(`totalPrincipalLiability`)와 보상 잔액(`totalRewardReserve`)을 따로 집계합니다. 한 번이라도 원금 또는 결제 자산으로 등록한 토큰은 외부 토큰 회수 대상에서 제외합니다. [청구와 출금](contracts/CurationVaultV3.sol#L477-L541) · [토큰 회수 제한](contracts/CurationVaultV3.sol#L227-L234)

## 유료 서비스 에스크로

`ServiceEscrow`는 서비스 주문의 결제 자산을 보관하고, 결과 제공 이후 지급하거나 원래 결제자에게 환불합니다. 생성 시 결제 토큰과 Router를 고정합니다. Router의 토큰 주소, 서비스 확장 버전 `1`, 수익 정책 `2`도 생성 시 확인합니다. [ServiceEscrow 소스](contracts/ServiceEscrow.sol) · [ABI](abi/ServiceEscrow.json)

### 주문 조건과 입금

- `DepositTerms`에는 주문·실행 단위·큐레이션 기준 포스트 식별자(`orderId`, `sliceId`, `anchorPostId`), 주문 조건 해시(`termsHash`), 결제자·판매자·Treasury 주소, 금액과 환불 기간이 들어갑니다. Vault에 기준 포스트의 작성자가 등록되어 있다면 판매자와 일치해야 합니다.
- 구매자는 결제 토큰의 EIP-3009 `ReceiveWithAuthorization`에 서명합니다. 수취 주소는 에스크로입니다. `depositNonce`는 체인 ID, 에스크로·토큰·Router·Vault 주소, 전체 주문 조건과 서명 유효 시각을 하나의 해시에 묶습니다. 환불 기간이 `0`이면 해시와 주문 기록 모두 기본값 7일을 적용합니다. 명시하는 값은 3~7일 사이의 일 단위입니다.
- `DEPOSITOR` 권한을 가진 호출자가 구매자 서명을 제출합니다. 계약은 주문 ID가 처음 사용됐는지, 블록 시각이 서명 유효 범위 안인지, 서명 nonce가 같은 조건으로 계산됐는지 확인합니다. 토큰 호출 뒤에는 결제자와 에스크로 잔액이 정확히 주문 금액만큼 변했는지 확인합니다. 입금이 완료되면 상태는 `FUNDED`, `stateNonce`는 `1`이 되고 `totalLiability`에 보관 금액을 더합니다.

### 주문 상태와 호출 권한

`getOrder(orderId)`의 상태는 `NONE`, `FUNDED`, `RELEASED`, `REFUNDED`입니다. 결과 준비, 환불 기간, 보류, 지급 준비는 `FUNDED` 주문의 필드로 표현합니다. 결제 화면의 입금 확인 중은 Facilitator가 영수증과 일치하는 입금 이벤트의 확정을 기다리는 과정입니다. 화면은 Server의 결제·결과 진행 상태도 함께 표시할 수 있습니다. [입금 이벤트 확인](docs/giwa-sepolia.md#읽기-호출과-거래-로그로-확인할-항목)

```mermaid
stateDiagram-v2
    state "입금 전 · NONE" as Unfunded
    state "자금 보관 · FUNDED" as Funded
    state "지급 완료 · RELEASED" as Released
    state "전액 환불 · REFUNDED" as Refunded
    [*] --> Unfunded
    Unfunded --> Funded: deposit · 결제 승인 확인
    Funded --> Funded: 결과 기록, 보류 변경, 지급 준비
    Funded --> Released: executeSettlement · 실행 조건 충족
    Funded --> Refunded: refund · 환불 승인
```

| 작업      | 호출 권한과 조건                                                                                                                                                | 확인할 이벤트               |
| --------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------- |
| 입금      | `DEPOSITOR`가 `deposit`을 호출합니다. 결제 토큰이 에스크로로 이동하고 주문별 보관 금액을 기록합니다.                                                            | `Deposited`                 |
| 결과 기록 | `RESULT_RECORDER`가 `markResultReady`로 결과 해시를 한 번 기록합니다. 계약은 호출 블록 시각으로 환불 종료 시각을 계산합니다.                                    | `ResultReady`               |
| 보류 변경 | `GUARDIAN`이 `setHold`를 호출합니다. 준비 작업이 있으면 취소하고, 보류 값과 `stateNonce`를 갱신합니다.                                                          | `HoldSet`                   |
| 지급 준비 | `SETTLER`가 환불 기간 종료 후 `prepareSettlement`로 작업 ID, 정산 조건 해시(`economicHash`), 실행 만료 시각을 기록합니다. 주문이 보류 중이면 준비를 거절합니다. | `SettlementPrepared`        |
| 지급 실행 | `SETTLER`가 안전 지연과 준비 지연을 모두 충족할 때 `executeSettlement`을 호출합니다. Router의 자금 배분과 주문의 `RELEASED` 상태를 한 트랜잭션에서 확정합니다.  | `EscrowSettled`, `Released` |
| 환불 실행 | `REFUNDER`가 `FUNDED` 주문에 `refund`를 호출합니다. 준비 작업을 취소하고 원래 결제자에게 수수료 없이 전액 반환합니다.                                           | `Refunded`                  |

### 지급 시각과 재시도

입금과 지급은 서로 다른 일시 정지 플래그를 사용합니다. 소유자나 `GUARDIAN`이 경로를 중지할 수 있으며 재개는 소유자가 수행합니다. 지급을 준비하거나 실행할 때는 주문별 보류 상태와 지급 플래그를 함께 확인합니다.

- 결과를 기록한 블록 시각에 주문의 환불 기간을 더하면 `refundUntil`이 됩니다. 지급 실행 가능 시각은 `refundUntil + 1시간`입니다. `executeSettlement`는 여기에 `preparedAt + 1시간` 조건도 확인합니다. 준비 작업의 `validUntil`은 준비 시각보다 1시간 넘게 늦고 최대 1일 후여야 합니다. 실행은 만료 시각 전에 가능합니다.
- 결과 기록, 보류 변경, 지급 준비·실행과 환불 요청은 최신 `stateNonce`를 사용합니다. 준비가 만료되면 `getOrder`와 `operations`에서 상태를 읽고, 권한 있는 `setHold` 호출로 기존 준비를 취소한 다음 새 작업 ID로 준비합니다. 보류를 해제한 뒤에도 새 작업 ID와 갱신된 nonce가 필요합니다. 환불의 작업 ID 역시 최초 사용이어야 하며, 유효 시각은 실행 시점보다 늦고 최대 1일 후여야 합니다.
- 지급 시 에스크로는 Router에 주문 금액만 승인합니다. Router는 등록된 에스크로인지와 작업 ID를 확인하고 Vault에서 주문·실행 단위에 묶인 지급 식별자를 소비합니다. 입금 당시의 판매자와 Treasury 주소를 사용해 Vault와 함께 금액을 배분한 뒤 에스크로의 토큰 승인을 초기화합니다. 계약의 상태 변경, 자금 이동, 로그는 같은 트랜잭션에서 확정됩니다. [Router의 `settleEscrow`](contracts/RevenueRouterV2.sol)
- 환불 승인 사유와 시점은 서비스 정책에서 판정합니다. 계약은 보류 상태에서도 `REFUNDER`의 환불을 지원하며, `FUNDED` 상태와 작업 유효성, 원래 결제자에게 반환되는 정확한 금액을 확인합니다. 지급·환불이 완료되면 `totalLiability`에서 해당 금액을 차감합니다.

## 온체인 검토 순서

GIWA Sepolia의 체인 ID는 `91342`입니다. 계약 주소와 Explorer 검증 상태는 배포 참조에서 확인합니다. 프록시를 읽을 때는 Router **프록시 주소**에 `RevenueRouterV2.json`의 ABI를 적용합니다. 같은 ABI로 프록시 주소에서 발생한 정산 이벤트를 디코딩할 수 있습니다. [배포 주소와 소스 검증 상태](docs/giwa-sepolia.md) · [GIWA 네트워크 문서](https://docs.giwa.io/get-started/connect-to-giwa)

| 확인 범위   | 읽기 함수                                                                                                            | 대조할 내용                                                                                                                             |
| ----------- | -------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------- |
| Router 연결 | `VERSION()`, `REVENUE_POLICY()`, `token()`, `vault()`                                                                | 공유 소스의 버전·수익 정책 값은 각각 `2`입니다. 결제 자산과 Vault 주소를 배포 구성과 대조합니다.                                        |
| Vault 등록  | `routerForToken(token)`, `paymentAssetConfigs(token)`, `routers(router)`                                             | 토큰이 활성화돼 있고 해당 Router 프록시가 등록돼 있는지 확인합니다.                                                                     |
| 서비스 연결 | `ServiceEscrow.token()`, `router()`, Router의 `serviceEscrows(escrow)`                                               | 에스크로와 Router가 같은 토큰을 사용하는지, Router가 에스크로를 지급 경로로 허용하는지 확인합니다.                                      |
| 일시정지    | Router의 `paused()`, `serviceReleasePaused()`, Vault의 `paused()`, 에스크로의 `depositsPaused()`, `releasesPaused()` | 포스트 결제, Vault 스테이킹, 에스크로 입금과 지급 각각의 상태를 식별합니다.                                                             |
| 거래 추적   | 프록시의 `Settled`와 `EscrowSettled`, 에스크로의 `Deposited`, `Released`, `Refunded`                                 | 이벤트의 발행 주소와 구매 또는 주문 식별자, 결제자, 금액을 원래 요청과 비교합니다. 현재 주문 상태는 `getOrder(orderId)`에서 확인합니다. |

### Router 읽기 예제

저장소 루트에서 의존성을 설치한 후 실행합니다. `ROUTER_PROXY`에는 배포 문서의 `RevenueRouterProxy` 주소를 넣습니다. 이 예제는 공개 RPC에서 체인 ID와 프록시의 공개 값을 조회합니다. [GIWA Sepolia 주소 표](docs/giwa-sepolia.md#배포-주소와-계약-역할)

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

## 빌드와 테스트 및 ABI

Node.js 22.13.0 이상, Corepack, Yarn 4.9.2를 사용합니다. Hardhat 3.9.1은 두 빌드 프로필에서 Solidity 0.8.28과 optimizer 200회를 사용합니다. [패키지 설정](package.json) · [Hardhat 설정](hardhat.config.ts)

```sh
git clone https://github.com/Boutlet/contracts.git
cd contracts
corepack enable
yarn install --immutable
yarn check
```

`yarn build`, `yarn typecheck`, `yarn test`, `yarn test:solidity`로 개별 작업을 실행할 수 있습니다. Hardhat 결과는 `artifacts/`에 생성되며, 계약별 산출물의 `abi` 필드에 빌드한 호출과 이벤트 인터페이스가 들어 있습니다. 네 계약의 공개 인터페이스는 [ABI 디렉터리](abi/)에도 포함됩니다.

## 배포 및 검증

문서의 주소는 [GIWA Sepolia 배포](docs/giwa-sepolia.md#배포-주소와-계약-역할) 기준입니다. 배포 설정, 역할 지정, Explorer 검증은 별도 가이드에서 확인할 수 있습니다. Router 프록시와 구현체는 각 배포에 사용한 컴파일 입력과 생성자 인자로 따로 검증합니다. [배포 가이드](docs/giwa-sepolia.md#로컬-빌드와-배포-소스-검증)

## 메인넷 계획

Phase 4 이후 메인넷에서는 판매자가 자신의 상품에 적용할 큐레이션 Vault 수익 배분율을 0~10% 범위에서 설정할 수 있도록 할 계획입니다.

## 라이선스

스마트 계약은 [MIT 라이선스](LICENSE)로 공개합니다.
