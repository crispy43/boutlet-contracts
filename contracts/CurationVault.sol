// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IRevenueRouterConfiguration {
    function usdc() external view returns (address);
    function vault() external view returns (address);
}

/// @title CurationVault
/// @notice Holds curator principal and distributes the curator share of paywall revenue.
/// @dev A post is registered atomically with its first stake. Positions use immutable
///      entry-sequence weights so exits never require iterating over other curators.
contract CurationVault is Ownable2Step, Pausable, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    uint256 public constant VERSION = 2;
    uint256 public constant BPS = 10_000;
    uint256 public constant ACC_REWARD_PRECISION = 1e27;

    uint64 public constant MIN_WITHDRAWAL_COOLDOWN = 1 hours;
    uint64 public constant MAX_WITHDRAWAL_COOLDOWN = 30 days;
    uint64 public constant MAX_STAKE_AUTH_VALIDITY = 1 days;

    bytes32 public constant STAKE_TYPEHASH = keccak256(
        "Stake(bytes32 postId,address creator,address curator,uint256 amount,uint256 deadline,bytes32 nonce)"
    );

    enum PositionState {
        NONE,
        ACTIVE,
        WITHDRAWING
    }

    struct Pool {
        address creator;
        uint64 registeredAt;
        uint64 lastSequence;
        uint64 activeStakerCount;
        uint256 totalPrincipal;
        uint256 totalWeight;
        uint256 accRewardPerWeight;
        uint256 rewardRemainder;
    }

    struct Position {
        uint256 amount;
        uint256 weight;
        uint256 rewardDebt;
        uint256 pendingRewards;
        uint64 sequence;
        uint64 withdrawalAvailableAt;
        PositionState state;
    }

    IERC20 public immutable usdc;
    uint256 public immutable minStake;
    uint256 public immutable maxStakePerPosition;
    uint64 public immutable withdrawalCooldown;

    address public curationSigner;
    address public router;

    mapping(bytes32 postId => Pool) public pools;
    mapping(bytes32 postId => mapping(address curator => Position)) public positions;
    mapping(bytes32 nonce => bool used) public usedStakeAuthorizationNonces;

    event RouterInitialized(address indexed router);
    event CurationSignerUpdated(
        address indexed previousSigner,
        address indexed newSigner
    );
    event PostRegistered(
        bytes32 indexed postId,
        address indexed creator,
        address indexed firstCurator,
        uint64 registeredAt
    );
    event Staked(
        bytes32 indexed postId,
        address indexed curator,
        uint256 amount,
        uint256 weight,
        uint64 sequence
    );
    event RevenueNotified(
        bytes32 indexed postId,
        uint256 amount,
        uint256 totalWeight
    );
    event RevenuePassedThrough(bytes32 indexed postId, uint256 amount);
    event Claimed(bytes32 indexed postId, address indexed curator, uint256 reward);
    event ExitRequested(
        bytes32 indexed postId,
        address indexed curator,
        uint64 withdrawalAvailableAt
    );
    event Exited(
        bytes32 indexed postId,
        address indexed curator,
        uint256 principal,
        uint256 reward
    );
    event EmergencyExited(
        bytes32 indexed postId,
        address indexed curator,
        uint256 principal,
        uint256 reward
    );
    event ForeignTokenRecovered(
        address indexed token,
        address indexed recipient,
        uint256 amount
    );

    error ZeroAddress();
    error InvalidPostId();
    error InvalidDelay();
    error InvalidStakeBounds();
    error RouterAlreadyInitialized();
    error InvalidRouterConfiguration();
    error NotRouter();
    error UnknownPost();
    error CreatorMismatch();
    error PositionAlreadyExists();
    error InvalidPositionState();
    error StakeOutOfRange();
    error AuthorizationExpired();
    error AuthorizationValidityTooLong();
    error InvalidAuthorizationNonce();
    error AuthorizationNonceUsed();
    error InvalidStakeSignature();
    error InsufficientAllowance();
    error WithdrawalNotReady();
    error ZeroAmount();
    error StakingTokenRecoveryForbidden();

    constructor(
        IERC20 usdc_,
        address curationSigner_,
        address initialOwner_,
        uint256 minStake_,
        uint256 maxStakePerPosition_,
        uint64 withdrawalCooldown_
    ) Ownable(initialOwner_) EIP712("Boutlet CurationVault", "2") {
        if (
            address(usdc_) == address(0) ||
            curationSigner_ == address(0) ||
            initialOwner_ == address(0)
        ) revert ZeroAddress();
        if (
            minStake_ == 0 ||
            minStake_ > maxStakePerPosition_ ||
            maxStakePerPosition_ > type(uint128).max
        ) {
            revert InvalidStakeBounds();
        }
        if (
            withdrawalCooldown_ < MIN_WITHDRAWAL_COOLDOWN ||
            withdrawalCooldown_ > MAX_WITHDRAWAL_COOLDOWN
        ) revert InvalidDelay();

        usdc = usdc_;
        curationSigner = curationSigner_;
        minStake = minStake_;
        maxStakePerPosition = maxStakePerPosition_;
        withdrawalCooldown = withdrawalCooldown_;
    }

    // ---------------------------------------------------------------------
    // Governance
    // ---------------------------------------------------------------------

    /// @notice Connects the one immutable deployment of RevenueRouter.
    /// @dev This is intentionally one-time only. A replacement router requires a new vault.
    function initializeRouter(address router_) external onlyOwner {
        if (router_ == address(0)) revert ZeroAddress();
        if (router != address(0)) revert RouterAlreadyInitialized();
        if (
            router_.code.length == 0 ||
            IRevenueRouterConfiguration(router_).usdc() != address(usdc) ||
            IRevenueRouterConfiguration(router_).vault() != address(this)
        ) revert InvalidRouterConfiguration();
        router = router_;
        emit RouterInitialized(router_);
    }

    function setCurationSigner(address newSigner) external onlyOwner {
        if (newSigner == address(0)) revert ZeroAddress();
        address previousSigner = curationSigner;
        curationSigner = newSigner;
        emit CurationSignerUpdated(previousSigner, newSigner);
    }

    /// @notice Pausing blocks new stakes, never claims or principal exits.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Recovers unrelated tokens accidentally sent to this contract.
    /// @dev The staking token can never be recovered by governance.
    function recoverForeignToken(
        IERC20 token,
        address recipient,
        uint256 amount
    ) external onlyOwner nonReentrant {
        if (address(token) == address(usdc)) revert StakingTokenRecoveryForbidden();
        if (recipient == address(0)) revert ZeroAddress();
        token.safeTransfer(recipient, amount);
        emit ForeignTokenRecovered(address(token), recipient, amount);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function creatorOf(bytes32 postId) external view returns (address) {
        return pools[postId].creator;
    }

    function isRegistered(bytes32 postId) external view returns (bool) {
        return pools[postId].creator != address(0);
    }

    function hasActiveStake(bytes32 postId) external view returns (bool) {
        return pools[postId].totalWeight != 0;
    }

    /// @notice Earlier entry gets a larger, immutable multiplier.
    /// @dev sequence 1 = 2.0x, 2 = 1.5x, 3 ~= 1.333x, converging toward 1.0x.
    function priorityBps(uint64 sequence) public pure returns (uint256) {
        if (sequence == 0) return 0;
        return BPS + (BPS / sequence);
    }

    function stakeDigest(
        bytes32 postId,
        address creator,
        address curator,
        uint256 amount,
        uint256 deadline,
        bytes32 nonce
    ) public view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                STAKE_TYPEHASH,
                postId,
                creator,
                curator,
                amount,
                deadline,
                nonce
            )
        );
        return _hashTypedDataV4(structHash);
    }

    function pendingReward(
        bytes32 postId,
        address curator
    ) public view returns (uint256) {
        Pool storage pool = pools[postId];
        Position storage position = positions[postId][curator];

        uint256 reward = position.pendingRewards;
        if (position.state == PositionState.ACTIVE) {
            reward +=
                Math.mulDiv(
                    position.weight,
                    pool.accRewardPerWeight,
                    ACC_REWARD_PRECISION
                ) -
                position.rewardDebt;
        }
        return reward;
    }

    // ---------------------------------------------------------------------
    // Staking
    // ---------------------------------------------------------------------

    /// @notice Creates an authorized position and lazily registers the post if needed.
    /// @dev Every position is server-authorized to protect sequence priority from Sybil griefing.
    function stake(
        bytes32 postId,
        address creator,
        uint256 amount,
        uint256 deadline,
        bytes32 nonce,
        bytes calldata signature
    ) external whenNotPaused nonReentrant {
        _validateStake(postId, creator, amount, deadline, nonce, signature);
        _executeStake(postId, creator, amount, nonce);
    }

    /// @notice Stakes atomically after setting an exact allowance with EIP-2612 permit.
    /// @dev A front-run permit is tolerated when it already established enough allowance.
    function stakeWithPermit(
        bytes32 postId,
        address creator,
        uint256 amount,
        uint256 deadline,
        bytes32 nonce,
        bytes calldata signature,
        uint256 permitDeadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external whenNotPaused nonReentrant {
        _validateStake(postId, creator, amount, deadline, nonce, signature);

        try
            IERC20Permit(address(usdc)).permit(
                msg.sender,
                address(this),
                amount,
                permitDeadline,
                v,
                r,
                s
            )
        {} catch {}

        if (usdc.allowance(msg.sender, address(this)) < amount) {
            revert InsufficientAllowance();
        }

        _executeStake(postId, creator, amount, nonce);
    }

    function _validateStake(
        bytes32 postId,
        address creator,
        uint256 amount,
        uint256 deadline,
        bytes32 nonce,
        bytes calldata signature
    ) private view {
        if (postId == bytes32(0)) revert InvalidPostId();
        if (creator == address(0)) revert ZeroAddress();
        if (block.timestamp > deadline) revert AuthorizationExpired();
        if (deadline > block.timestamp + MAX_STAKE_AUTH_VALIDITY) {
            revert AuthorizationValidityTooLong();
        }
        if (nonce == bytes32(0)) revert InvalidAuthorizationNonce();
        if (usedStakeAuthorizationNonces[nonce]) revert AuthorizationNonceUsed();

        bytes32 digest = stakeDigest(
            postId,
            creator,
            msg.sender,
            amount,
            deadline,
            nonce
        );
        if (!SignatureChecker.isValidSignatureNow(curationSigner, digest, signature)) {
            revert InvalidStakeSignature();
        }

        Pool storage pool = pools[postId];
        if (pool.creator != address(0) && pool.creator != creator) {
            revert CreatorMismatch();
        }
        if (amount < minStake || amount > maxStakePerPosition) {
            revert StakeOutOfRange();
        }
        if (positions[postId][msg.sender].state != PositionState.NONE) {
            revert PositionAlreadyExists();
        }
    }

    function _executeStake(
        bytes32 postId,
        address creator,
        uint256 amount,
        bytes32 nonce
    ) private {
        Pool storage pool = pools[postId];
        if (pool.creator == address(0)) {
            pool.creator = creator;
            pool.registeredAt = block.timestamp.toUint64();
            emit PostRegistered(postId, creator, msg.sender, pool.registeredAt);
        }

        usedStakeAuthorizationNonces[nonce] = true;
        _createPosition(postId, pool, msg.sender, amount);
    }

    function _createPosition(
        bytes32 postId,
        Pool storage pool,
        address curator,
        uint256 amount
    ) private {
        Position storage position = positions[postId][curator];

        uint64 sequence = uint256(pool.lastSequence + 1).toUint64();
        uint256 weight = Math.mulDiv(amount, priorityBps(sequence), BPS);

        pool.lastSequence = sequence;
        pool.totalPrincipal += amount;
        pool.totalWeight += weight;
        pool.activeStakerCount += 1;

        position.amount = amount;
        position.weight = weight;
        position.rewardDebt = Math.mulDiv(
            weight,
            pool.accRewardPerWeight,
            ACC_REWARD_PRECISION
        );
        position.sequence = sequence;
        position.state = PositionState.ACTIVE;

        usdc.safeTransferFrom(curator, address(this), amount);

        emit Staked(postId, curator, amount, weight, sequence);
    }

    // ---------------------------------------------------------------------
    // Revenue accounting
    // ---------------------------------------------------------------------

    /// @notice Pulls curator revenue from RevenueRouter and checkpoints it.
    /// @dev If no position is active, the amount is passed to the creator defensively.
    function notifyRevenue(bytes32 postId, uint256 amount) external nonReentrant {
        if (msg.sender != router || router == address(0)) revert NotRouter();
        if (amount == 0) revert ZeroAmount();

        Pool storage pool = pools[postId];
        if (pool.creator == address(0)) revert UnknownPost();

        usdc.safeTransferFrom(msg.sender, address(this), amount);

        uint256 totalWeight = pool.totalWeight;
        if (totalWeight == 0) {
            usdc.safeTransfer(pool.creator, amount);
            emit RevenuePassedThrough(postId, amount);
            return;
        }

        uint256 increment = _mulDivWithCarry(
            amount,
            ACC_REWARD_PRECISION,
            totalWeight,
            pool.rewardRemainder
        );
        pool.rewardRemainder = _combinedRemainder(
            amount,
            ACC_REWARD_PRECISION,
            totalWeight,
            pool.rewardRemainder
        );
        pool.accRewardPerWeight += increment;

        emit RevenueNotified(postId, amount, totalWeight);
    }

    function _mulDivWithCarry(
        uint256 x,
        uint256 y,
        uint256 denominator,
        uint256 carry
    ) private pure returns (uint256 quotient) {
        quotient = Math.mulDiv(x, y, denominator);
        quotient += carry / denominator;

        uint256 productRemainder = mulmod(x, y, denominator);
        uint256 carryRemainder = carry % denominator;
        if (
            carryRemainder != 0 &&
            productRemainder >= denominator - carryRemainder
        ) {
            quotient += 1;
        }
    }

    function _combinedRemainder(
        uint256 x,
        uint256 y,
        uint256 denominator,
        uint256 carry
    ) private pure returns (uint256) {
        uint256 productRemainder = mulmod(x, y, denominator);
        uint256 carryRemainder = carry % denominator;
        if (carryRemainder == 0) return productRemainder;
        if (productRemainder >= denominator - carryRemainder) {
            return productRemainder - (denominator - carryRemainder);
        }
        return productRemainder + carryRemainder;
    }

    // ---------------------------------------------------------------------
    // Claims and exits
    // ---------------------------------------------------------------------

    function claim(bytes32 postId) external nonReentrant {
        Position storage position = positions[postId][msg.sender];
        if (
            position.state != PositionState.ACTIVE &&
            position.state != PositionState.WITHDRAWING
        ) revert InvalidPositionState();

        Pool storage pool = pools[postId];
        if (position.state == PositionState.ACTIVE) {
            _checkpoint(pool, position);
        }

        uint256 reward = position.pendingRewards;
        position.pendingRewards = 0;
        if (reward != 0) usdc.safeTransfer(msg.sender, reward);
        emit Claimed(postId, msg.sender, reward);
    }

    /// @notice Stops rewards immediately and starts the principal withdrawal cooldown.
    function requestExit(bytes32 postId) external nonReentrant {
        Pool storage pool = pools[postId];
        Position storage position = positions[postId][msg.sender];

        if (position.state != PositionState.ACTIVE) {
            revert InvalidPositionState();
        }

        _checkpoint(pool, position);
        pool.totalWeight -= position.weight;
        pool.activeStakerCount -= 1;

        position.weight = 0;
        position.rewardDebt = 0;
        position.withdrawalAvailableAt = (block.timestamp + withdrawalCooldown).toUint64();
        position.state = PositionState.WITHDRAWING;

        emit ExitRequested(postId, msg.sender, position.withdrawalAvailableAt);
    }

    function finalizeExit(bytes32 postId) external nonReentrant {
        Position storage position = positions[postId][msg.sender];
        if (position.state != PositionState.WITHDRAWING) {
            revert InvalidPositionState();
        }
        if (block.timestamp < position.withdrawalAvailableAt) {
            revert WithdrawalNotReady();
        }

        Pool storage pool = pools[postId];
        uint256 principal = position.amount;
        uint256 reward = position.pendingRewards;
        pool.totalPrincipal -= principal;
        delete positions[postId][msg.sender];

        usdc.safeTransfer(msg.sender, principal + reward);
        emit Exited(postId, msg.sender, principal, reward);
    }

    /// @notice Incident escape hatch: while paused, bypasses the cooldown but not accounting.
    function emergencyExit(bytes32 postId) external whenPaused nonReentrant {
        Pool storage pool = pools[postId];
        Position storage position = positions[postId][msg.sender];

        if (position.state == PositionState.ACTIVE) {
            _checkpoint(pool, position);
            pool.totalWeight -= position.weight;
            pool.activeStakerCount -= 1;
        } else if (position.state != PositionState.WITHDRAWING) {
            revert InvalidPositionState();
        }

        uint256 principal = position.amount;
        uint256 reward = position.pendingRewards;
        pool.totalPrincipal -= principal;
        delete positions[postId][msg.sender];

        usdc.safeTransfer(msg.sender, principal + reward);
        emit EmergencyExited(postId, msg.sender, principal, reward);
    }

    function _checkpoint(Pool storage pool, Position storage position) private {
        uint256 accumulated = Math.mulDiv(
            position.weight,
            pool.accRewardPerWeight,
            ACC_REWARD_PRECISION
        );
        position.pendingRewards += accumulated - position.rewardDebt;
        position.rewardDebt = accumulated;
    }
}
