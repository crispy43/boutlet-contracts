// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CurationVault} from "./CurationVault.sol";
import {ICurationVault, RevenueRouter} from "./RevenueRouter.sol";
import {RevenueRouterProxy} from "./RevenueRouterProxy.sol";
import {MockEIP3009USDC} from "./mocks/MockEIP3009USDC.sol";

contract RevenueRouterV2Mock is RevenueRouter {
    constructor(IERC20 token, ICurationVault curationVault) RevenueRouter(token, curationVault) {}

    function version() external pure returns (uint256) {
        return 2;
    }
}

contract RevenueSystemTest is Test {
    uint256 private constant USDC = 1e6;
    uint256 private constant REGISTRATION_SIGNER_KEY = 0xA11CE;
    uint256 private constant PAYER_KEY = 0xB0B;
    uint256 private constant PERMIT_CURATOR_KEY = 0xC0FFEE;

    address private owner = makeAddr("owner");
    address private treasury = makeAddr("treasury");
    address private facilitator = makeAddr("facilitator");
    address private creator = makeAddr("creator");
    address private curatorOne = makeAddr("curatorOne");
    address private curatorTwo = makeAddr("curatorTwo");
    address private curationSigner;
    address private payer;
    address private permitCurator;

    bytes32 private constant POST_ID = keccak256("post-1");
    bytes32 private constant PAYWALL_KEY = keccak256("paywall-1");

    MockEIP3009USDC private token;
    CurationVault private vault;
    RevenueRouter private routerImplementation;
    RevenueRouter private router;

    function setUp() public {
        curationSigner = vm.addr(REGISTRATION_SIGNER_KEY);
        payer = vm.addr(PAYER_KEY);
        permitCurator = vm.addr(PERMIT_CURATOR_KEY);

        token = new MockEIP3009USDC();
        vault = new CurationVault(
            token,
            curationSigner,
            owner,
            1 * USDC,
            100 * USDC,
            1 hours
        );
        routerImplementation = new RevenueRouter(
            token,
            ICurationVault(address(vault))
        );
        RevenueRouterProxy proxy = new RevenueRouterProxy(
            address(routerImplementation),
            abi.encodeCall(RevenueRouter.initialize, (treasury, owner))
        );
        router = RevenueRouter(address(proxy));

        vm.prank(owner);
        vault.initializeRouter(address(router));
        vm.prank(owner);
        router.setFacilitator(facilitator, true);

        token.mint(payer, 1_000_000 * USDC);
        token.mint(curatorOne, 1_000 * USDC);
        token.mint(curatorTwo, 1_000 * USDC);
        token.mint(permitCurator, 1_000 * USDC);

        vm.prank(curatorOne);
        token.approve(address(vault), type(uint256).max);
        vm.prank(curatorTwo);
        token.approve(address(vault), type(uint256).max);
    }

    function test_ProxyIsInitializedAtomicallyAndCannotBeReinitialized() public {
        assertEq(router.owner(), owner);
        assertEq(router.treasury(), treasury);
        assertEq(address(router.usdc()), address(token));
        assertEq(address(router.vault()), address(vault));

        vm.expectRevert();
        router.initialize(treasury, owner);

        vm.expectRevert();
        routerImplementation.initialize(treasury, owner);
    }

    function test_ProxyRejectsDeploymentWithoutInitializationData() public {
        vm.expectRevert();
        new RevenueRouterProxy(address(routerImplementation), bytes(""));
    }

    function test_OnlyOwnerCanUpgradeAndStateSurvivesUpgrade() public {
        bytes32 purchaseId = keccak256("purchase-before-upgrade");
        _settle(POST_ID, PAYWALL_KEY, purchaseId, creator, 10 * USDC);

        RevenueRouterV2Mock nextImplementation = new RevenueRouterV2Mock(
            token,
            ICurationVault(address(vault))
        );

        vm.prank(curatorOne);
        vm.expectRevert();
        router.upgradeToAndCall(address(nextImplementation), bytes(""));

        vm.prank(owner);
        router.upgradeToAndCall(address(nextImplementation), bytes(""));

        RevenueRouterV2Mock upgraded = RevenueRouterV2Mock(address(router));
        assertEq(upgraded.version(), 2);
        assertEq(upgraded.owner(), owner);
        assertEq(upgraded.treasury(), treasury);
        assertTrue(upgraded.facilitators(facilitator));
        assertTrue(upgraded.usedPurchaseIds(purchaseId));
        assertEq(address(upgraded.usdc()), address(token));
        assertEq(address(upgraded.vault()), address(vault));
    }

    function test_UpgradeRejectsDifferentImmutableConfiguration() public {
        CurationVault otherVault = new CurationVault(
            token,
            curationSigner,
            owner,
            1 * USDC,
            100 * USDC,
            1 hours
        );
        RevenueRouterV2Mock incompatibleImplementation = new RevenueRouterV2Mock(
            token,
            ICurationVault(address(otherVault))
        );

        vm.prank(owner);
        vm.expectRevert(RevenueRouter.InvalidUpgradeConfiguration.selector);
        router.upgradeToAndCall(address(incompatibleImplementation), bytes(""));
    }

    function test_UnregisteredPostSettlesNinetySevenThree() public {
        uint256 value = 10 * USDC;
        _settle(POST_ID, PAYWALL_KEY, keccak256("purchase-1"), creator, value);

        assertEq(token.balanceOf(creator), 9_700_000);
        assertEq(token.balanceOf(treasury), 300_000);
        assertEq(token.balanceOf(address(vault)), 0);
        assertEq(token.balanceOf(address(router)), 0);
    }

    function test_FirstStakeRegistersPostAtomically() public {
        _stake(curatorOne, creator, 100 * USDC, keccak256("registration-1"));

        (
            address registeredCreator,
            ,
            uint64 lastSequence,
            uint64 activeStakerCount,
            uint256 totalPrincipal,
            uint256 totalWeight,
            ,

        ) = vault.pools(POST_ID);
        assertEq(registeredCreator, creator);
        assertEq(lastSequence, 1);
        assertEq(activeStakerCount, 1);
        assertEq(totalPrincipal, 100 * USDC);
        assertEq(totalWeight, 200 * USDC);

        (
            uint256 amount,
            uint256 weight,
            ,
            ,
            uint64 sequence,
            ,
            CurationVault.PositionState state
        ) = vault.positions(POST_ID, curatorOne);
        assertEq(amount, 100 * USDC);
        assertEq(weight, 200 * USDC);
        assertEq(sequence, 1);
        assertEq(uint256(state), uint256(CurationVault.PositionState.ACTIVE));
        assertTrue(vault.hasActiveStake(POST_ID));
    }

    function test_InvalidRegistrationSignatureCannotRegisterOrTakeFunds() public {
        uint256 amount = 100 * USDC;
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 nonce = keccak256("registration-invalid");
        bytes32 digest = vault.stakeDigest(
            POST_ID,
            creator,
            curatorOne,
            amount + 1,
            deadline,
            nonce
        );
        bytes memory signature = _sign(REGISTRATION_SIGNER_KEY, digest);

        uint256 balanceBefore = token.balanceOf(curatorOne);
        vm.prank(curatorOne);
        vm.expectRevert(CurationVault.InvalidStakeSignature.selector);
        vault.stake(POST_ID, creator, amount, deadline, nonce, signature);

        assertEq(token.balanceOf(curatorOne), balanceBefore);
        assertEq(vault.creatorOf(POST_ID), address(0));
    }

    function test_StakeImmediatelyReceivesFutureRevenue() public {
        _stake(curatorOne, creator, 100 * USDC, keccak256("registration-2"));

        _settle(POST_ID, PAYWALL_KEY, keccak256("purchase-after-stake"), creator, 10 * USDC);
        assertEq(vault.pendingReward(POST_ID, curatorOne), 700_000);
        assertEq(token.balanceOf(creator), 9_000_000);

        uint256 balanceBeforeClaim = token.balanceOf(curatorOne);
        vm.prank(curatorOne);
        vault.claim(POST_ID);
        assertEq(token.balanceOf(curatorOne), balanceBeforeClaim + 700_000);
    }

    function test_NewStakeCannotClaimRevenueFromBeforeItsEntry() public {
        _stake(curatorOne, creator, 100 * USDC, keccak256("historical-first"));
        _settle(POST_ID, PAYWALL_KEY, keccak256("historical-purchase"), creator, 10 * USDC);

        _stake(curatorTwo, creator, 100 * USDC, keccak256("historical-second"));
        assertEq(vault.pendingReward(POST_ID, curatorOne), 700_000);
        assertEq(vault.pendingReward(POST_ID, curatorTwo), 0);

        _settle(POST_ID, PAYWALL_KEY, keccak256("shared-purchase"), creator, 10 * USDC);
        assertEq(vault.pendingReward(POST_ID, curatorOne), 1_100_000);
        assertEq(vault.pendingReward(POST_ID, curatorTwo), 300_000);
    }

    function test_StakeWithPermitNeedsNoPriorApproval() public {
        uint256 amount = 25 * USDC;
        bytes32 stakeNonce = keccak256("permit-stake");
        (uint256 deadline, bytes memory stakeSignature) = _stakeAuthorization(
            permitCurator,
            creator,
            amount,
            stakeNonce
        );
        (uint8 v, bytes32 r, bytes32 s) = _permitSignature(
            PERMIT_CURATOR_KEY,
            permitCurator,
            amount,
            deadline
        );

        uint256 balanceBefore = token.balanceOf(permitCurator);
        vm.prank(permitCurator);
        vault.stakeWithPermit(
            POST_ID,
            creator,
            amount,
            deadline,
            stakeNonce,
            stakeSignature,
            deadline,
            v,
            r,
            s
        );

        assertEq(token.balanceOf(permitCurator), balanceBefore - amount);
        assertEq(token.nonces(permitCurator), 1);
        assertEq(token.allowance(permitCurator, address(vault)), 0);
        assertTrue(vault.usedStakeAuthorizationNonces(stakeNonce));
        (uint256 principal, , , , , , CurationVault.PositionState state) = vault
            .positions(POST_ID, permitCurator);
        assertEq(principal, amount);
        assertEq(uint256(state), uint256(CurationVault.PositionState.ACTIVE));
    }

    function test_StakeWithPermitRejectsInvalidPermitWithoutConsumingStakeNonce() public {
        uint256 amount = 25 * USDC;
        bytes32 stakeNonce = keccak256("invalid-permit");
        (uint256 deadline, bytes memory stakeSignature) = _stakeAuthorization(
            permitCurator,
            creator,
            amount,
            stakeNonce
        );
        (uint8 v, bytes32 r, bytes32 s) = _permitSignature(
            PERMIT_CURATOR_KEY,
            permitCurator,
            amount + 1,
            deadline
        );

        vm.prank(permitCurator);
        vm.expectRevert(CurationVault.InsufficientAllowance.selector);
        vault.stakeWithPermit(
            POST_ID,
            creator,
            amount,
            deadline,
            stakeNonce,
            stakeSignature,
            deadline,
            v,
            r,
            s
        );

        assertEq(token.nonces(permitCurator), 0);
        assertFalse(vault.usedStakeAuthorizationNonces(stakeNonce));
        assertEq(vault.creatorOf(POST_ID), address(0));
    }

    function test_InvalidStakeSignatureRollsBackBeforePermit() public {
        uint256 amount = 25 * USDC;
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 stakeNonce = keccak256("invalid-stake-valid-permit");
        bytes32 invalidStakeDigest = vault.stakeDigest(
            POST_ID,
            creator,
            permitCurator,
            amount,
            deadline,
            stakeNonce
        );
        bytes memory invalidStakeSignature = _sign(PAYER_KEY, invalidStakeDigest);
        (uint8 v, bytes32 r, bytes32 s) = _permitSignature(
            PERMIT_CURATOR_KEY,
            permitCurator,
            amount,
            deadline
        );

        vm.prank(permitCurator);
        vm.expectRevert(CurationVault.InvalidStakeSignature.selector);
        vault.stakeWithPermit(
            POST_ID,
            creator,
            amount,
            deadline,
            stakeNonce,
            invalidStakeSignature,
            deadline,
            v,
            r,
            s
        );

        assertEq(token.nonces(permitCurator), 0);
        assertEq(token.allowance(permitCurator, address(vault)), 0);
        assertFalse(vault.usedStakeAuthorizationNonces(stakeNonce));
    }

    function test_StakeWithPermitToleratesFrontRunPermit() public {
        uint256 amount = 25 * USDC;
        bytes32 stakeNonce = keccak256("front-run-permit");
        (uint256 deadline, bytes memory stakeSignature) = _stakeAuthorization(
            permitCurator,
            creator,
            amount,
            stakeNonce
        );
        (uint8 v, bytes32 r, bytes32 s) = _permitSignature(
            PERMIT_CURATOR_KEY,
            permitCurator,
            amount,
            deadline
        );

        token.permit(permitCurator, address(vault), amount, deadline, v, r, s);
        assertEq(token.nonces(permitCurator), 1);

        vm.prank(permitCurator);
        vault.stakeWithPermit(
            POST_ID,
            creator,
            amount,
            deadline,
            stakeNonce,
            stakeSignature,
            deadline,
            v,
            r,
            s
        );

        assertTrue(vault.usedStakeAuthorizationNonces(stakeNonce));
        assertEq(token.allowance(permitCurator, address(vault)), 0);
    }

    function test_SequenceWeightsAndFirstExitRecalculateFutureDistribution() public {
        _stake(curatorOne, creator, 100 * USDC, keccak256("registration-3"));

        _stake(curatorTwo, creator, 100 * USDC, keccak256("stake-second"));

        (, uint256 firstWeight, , , uint64 firstSequence, , ) = vault.positions(
            POST_ID,
            curatorOne
        );
        (, uint256 secondWeight, , , uint64 secondSequence, , ) = vault.positions(
            POST_ID,
            curatorTwo
        );
        assertEq(firstWeight, 200 * USDC);
        assertEq(secondWeight, 150 * USDC);
        assertEq(firstSequence, 1);
        assertEq(secondSequence, 2);

        _settle(POST_ID, PAYWALL_KEY, keccak256("purchase-shared"), creator, 1_000 * USDC);
        assertEq(vault.pendingReward(POST_ID, curatorOne), 40 * USDC);
        assertEq(vault.pendingReward(POST_ID, curatorTwo), 30 * USDC);

        vm.prank(curatorOne);
        vault.requestExit(POST_ID);

        _settle(POST_ID, PAYWALL_KEY, keccak256("purchase-after-exit"), creator, 1_000 * USDC);
        assertEq(vault.pendingReward(POST_ID, curatorOne), 40 * USDC);
        assertApproxEqAbs(vault.pendingReward(POST_ID, curatorTwo), 100 * USDC, 1);
    }

    function test_WithdrawalCooldownBlocksImmediateFinalization() public {
        _stake(curatorOne, creator, 100 * USDC, keccak256("registration-4"));

        vm.prank(curatorOne);
        vault.requestExit(POST_ID);

        vm.prank(curatorOne);
        vm.expectRevert(CurationVault.WithdrawalNotReady.selector);
        vault.finalizeExit(POST_ID);

        vm.warp(block.timestamp + 1 hours);
        uint256 balanceBefore = token.balanceOf(curatorOne);
        vm.prank(curatorOne);
        vault.finalizeExit(POST_ID);
        assertEq(token.balanceOf(curatorOne), balanceBefore + 100 * USDC);
    }

    function test_SettlementBindingRejectsMutationAndPurchaseReplay() public {
        bytes32 purchaseId = keccak256("purchase-bound");
        uint256 value = 10 * USDC;
        RevenueRouter.Authorization memory auth = _authorization(
            POST_ID,
            PAYWALL_KEY,
            purchaseId,
            creator,
            value
        );

        vm.prank(facilitator);
        vm.expectRevert(RevenueRouter.InvalidSettlementNonce.selector);
        router.settle(
            keccak256("different-post"),
            PAYWALL_KEY,
            purchaseId,
            creator,
            auth
        );

        vm.prank(facilitator);
        router.settle(POST_ID, PAYWALL_KEY, purchaseId, creator, auth);

        vm.prank(facilitator);
        vm.expectRevert(RevenueRouter.PurchaseAlreadySettled.selector);
        router.settle(POST_ID, PAYWALL_KEY, purchaseId, creator, auth);
    }

    function test_RegisteredCreatorCannotBeSubstituted() public {
        _stake(curatorOne, creator, 100 * USDC, keccak256("registration-5"));

        address attacker = makeAddr("attacker");
        bytes32 purchaseId = keccak256("purchase-wrong-creator");
        RevenueRouter.Authorization memory auth = _authorization(
            POST_ID,
            PAYWALL_KEY,
            purchaseId,
            attacker,
            10 * USDC
        );

        vm.prank(facilitator);
        vm.expectRevert(RevenueRouter.CreatorMismatch.selector);
        router.settle(POST_ID, PAYWALL_KEY, purchaseId, attacker, auth);
    }

    function test_PausedVaultStillAllowsImmediateEmergencyPrincipalExit() public {
        _stake(curatorOne, creator, 100 * USDC, keccak256("registration-6"));

        vm.prank(owner);
        vault.pause();

        uint256 balanceBefore = token.balanceOf(curatorOne);
        vm.prank(curatorOne);
        vault.emergencyExit(POST_ID);
        assertEq(token.balanceOf(curatorOne), balanceBefore + 100 * USDC);
    }

    function test_AllActiveStakeExitedRestoresNinetySevenThreeSplit() public {
        _stake(curatorOne, creator, 100 * USDC, keccak256("registration-7"));

        vm.prank(curatorOne);
        vault.requestExit(POST_ID);
        assertFalse(vault.hasActiveStake(POST_ID));

        uint256 creatorBefore = token.balanceOf(creator);
        uint256 treasuryBefore = token.balanceOf(treasury);
        _settle(POST_ID, PAYWALL_KEY, keccak256("purchase-no-active"), creator, 10 * USDC);

        assertEq(token.balanceOf(creator) - creatorBefore, 9_700_000);
        assertEq(token.balanceOf(treasury) - treasuryBefore, 300_000);
    }

    function test_EveryStakeNeedsAuthorizationAndTopUpIsRejected() public {
        _stake(curatorOne, creator, 100 * USDC, keccak256("registration-8"));

        uint256 deadline = block.timestamp + 1 hours;
        bytes32 invalidNonce = keccak256("invalid-second-stake");
        bytes32 invalidDigest = vault.stakeDigest(
            POST_ID,
            creator,
            curatorTwo,
            100 * USDC,
            deadline,
            invalidNonce
        );
        bytes memory invalidSignature = _sign(PAYER_KEY, invalidDigest);

        vm.prank(curatorTwo);
        vm.expectRevert(CurationVault.InvalidStakeSignature.selector);
        vault.stake(
            POST_ID,
            creator,
            100 * USDC,
            deadline,
            invalidNonce,
            invalidSignature
        );

        bytes32 topUpNonce = keccak256("top-up");
        bytes32 topUpDigest = vault.stakeDigest(
            POST_ID,
            creator,
            curatorOne,
            1 * USDC,
            deadline,
            topUpNonce
        );
        bytes memory topUpSignature = _sign(REGISTRATION_SIGNER_KEY, topUpDigest);

        vm.prank(curatorOne);
        vm.expectRevert(CurationVault.PositionAlreadyExists.selector);
        vault.stake(
            POST_ID,
            creator,
            1 * USDC,
            deadline,
            topUpNonce,
            topUpSignature
        );
        assertFalse(vault.usedStakeAuthorizationNonces(topUpNonce));
    }

    function test_CreatorCanStakeWithValidAuthorization() public {
        uint256 amount = 100 * USDC;
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 nonce = keccak256("creator-stake");
        bytes32 digest = vault.stakeDigest(
            POST_ID,
            creator,
            creator,
            amount,
            deadline,
            nonce
        );
        bytes memory signature = _sign(REGISTRATION_SIGNER_KEY, digest);

        token.mint(creator, amount);
        vm.prank(creator);
        token.approve(address(vault), amount);

        vm.prank(creator);
        vault.stake(POST_ID, creator, amount, deadline, nonce, signature);

        (
            uint256 principal,
            uint256 weight,
            ,
            ,
            uint64 sequence,
            ,
            CurationVault.PositionState state
        ) = vault.positions(POST_ID, creator);
        assertEq(principal, amount);
        assertEq(weight, 200 * USDC);
        assertEq(sequence, 1);
        assertEq(uint256(state), uint256(CurationVault.PositionState.ACTIVE));
    }

    function test_UnauthorizedFacilitatorAndPauseCannotConsumeAuthorization() public {
        bytes32 purchaseId = keccak256("purchase-paused");
        RevenueRouter.Authorization memory auth = _authorization(
            POST_ID,
            PAYWALL_KEY,
            purchaseId,
            creator,
            10 * USDC
        );

        vm.expectRevert(RevenueRouter.NotFacilitator.selector);
        router.settle(POST_ID, PAYWALL_KEY, purchaseId, creator, auth);

        vm.prank(owner);
        router.pause();
        vm.prank(facilitator);
        vm.expectRevert();
        router.settle(POST_ID, PAYWALL_KEY, purchaseId, creator, auth);

        assertFalse(router.usedPurchaseIds(purchaseId));
        assertFalse(token.authorizationState(payer, auth.nonce));

        vm.prank(owner);
        router.unpause();
        vm.prank(facilitator);
        router.settle(POST_ID, PAYWALL_KEY, purchaseId, creator, auth);
        assertTrue(router.usedPurchaseIds(purchaseId));
    }

    function test_VaultOwnerCanNeverRecoverStakingToken() public {
        vm.prank(owner);
        vm.expectRevert(CurationVault.StakingTokenRecoveryForbidden.selector);
        vault.recoverForeignToken(token, owner, 1);
    }

    function testFuzz_UnregisteredSettlementAlwaysConservesValue(uint96 rawValue) public {
        uint256 value = bound(uint256(rawValue), 1, 1_000_000 * USDC);
        bytes32 purchaseId = keccak256(abi.encode("fuzz-purchase", value));

        uint256 payerBefore = token.balanceOf(payer);
        uint256 creatorBefore = token.balanceOf(creator);
        uint256 treasuryBefore = token.balanceOf(treasury);

        _settle(POST_ID, PAYWALL_KEY, purchaseId, creator, value);

        assertEq(payerBefore - token.balanceOf(payer), value);
        assertEq(
            token.balanceOf(creator) - creatorBefore +
                token.balanceOf(treasury) -
                treasuryBefore,
            value
        );
        assertEq(token.balanceOf(address(router)), 0);
    }

    function testFuzz_CuratedSettlementAlwaysConservesValue(uint96 rawValue) public {
        uint256 value = bound(uint256(rawValue), 1, 1_000_000 * USDC);
        _stake(curatorOne, creator, 100 * USDC, keccak256(abi.encode("fuzz-stake", value)));

        uint256 payerBefore = token.balanceOf(payer);
        uint256 creatorBefore = token.balanceOf(creator);
        uint256 treasuryBefore = token.balanceOf(treasury);
        uint256 vaultBefore = token.balanceOf(address(vault));

        _settle(
            POST_ID,
            PAYWALL_KEY,
            keccak256(abi.encode("fuzz-curated-purchase", value)),
            creator,
            value
        );

        assertEq(payerBefore - token.balanceOf(payer), value);
        assertEq(
            token.balanceOf(creator) - creatorBefore +
                token.balanceOf(treasury) -
                treasuryBefore +
                token.balanceOf(address(vault)) -
                vaultBefore,
            value
        );
        assertEq(token.balanceOf(address(router)), 0);
    }

    function testFuzz_PriorityNeverIncreases(uint64 rawSequence) public view {
        uint64 sequence = uint64(bound(uint256(rawSequence), 1, type(uint64).max - 1));
        uint256 current = vault.priorityBps(sequence);
        uint256 next = vault.priorityBps(sequence + 1);
        assertGe(current, next);
        assertGe(next, vault.BPS());
    }

    function _stake(
        address curator,
        address postCreator,
        uint256 amount,
        bytes32 nonce
    ) private {
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = vault.stakeDigest(
            POST_ID,
            postCreator,
            curator,
            amount,
            deadline,
            nonce
        );
        bytes memory signature = _sign(REGISTRATION_SIGNER_KEY, digest);

        vm.prank(curator);
        vault.stake(
            POST_ID,
            postCreator,
            amount,
            deadline,
            nonce,
            signature
        );
    }

    function _stakeAuthorization(
        address curator,
        address postCreator,
        uint256 amount,
        bytes32 nonce
    ) private view returns (uint256 deadline, bytes memory signature) {
        deadline = block.timestamp + 1 hours;
        bytes32 digest = vault.stakeDigest(
            POST_ID,
            postCreator,
            curator,
            amount,
            deadline,
            nonce
        );
        signature = _sign(REGISTRATION_SIGNER_KEY, digest);
    }

    function _permitSignature(
        uint256 privateKey,
        address permitOwner,
        uint256 amount,
        uint256 deadline
    ) private view returns (uint8 v, bytes32 r, bytes32 s) {
        bytes32 digest = token.permitDigest(
            permitOwner,
            address(vault),
            amount,
            deadline
        );
        return vm.sign(privateKey, digest);
    }

    function _settle(
        bytes32 postId,
        bytes32 paywallKey,
        bytes32 purchaseId,
        address postCreator,
        uint256 value
    ) private {
        RevenueRouter.Authorization memory auth = _authorization(
            postId,
            paywallKey,
            purchaseId,
            postCreator,
            value
        );
        vm.prank(facilitator);
        router.settle(postId, paywallKey, purchaseId, postCreator, auth);
    }

    function _authorization(
        bytes32 postId,
        bytes32 paywallKey,
        bytes32 purchaseId,
        address postCreator,
        uint256 value
    ) private view returns (RevenueRouter.Authorization memory auth) {
        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 5 minutes;
        bytes32 nonce = router.settlementNonce(
            postId,
            paywallKey,
            purchaseId,
            postCreator,
            payer,
            value,
            validAfter,
            validBefore
        );
        bytes32 digest = token.authorizationDigest(
            payer,
            address(router),
            value,
            validAfter,
            validBefore,
            nonce
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PAYER_KEY, digest);
        auth = RevenueRouter.Authorization({
            from: payer,
            value: value,
            validAfter: validAfter,
            validBefore: validBefore,
            nonce: nonce,
            v: v,
            r: r,
            s: s
        });
    }

    function _sign(uint256 privateKey, bytes32 digest) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }
}
