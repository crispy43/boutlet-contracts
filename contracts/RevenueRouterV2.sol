// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

interface IERC3009V2 {
    function receiveWithAuthorization(address from, address to, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce, uint8 v, bytes32 r, bytes32 s) external;
}

interface ICurationVaultV3 {
    function creatorOf(bytes32 postId) external view returns (address);
    function hasActiveStake(bytes32 postId) external view returns (bool);
    function consumeCheckoutId(bytes32 checkoutId) external;
    function notifyRevenue(bytes32 postId, address creator, uint256 amount) external;
}

/// @notice One payment-asset x402 rail. Multiple rails share a V3 vault checkout registry.
/// @dev Deploy each implementation behind RevenueRouterProxy and initialize atomically.
contract RevenueRouterV2 is Ownable2StepUpgradeable, PausableUpgradeable, ReentrancyGuard, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    uint256 public constant VERSION = 2;
    uint256 public constant REVENUE_POLICY = 2;
    uint256 public constant BPS = 10_000;
    uint256 public constant CREATOR_BPS = 9_000;
    uint256 public constant CURATOR_BPS = 700;
    uint256 public constant SERVICE_EXTENSION_VERSION = 1;
    bytes32 public constant SERVICE_RELEASE_TAG = keccak256("BOUTLET_SERVICE_FINAL_RELEASE_V1");
    bytes32 public constant SETTLEMENT_NONCE_TYPEHASH = keccak256(
        "BoutletSettlementV2(uint256 chainId,address router,address token,bytes32 postId,bytes32 paywallKey,bytes32 purchaseId,bytes32 checkoutId,address creator,address payer,uint256 value,uint256 validAfter,uint256 validBefore)"
    );

    struct Authorization {
        address from;
        uint256 value;
        uint256 validAfter;
        uint256 validBefore;
        bytes32 nonce;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    struct SettlementInput {
        bytes32 postId;
        bytes32 paywallKey;
        bytes32 purchaseId;
        bytes32 checkoutId;
        address creator;
        uint256 creatorAmount;
        uint256 curatorAmount;
        uint256 treasuryAmount;
        bool curationActive;
    }

    struct ServiceSettlement {
        bytes32 orderId;
        bytes32 sliceId;
        bytes32 operationId;
        bytes32 anchorPostId;
        bytes32 termsHash;
        address seller;
        address treasury;
        uint256 amount;
    }

    /// @custom:storage-location erc7201:boutlet.storage.ServiceRevenueV1
    struct ServiceRevenueStorage {
        mapping(address escrow => bool allowed) escrows;
        mapping(address escrow => mapping(bytes32 operationId => bool used)) usedOperations;
        bool paused;
    }

    bytes32 private constant SERVICE_REVENUE_STORAGE_LOCATION =
        0x0602d6cd698561a1918cc2880f67289d1a795a9c39ee57525cf79f2ab1511400;

    IERC20 public immutable token;
    ICurationVaultV3 public immutable vault;

    /// @custom:storage-location erc7201:boutlet.storage.RevenueRouterV2
    struct RevenueRouterV2Storage {
        address treasury;
        address pendingTreasury;
        mapping(address facilitator => bool allowed) facilitators;
        mapping(bytes32 purchaseId => bool used) usedPurchaseIds;
    }

    // keccak256(abi.encode(uint256(keccak256("boutlet.storage.RevenueRouterV2")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant REVENUE_ROUTER_V2_STORAGE_LOCATION =
        0x6ba0b6b295c28d2b9ad1c1a2213fe98f66f29ab9a8ec5258739605c5f9ab0c00;

    event Settled(bytes32 indexed postId, bytes32 indexed paywallKey, address indexed payer, bytes32 purchaseId, bytes32 checkoutId, address token, address creator, uint256 value, uint256 creatorAmount, uint256 curatorAmount, uint256 treasuryAmount, bool curationActive);
    event FacilitatorSet(address indexed facilitator, bool allowed);
    event TreasuryTransferStarted(address indexed currentTreasury, address indexed pendingTreasury);
    event TreasuryTransferred(address indexed previousTreasury, address indexed newTreasury);
    event TokenRecovered(address indexed token, uint256 amount);
    event ServiceEscrowSet(address indexed escrow, bool allowed);
    event ServiceReleasePauseSet(bool paused);
    event EscrowSettled(address indexed escrow, bytes32 indexed orderId, bytes32 indexed operationId, bytes32 sliceId, bytes32 anchorPostId, bytes32 termsHash, address seller, address treasury, uint256 amount, uint256 creatorAmount, uint256 curatorAmount, uint256 treasuryAmount);

    error ZeroAddress();
    error InvalidContract();
    error InvalidId();
    error NotFacilitator();
    error NotPendingTreasury();
    error ZeroValue();
    error AuthorizationNotYetValid();
    error AuthorizationExpired();
    error InvalidSettlementNonce();
    error PurchaseAlreadySettled();
    error CreatorMismatch();
    error InexactTransfer();
    error InvalidUpgradeConfiguration();
    error NotServiceEscrow();
    error ServiceReleasePaused();
    error ServiceOperationAlreadySettled();

    modifier onlyFacilitator() {
        if (!_getStorage().facilitators[msg.sender]) revert NotFacilitator();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor state-variable-immutable
    constructor(IERC20 token_, ICurationVaultV3 vault_) {
        if (address(token_) == address(0) || address(vault_) == address(0)) revert ZeroAddress();
        if (address(token_).code.length == 0 || address(vault_).code.length == 0) revert InvalidContract();
        token = token_;
        vault = vault_;
        _disableInitializers();
    }

    function initialize(address treasury_, address initialOwner_) external initializer {
        if (treasury_ == address(0) || initialOwner_ == address(0)) revert ZeroAddress();
        __Ownable_init(initialOwner_);
        __Ownable2Step_init();
        __Pausable_init();
        _getStorage().treasury = treasury_;
    }

    function setFacilitator(address facilitator, bool allowed) external onlyOwner {
        if (facilitator == address(0)) revert ZeroAddress();
        _getStorage().facilitators[facilitator] = allowed;
        emit FacilitatorSet(facilitator, allowed);
    }

    function beginTreasuryTransfer(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        RevenueRouterV2Storage storage $ = _getStorage();
        $.pendingTreasury = newTreasury;
        emit TreasuryTransferStarted($.treasury, newTreasury);
    }

    function acceptTreasury() external {
        RevenueRouterV2Storage storage $ = _getStorage();
        if (msg.sender != $.pendingTreasury) revert NotPendingTreasury();
        address previous = $.treasury;
        $.treasury = msg.sender;
        $.pendingTreasury = address(0);
        emit TreasuryTransferred(previous, msg.sender);
    }

    function treasury() public view returns (address) { return _getStorage().treasury; }
    function pendingTreasury() public view returns (address) { return _getStorage().pendingTreasury; }
    function facilitators(address facilitator) public view returns (bool) { return _getStorage().facilitators[facilitator]; }
    function usedPurchaseIds(bytes32 purchaseId) public view returns (bool) { return _getStorage().usedPurchaseIds[purchaseId]; }
    function pause() external onlyOwner { _pause(); }
    function unpause() external onlyOwner { _unpause(); }

    function setServiceEscrow(address escrow, bool allowed) external onlyOwner {
        if (escrow == address(0)) revert ZeroAddress();
        if (allowed && escrow.code.length == 0) revert InvalidContract();
        _getServiceStorage().escrows[escrow] = allowed;
        emit ServiceEscrowSet(escrow, allowed);
    }

    function setServiceReleasePaused(bool paused_) external onlyOwner {
        _getServiceStorage().paused = paused_;
        emit ServiceReleasePauseSet(paused_);
    }

    function serviceEscrows(address escrow) external view returns (bool) { return _getServiceStorage().escrows[escrow]; }
    function serviceReleasePaused() external view returns (bool) { return _getServiceStorage().paused; }
    function usedServiceOperations(address escrow, bytes32 operationId) external view returns (bool) { return _getServiceStorage().usedOperations[escrow][operationId]; }

    /// @notice Only a trusted escrow may release its own custody balance. No buyer authorization is consumed here.
    function settleEscrow(ServiceSettlement calldata input) external whenNotPaused nonReentrant {
        ServiceRevenueStorage storage $ = _getServiceStorage();
        if (!$.escrows[msg.sender]) revert NotServiceEscrow();
        if ($.paused) revert ServiceReleasePaused();
        if (input.orderId == 0 || input.sliceId == 0 || input.operationId == 0 || input.anchorPostId == 0 || input.termsHash == 0) revert InvalidId();
        if (input.seller == address(0) || input.treasury == address(0)) revert ZeroAddress();
        if (input.amount == 0) revert ZeroValue();
        if ($.usedOperations[msg.sender][input.operationId]) revert ServiceOperationAlreadySettled();
        address registeredCreator = vault.creatorOf(input.anchorPostId);
        if (registeredCreator != address(0) && registeredCreator != input.seller) revert CreatorMismatch();
        $.usedOperations[msg.sender][input.operationId] = true;
        // A slice can have only one final release, even if a caller changes operationId.
        vault.consumeCheckoutId(keccak256(abi.encode(SERVICE_RELEASE_TAG, block.chainid, msg.sender, input.orderId, input.sliceId)));
        uint256 routerBefore = token.balanceOf(address(this));
        uint256 escrowBefore = token.balanceOf(msg.sender);
        token.safeTransferFrom(msg.sender, address(this), input.amount);
        if (token.balanceOf(address(this)) - routerBefore != input.amount || escrowBefore - token.balanceOf(msg.sender) != input.amount) revert InexactTransfer();
        (uint256 creatorAmount, uint256 curatorAmount, uint256 treasuryAmount) =
            _distribute(input.anchorPostId, input.seller, input.treasury, input.amount);
        _emitEscrowSettled(input, creatorAmount, curatorAmount, treasuryAmount);
    }

    function _emitEscrowSettled(ServiceSettlement calldata input, uint256 creatorAmount, uint256 curatorAmount, uint256 treasuryAmount) private {
        emit EscrowSettled(msg.sender, input.orderId, input.operationId, input.sliceId, input.anchorPostId, input.termsHash, input.seller, input.treasury, input.amount, creatorAmount, curatorAmount, treasuryAmount);
    }

    function recoverToken(IERC20 foreignToken, uint256 amount) external onlyOwner nonReentrant {
        if (address(foreignToken) == address(0)) revert ZeroAddress();
        foreignToken.safeTransfer(treasury(), amount);
        emit TokenRecovered(address(foreignToken), amount);
    }

    function _authorizeUpgrade(address newImplementation) internal view override onlyOwner {
        if (newImplementation.code.length == 0) revert InvalidUpgradeConfiguration();
        try RevenueRouterV2(newImplementation).REVENUE_POLICY() returns (uint256 policy) {
            if (policy != REVENUE_POLICY) revert InvalidUpgradeConfiguration();
        } catch { revert InvalidUpgradeConfiguration(); }
        try RevenueRouterV2(newImplementation).token() returns (IERC20 newToken) {
            if (address(newToken) != address(token)) revert InvalidUpgradeConfiguration();
        } catch { revert InvalidUpgradeConfiguration(); }
        try RevenueRouterV2(newImplementation).vault() returns (ICurationVaultV3 newVault) {
            if (address(newVault) != address(vault)) revert InvalidUpgradeConfiguration();
        } catch { revert InvalidUpgradeConfiguration(); }
    }

    function settlementNonce(bytes32 postId, bytes32 paywallKey, bytes32 purchaseId, bytes32 checkoutId, address creator, address payer, uint256 value, uint256 validAfter, uint256 validBefore) public view returns (bytes32) {
        return keccak256(abi.encode(
            SETTLEMENT_NONCE_TYPEHASH,
            block.chainid,
            address(this),
            address(token),
            postId,
            paywallKey,
            purchaseId,
            checkoutId,
            creator,
            payer,
            value,
            validAfter,
            validBefore
        ));
    }

    function settle(bytes32 postId, bytes32 paywallKey, bytes32 purchaseId, bytes32 checkoutId, address creator, Authorization calldata auth) external onlyFacilitator whenNotPaused nonReentrant {
        SettlementInput memory input = SettlementInput(postId, paywallKey, purchaseId, checkoutId, creator, 0, 0, 0, false);
        _settle(input, auth);
    }

    function _settle(SettlementInput memory input, Authorization calldata auth) private {
        if (input.postId == bytes32(0) || input.paywallKey == bytes32(0) || input.purchaseId == bytes32(0) || input.checkoutId == bytes32(0)) revert InvalidId();
        if (input.creator == address(0) || auth.from == address(0)) revert ZeroAddress();
        if (auth.value == 0) revert ZeroValue();
        if (block.timestamp <= auth.validAfter) revert AuthorizationNotYetValid();
        if (block.timestamp >= auth.validBefore) revert AuthorizationExpired();
        RevenueRouterV2Storage storage $ = _getStorage();
        if ($.usedPurchaseIds[input.purchaseId]) revert PurchaseAlreadySettled();
        if (auth.nonce != settlementNonce(input.postId, input.paywallKey, input.purchaseId, input.checkoutId, input.creator, auth.from, auth.value, auth.validAfter, auth.validBefore)) revert InvalidSettlementNonce();

        address registeredCreator = vault.creatorOf(input.postId);
        if (registeredCreator != address(0) && registeredCreator != input.creator) revert CreatorMismatch();
        input.curationActive = registeredCreator != address(0) && vault.hasActiveStake(input.postId);
        $.usedPurchaseIds[input.purchaseId] = true;
        vault.consumeCheckoutId(input.checkoutId);

        uint256 beforeBalance = token.balanceOf(address(this));
        uint256 payerBefore = token.balanceOf(auth.from);
        IERC3009V2(address(token)).receiveWithAuthorization(auth.from, address(this), auth.value, auth.validAfter, auth.validBefore, auth.nonce, auth.v, auth.r, auth.s);
        if (token.balanceOf(address(this)) - beforeBalance != auth.value || payerBefore - token.balanceOf(auth.from) != auth.value) revert InexactTransfer();

        (input.creatorAmount, input.curatorAmount, input.treasuryAmount) = _distribute(input.postId, input.creator, $.treasury, auth.value);
        _emitSettled(input, auth);
    }

    function _distribute(bytes32 postId, address creator, address treasury_, uint256 value) private returns (uint256 creatorAmount, uint256 curatorAmount, uint256 treasuryAmount) {
        curatorAmount = Math.mulDiv(value, CURATOR_BPS, BPS);
        creatorAmount = Math.mulDiv(value, CREATOR_BPS, BPS);
        treasuryAmount = value - creatorAmount - curatorAmount;
        if (creatorAmount != 0) _sendExact(creator, creatorAmount);
        if (curatorAmount != 0) token.forceApprove(address(vault), curatorAmount);
        vault.notifyRevenue(postId, creator, curatorAmount);
        if (curatorAmount != 0) token.forceApprove(address(vault), 0);
        if (treasuryAmount != 0) _sendExact(treasury_, treasuryAmount);
    }

    function _emitSettled(SettlementInput memory input, Authorization calldata auth) private {
        emit Settled(input.postId, input.paywallKey, auth.from, input.purchaseId, input.checkoutId, address(token), input.creator, auth.value, input.creatorAmount, input.curatorAmount, input.treasuryAmount, input.curationActive);

    }

    function _sendExact(address to, uint256 amount) private {
        uint256 beforeBalance = token.balanceOf(to);
        uint256 routerBefore = token.balanceOf(address(this));
        token.safeTransfer(to, amount);
        if (token.balanceOf(to) - beforeBalance != amount || routerBefore - token.balanceOf(address(this)) != amount) revert InexactTransfer();
    }

    function _getStorage() private pure returns (RevenueRouterV2Storage storage $) {
        assembly { $.slot := REVENUE_ROUTER_V2_STORAGE_LOCATION }
    }

    function _getServiceStorage() private pure returns (ServiceRevenueStorage storage $) {
        assembly { $.slot := SERVICE_REVENUE_STORAGE_LOCATION }
    }
}
