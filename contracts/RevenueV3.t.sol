// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CurationVaultV3} from "./CurationVaultV3.sol";
import {RevenueRouterV2, ICurationVaultV3} from "./RevenueRouterV2.sol";
import {RevenueRouterProxy} from "./RevenueRouterProxy.sol";
import {MockPaymentAsset} from "./mocks/MockPaymentAsset.sol";

contract MockToggleSenderFeeAsset is MockPaymentAsset {
    bool public feeEnabled;
    constructor() MockPaymentAsset("Sender fee", "SFE", 6) {}
    function setFeeEnabled(bool enabled) external { feeEnabled = enabled; }
    function _update(address from, address to, uint256 value) internal override {
        if (feeEnabled && from != address(0) && to != address(0) && value > 0) {
            super._update(from, to, value);
            super._update(from, address(0), 1);
        } else super._update(from, to, value);
    }
}

contract MockFeeAsset is MockPaymentAsset {
    constructor() MockPaymentAsset("Fee asset", "FEE", 6) {}
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && value > 1) {
            super._update(from, to, value - 1);
            super._update(from, address(0), 1);
        } else super._update(from, to, value);
    }
}

contract RevenueV3Test is Test {
    struct StatefulTotals {
        uint256 fundedUsdc;
        uint256 fundedAlt;
        uint256 claimedUsdc;
        uint256 claimedAlt;
    }

    uint256 private constant SIGNER_KEY = 0xA11CE;
    uint256 private constant PAYER_KEY = 0xB0B;
    uint256 private constant USDC_UNIT = 1e6;
    uint256 private constant ALT_UNIT = 1e18;
    bytes32 private constant POST_USDC = keccak256("post-usdc-stake");
    bytes32 private constant POST_ALT = keccak256("post-alt-stake");
    bytes32 private constant PAYWALL = keccak256("paywall");

    address private owner = makeAddr("owner");
    address private treasury = makeAddr("treasury");
    address private facilitator = makeAddr("facilitator");
    address private creator = makeAddr("creator");
    address private curatorOne = makeAddr("curator-one");
    address private curatorTwo = makeAddr("curator-two");
    address private payer;
    MockPaymentAsset private usdc;
    MockPaymentAsset private alt;
    CurationVaultV3 private vault;
    RevenueRouterV2 private usdcRouter;
    RevenueRouterV2 private altRouter;

    function setUp() public {
        payer = vm.addr(PAYER_KEY);
        usdc = new MockPaymentAsset("Mock USDC", "USDC", 6);
        alt = new MockPaymentAsset("Mock Asset", "ALT", 18);
        vault = new CurationVaultV3(vm.addr(SIGNER_KEY), owner, 1 hours);
        usdcRouter = _deployRouter(usdc);
        altRouter = _deployRouter(alt);
        vm.startPrank(owner);
        vault.setStakeAsset(address(usdc), true, 1 * USDC_UNIT, 100 * USDC_UNIT);
        vault.setStakeAsset(address(alt), true, 1 * ALT_UNIT, 100 * ALT_UNIT);
        vault.setPaymentAsset(address(usdc), true);
        vault.setPaymentAsset(address(alt), true);
        vault.setRouter(address(usdcRouter), true);
        vault.setRouter(address(altRouter), true);
        usdcRouter.setFacilitator(facilitator, true);
        altRouter.setFacilitator(facilitator, true);
        vm.stopPrank();
        usdc.mint(payer, 1_000_000 * USDC_UNIT);
        alt.mint(payer, 1_000_000 * ALT_UNIT);
        usdc.mint(curatorOne, 1_000 * USDC_UNIT);
        usdc.mint(curatorTwo, 1_000 * USDC_UNIT);
        alt.mint(curatorOne, 1_000 * ALT_UNIT);
        alt.mint(curatorTwo, 1_000 * ALT_UNIT);
        vm.prank(curatorOne);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(curatorOne);
        alt.approve(address(vault), type(uint256).max);
        vm.prank(curatorTwo);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(curatorTwo);
        alt.approve(address(vault), type(uint256).max);
    }

    function test_FourStakeAndPaymentCombinationsShareCuratorSetPerPost() public {
        _stake(POST_USDC, curatorOne, usdc, 100 * USDC_UNIT, "stake-usdc");
        _stake(POST_ALT, curatorTwo, alt, 100 * ALT_UNIT, "stake-alt");
        _settle(usdcRouter, usdc, POST_USDC, 100 * USDC_UNIT, "buy-1");
        _settle(altRouter, alt, POST_USDC, 100 * ALT_UNIT, "buy-2");
        _settle(usdcRouter, usdc, POST_ALT, 100 * USDC_UNIT, "buy-3");
        _settle(altRouter, alt, POST_ALT, 100 * ALT_UNIT, "buy-4");

        assertEq(vault.stakeTokenOf(POST_USDC), address(usdc));
        assertEq(vault.stakeTokenOf(POST_ALT), address(alt));
        assertEq(vault.pendingReward(POST_USDC, curatorOne, address(usdc)), 7 * USDC_UNIT);
        assertEq(vault.pendingReward(POST_USDC, curatorOne, address(alt)), 7 * ALT_UNIT);
        assertEq(vault.pendingReward(POST_ALT, curatorTwo, address(usdc)), 7 * USDC_UNIT);
        assertEq(vault.pendingReward(POST_ALT, curatorTwo, address(alt)), 7 * ALT_UNIT);
        assertEq(usdc.balanceOf(creator), 180 * USDC_UNIT);
        assertEq(alt.balanceOf(creator), 180 * ALT_UNIT);
        assertEq(usdc.balanceOf(treasury), 6 * USDC_UNIT);
        assertEq(alt.balanceOf(treasury), 6 * ALT_UNIT);
        assertEq(vault.totalRewardReserve(address(usdc)), 14 * USDC_UNIT);
        assertEq(vault.totalRewardReserve(address(alt)), 14 * ALT_UNIT);
    }

    function test_PaymentBeforeFirstStakeReservesSevenPercentAndLeavesStakeChoiceOpen() public {
        bytes32 post = keccak256("pre-stake-payment");
        _settle(usdcRouter, usdc, post, 100 * USDC_UNIT, "pre-stake-usdc");
        _settle(altRouter, alt, post, 100 * ALT_UNIT, "pre-stake-alt");
        assertEq(vault.REVENUE_POLICY(), 2);
        assertEq(usdcRouter.REVENUE_POLICY(), 2);
        assertEq(vault.RESERVE_RELEASE_DURATION(), 7 days);
        assertEq(usdc.balanceOf(creator), 90 * USDC_UNIT);
        assertEq(alt.balanceOf(creator), 90 * ALT_UNIT);
        assertEq(usdc.balanceOf(treasury), 3 * USDC_UNIT);
        assertEq(alt.balanceOf(treasury), 3 * ALT_UNIT);
        assertEq(usdc.balanceOf(address(vault)), 7 * USDC_UNIT);
        assertEq(alt.balanceOf(address(vault)), 7 * ALT_UNIT);
        assertEq(vault.creatorOf(post), creator);
        assertEq(vault.stakeTokenOf(post), address(0));
        assertFalse(vault.isRegistered(post));
        (uint256 queued, uint256 remaining, uint256 secondsLeft, uint256 funded, uint256 allocated, uint256 claimed) = vault.previewRewardPool(post, address(usdc));
        assertEq(queued, 7 * USDC_UNIT);
        assertEq(remaining, 0);
        assertEq(secondsLeft, 0);
        assertEq(funded, 7 * USDC_UNIT);
        assertEq(allocated, 0);
        assertEq(claimed, 0);

        vm.prank(address(usdcRouter));
        vm.expectRevert(CurationVaultV3.CreatorMismatch.selector);
        vault.notifyRevenue(post, makeAddr("wrong-creator"), 0);
        vm.prank(owner);
        vault.setStakeAsset(address(alt), true, 20 * ALT_UNIT, 100 * ALT_UNIT);
        bytes32 failedNonce = keccak256("pre-stake-bounds-failed");
        bytes memory failedSignature = _stakeSignature(post, curatorOne, alt, 10 * ALT_UNIT, failedNonce);
        vm.prank(curatorOne);
        vm.expectRevert(CurationVaultV3.StakeOutOfRange.selector);
        vault.stake(post, creator, address(alt), 10 * ALT_UNIT, block.timestamp + 1 hours, failedNonce, failedSignature);
        assertFalse(vault.usedStakeAuthorizationNonces(failedNonce));
        _stake(post, curatorOne, alt, 20 * ALT_UNIT, "pre-stake-first-alt");
        assertTrue(vault.isRegistered(post));
        assertEq(vault.stakeTokenOf(post), address(alt));
        (uint256 minStake, uint256 maxStake) = vault.postStakeBounds(post);
        assertEq(minStake, 20 * ALT_UNIT);
        assertEq(maxStake, 100 * ALT_UNIT);
        (queued, remaining, secondsLeft, funded, allocated, claimed) = vault.previewRewardPool(post, address(usdc));
        assertEq(queued, 0);
        assertEq(remaining, 7 * USDC_UNIT);
        assertEq(secondsLeft, 7 days);
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 0);
        vm.warp(block.timestamp + 1 days);
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 1 * USDC_UNIT);
        assertEq(vault.pendingReward(post, curatorOne, address(alt)), 1 * ALT_UNIT);
        vm.prank(curatorOne);
        vault.claim(post, address(usdc));
        assertEq(vault.totalRewardReserve(address(usdc)), 6 * USDC_UNIT);
        vm.warp(block.timestamp + 6 days);
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 6 * USDC_UNIT);
        assertEq(vault.pendingReward(post, curatorOne, address(alt)), 7 * ALT_UNIT);
        vm.prank(curatorOne);
        vault.claim(post, address(usdc));
        vm.prank(curatorOne);
        vault.claim(post, address(alt));
        assertEq(vault.totalRewardReserve(address(usdc)), 0);
        assertEq(vault.totalRewardReserve(address(alt)), 0);
        (,,,funded, allocated, claimed) = vault.previewRewardPool(post, address(usdc));
        assertEq(funded, 7 * USDC_UNIT);
        assertEq(allocated, 7 * USDC_UNIT);
        assertEq(claimed, 7 * USDC_UNIT);
    }

    function test_ZeroCuratorAtomicShareStillSettlesAndBindsCreator() public {
        bytes32 post = keccak256("tiny-payment-before-stake");
        _settle(usdcRouter, usdc, post, 1, "tiny-payment");
        assertEq(usdc.balanceOf(treasury), 1);
        assertEq(usdc.balanceOf(creator), 0);
        assertEq(vault.creatorOf(post), creator);
        assertFalse(vault.isRegistered(post));
        assertEq(vault.totalRewardReserve(address(usdc)), 0);
        assertEq(vault.getRewardTokens(post).length, 0);
    }

    function test_StreamPausesWithoutStakeAndQueuesLaterIdlePayments() public {
        bytes32 post = keccak256("paused-and-queued-reserve");
        _settle(usdcRouter, usdc, post, 100 * USDC_UNIT, "initial-idle-payment");
        _stake(post, curatorOne, usdc, 10 * USDC_UNIT, "initial-stake");
        vm.warp(block.timestamp + 2 days);
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 2 * USDC_UNIT);
        vm.prank(curatorOne);
        vault.requestExit(post);
        _settle(usdcRouter, usdc, post, 100 * USDC_UNIT, "later-idle-payment");
        vm.warp(block.timestamp + 10 days);
        (uint256 queued, uint256 streamRemaining, uint256 secondsLeft, uint256 funded, uint256 allocated,) = vault.previewRewardPool(post, address(usdc));
        assertEq(queued, 7 * USDC_UNIT);
        assertEq(streamRemaining, 5 * USDC_UNIT);
        assertEq(secondsLeft, 5 days);
        assertEq(funded, 14 * USDC_UNIT);
        assertEq(allocated, 2 * USDC_UNIT);
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 2 * USDC_UNIT);
        vm.prank(curatorOne);
        vault.finalizeExit(post);
        _stake(post, curatorTwo, usdc, 10 * USDC_UNIT, "replacement-stake");
        vm.warp(block.timestamp + 5 days);
        assertApproxEqAbs(vault.pendingReward(post, curatorTwo, address(usdc)), 5 * USDC_UNIT, 1);
        (queued, streamRemaining, secondsLeft,, allocated,) = vault.previewRewardPool(post, address(usdc));
        assertEq(queued, 0);
        assertEq(streamRemaining, 7 * USDC_UNIT);
        assertEq(secondsLeft, 7 days);
        assertEq(allocated, 7 * USDC_UNIT);
        vm.warp(block.timestamp + 7 days);
        assertEq(vault.pendingReward(post, curatorTwo, address(usdc)), 12 * USDC_UNIT);
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 2 * USDC_UNIT);
        vm.prank(curatorOne);
        vault.claim(post, address(usdc));
        vm.prank(curatorTwo);
        vault.claim(post, address(usdc));
        assertEq(vault.totalRewardReserve(address(usdc)), 0);
    }

    function test_FrequentClaimsReleaseFullBudgetIndependentOfCheckpointFrequency() public {
        bytes32 post = keccak256("frequent-release-checkpoints");
        _settle(usdcRouter, usdc, post, 160, "eleven-atomic-units");
        _stake(post, curatorOne, usdc, 1 * USDC_UNIT, "frequent-stake");
        uint256 claimed;
        for (uint256 i; i < 7; ++i) {
            vm.warp(block.timestamp + 1 days);
            uint256 pending = vault.pendingReward(post, curatorOne, address(usdc));
            claimed += pending;
            vm.prank(curatorOne);
            vault.claim(post, address(usdc));
        }
        assertEq(claimed, 11);
        assertEq(vault.totalRewardReserve(address(usdc)), 0);
        (,,,,uint256 allocated,uint256 totalClaimed) = vault.previewRewardPool(post, address(usdc));
        assertEq(allocated, 11);
        assertEq(totalClaimed, 11);
    }

    function test_OneCheckpointCompletesCurrentAndQueuedTranches() public {
        bytes32 post = keccak256("two-tranches-one-checkpoint");
        _settle(usdcRouter, usdc, post, 100 * USDC_UNIT, "tranche-one");
        _stake(post, curatorOne, usdc, 10 * USDC_UNIT, "tranche-one-stake");
        vm.warp(block.timestamp + 1 days);
        vm.prank(curatorOne);
        vault.requestExit(post);
        _settle(usdcRouter, usdc, post, 100 * USDC_UNIT, "tranche-two-idle");
        vm.warp(block.timestamp + 1 days);
        vm.prank(curatorOne);
        vault.finalizeExit(post);
        _stake(post, curatorTwo, usdc, 10 * USDC_UNIT, "tranche-two-stake");
        vm.warp(block.timestamp + 20 days);
        (uint256 queued, uint256 streamRemaining, uint256 secondsLeft, uint256 funded, uint256 allocated,) = vault.previewRewardPool(post, address(usdc));
        assertEq(queued, 0);
        assertEq(streamRemaining, 0);
        assertEq(secondsLeft, 0);
        assertEq(funded, 14 * USDC_UNIT);
        assertEq(allocated, 14 * USDC_UNIT);
        uint256 oldReward = vault.pendingReward(post, curatorOne, address(usdc));
        uint256 newReward = vault.pendingReward(post, curatorTwo, address(usdc));
        assertApproxEqAbs(oldReward, 1 * USDC_UNIT, 1);
        assertApproxEqAbs(newReward, 13 * USDC_UNIT, 1);
        vm.prank(curatorOne);
        vault.claim(post, address(usdc));
        vm.prank(curatorTwo);
        vault.claim(post, address(usdc));
        assertEq(vault.totalRewardReserve(address(usdc)), 14 * USDC_UNIT - oldReward - newReward);
    }

    function test_StreamCheckpointsOldWeightsBeforeJoinAndImmediatePayment() public {
        bytes32 post = keccak256("stream-weight-change");
        _settle(usdcRouter, usdc, post, 100 * USDC_UNIT, "weight-change-idle");
        _stake(post, curatorOne, usdc, 10 * USDC_UNIT, "weight-change-first");
        vm.warp(block.timestamp + 1 days);
        _stake(post, curatorTwo, usdc, 10 * USDC_UNIT, "weight-change-second");
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 1 * USDC_UNIT);
        assertEq(vault.pendingReward(post, curatorTwo, address(usdc)), 0);
        _settle(usdcRouter, usdc, post, 100 * USDC_UNIT, "weight-change-active");
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 5 * USDC_UNIT);
        assertEq(vault.pendingReward(post, curatorTwo, address(usdc)), 3 * USDC_UNIT);
        vm.warp(block.timestamp + 6 days);
        uint256 one = vault.pendingReward(post, curatorOne, address(usdc));
        uint256 two = vault.pendingReward(post, curatorTwo, address(usdc));
        assertApproxEqAbs(one, 8_428_571, 1);
        assertApproxEqAbs(two, 5_571_428, 1);
        assertLe(one + two, 14 * USDC_UNIT);
        vm.prank(curatorOne);
        vault.claim(post, address(usdc));
        vm.prank(curatorTwo);
        vault.claim(post, address(usdc));
        assertEq(vault.totalRewardReserve(address(usdc)), 14 * USDC_UNIT - one - two);
    }

    function test_DisabledPaymentAssetStreamAndEmergencyExitKeepHistoricalClaims() public {
        bytes32 post = keccak256("disabled-stream-emergency");
        _settle(usdcRouter, usdc, post, 100 * USDC_UNIT, "disabled-stream-payment");
        _stake(post, curatorOne, alt, 10 * ALT_UNIT, "disabled-stream-stake");
        vm.warp(block.timestamp + 2 days);
        vm.prank(owner);
        vault.pause();
        vm.prank(curatorOne);
        vault.emergencyExit(post);
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 2 * USDC_UNIT);
        vm.startPrank(owner);
        vault.setRouter(address(usdcRouter), false);
        vault.setPaymentAsset(address(usdc), false);
        vm.stopPrank();
        vm.warp(block.timestamp + 10 days);
        assertEq(vault.pendingReward(post, curatorOne, address(usdc)), 2 * USDC_UNIT);
        vm.prank(curatorOne);
        vault.claim(post, address(usdc));
        assertEq(vault.totalRewardReserve(address(usdc)), 5 * USDC_UNIT);
        vm.prank(owner);
        vault.unpause();
        _stake(post, curatorTwo, alt, 10 * ALT_UNIT, "disabled-stream-restake");
        vm.warp(block.timestamp + 5 days);
        assertApproxEqAbs(vault.pendingReward(post, curatorTwo, address(usdc)), 5 * USDC_UNIT, 1);
        vm.prank(curatorTwo);
        vault.claim(post, address(usdc));
        assertLe(vault.totalRewardReserve(address(usdc)), 1);
    }

    function testFuzz_ReserveConservationAcrossExitRestake(uint64 seed) public {
        bytes32 post = keccak256("fuzz-reserve-churn");
        uint256 firstValue = bound(uint256(seed & 0xffff), 15, 10_000) * USDC_UNIT;
        uint256 secondValue = bound(uint256(seed >> 16), 15, 10_000) * USDC_UNIT;
        uint256 firstShare = firstValue * 700 / 10_000;
        uint256 secondShare = secondValue * 700 / 10_000;
        _settle(usdcRouter, usdc, post, firstValue, "fuzz-reserve-first");
        _stake(post, curatorOne, usdc, 10 * USDC_UNIT, "fuzz-reserve-stake-one");
        vm.warp(block.timestamp + (1 + (uint256(seed >> 32) % 6)) * 1 days);
        vm.prank(curatorOne);
        vault.requestExit(post);
        _settle(usdcRouter, usdc, post, secondValue, "fuzz-reserve-second");
        vm.warp(block.timestamp + 1 days);
        vm.prank(curatorOne);
        vault.finalizeExit(post);
        _stake(post, curatorTwo, usdc, 10 * USDC_UNIT, "fuzz-reserve-stake-two");
        vm.warp(block.timestamp + (1 + (uint256(seed >> 40) % 15)) * 1 days);
        uint256 oldReward = vault.pendingReward(post, curatorOne, address(usdc));
        uint256 newReward = vault.pendingReward(post, curatorTwo, address(usdc));
        assertLe(oldReward + newReward, firstShare + secondShare);
        vm.prank(curatorOne);
        vault.claim(post, address(usdc));
        vm.prank(curatorTwo);
        vault.claim(post, address(usdc));
        assertEq(vault.totalRewardReserve(address(usdc)), firstShare + secondShare - oldReward - newReward);
        assertGe(usdc.balanceOf(address(vault)), vault.totalPrincipalLiability(address(usdc)) + vault.totalRewardReserve(address(usdc)));
        (,,,uint256 funded, uint256 allocated, uint256 claimed) = vault.previewRewardPool(post, address(usdc));
        assertEq(funded, firstShare + secondShare);
        assertLe(claimed, allocated);
        assertLe(allocated, funded);
    }

    function test_FirstSuccessfulStakeLocksTokenAndFailedRaceDoesNotConsumeNonce() public {
        bytes32 post = keccak256("racing-first-stake");
        bytes32 altNonce = keccak256("race-alt");
        bytes memory altSignature = _stakeSignature(post, curatorTwo, alt, 2 * ALT_UNIT, altNonce);
        _stake(post, curatorOne, usdc, 2 * USDC_UNIT, "race-usdc");
        vm.prank(curatorTwo);
        vm.expectRevert(CurationVaultV3.StakeAssetMismatch.selector);
        vault.stake(post, creator, address(alt), 2 * ALT_UNIT, block.timestamp + 1 hours, altNonce, altSignature);
        assertFalse(vault.usedStakeAuthorizationNonces(altNonce));
        assertEq(vault.stakeTokenOf(post), address(usdc));
    }

    function test_CheckoutIdIsConsumedAcrossRoutersAtomically() public {
        _stake(POST_USDC, curatorOne, usdc, 10 * USDC_UNIT, "checkout-stake");
        bytes32 checkout = keccak256("same-checkout");
        _settleWithIds(usdcRouter, usdc, POST_USDC, 100 * USDC_UNIT, keccak256("usdc-attempt"), checkout);
        bytes32 secondPurchase = keccak256("alt-attempt");
        RevenueRouterV2.Authorization memory second = _authorization(altRouter, alt, POST_USDC, secondPurchase, checkout, 100 * ALT_UNIT);
        vm.prank(facilitator);
        vm.expectRevert(CurationVaultV3.CheckoutAlreadyUsed.selector);
        altRouter.settle(POST_USDC, PAYWALL, secondPurchase, checkout, creator, second);
        assertFalse(altRouter.usedPurchaseIds(secondPurchase));
        assertFalse(alt.authorizationState(payer, second.nonce));
    }

    function test_LateRewardAssetAndExitRestakePreserveHistoricalClaims() public {
        _stake(POST_USDC, curatorOne, usdc, 100 * USDC_UNIT, "old-stake");
        _settle(usdcRouter, usdc, POST_USDC, 100 * USDC_UNIT, "old-usdc-buy");
        _stake(POST_USDC, curatorTwo, usdc, 100 * USDC_UNIT, "late-stake");
        _settle(altRouter, alt, POST_USDC, 100 * ALT_UNIT, "new-alt-buy");
        assertEq(vault.pendingReward(POST_USDC, curatorOne, address(usdc)), 7 * USDC_UNIT);
        assertEq(vault.pendingReward(POST_USDC, curatorTwo, address(usdc)), 0);
        assertEq(vault.pendingReward(POST_USDC, curatorOne, address(alt)), 4 * ALT_UNIT);
        assertEq(vault.pendingReward(POST_USDC, curatorTwo, address(alt)), 3 * ALT_UNIT);

        vm.prank(curatorOne);
        vault.requestExit(POST_USDC);
        _settle(altRouter, alt, POST_USDC, 100 * ALT_UNIT, "after-exit");
        assertEq(vault.pendingReward(POST_USDC, curatorOne, address(alt)), 4 * ALT_UNIT);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(curatorOne);
        vault.finalizeExit(POST_USDC);
        assertEq(vault.pendingReward(POST_USDC, curatorOne, address(usdc)), 7 * USDC_UNIT);
        assertEq(vault.pendingReward(POST_USDC, curatorOne, address(alt)), 4 * ALT_UNIT);
        _stake(POST_USDC, curatorOne, usdc, 100 * USDC_UNIT, "restake");
        _settle(usdcRouter, usdc, POST_USDC, 100 * USDC_UNIT, "after-restake");
        assertGt(vault.pendingReward(POST_USDC, curatorOne, address(usdc)), 7 * USDC_UNIT);
        vm.prank(facilitator);
        vault.claimFor(POST_USDC, curatorOne, address(alt));
        assertEq(vault.pendingReward(POST_USDC, curatorOne, address(alt)), 0);
    }

    function test_DisabledAssetCannotSettleButHistoricalRewardIsClaimable() public {
        _stake(POST_ALT, curatorOne, alt, 10 * ALT_UNIT, "disable-stake");
        _settle(altRouter, alt, POST_ALT, 100 * ALT_UNIT, "before-disable");
        vm.prank(owner);
        vault.setPaymentAsset(address(alt), false);
        bytes32 purchase = keccak256("after-disable");
        bytes32 checkout = keccak256("after-disable-checkout");
        RevenueRouterV2.Authorization memory auth = _authorization(altRouter, alt, POST_ALT, purchase, checkout, 100 * ALT_UNIT);
        vm.prank(facilitator);
        vm.expectRevert(CurationVaultV3.NotRouter.selector);
        altRouter.settle(POST_ALT, PAYWALL, purchase, checkout, creator, auth);
        vm.prank(curatorOne);
        vault.claim(POST_ALT, address(alt));
        assertEq(vault.pendingReward(POST_ALT, curatorOne, address(alt)), 0);
        vm.prank(owner);
        vault.setPaymentAsset(address(alt), true);
        _settle(altRouter, alt, POST_ALT, 100 * ALT_UNIT, "after-reenable");
    }

    function test_SenderExtraFeeCannotDrainPrincipalOrOverchargePayer() public {
        MockToggleSenderFeeAsset fee = new MockToggleSenderFeeAsset();
        fee.mint(curatorOne, 100 * USDC_UNIT);
        fee.mint(payer, 201 * USDC_UNIT);
        RevenueRouterV2 feeRouter = _deployRouter(fee);
        vm.startPrank(owner);
        vault.setStakeAsset(address(fee), true, 1 * USDC_UNIT, 100 * USDC_UNIT);
        vault.setPaymentAsset(address(fee), true);
        vault.setRouter(address(feeRouter), true);
        feeRouter.setFacilitator(facilitator, true);
        vm.stopPrank();
        vm.prank(curatorOne);
        fee.approve(address(vault), type(uint256).max);
        bytes32 post = keccak256("sender-fee-post");
        bytes32 nonce = keccak256("sender-fee-stake-failed");
        bytes memory signature = _stakeSignature(post, curatorOne, fee, 10 * USDC_UNIT, nonce);
        fee.setFeeEnabled(true);
        vm.prank(curatorOne);
        vm.expectRevert(CurationVaultV3.InexactTransfer.selector);
        vault.stake(post, creator, address(fee), 10 * USDC_UNIT, block.timestamp + 1 hours, nonce, signature);
        assertEq(vault.creatorOf(post), address(0));
        fee.setFeeEnabled(false);
        _stake(post, curatorOne, fee, 10 * USDC_UNIT, "sender-fee-stake-good");
        _settle(feeRouter, fee, post, 100 * USDC_UNIT, "sender-fee-buy-good");
        assertEq(vault.totalPrincipalLiability(address(fee)), 10 * USDC_UNIT);
        assertEq(vault.totalRewardReserve(address(fee)), 7 * USDC_UNIT);
        fee.setFeeEnabled(true);
        vm.prank(curatorOne);
        vm.expectRevert(CurationVaultV3.InexactTransfer.selector);
        vault.claim(post, address(fee));
        assertEq(vault.pendingReward(post, curatorOne, address(fee)), 7 * USDC_UNIT);
        assertEq(fee.balanceOf(address(vault)), 17 * USDC_UNIT);
        bytes32 purchase = keccak256("sender-fee-buy-failed");
        bytes32 checkout = keccak256("sender-fee-checkout-failed");
        RevenueRouterV2.Authorization memory auth = _authorization(feeRouter, fee, post, purchase, checkout, 100 * USDC_UNIT);
        vm.prank(facilitator);
        vm.expectRevert(RevenueRouterV2.InexactTransfer.selector);
        feeRouter.settle(post, PAYWALL, purchase, checkout, creator, auth);
        assertFalse(vault.usedCheckoutIds(checkout));
        assertFalse(fee.authorizationState(payer, auth.nonce));
    }

    function test_UnknownRewardTokenCannotEmitClaimEvent() public {
        _stake(POST_USDC, curatorOne, usdc, 5 * USDC_UNIT, "unknown-reward-stake");
        vm.prank(curatorOne);
        vm.expectRevert(CurationVaultV3.UnsupportedPaymentAsset.selector);
        vault.claim(POST_USDC, makeAddr("unknown-reward-token"));
    }

    function test_EconomicTokenCannotBeRecoveredAndLiabilityConservesBalances() public {
        _stake(POST_USDC, curatorOne, usdc, 5 * USDC_UNIT, "liability-stake");
        _settle(usdcRouter, usdc, POST_USDC, 100 * USDC_UNIT, "liability-buy");
        assertEq(vault.totalPrincipalLiability(address(usdc)), 5 * USDC_UNIT);
        assertEq(vault.totalRewardReserve(address(usdc)), 7 * USDC_UNIT);
        assertEq(usdc.balanceOf(address(vault)), 12 * USDC_UNIT);
        vm.prank(owner);
        vm.expectRevert(CurationVaultV3.EconomicTokenRecoveryForbidden.selector);
        vault.recoverForeignToken(IERC20(address(usdc)), owner, 1);
        vm.prank(curatorOne);
        vault.claim(POST_USDC, address(usdc));
        assertEq(vault.totalRewardReserve(address(usdc)), 0);
        assertEq(usdc.balanceOf(address(vault)), 5 * USDC_UNIT);
    }

    function testFuzz_SmallPaymentConservesAllAtomicUnits(uint64 raw) public {
        uint256 value = bound(uint256(raw), 1, 1_000_000 * USDC_UNIT);
        _stake(POST_USDC, curatorOne, usdc, 1 * USDC_UNIT, "fuzz-stake");
        uint256 payerBefore = usdc.balanceOf(payer);
        uint256 creatorBefore = usdc.balanceOf(creator);
        uint256 treasuryBefore = usdc.balanceOf(treasury);
        uint256 vaultBefore = usdc.balanceOf(address(vault));
        _settle(usdcRouter, usdc, POST_USDC, value, "fuzz-buy");
        assertEq(payerBefore - usdc.balanceOf(payer), value);
        assertEq(usdc.balanceOf(creator) - creatorBefore + usdc.balanceOf(treasury) - treasuryBefore + usdc.balanceOf(address(vault)) - vaultBefore, value);
        assertGe(usdc.balanceOf(address(vault)), vault.totalPrincipalLiability(address(usdc)) + vault.totalRewardReserve(address(usdc)));
    }

    function test_PostStakeBoundsAreSnapshottedOnFirstStake() public {
        _stake(POST_USDC, curatorOne, usdc, 10 * USDC_UNIT, "bounds-first");
        (uint256 minStake, uint256 maxStake) = vault.postStakeBounds(POST_USDC);
        assertEq(minStake, 1 * USDC_UNIT);
        assertEq(maxStake, 100 * USDC_UNIT);
        vm.prank(owner);
        vault.setStakeAsset(address(usdc), true, 50 * USDC_UNIT, 50 * USDC_UNIT);
        _stake(POST_USDC, curatorTwo, usdc, 2 * USDC_UNIT, "bounds-existing");
        bytes32 fresh = keccak256("fresh-bounds-post");
        bytes32 nonce = keccak256("fresh-bounds-nonce");
        bytes memory signature = _stakeSignature(fresh, curatorOne, usdc, 2 * USDC_UNIT, nonce);
        vm.prank(curatorOne);
        vm.expectRevert(CurationVaultV3.StakeOutOfRange.selector);
        vault.stake(fresh, creator, address(usdc), 2 * USDC_UNIT, block.timestamp + 1 hours, nonce, signature);
    }

    function test_ExactBalanceDeltaRejectsTransferFeeForStakeAndPayment() public {
        MockFeeAsset fee = new MockFeeAsset();
        fee.mint(curatorOne, 100 * USDC_UNIT);
        fee.mint(payer, 100 * USDC_UNIT);
        vm.startPrank(owner);
        vault.setStakeAsset(address(fee), true, 1 * USDC_UNIT, 100 * USDC_UNIT);
        vault.setPaymentAsset(address(fee), true);
        vm.stopPrank();
        vm.prank(curatorOne);
        fee.approve(address(vault), type(uint256).max);
        bytes32 stakeNonce = keccak256("fee-stake");
        bytes memory signature = _stakeSignature(keccak256("fee-post"), curatorOne, fee, 10 * USDC_UNIT, stakeNonce);
        vm.prank(curatorOne);
        vm.expectRevert(CurationVaultV3.InexactTransfer.selector);
        vault.stake(keccak256("fee-post"), creator, address(fee), 10 * USDC_UNIT, block.timestamp + 1 hours, stakeNonce, signature);
        assertEq(vault.creatorOf(keccak256("fee-post")), address(0));
        RevenueRouterV2 feeRouter = _deployRouter(fee);
        vm.startPrank(owner);
        vault.setRouter(address(feeRouter), true);
        feeRouter.setFacilitator(facilitator, true);
        vm.stopPrank();
        bytes32 purchase = keccak256("fee-purchase");
        bytes32 checkout = keccak256("fee-checkout");
        RevenueRouterV2.Authorization memory auth = _authorization(feeRouter, fee, POST_USDC, purchase, checkout, 10 * USDC_UNIT);
        vm.prank(facilitator);
        vm.expectRevert(RevenueRouterV2.InexactTransfer.selector);
        feeRouter.settle(POST_USDC, PAYWALL, purchase, checkout, creator, auth);
        assertFalse(vault.usedCheckoutIds(checkout));
        assertFalse(fee.authorizationState(payer, auth.nonce));
    }

    function testFuzz_StatefulTwoPostsTwoAssetsPreserveRewardReserve(uint64 seed) public {
        _stake(POST_USDC, curatorOne, usdc, 10 * USDC_UNIT, "stateful-stake-1");
        _stake(POST_USDC, curatorTwo, usdc, 20 * USDC_UNIT, "stateful-stake-2");
        _stake(POST_ALT, curatorTwo, alt, 10 * ALT_UNIT, "stateful-stake-3");
        StatefulTotals memory totals;
        for (uint256 i; i < 12; ++i) {
            (bytes32 post, bool payAlt, uint256 value) = _randomSettlement(seed, i);
            if (payAlt) totals.fundedAlt += value * 700 / 10_000;
            else totals.fundedUsdc += value * 700 / 10_000;
            if (i % 3 == 0) {
                address curator = post == POST_ALT ? curatorTwo : (i % 2 == 0 ? curatorOne : curatorTwo);
                address rewardToken = payAlt ? address(alt) : address(usdc);
                uint256 reward = vault.pendingReward(post, curator, rewardToken);
                if (reward != 0) {
                    vm.prank(curator);
                    vault.claim(post, rewardToken);
                    if (payAlt) totals.claimedAlt += reward;
                    else totals.claimedUsdc += reward;
                }
            }
            if (i == 4) { vm.prank(curatorOne); vault.requestExit(POST_USDC); }
            if (i == 7) { vm.warp(block.timestamp + 1 hours); vm.prank(curatorOne); vault.finalizeExit(POST_USDC); }
            if (i == 8) _stake(POST_USDC, curatorOne, usdc, 10 * USDC_UNIT, "stateful-restake");
            assertEq(vault.totalRewardReserve(address(usdc)) + totals.claimedUsdc, totals.fundedUsdc);
            assertEq(vault.totalRewardReserve(address(alt)) + totals.claimedAlt, totals.fundedAlt);
            assertGe(usdc.balanceOf(address(vault)), vault.totalPrincipalLiability(address(usdc)) + vault.totalRewardReserve(address(usdc)));
            assertGe(alt.balanceOf(address(vault)), vault.totalPrincipalLiability(address(alt)) + vault.totalRewardReserve(address(alt)));
        }
    }

    function _randomSettlement(uint64 seed, uint256 i) private returns (bytes32 post, bool payAlt, uint256 value) {
        uint256 choice = uint256(keccak256(abi.encode(seed, i)));
        post = (choice & 1) == 0 ? POST_USDC : POST_ALT;
        payAlt = (choice & 2) != 0;
        value = (1 + (choice % 100)) * (payAlt ? ALT_UNIT : USDC_UNIT);
        bytes32 purchase = keccak256(abi.encode(seed, i, "purchase"));
        bytes32 checkout = keccak256(abi.encode(seed, i, "checkout"));
        if (payAlt) _settleWithIds(altRouter, alt, post, value, purchase, checkout);
        else _settleWithIds(usdcRouter, usdc, post, value, purchase, checkout);
    }

    function test_EightLifetimePaymentAssetsBoundCheckpointGas() public {
        MockPaymentAsset[] memory assets = new MockPaymentAsset[](8);
        RevenueRouterV2[] memory paymentRouters = new RevenueRouterV2[](8);
        assets[0] = usdc;
        paymentRouters[0] = usdcRouter;
        assets[1] = alt;
        paymentRouters[1] = altRouter;
        _stake(POST_USDC, curatorOne, usdc, 100 * USDC_UNIT, "eight-assets-first");
        _settle(usdcRouter, usdc, POST_USDC, 100 * USDC_UNIT, "eight-usdc");
        _settle(altRouter, alt, POST_USDC, 100 * ALT_UNIT, "eight-alt");
        for (uint256 i; i < 6; ++i) {
            MockPaymentAsset extra = new MockPaymentAsset("Extra", "EXT", 6);
            extra.mint(payer, 200 * USDC_UNIT);
            RevenueRouterV2 router = _deployRouter(extra);
            assets[i + 2] = extra;
            paymentRouters[i + 2] = router;
            vm.startPrank(owner);
            vault.setPaymentAsset(address(extra), true);
            vault.setRouter(address(router), true);
            router.setFacilitator(facilitator, true);
            vm.stopPrank();
            _settleWithIds(router, extra, POST_USDC, 100 * USDC_UNIT, keccak256(abi.encode(i, "extra-purchase")), keccak256(abi.encode(i, "extra-checkout")));
        }
        assertEq(vault.paymentAssetCount(), 8);
        assertEq(vault.getRewardTokens(POST_USDC).length, 8);
        MockPaymentAsset ninth = new MockPaymentAsset("Ninth", "NTH", 6);
        vm.prank(owner);
        vm.expectRevert(CurationVaultV3.PaymentAssetLimit.selector);
        vault.setPaymentAsset(address(ninth), true);
        vm.prank(curatorOne);
        vault.requestExit(POST_USDC);
        for (uint256 i; i < 8; ++i) {
            uint256 value = i == 1 ? 100 * ALT_UNIT : 100 * USDC_UNIT;
            _settleWithIds(paymentRouters[i], assets[i], POST_USDC, value, keccak256(abi.encode(i, "idle-purchase")), keccak256(abi.encode(i, "idle-checkout")));
        }
        vm.warp(block.timestamp + 1 hours);
        vm.prank(curatorOne);
        vault.finalizeExit(POST_USDC);
        uint256 gasBefore = gasleft();
        _stake(POST_USDC, curatorTwo, usdc, 100 * USDC_UNIT, "eight-assets-second");
        uint256 stakeGas = gasBefore - gasleft();
        vm.warp(block.timestamp + 1 days);
        gasBefore = gasleft();
        vm.prank(curatorTwo);
        vault.requestExit(POST_USDC);
        uint256 exitGas = gasBefore - gasleft();
        emit log_named_uint("V3 stake with eight queued reward streams gas", stakeGas);
        emit log_named_uint("V3 requestExit checkpointing eight reward streams gas", exitGas);
        assertLt(stakeGas, 1_500_000);
        assertLt(exitGas, 1_500_000);
    }

    function _deployRouter(MockPaymentAsset asset) private returns (RevenueRouterV2) {
        RevenueRouterV2 implementation = new RevenueRouterV2(IERC20(address(asset)), ICurationVaultV3(address(vault)));
        RevenueRouterProxy proxy = new RevenueRouterProxy(address(implementation), abi.encodeCall(RevenueRouterV2.initialize, (treasury, owner)));
        return RevenueRouterV2(address(proxy));
    }

    function _stake(bytes32 post, address curator, MockPaymentAsset asset, uint256 amount, string memory label) private {
        bytes32 nonce = keccak256(bytes(label));
        bytes memory signature = _stakeSignature(post, curator, asset, amount, nonce);
        vm.prank(curator);
        vault.stake(post, creator, address(asset), amount, block.timestamp + 1 hours, nonce, signature);
    }

    function _stakeSignature(bytes32 post, address curator, MockPaymentAsset asset, uint256 amount, bytes32 nonce) private view returns (bytes memory) {
        bytes32 digest = vault.stakeDigest(post, creator, curator, address(asset), amount, block.timestamp + 1 hours, nonce);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_KEY, digest);
        return abi.encodePacked(r, s, v);
    }

    function _settle(RevenueRouterV2 router, MockPaymentAsset asset, bytes32 post, uint256 value, string memory label) private {
        bytes32 purchase = keccak256(abi.encode(label, "purchase"));
        bytes32 checkout = keccak256(abi.encode(label, "checkout"));
        _settleWithIds(router, asset, post, value, purchase, checkout);
    }

    function _settleWithIds(RevenueRouterV2 router, MockPaymentAsset asset, bytes32 post, uint256 value, bytes32 purchase, bytes32 checkout) private {
        RevenueRouterV2.Authorization memory auth = _authorization(router, asset, post, purchase, checkout, value);
        vm.prank(facilitator);
        router.settle(post, PAYWALL, purchase, checkout, creator, auth);
    }

    function _authorization(RevenueRouterV2 router, MockPaymentAsset asset, bytes32 post, bytes32 purchase, bytes32 checkout, uint256 value) private view returns (RevenueRouterV2.Authorization memory) {
        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 5 minutes;
        bytes32 nonce = router.settlementNonce(post, PAYWALL, purchase, checkout, creator, payer, value, validAfter, validBefore);
        bytes32 digest = asset.authorizationDigest(payer, address(router), value, validAfter, validBefore, nonce);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PAYER_KEY, digest);
        return RevenueRouterV2.Authorization(payer, value, validAfter, validBefore, nonce, v, r, s);
    }
}
