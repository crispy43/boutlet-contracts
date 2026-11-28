// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ServiceEscrow} from "./ServiceEscrow.sol";
import {RevenueRouterV2, ICurationVaultV3} from "./RevenueRouterV2.sol";
import {RevenueRouterProxy} from "./RevenueRouterProxy.sol";
import {CurationVaultV3} from "./CurationVaultV3.sol";
import {MockEIP3009USDC} from "./mocks/MockEIP3009USDC.sol";

contract ServiceEscrowTest is Test {
    uint256 private constant USDC_UNIT = 1e6;
    uint256 private constant PAYER_KEY = 0xB0B;
    bytes32 private constant ORDER = keccak256("service-order");
    bytes32 private constant SLICE = keccak256("service-slice");
    bytes32 private constant ANCHOR = keccak256("seller-owned-anchor");
    bytes32 private constant OP = keccak256("payout-operation");
    address private owner = makeAddr("owner");
    address private coordinator = makeAddr("coordinator");
    address private seller = makeAddr("seller");
    address private treasury = makeAddr("treasury");
    address private payer;
    MockEIP3009USDC private token;
    CurationVaultV3 private vault;
    RevenueRouterV2 private router;
    ServiceEscrow private escrow;

    function setUp() public {
        vm.warp(1_800_000_000);
        payer = vm.addr(PAYER_KEY);
        token = new MockEIP3009USDC();
        vault = new CurationVaultV3(makeAddr("stake-signer"), owner, 1 hours);
        RevenueRouterV2 implementation = new RevenueRouterV2(IERC20(address(token)), ICurationVaultV3(address(vault)));
        router = RevenueRouterV2(address(new RevenueRouterProxy(address(implementation), abi.encodeCall(RevenueRouterV2.initialize, (treasury, owner)))));
        escrow = new ServiceEscrow(IERC20(address(token)), router, owner);
        vm.startPrank(owner);
        vault.setPaymentAsset(address(token), true);
        vault.setRouter(address(router), true);
        router.setServiceEscrow(address(escrow), true);
        router.setFacilitator(coordinator, true);
        escrow.setOperatorRoles(coordinator, 31);
        vm.stopPrank();
        token.mint(payer, 1_000 * USDC_UNIT);
    }
    function _terms(uint256 amount) private view returns (ServiceEscrow.DepositTerms memory) {
        return ServiceEscrow.DepositTerms(ORDER, SLICE, keccak256("immutable-terms"), ANCHOR, payer, seller, treasury, amount, 7 days);
    }
    function _auth(ServiceEscrow.DepositTerms memory terms) private view returns (ServiceEscrow.Authorization memory auth) {
        auth.validAfter = block.timestamp - 1;
        auth.validBefore = block.timestamp + 3 minutes;
        auth.nonce = escrow.depositNonce(terms, auth.validAfter, auth.validBefore);
        (auth.v, auth.r, auth.s) = vm.sign(PAYER_KEY, token.authorizationDigest(terms.payer, address(escrow), terms.amount, auth.validAfter, auth.validBefore, auth.nonce));
    }
    function _deposit(uint256 amount) private {
        ServiceEscrow.DepositTerms memory terms = _terms(amount);
        ServiceEscrow.Authorization memory auth = _auth(terms);
        vm.prank(coordinator);
        escrow.deposit(terms, auth);
    }
    function _ready() private {
        vm.prank(coordinator);
        escrow.markResultReady(ORDER, keccak256("persisted-result"), uint64(block.timestamp), 1);
    }
    function _prepare() private {
        ServiceEscrow.Order memory order = escrow.getOrder(ORDER);
        vm.warp(order.refundUntil + 1);
        vm.prank(coordinator);
        escrow.prepareSettlement(ORDER, OP, order.stateNonce, uint64(block.timestamp + 2 hours));
    }
    function _execute() private {
        vm.warp(block.timestamp + 1 hours);
        uint64 nonce = escrow.getOrder(ORDER).stateNonce;
        vm.prank(coordinator);
        escrow.executeSettlement(ORDER, OP, nonce);
    }

    function test_DepositKeepsFullCustodyAndDefaultSevenDays() public {
        ServiceEscrow.DepositTerms memory terms = _terms(100 * USDC_UNIT);
        terms.refundWindowSeconds = 0;
        ServiceEscrow.Authorization memory auth = _auth(terms);
        vm.prank(coordinator);
        escrow.deposit(terms, auth);
        assertEq(token.balanceOf(address(escrow)), 100 * USDC_UNIT);
        assertEq(escrow.totalLiability(), 100 * USDC_UNIT);
        assertEq(token.balanceOf(seller), 0);
        assertEq(token.balanceOf(treasury), 0);
        assertEq(escrow.getOrder(ORDER).terms.refundWindowSeconds, 7 days);
        _ready();
        assertEq(escrow.getOrder(ORDER).refundUntil, block.timestamp + 7 days);
        assertEq(escrow.getOrder(ORDER).releaseEligibleAt, block.timestamp + 7 days + 1 hours);
    }
    function test_AtomicPayoutUsesSnapshotTreasuryAndExistingReserve() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        _prepare();
        address nextTreasury = makeAddr("new-treasury");
        vm.prank(owner);
        router.beginTreasuryTransfer(nextTreasury);
        vm.prank(nextTreasury);
        router.acceptTreasury();
        _execute();
        assertEq(token.balanceOf(seller), 90 * USDC_UNIT);
        assertEq(token.balanceOf(address(vault)), 7 * USDC_UNIT);
        assertEq(token.balanceOf(treasury), 3 * USDC_UNIT);
        assertEq(token.balanceOf(nextTreasury), 0);
        assertEq(escrow.totalLiability(), 0);
        assertEq(token.allowance(address(escrow), address(router)), 0);
        assertEq(token.allowance(address(router), address(vault)), 0);
        assertEq(uint8(escrow.getOrder(ORDER).status), uint8(ServiceEscrow.Status.RELEASED));
        assertEq(vault.creatorOf(ANCHOR), seller);
        assertFalse(vault.isRegistered(ANCHOR));
        assertFalse(router.usedPurchaseIds(ORDER));
        (uint256 queued,,,,,) = vault.previewRewardPool(ANCHOR, address(token));
        assertEq(queued, 7 * USDC_UNIT);
    }
    function test_PayoutFailureRollsBackEveryBalanceAndLedger() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        _prepare();
        vm.prank(owner);
        vault.setPaymentAsset(address(token), false);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(coordinator);
        vm.expectRevert();
        escrow.executeSettlement(ORDER, OP, 3);
        assertEq(token.balanceOf(seller), 0);
        assertEq(token.balanceOf(treasury), 0);
        assertEq(token.balanceOf(address(escrow)), 100 * USDC_UNIT);
        assertEq(escrow.totalLiability(), 100 * USDC_UNIT);
        assertFalse(router.usedServiceOperations(address(escrow), OP));
        assertEq(token.allowance(address(escrow), address(router)), 0);
        assertEq(uint8(escrow.getOrder(ORDER).status), uint8(ServiceEscrow.Status.FUNDED));
    }
    function test_DuplicateDepositCannotChargeAgainEvenWithFreshAuthorization() public {
        _deposit(100 * USDC_UNIT);
        ServiceEscrow.DepositTerms memory terms = _terms(100 * USDC_UNIT);
        ServiceEscrow.Authorization memory auth = _auth(terms);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.OrderAlreadyExists.selector);
        escrow.deposit(terms, auth);
        assertEq(token.balanceOf(payer), 900 * USDC_UNIT);
    }
    function test_SellerAndTreasuryMutationInvalidateBuyerAuthorization() public {
        ServiceEscrow.DepositTerms memory terms = _terms(100 * USDC_UNIT);
        ServiceEscrow.Authorization memory auth = _auth(terms);
        terms.treasury = makeAddr("attacker");
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.InvalidAuthorization.selector);
        escrow.deposit(terms, auth);
        assertEq(token.balanceOf(payer), 1_000 * USDC_UNIT);
    }
    function test_ExistingAnchorCreatorMismatchRejectsDepositBeforeCharging() public {
        vm.prank(address(router));
        vault.notifyRevenue(ANCHOR, makeAddr("other-seller"), 0);
        ServiceEscrow.DepositTerms memory terms = _terms(100 * USDC_UNIT);
        ServiceEscrow.Authorization memory auth = _auth(terms);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.InvalidTerms.selector);
        escrow.deposit(terms, auth);
        assertEq(token.balanceOf(payer), 1_000 * USDC_UNIT);
        assertEq(escrow.totalLiability(), 0);
        assertEq(uint8(escrow.getOrder(ORDER).status), uint8(ServiceEscrow.Status.NONE));
    }
    function test_AnchorBoundAfterDepositCannotDivertPayoutAndRemainsRefundable() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        _prepare();
        address otherSeller = makeAddr("other-seller");
        vm.prank(address(router));
        vault.notifyRevenue(ANCHOR, otherSeller, 0);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(coordinator);
        vm.expectRevert(RevenueRouterV2.CreatorMismatch.selector);
        escrow.executeSettlement(ORDER, OP, 3);
        assertEq(token.balanceOf(otherSeller), 0);
        assertEq(token.balanceOf(seller), 0);
        assertEq(token.balanceOf(address(escrow)), 100 * USDC_UNIT);
        vm.prank(coordinator);
        escrow.refund(ORDER, keccak256("anchor-conflict-refund"), 3, uint64(block.timestamp + 1 hours));
        assertEq(token.balanceOf(payer), 1_000 * USDC_UNIT);
    }
    function test_EarlyPreparationAndExecutionAreRejected() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.ReleaseBlocked.selector);
        escrow.prepareSettlement(ORDER, OP, 2, uint64(block.timestamp + 2 hours));
        _prepare();
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.InvalidPhase.selector);
        escrow.executeSettlement(ORDER, OP, 3);
    }
    function test_ResultReadyCannotBackdateOrReplaceAndFundingDoesNotStartClock() public {
        _deposit(100 * USDC_UNIT);
        vm.warp(block.timestamp + 30 days);
        assertEq(escrow.getOrder(ORDER).refundUntil, 0);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.InvalidPhase.selector);
        escrow.markResultReady(ORDER, keccak256("result"), uint64(block.timestamp + 1), 1);
        vm.prank(coordinator);
        escrow.markResultReady(ORDER, keccak256("result"), uint64(block.timestamp - 30 days), 1);
        assertEq(escrow.getOrder(ORDER).refundUntil, block.timestamp + 7 days);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.ResultConflict.selector);
        escrow.markResultReady(ORDER, keccak256("replace"), uint64(block.timestamp), 2);
    }
    function test_HoldCancelsPreparationCannotReviveOperation() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        _prepare();
        bytes32 economic = escrow.economicHash(ORDER, OP, ServiceEscrow.OperationKind.PAYOUT);
        vm.prank(coordinator);
        escrow.setHold(ORDER, true, 3);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.StaleState.selector);
        escrow.executeSettlement(ORDER, OP, 3);
        vm.prank(coordinator);
        escrow.setHold(ORDER, false, 4);
        assertEq(escrow.economicHash(ORDER, OP, ServiceEscrow.OperationKind.PAYOUT), economic);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.OperationAlreadyUsed.selector);
        escrow.prepareSettlement(ORDER, OP, 5, uint64(block.timestamp + 2 hours));
        vm.prank(coordinator);
        escrow.prepareSettlement(ORDER, keccak256("replacement"), 5, uint64(block.timestamp + 2 hours));
    }
    function test_RefundOnlyOriginalPayerAndOnlyBeforeDistribution() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        _prepare();
        vm.prank(coordinator);
        escrow.setHold(ORDER, true, 3);
        vm.warp(block.timestamp + 30 days);
        vm.prank(coordinator);
        escrow.refund(ORDER, keccak256("refund"), 4, uint64(block.timestamp + 1 hours));
        assertEq(token.balanceOf(payer), 1_000 * USDC_UNIT);
        assertEq(token.balanceOf(seller), 0);
        assertEq(escrow.totalLiability(), 0);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.OrderNotFunded.selector);
        escrow.refund(ORDER, keccak256("refund-again"), 5, uint64(block.timestamp + 1 hours));
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.OrderNotFunded.selector);
        escrow.executeSettlement(ORDER, OP, 5);
    }
    function test_ReleasedOrderCannotRefundFromAnotherOrdersCustody() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        _prepare();
        _execute();
        ServiceEscrow.DepositTerms memory terms = _terms(100 * USDC_UNIT);
        terms.orderId = keccak256("other-order");
        ServiceEscrow.Authorization memory auth = _auth(terms);
        vm.prank(coordinator);
        escrow.deposit(terms, auth);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.OrderNotFunded.selector);
        escrow.refund(ORDER, keccak256("refund"), 4, uint64(block.timestamp + 1 hours));
        assertEq(token.balanceOf(address(escrow)), 100 * USDC_UNIT);
    }
    function test_PauseBlocksPayoutButAllowsRefund() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        _prepare();
        vm.prank(coordinator);
        escrow.setPaused(true, true);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.ReleaseBlocked.selector);
        escrow.executeSettlement(ORDER, OP, 3);
        vm.prank(coordinator);
        escrow.refund(ORDER, keccak256("refund"), 3, uint64(block.timestamp + 1 hours));
        assertEq(token.balanceOf(payer), 1_000 * USDC_UNIT);
    }
    function test_RouterServicePauseDoesNotPermitReleaseAndProtectsEscrow() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        _prepare();
        vm.prank(owner);
        router.setServiceReleasePaused(true);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(coordinator);
        vm.expectRevert(RevenueRouterV2.ServiceReleasePaused.selector);
        escrow.executeSettlement(ORDER, OP, 3);
        assertEq(token.balanceOf(address(escrow)), 100 * USDC_UNIT);
        assertFalse(router.paused());
    }
    function test_RolesCannotBeBypassedAndCustodyCannotBeRecovered() public {
        _deposit(100 * USDC_UNIT);
        vm.prank(payer);
        vm.expectRevert(ServiceEscrow.UnauthorizedRole.selector);
        escrow.refund(ORDER, OP, 1, uint64(block.timestamp + 1 hours));
        vm.prank(owner);
        vm.expectRevert(ServiceEscrow.CustodyTokenRecoveryForbidden.selector);
        escrow.recoverForeignToken(IERC20(address(token)), owner, 1);
        vm.prank(coordinator);
        vm.expectRevert(RevenueRouterV2.NotServiceEscrow.selector);
        router.settleEscrow(RevenueRouterV2.ServiceSettlement(ORDER, SLICE, OP, ANCHOR, keccak256("terms"), seller, treasury, 1));
    }
    function test_AtomicRemaindersAndZeroCuratorStillBindCreator() public {
        _deposit(1);
        _ready();
        _prepare();
        _execute();
        assertEq(token.balanceOf(treasury), 1);
        assertEq(token.balanceOf(seller), 0);
        assertEq(vault.creatorOf(ANCHOR), seller);
        assertTrue(router.usedServiceOperations(address(escrow), OP));
    }
    function test_EconomicHashStableAcrossPhasesButSeparatedByKind() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        bytes32 economic = escrow.economicHash(ORDER, OP, ServiceEscrow.OperationKind.PAYOUT);
        bytes32 phase = escrow.phaseApprovalHash(keccak256("PREPARE"), economic, 2, uint64(block.timestamp + 1 hours));
        _prepare();
        assertEq(escrow.economicHash(ORDER, OP, ServiceEscrow.OperationKind.PAYOUT), economic);
        assertNotEq(escrow.economicHash(ORDER, OP, ServiceEscrow.OperationKind.REFUND), economic);
        assertNotEq(escrow.phaseApprovalHash(keccak256("EXECUTE"), economic, 3, uint64(block.timestamp + 1 hours)), phase);
    }
    function test_ExpiredPreparationCannotExecute() public {
        _deposit(100 * USDC_UNIT);
        _ready();
        _prepare();
        vm.warp(block.timestamp + 2 hours);
        vm.prank(coordinator);
        vm.expectRevert(ServiceEscrow.InvalidPhase.selector);
        escrow.executeSettlement(ORDER, OP, 3);
    }
    function testFuzz_ConservesFullGross(uint96 rawAmount) public {
        uint256 amount = bound(uint256(rawAmount), 1, 1_000 * USDC_UNIT);
        _deposit(amount);
        _ready();
        _prepare();
        _execute();
        uint256 sellerAmount = amount * 9_000 / 10_000;
        uint256 curatorAmount = amount * 700 / 10_000;
        assertEq(token.balanceOf(seller), sellerAmount);
        assertEq(token.balanceOf(address(vault)), curatorAmount);
        assertEq(token.balanceOf(treasury), amount - sellerAmount - curatorAmount);
        assertEq(token.balanceOf(address(escrow)), 0);
        assertEq(token.balanceOf(address(router)), 0);
    }
}
