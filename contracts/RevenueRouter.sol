// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

interface IERC3009 {
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}

interface ICurationVault {
    function creatorOf(bytes32 postId) external view returns (address);
    function hasActiveStake(bytes32 postId) external view returns (bool);
    function notifyRevenue(bytes32 postId, uint256 amount) external;
}

/// @title RevenueRouter
/// @notice UUPS-upgradeable x402 settlement router for Boutlet paywall revenue.
/// @dev Before active curation the split is creator 97% / treasury 3%.
///      With active curation it is creator 90% / curators 7% / treasury 3%.
///      Deploy behind RevenueRouterProxy and initialize in the proxy constructor.
contract RevenueRouter is
    Ownable2StepUpgradeable,
    PausableUpgradeable,
    ReentrancyGuard,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant CREATOR_BPS_WITH_CURATION = 9_000;
    uint256 public constant CURATOR_BPS = 700;
    uint256 public constant CREATOR_BPS_WITHOUT_CURATION = 9_700;

    bytes32 public constant SETTLEMENT_NONCE_TYPEHASH = keccak256(
        "BoutletSettlement(uint256 chainId,address router,address token,bytes32 postId,bytes32 paywallKey,bytes32 purchaseId,address creator,address payer,uint256 value,uint256 validAfter,uint256 validBefore)"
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

    IERC20 public immutable usdc;
    ICurationVault public immutable vault;

    /// @custom:storage-location erc7201:boutlet.storage.RevenueRouter
    struct RevenueRouterStorage {
        address treasury;
        address pendingTreasury;
        mapping(address facilitator => bool allowed) facilitators;
        mapping(bytes32 purchaseId => bool used) usedPurchaseIds;
    }

    // keccak256(abi.encode(uint256(keccak256("boutlet.storage.RevenueRouter")) - 1))
    // & ~bytes32(uint256(0xff))
    bytes32 private constant REVENUE_ROUTER_STORAGE_LOCATION =
        0x5491dde253465125986661b37357c79112e57705159332551103d2a31ca6f800;

    event Settled(
        bytes32 indexed postId,
        bytes32 indexed paywallKey,
        address indexed payer,
        bytes32 purchaseId,
        address creator,
        uint256 value,
        uint256 creatorAmount,
        uint256 curatorAmount,
        uint256 treasuryAmount,
        bool curationActive
    );
    event FacilitatorSet(address indexed facilitator, bool allowed);
    event TreasuryTransferStarted(
        address indexed currentTreasury,
        address indexed pendingTreasury
    );
    event TreasuryTransferred(
        address indexed previousTreasury,
        address indexed newTreasury
    );
    event TokenRecovered(address indexed token, uint256 amount);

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
    error InvalidUpgradeConfiguration();

    modifier onlyFacilitator() {
        if (!_getRevenueRouterStorage().facilitators[msg.sender]) {
            revert NotFacilitator();
        }
        _;
    }

    /// @dev USDC and vault are immutable implementation configuration. Every
    ///      future implementation must be deployed with the same values.
    /// @custom:oz-upgrades-unsafe-allow constructor state-variable-immutable
    constructor(IERC20 usdc_, ICurationVault vault_) {
        if (address(usdc_) == address(0) || address(vault_) == address(0)) {
            revert ZeroAddress();
        }
        if (address(usdc_).code.length == 0 || address(vault_).code.length == 0) {
            revert InvalidContract();
        }

        usdc = usdc_;
        vault = vault_;
        _disableInitializers();
    }

    /// @notice Initializes proxy storage. Must be invoked atomically as the
    ///         RevenueRouterProxy constructor's initialization calldata.
    function initialize(address treasury_, address initialOwner_) external initializer {
        if (treasury_ == address(0) || initialOwner_ == address(0)) {
            revert ZeroAddress();
        }

        __Ownable_init(initialOwner_);
        __Ownable2Step_init();
        __Pausable_init();

        _getRevenueRouterStorage().treasury = treasury_;
    }

    // ---------------------------------------------------------------------
    // Governance
    // ---------------------------------------------------------------------

    function setFacilitator(address facilitator, bool allowed) external onlyOwner {
        if (facilitator == address(0)) revert ZeroAddress();
        _getRevenueRouterStorage().facilitators[facilitator] = allowed;
        emit FacilitatorSet(facilitator, allowed);
    }

    function beginTreasuryTransfer(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        RevenueRouterStorage storage $ = _getRevenueRouterStorage();
        $.pendingTreasury = newTreasury;
        emit TreasuryTransferStarted($.treasury, newTreasury);
    }

    function acceptTreasury() external {
        RevenueRouterStorage storage $ = _getRevenueRouterStorage();
        if (msg.sender != $.pendingTreasury) revert NotPendingTreasury();
        address previousTreasury = $.treasury;
        $.treasury = msg.sender;
        $.pendingTreasury = address(0);
        emit TreasuryTransferred(previousTreasury, msg.sender);
    }

    function treasury() public view returns (address) {
        return _getRevenueRouterStorage().treasury;
    }

    function pendingTreasury() public view returns (address) {
        return _getRevenueRouterStorage().pendingTreasury;
    }

    function facilitators(address facilitator) public view returns (bool) {
        return _getRevenueRouterStorage().facilitators[facilitator];
    }

    function usedPurchaseIds(bytes32 purchaseId) public view returns (bool) {
        return _getRevenueRouterStorage().usedPurchaseIds[purchaseId];
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Sends tokens accidentally transferred to this stateless router to treasury.
    function recoverToken(IERC20 token, uint256 amount) external onlyOwner nonReentrant {
        if (address(token) == address(0)) revert ZeroAddress();
        token.safeTransfer(treasury(), amount);
        emit TokenRecovered(address(token), amount);
    }

    /// @dev Only the proxy owner can upgrade. Immutable configuration is checked
    ///      before ERC-1967 changes the implementation, preventing an upgrade to
    ///      a Router wired to a different token or vault.
    function _authorizeUpgrade(address newImplementation) internal view override onlyOwner {
        if (newImplementation.code.length == 0) {
            revert InvalidUpgradeConfiguration();
        }

        try RevenueRouter(newImplementation).usdc() returns (IERC20 newUsdc) {
            if (address(newUsdc) != address(usdc)) {
                revert InvalidUpgradeConfiguration();
            }
        } catch {
            revert InvalidUpgradeConfiguration();
        }

        try RevenueRouter(newImplementation).vault() returns (ICurationVault newVault) {
            if (address(newVault) != address(vault)) {
                revert InvalidUpgradeConfiguration();
            }
        } catch {
            revert InvalidUpgradeConfiguration();
        }
    }

    // ---------------------------------------------------------------------
    // Settlement
    // ---------------------------------------------------------------------

    /// @notice Computes the nonce that the payer must sign in EIP-3009 authorization.
    /// @dev Binding all settlement fields prevents a facilitator from reassigning a
    ///      signed payment to another post, purchase, or creator.
    function settlementNonce(
        bytes32 postId,
        bytes32 paywallKey,
        bytes32 purchaseId,
        address creator,
        address payer,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore
    ) public view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    SETTLEMENT_NONCE_TYPEHASH,
                    block.chainid,
                    address(this),
                    address(usdc),
                    postId,
                    paywallKey,
                    purchaseId,
                    creator,
                    payer,
                    value,
                    validAfter,
                    validBefore
                )
            );
    }

    function settle(
        bytes32 postId,
        bytes32 paywallKey,
        bytes32 purchaseId,
        address creator,
        Authorization calldata auth
    ) external onlyFacilitator whenNotPaused nonReentrant {
        if (
            postId == bytes32(0) ||
            paywallKey == bytes32(0) ||
            purchaseId == bytes32(0)
        ) revert InvalidId();
        if (creator == address(0) || auth.from == address(0)) revert ZeroAddress();
        if (auth.value == 0) revert ZeroValue();
        if (block.timestamp <= auth.validAfter) revert AuthorizationNotYetValid();
        if (block.timestamp >= auth.validBefore) revert AuthorizationExpired();
        RevenueRouterStorage storage $ = _getRevenueRouterStorage();
        if ($.usedPurchaseIds[purchaseId]) revert PurchaseAlreadySettled();

        bytes32 expectedNonce = settlementNonce(
            postId,
            paywallKey,
            purchaseId,
            creator,
            auth.from,
            auth.value,
            auth.validAfter,
            auth.validBefore
        );
        if (auth.nonce != expectedNonce) revert InvalidSettlementNonce();

        address registeredCreator = vault.creatorOf(postId);
        if (registeredCreator != address(0) && registeredCreator != creator) {
            revert CreatorMismatch();
        }

        bool curationActive =
            registeredCreator != address(0) && vault.hasActiveStake(postId);

        // Effects before interactions. A revert from USDC or a transfer rolls this back.
        $.usedPurchaseIds[purchaseId] = true;

        IERC3009(address(usdc)).receiveWithAuthorization(
            auth.from,
            address(this),
            auth.value,
            auth.validAfter,
            auth.validBefore,
            auth.nonce,
            auth.v,
            auth.r,
            auth.s
        );

        uint256 curatorAmount = curationActive
            ? Math.mulDiv(auth.value, CURATOR_BPS, BPS)
            : 0;
        uint256 creatorAmount = Math.mulDiv(
            auth.value,
            curationActive
                ? CREATOR_BPS_WITH_CURATION
                : CREATOR_BPS_WITHOUT_CURATION,
            BPS
        );
        uint256 treasuryAmount = auth.value - creatorAmount - curatorAmount;

        usdc.safeTransfer(creator, creatorAmount);

        if (curatorAmount != 0) {
            usdc.forceApprove(address(vault), curatorAmount);
            vault.notifyRevenue(postId, curatorAmount);
            usdc.forceApprove(address(vault), 0);
        }

        usdc.safeTransfer($.treasury, treasuryAmount);

        emit Settled(
            postId,
            paywallKey,
            auth.from,
            purchaseId,
            creator,
            auth.value,
            creatorAmount,
            curatorAmount,
            treasuryAmount,
            curationActive
        );
    }

    function _getRevenueRouterStorage()
        private
        pure
        returns (RevenueRouterStorage storage $)
    {
        assembly {
            $.slot := REVENUE_ROUTER_STORAGE_LOCATION
        }
    }
}
