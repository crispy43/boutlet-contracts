// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {RevenueRouterV2, IERC3009V2} from "./RevenueRouterV2.sol";

/// @notice Service PER_RUN custody: one immutable order/slice, full refund OR one atomic 90/7/3 payout.
/// @dev Result durability, provider quality and refund eligibility are attested by trusted platform roles.
///      No permissionless pre-issued payout vouchers. Do not activate until coordinator/hold relay is healthy.
contract ServiceEscrow is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;
    uint256 public constant VERSION = 1;
    uint32 public constant DEFAULT_REFUND_WINDOW = 7 days;
    uint64 public constant SAFETY_DELAY = 1 hours;
    uint64 public constant PREPARE_DELAY = 1 hours;
    uint8 public constant DEPOSITOR = 1;
    uint8 public constant RESULT_RECORDER = 2;
    uint8 public constant SETTLER = 4;
    uint8 public constant REFUNDER = 8;
    uint8 public constant GUARDIAN = 16;
    bytes32 public constant DEPOSIT_TAG = keccak256("BOUTLET_SERVICE_DEPOSIT_V1");
    bytes32 public constant ECONOMIC_TAG = keccak256("BOUTLET_SERVICE_ECONOMIC_V1");
    bytes32 public constant PHASE_TAG = keccak256("BOUTLET_SERVICE_PHASE_V1");

    enum Status { NONE, FUNDED, RELEASED, REFUNDED }
    enum OperationStatus { NONE, PREPARED, EXECUTED, CANCELLED }
    enum OperationKind { NONE, PAYOUT, REFUND }
    struct DepositTerms {
        bytes32 orderId;
        bytes32 sliceId;
        bytes32 termsHash;
        bytes32 anchorPostId;
        address payer;
        address seller;
        address treasury;
        uint256 amount;
        uint32 refundWindowSeconds;
    }
    struct Authorization {
        uint256 validAfter;
        uint256 validBefore;
        bytes32 nonce;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }
    struct Order {
        DepositTerms terms;
        Status status;
        bool held;
        uint64 stateNonce;
        uint64 resultReadyAt;
        uint64 refundUntil;
        uint64 releaseEligibleAt;
        bytes32 resultHash;
        bytes32 preparedOperationId;
    }
    struct Operation {
        bytes32 economicHash;
        OperationStatus status;
        uint64 preparedAt;
        uint64 validUntil;
    }
    IERC20 public immutable token;
    RevenueRouterV2 public immutable router;
    mapping(address => uint8) public operatorRoles;
    mapping(bytes32 => Order) private orders;
    mapping(bytes32 => Operation) public operations;
    uint256 public totalLiability;
    bool public depositsPaused;
    bool public releasesPaused;

    event OperatorRolesSet(address indexed operator, uint8 roles);
    event PauseSet(bool depositsPaused, bool releasesPaused);
    event Deposited(bytes32 indexed orderId, bytes32 indexed sliceId, address indexed payer, bytes32 termsHash, uint256 amount, uint32 refundWindowSeconds);
    event ResultReady(bytes32 indexed orderId, bytes32 resultHash, uint64 boutletCommittedAt, uint64 resultReadyAt, uint64 refundUntil, uint64 releaseEligibleAt, uint64 stateNonce);
    event HoldSet(bytes32 indexed orderId, bool held, uint64 stateNonce);
    event SettlementPrepared(bytes32 indexed orderId, bytes32 indexed operationId, bytes32 economicHash, uint64 preparedAt, uint64 validUntil, uint64 stateNonce);
    event Released(bytes32 indexed orderId, bytes32 indexed operationId, bytes32 economicHash, uint256 amount, uint64 stateNonce);
    event Refunded(bytes32 indexed orderId, bytes32 indexed operationId, bytes32 economicHash, address payer, uint256 amount, uint64 stateNonce);
    error UnauthorizedRole();
    error InvalidTerms();
    error InvalidAuthorization();
    error OrderAlreadyExists();
    error OrderNotFunded();
    error StaleState();
    error ReleaseBlocked();
    error InvalidPhase();
    error OperationAlreadyUsed();
    error ResultConflict();
    error InexactTransfer();
    error CustodyTokenRecoveryForbidden();

    constructor(IERC20 token_, RevenueRouterV2 router_, address owner_) Ownable(owner_) {
        if (address(token_).code.length == 0 || address(router_).code.length == 0 || address(router_.token()) != address(token_) || router_.SERVICE_EXTENSION_VERSION() != 1 || router_.REVENUE_POLICY() != 2) revert InvalidTerms();
        token = token_;
        router = router_;
    }
    modifier onlyRole(uint8 role) {
        if ((operatorRoles[msg.sender] & role) == 0) revert UnauthorizedRole();
        _;
    }
    function setOperatorRoles(address operator, uint8 roles) external onlyOwner {
        if (operator == address(0) || roles > 31) revert InvalidTerms();
        operatorRoles[operator] = roles;
        emit OperatorRolesSet(operator, roles);
    }
    function setPaused(bool deposits_, bool releases_) external {
        if (msg.sender != owner() && (operatorRoles[msg.sender] & GUARDIAN) == 0) revert UnauthorizedRole();
        // Guardians can stop custody inflow/release; only governance can reopen either path.
        if (msg.sender != owner() && ((!deposits_ && depositsPaused) || (!releases_ && releasesPaused))) revert UnauthorizedRole();
        depositsPaused = deposits_;
        releasesPaused = releases_;
        emit PauseSet(deposits_, releases_);
    }
    function getOrder(bytes32 orderId) external view returns (Order memory) { return orders[orderId]; }

    function depositNonce(DepositTerms memory terms, uint256 validAfter, uint256 validBefore) public view returns (bytes32) {
        if (terms.refundWindowSeconds == 0) terms.refundWindowSeconds = DEFAULT_REFUND_WINDOW;
        return keccak256(abi.encode(DEPOSIT_TAG, block.chainid, address(this), address(token), address(router), address(router.vault()), terms, validAfter, validBefore));
    }

    function deposit(DepositTerms calldata input, Authorization calldata auth) external onlyRole(DEPOSITOR) nonReentrant {
        DepositTerms memory terms = input;
        if (terms.refundWindowSeconds == 0) terms.refundWindowSeconds = DEFAULT_REFUND_WINDOW;
        if (depositsPaused || terms.orderId == 0 || terms.sliceId == 0 || terms.termsHash == 0 || terms.anchorPostId == 0 || terms.amount == 0 || terms.payer == address(0) || terms.seller == address(0) || terms.treasury == address(0)) revert InvalidTerms();
        if (terms.payer == address(this) || terms.seller == address(this) || terms.treasury == address(this) || terms.seller == address(router) || terms.treasury == address(router)) revert InvalidTerms();
        if (terms.refundWindowSeconds < 3 days || terms.refundWindowSeconds > 7 days || terms.refundWindowSeconds % 1 days != 0) revert InvalidTerms();
        if (orders[terms.orderId].status != Status.NONE) revert OrderAlreadyExists();
        if (block.timestamp <= auth.validAfter || block.timestamp >= auth.validBefore || auth.nonce != depositNonce(terms, auth.validAfter, auth.validBefore)) revert InvalidAuthorization();
        address creator = router.vault().creatorOf(terms.anchorPostId);
        if (creator != address(0) && creator != terms.seller) revert InvalidTerms();
        orders[terms.orderId].terms = terms;
        orders[terms.orderId].status = Status.FUNDED;
        orders[terms.orderId].stateNonce = 1;
        totalLiability += terms.amount;
        uint256 escrowBefore = token.balanceOf(address(this));
        uint256 payerBefore = token.balanceOf(terms.payer);
        IERC3009V2(address(token)).receiveWithAuthorization(terms.payer, address(this), terms.amount, auth.validAfter, auth.validBefore, auth.nonce, auth.v, auth.r, auth.s);
        if (token.balanceOf(address(this)) - escrowBefore != terms.amount || payerBefore - token.balanceOf(terms.payer) != terms.amount) revert InexactTransfer();
        emit Deposited(terms.orderId, terms.sliceId, terms.payer, terms.termsHash, terms.amount, terms.refundWindowSeconds);
    }

    /// @dev A committed result must already exist. Provider timestamps are never accepted as this attestation.
    function markResultReady(bytes32 orderId, bytes32 resultHash, uint64 boutletCommittedAt, uint64 expectedNonce) external onlyRole(RESULT_RECORDER) {
        Order storage order = _funded(orderId, expectedNonce);
        if (resultHash == 0 || boutletCommittedAt == 0 || boutletCommittedAt > block.timestamp) revert InvalidPhase();
        if (order.resultReadyAt != 0) revert ResultConflict();
        order.resultHash = resultHash;
        order.resultReadyAt = uint64(block.timestamp);
        order.refundUntil = uint64(block.timestamp) + order.terms.refundWindowSeconds;
        order.releaseEligibleAt = order.refundUntil + SAFETY_DELAY;
        ++order.stateNonce;
        emit ResultReady(orderId, resultHash, boutletCommittedAt, order.resultReadyAt, order.refundUntil, order.releaseEligibleAt, order.stateNonce);
    }

    /// @notice A hold invalidates an already prepared operation permanently; clearing it requires a new operation.
    function setHold(bytes32 orderId, bool held, uint64 expectedNonce) external onlyRole(GUARDIAN) {
        Order storage order = _funded(orderId, expectedNonce);
        _cancelPreparation(order);
        order.held = held;
        ++order.stateNonce;
        emit HoldSet(orderId, held, order.stateNonce);
    }

    function economicHash(bytes32 orderId, bytes32 operationId, OperationKind kind) public view returns (bytes32) {
        Order storage order = orders[orderId];
        return keccak256(abi.encode(ECONOMIC_TAG, block.chainid, address(this), address(token), address(router), address(router.vault()), order.terms, operationId, kind));
    }
    function phaseApprovalHash(bytes32 action, bytes32 economic, uint64 expectedNonce, uint64 validUntil) external view returns (bytes32) {
        return keccak256(abi.encode(PHASE_TAG, block.chainid, address(this), action, economic, expectedNonce, validUntil));
    }

    function prepareSettlement(bytes32 orderId, bytes32 operationId, uint64 expectedNonce, uint64 validUntil) external onlyRole(SETTLER) {
        Order storage order = _funded(orderId, expectedNonce);
        if (releasesPaused || order.held || order.resultReadyAt == 0 || block.timestamp <= order.refundUntil) revert ReleaseBlocked();
        if (order.preparedOperationId != 0 || operationId == 0 || validUntil <= block.timestamp + PREPARE_DELAY || validUntil > block.timestamp + 1 days) revert InvalidPhase();
        if (operations[operationId].status != OperationStatus.NONE) revert OperationAlreadyUsed();
        bytes32 economic = economicHash(orderId, operationId, OperationKind.PAYOUT);
        operations[operationId] = Operation(economic, OperationStatus.PREPARED, uint64(block.timestamp), validUntil);
        order.preparedOperationId = operationId;
        ++order.stateNonce;
        emit SettlementPrepared(orderId, operationId, economic, uint64(block.timestamp), validUntil, order.stateNonce);
    }

    function executeSettlement(bytes32 orderId, bytes32 operationId, uint64 expectedNonce) external onlyRole(SETTLER) nonReentrant {
        Order storage order = _funded(orderId, expectedNonce);
        Operation storage operation = operations[operationId];
        if (releasesPaused || order.held || order.preparedOperationId != operationId || operationId == 0) revert ReleaseBlocked();
        if (operation.status != OperationStatus.PREPARED || operation.economicHash != economicHash(orderId, operationId, OperationKind.PAYOUT) || block.timestamp < order.releaseEligibleAt || block.timestamp < operation.preparedAt + PREPARE_DELAY || block.timestamp >= operation.validUntil) revert InvalidPhase();
        DepositTerms memory terms = order.terms;
        operation.status = OperationStatus.EXECUTED;
        order.status = Status.RELEASED;
        ++order.stateNonce;
        totalLiability -= terms.amount;
        uint256 beforeBalance = token.balanceOf(address(this));
        token.forceApprove(address(router), terms.amount);
        router.settleEscrow(RevenueRouterV2.ServiceSettlement(terms.orderId, terms.sliceId, operationId, terms.anchorPostId, terms.termsHash, terms.seller, terms.treasury, terms.amount));
        token.forceApprove(address(router), 0);
        if (beforeBalance - token.balanceOf(address(this)) != terms.amount) revert InexactTransfer();
        emit Released(orderId, operationId, operation.economicHash, terms.amount, order.stateNonce);
    }

    /// @notice Approved refunds only from undistributed custody, to the immutable original payer, without a fee.
    function refund(bytes32 orderId, bytes32 operationId, uint64 expectedNonce, uint64 validUntil) external onlyRole(REFUNDER) nonReentrant {
        Order storage order = _funded(orderId, expectedNonce);
        if (operationId == 0 || validUntil <= block.timestamp || validUntil > block.timestamp + 1 days) revert InvalidPhase();
        if (operations[operationId].status != OperationStatus.NONE) revert OperationAlreadyUsed();
        _cancelPreparation(order);
        bytes32 economic = economicHash(orderId, operationId, OperationKind.REFUND);
        operations[operationId] = Operation(economic, OperationStatus.EXECUTED, 0, validUntil);
        order.status = Status.REFUNDED;
        ++order.stateNonce;
        uint256 amount = order.terms.amount;
        totalLiability -= amount;
        uint256 beforeBalance = token.balanceOf(address(this));
        uint256 payerBefore = token.balanceOf(order.terms.payer);
        token.safeTransfer(order.terms.payer, amount);
        if (beforeBalance - token.balanceOf(address(this)) != amount || token.balanceOf(order.terms.payer) - payerBefore != amount) revert InexactTransfer();
        emit Refunded(orderId, operationId, economic, order.terms.payer, amount, order.stateNonce);
    }

    function recoverForeignToken(IERC20 foreignToken, address recipient, uint256 amount) external onlyOwner nonReentrant {
        if (address(foreignToken) == address(token)) revert CustodyTokenRecoveryForbidden();
        if (recipient == address(0)) revert InvalidTerms();
        foreignToken.safeTransfer(recipient, amount);
    }
    function _funded(bytes32 orderId, uint64 expectedNonce) private view returns (Order storage order) {
        order = orders[orderId];
        if (order.status != Status.FUNDED) revert OrderNotFunded();
        if (order.stateNonce != expectedNonce) revert StaleState();
    }
    function _cancelPreparation(Order storage order) private {
        if (order.preparedOperationId != 0) {
            operations[order.preparedOperationId].status = OperationStatus.CANCELLED;
            order.preparedOperationId = 0;
        }
    }
}
