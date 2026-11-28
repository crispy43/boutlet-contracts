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

interface IRevenueRouterV2Configuration {
    function VERSION() external view returns (uint256);
    function REVENUE_POLICY() external view returns (uint256);
    function token() external view returns (address);
    function vault() external view returns (address);
}

/// @notice Registered ERC20 principal per post, with rewards in any registered payment asset.
/// @dev A post's first successful stake fixes its stake asset for the post's lifetime.
///      The lifetime reward-asset cap bounds stake/exit checkpoint gas.
contract CurationVaultV3 is Ownable2Step, Pausable, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    uint256 public constant VERSION = 3;
    uint256 public constant REVENUE_POLICY = 2;
    uint256 public constant RESERVE_RELEASE_DURATION = 7 days;
    uint256 public constant BPS = 10_000;
    uint256 public constant ACC_REWARD_PRECISION = 1e27;
    uint256 public constant MAX_PAYMENT_ASSETS = 8;
    uint64 public constant MIN_WITHDRAWAL_COOLDOWN = 1 hours;
    uint64 public constant MAX_WITHDRAWAL_COOLDOWN = 30 days;
    uint64 public constant MAX_STAKE_AUTH_VALIDITY = 1 days;
    bytes32 public constant STAKE_TYPEHASH = keccak256(
        "Stake(bytes32 postId,address creator,address curator,address stakeToken,uint256 amount,uint256 deadline,bytes32 nonce)"
    );

    enum PositionState { NONE, ACTIVE, WITHDRAWING }

    struct StakeAssetConfig {
        bool enabled;
        uint256 minStake;
        uint256 maxStakePerPosition;
    }

    struct PaymentAssetConfig { bool enabled; }

    struct Pool {
        address creator;
        address stakeToken;
        uint64 registeredAt;
        uint64 lastSequence;
        uint64 activeStakerCount;
        uint256 totalPrincipal;
        uint256 totalWeight;
    }

    struct Position {
        uint256 amount;
        uint256 weight;
        uint64 sequence;
        uint64 withdrawalAvailableAt;
        PositionState state;
    }

    struct RewardPool {
        uint256 accRewardPerWeight;
        uint256 rewardRemainder;
        uint256 queuedReserve;
        uint256 currentBudget;
        uint256 currentReleased;
        uint64 remainingActiveSeconds;
        uint64 lastAccruedAt;
        uint256 totalFunded;
        uint256 totalAllocated;
        uint256 totalClaimed;
    }

    struct RewardPosition {
        uint256 indexPaid;
        uint256 fractionalCarry;
        uint256 pendingRewards;
    }

    struct PostStakeBounds {
        uint256 minStake;
        uint256 maxStakePerPosition;
    }

    uint64 public immutable withdrawalCooldown;
    address public curationSigner;

    mapping(address token => StakeAssetConfig config) public stakeAssetConfigs;
    mapping(address token => PaymentAssetConfig config) public paymentAssetConfigs;
    mapping(address router => bool allowed) public routers;
    mapping(address token => address router) public routerForToken;
    mapping(address router => address token) private _tokenForRouter;
    mapping(address token => bool used) public everStakeAsset;
    mapping(address token => bool used) public everPaymentAsset;
    address[] public paymentAssets;
    mapping(address token => uint256 amount) public totalPrincipalLiability;
    mapping(address token => uint256 amount) public totalRewardReserve;

    mapping(bytes32 postId => Pool) public pools;
    mapping(bytes32 postId => PostStakeBounds) public postStakeBounds;
    mapping(bytes32 postId => mapping(address curator => Position)) public positions;
    mapping(bytes32 postId => mapping(address rewardToken => RewardPool)) public rewardPools;
    mapping(bytes32 postId => mapping(address rewardToken => mapping(address curator => RewardPosition))) public rewardPositions;
    mapping(bytes32 postId => address[] rewardTokens) private _postRewardTokens;
    mapping(bytes32 postId => mapping(address rewardToken => bool)) private _postRewardTokenSeen;
    mapping(bytes32 nonce => bool used) public usedStakeAuthorizationNonces;
    mapping(bytes32 checkoutId => bool used) public usedCheckoutIds;

    event StakeAssetSet(address indexed token, bool enabled, uint256 minStake, uint256 maxStakePerPosition);
    event PaymentAssetSet(address indexed token, bool enabled);
    event RouterSet(address indexed router, address indexed token, bool allowed);
    event CurationSignerUpdated(address indexed previousSigner, address indexed newSigner);
    event CheckoutConsumed(bytes32 indexed checkoutId, address indexed router);
    event PostRegistered(bytes32 indexed postId, address indexed creator, address indexed firstCurator, address stakeToken, uint64 registeredAt);
    event RevenuePoolInitialized(bytes32 indexed postId, address indexed creator);
    event Staked(bytes32 indexed postId, address indexed curator, address indexed stakeToken, uint256 amount, uint256 weight, uint64 sequence);
    event RevenueNotified(bytes32 indexed postId, address indexed rewardToken, uint256 amount, uint256 totalWeight);
    event RevenueAllocated(bytes32 indexed postId, address indexed rewardToken, uint256 amount, bool fromReserve);
    event Claimed(bytes32 indexed postId, address indexed curator, address indexed rewardToken, uint256 reward);
    event ExitRequested(bytes32 indexed postId, address indexed curator, uint64 withdrawalAvailableAt);
    event Exited(bytes32 indexed postId, address indexed curator, address indexed stakeToken, uint256 principal);
    event EmergencyExited(bytes32 indexed postId, address indexed curator, address indexed stakeToken, uint256 principal);
    event ForeignTokenRecovered(address indexed token, address indexed recipient, uint256 amount);

    error ZeroAddress();
    error InvalidContract();
    error InvalidPostId();
    error InvalidCheckoutId();
    error InvalidDelay();
    error InvalidStakeBounds();
    error UnsupportedStakeAsset();
    error UnsupportedPaymentAsset();
    error PaymentAssetLimit();
    error StakeAssetMismatch();
    error RouterAlreadyActive();
    error InvalidRouterConfiguration();
    error NotRouter();
    error CheckoutAlreadyUsed();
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
    error InexactTransfer();
    error EconomicTokenRecoveryForbidden();

    constructor(
        address curationSigner_,
        address initialOwner_,
        uint64 withdrawalCooldown_
    ) Ownable(initialOwner_) EIP712("Boutlet CurationVault", "3") {
        if (curationSigner_ == address(0) || initialOwner_ == address(0)) revert ZeroAddress();
        if (withdrawalCooldown_ < MIN_WITHDRAWAL_COOLDOWN || withdrawalCooldown_ > MAX_WITHDRAWAL_COOLDOWN) revert InvalidDelay();
        curationSigner = curationSigner_;
        withdrawalCooldown = withdrawalCooldown_;
    }

    // Governance: disabling an asset stops new activity but never erases claims or principal.
    function setStakeAsset(address token, bool enabled, uint256 minStake, uint256 maxStakePerPosition) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (enabled && token.code.length == 0) revert InvalidContract();
        if (minStake == 0 || minStake > maxStakePerPosition || maxStakePerPosition > type(uint128).max) revert InvalidStakeBounds();
        stakeAssetConfigs[token] = StakeAssetConfig(enabled, minStake, maxStakePerPosition);
        if (enabled) everStakeAsset[token] = true;
        emit StakeAssetSet(token, enabled, minStake, maxStakePerPosition);
    }

    function setPaymentAsset(address token, bool enabled) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (enabled && token.code.length == 0) revert InvalidContract();
        if (enabled && !everPaymentAsset[token]) {
            if (paymentAssets.length >= MAX_PAYMENT_ASSETS) revert PaymentAssetLimit();
            everPaymentAsset[token] = true;
            paymentAssets.push(token);
        }
        paymentAssetConfigs[token].enabled = enabled;
        emit PaymentAssetSet(token, enabled);
    }

    function setRouter(address router, bool allowed) external onlyOwner {
        if (router == address(0)) revert ZeroAddress();
        if (router.code.length == 0) revert InvalidContract();
        address token = IRevenueRouterV2Configuration(router).token();
        if (IRevenueRouterV2Configuration(router).VERSION() != 2 || IRevenueRouterV2Configuration(router).REVENUE_POLICY() != REVENUE_POLICY || IRevenueRouterV2Configuration(router).vault() != address(this) || token == address(0)) revert InvalidRouterConfiguration();
        if (allowed) {
            if (!paymentAssetConfigs[token].enabled) revert UnsupportedPaymentAsset();
            address current = routerForToken[token];
            if (current != address(0) && current != router && routers[current]) revert RouterAlreadyActive();
            routers[router] = true;
            routerForToken[token] = router;
            _tokenForRouter[router] = token;
        } else {
            routers[router] = false;
            if (routerForToken[token] == router) routerForToken[token] = address(0);
        }
        emit RouterSet(router, token, allowed);
    }

    function setCurationSigner(address newSigner) external onlyOwner {
        if (newSigner == address(0)) revert ZeroAddress();
        address previous = curationSigner;
        curationSigner = newSigner;
        emit CurationSignerUpdated(previous, newSigner);
    }

    function pause() external onlyOwner { _pause(); }
    function unpause() external onlyOwner { _unpause(); }

    /// @dev Economic assets remain protected forever, including stray deposits and reward dust.
    function recoverForeignToken(IERC20 token, address recipient, uint256 amount) external onlyOwner nonReentrant {
        address asset = address(token);
        if (asset == address(0) || recipient == address(0)) revert ZeroAddress();
        if (everStakeAsset[asset] || everPaymentAsset[asset]) revert EconomicTokenRecoveryForbidden();
        token.safeTransfer(recipient, amount);
        emit ForeignTokenRecovered(asset, recipient, amount);
    }

    function creatorOf(bytes32 postId) external view returns (address) { return pools[postId].creator; }
    function stakeTokenOf(bytes32 postId) external view returns (address) { return pools[postId].stakeToken; }
    function hasActiveStake(bytes32 postId) external view returns (bool) { return pools[postId].totalWeight != 0; }
    function isRegistered(bytes32 postId) external view returns (bool) { return pools[postId].stakeToken != address(0); }
    function getRewardTokens(bytes32 postId) external view returns (address[] memory) { return _postRewardTokens[postId]; }
    function paymentAssetCount() external view returns (uint256) { return paymentAssets.length; }

    function priorityBps(uint64 sequence) public pure returns (uint256) {
        if (sequence == 0) return 0;
        return BPS + (BPS / sequence);
    }

    function stakeDigest(bytes32 postId, address creator, address curator, address stakeToken, uint256 amount, uint256 deadline, bytes32 nonce) public view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(STAKE_TYPEHASH, postId, creator, curator, stakeToken, amount, deadline, nonce));
        return _hashTypedDataV4(structHash);
    }

    function pendingReward(bytes32 postId, address curator, address rewardToken) public view returns (uint256) {
        RewardPosition storage rp = rewardPositions[postId][rewardToken][curator];
        uint256 reward = rp.pendingRewards;
        Position storage position = positions[postId][curator];
        if (position.state == PositionState.ACTIVE) {
            uint256 index = rewardPools[postId][rewardToken].accRewardPerWeight;
            uint256 weight = pools[postId].totalWeight;
            if (weight != 0) {
                (RewardPool memory preview, uint256 released) = _previewAccrual(rewardPools[postId][rewardToken], weight);
                if (released != 0) index += _mulDivWithCarry(released, ACC_REWARD_PRECISION, weight, preview.rewardRemainder);
            }
            uint256 deltaIndex = index - rp.indexPaid;
            reward += Math.mulDiv(position.weight, deltaIndex, ACC_REWARD_PRECISION);
            reward += (mulmod(position.weight, deltaIndex, ACC_REWARD_PRECISION) + rp.fractionalCarry) / ACC_REWARD_PRECISION;
        }
        return reward;
    }

    function previewRewardPool(bytes32 postId, address rewardToken) external view returns (
        uint256 queuedReserve,
        uint256 streamRemaining,
        uint256 remainingActiveSeconds,
        uint256 totalFunded,
        uint256 totalAllocated,
        uint256 totalClaimed
    ) {
        (RewardPool memory preview, uint256 released) = _previewAccrual(rewardPools[postId][rewardToken], pools[postId].totalWeight);
        return (
            preview.queuedReserve,
            preview.currentBudget - preview.currentReleased,
            preview.remainingActiveSeconds,
            preview.totalFunded,
            preview.totalAllocated + released,
            preview.totalClaimed
        );
    }

    function stake(bytes32 postId, address creator, address stakeToken, uint256 amount, uint256 deadline, bytes32 nonce, bytes calldata signature) external whenNotPaused nonReentrant {
        _validateStake(postId, creator, stakeToken, amount, deadline, nonce, signature);
        _executeStake(postId, creator, stakeToken, amount, nonce);
    }

    function stakeWithPermit(bytes32 postId, address creator, address stakeToken, uint256 amount, uint256 deadline, bytes32 nonce, bytes calldata signature, uint256 permitDeadline, uint8 v, bytes32 r, bytes32 s) external whenNotPaused nonReentrant {
        _validateStake(postId, creator, stakeToken, amount, deadline, nonce, signature);
        try IERC20Permit(stakeToken).permit(msg.sender, address(this), amount, permitDeadline, v, r, s) {} catch {}
        if (IERC20(stakeToken).allowance(msg.sender, address(this)) < amount) revert InsufficientAllowance();
        _executeStake(postId, creator, stakeToken, amount, nonce);
    }

    function _validateStake(bytes32 postId, address creator, address stakeToken, uint256 amount, uint256 deadline, bytes32 nonce, bytes calldata signature) private view {
        if (postId == bytes32(0)) revert InvalidPostId();
        if (creator == address(0) || stakeToken == address(0)) revert ZeroAddress();
        if (!stakeAssetConfigs[stakeToken].enabled) revert UnsupportedStakeAsset();
        if (block.timestamp > deadline) revert AuthorizationExpired();
        if (deadline > block.timestamp + MAX_STAKE_AUTH_VALIDITY) revert AuthorizationValidityTooLong();
        if (nonce == bytes32(0)) revert InvalidAuthorizationNonce();
        if (usedStakeAuthorizationNonces[nonce]) revert AuthorizationNonceUsed();
        if (!SignatureChecker.isValidSignatureNow(curationSigner, stakeDigest(postId, creator, msg.sender, stakeToken, amount, deadline, nonce), signature)) revert InvalidStakeSignature();
        Pool storage pool = pools[postId];
        if (pool.creator != address(0) && pool.creator != creator) revert CreatorMismatch();
        if (pool.stakeToken != address(0) && pool.stakeToken != stakeToken) revert StakeAssetMismatch();
        StakeAssetConfig storage config = stakeAssetConfigs[stakeToken];
        PostStakeBounds storage bounds = postStakeBounds[postId];
        uint256 minimum = pool.stakeToken == address(0) ? config.minStake : bounds.minStake;
        uint256 maximum = pool.stakeToken == address(0) ? config.maxStakePerPosition : bounds.maxStakePerPosition;
        if (amount < minimum || amount > maximum) revert StakeOutOfRange();
        if (positions[postId][msg.sender].state != PositionState.NONE) revert PositionAlreadyExists();
    }

    function _executeStake(bytes32 postId, address creator, address stakeToken, uint256 amount, bytes32 nonce) private {
        Pool storage pool = pools[postId];
        _accrueAll(postId);
        if (pool.stakeToken == address(0)) {
            if (pool.creator == address(0)) {
                pool.creator = creator;
                emit RevenuePoolInitialized(postId, creator);
            }
            pool.stakeToken = stakeToken;
            pool.registeredAt = block.timestamp.toUint64();
            StakeAssetConfig storage config = stakeAssetConfigs[stakeToken];
            postStakeBounds[postId] = PostStakeBounds(config.minStake, config.maxStakePerPosition);
            emit PostRegistered(postId, creator, msg.sender, stakeToken, pool.registeredAt);
        }
        usedStakeAuthorizationNonces[nonce] = true;
        uint64 sequence = uint256(pool.lastSequence + 1).toUint64();
        uint256 weight = Math.mulDiv(amount, priorityBps(sequence), BPS);
        pool.lastSequence = sequence;
        pool.totalPrincipal += amount;
        pool.totalWeight += weight;
        pool.activeStakerCount += 1;
        _startQueuedForPost(postId);
        totalPrincipalLiability[stakeToken] += amount;
        Position storage position = positions[postId][msg.sender];
        position.amount = amount;
        position.weight = weight;
        position.sequence = sequence;
        position.state = PositionState.ACTIVE;
        address[] storage tokens = _postRewardTokens[postId];
        for (uint256 i; i < tokens.length; ++i) {
            address rewardToken = tokens[i];
            rewardPositions[postId][rewardToken][msg.sender].indexPaid = rewardPools[postId][rewardToken].accRewardPerWeight;
        }
        _pullExact(IERC20(stakeToken), msg.sender, amount);
        emit Staked(postId, msg.sender, stakeToken, amount, weight, sequence);
    }

    /// @notice Shared V3 checkout registry, called by the canonical router before transfer.
    function consumeCheckoutId(bytes32 checkoutId) external {
        _requireRouter();
        if (checkoutId == bytes32(0)) revert InvalidCheckoutId();
        if (usedCheckoutIds[checkoutId]) revert CheckoutAlreadyUsed();
        usedCheckoutIds[checkoutId] = true;
        emit CheckoutConsumed(checkoutId, msg.sender);
    }

    /// @notice Binds the post creator and deposits its fixed 7% curator share.
    function notifyRevenue(bytes32 postId, address creator, uint256 amount) external nonReentrant {
        address rewardToken = _requireRouter();
        if (postId == bytes32(0)) revert InvalidPostId();
        if (creator == address(0)) revert ZeroAddress();
        Pool storage pool = pools[postId];
        if (pool.creator == address(0)) {
            pool.creator = creator;
            emit RevenuePoolInitialized(postId, creator);
        } else if (pool.creator != creator) {
            revert CreatorMismatch();
        }
        if (amount == 0) return;
        _pullExact(IERC20(rewardToken), msg.sender, amount);
        if (!_postRewardTokenSeen[postId][rewardToken]) {
            _postRewardTokenSeen[postId][rewardToken] = true;
            _postRewardTokens[postId].push(rewardToken);
        }
        _accrue(postId, rewardToken);
        RewardPool storage rp = rewardPools[postId][rewardToken];
        rp.totalFunded += amount;
        totalRewardReserve[rewardToken] += amount;
        if (pool.totalWeight == 0) {
            rp.queuedReserve += amount;
        } else {
            _indexRevenue(postId, rewardToken, amount, pool.totalWeight, false);
        }
        emit RevenueNotified(postId, rewardToken, amount, pool.totalWeight);
    }

    function _accrueAll(bytes32 postId) private {
        address[] storage tokens = _postRewardTokens[postId];
        for (uint256 i; i < tokens.length; ++i) _accrue(postId, tokens[i]);
    }

    function _startQueuedForPost(bytes32 postId) private {
        address[] storage tokens = _postRewardTokens[postId];
        for (uint256 i; i < tokens.length; ++i) {
            RewardPool storage rp = rewardPools[postId][tokens[i]];
            if (rp.currentBudget == 0 && rp.queuedReserve != 0) {
                rp.currentBudget = rp.queuedReserve;
                rp.queuedReserve = 0;
                rp.currentReleased = 0;
                rp.remainingActiveSeconds = uint64(RESERVE_RELEASE_DURATION);
                rp.lastAccruedAt = block.timestamp.toUint64();
            }
        }
    }

    function _accrue(bytes32 postId, address rewardToken) private {
        RewardPool storage rp = rewardPools[postId][rewardToken];
        uint256 weight = pools[postId].totalWeight;
        (RewardPool memory preview, uint256 released) = _previewAccrual(rp, weight);
        rp.queuedReserve = preview.queuedReserve;
        rp.currentBudget = preview.currentBudget;
        rp.currentReleased = preview.currentReleased;
        rp.remainingActiveSeconds = preview.remainingActiveSeconds;
        rp.lastAccruedAt = preview.lastAccruedAt;
        if (released != 0) _indexRevenue(postId, rewardToken, released, weight, true);
    }

    function _previewAccrual(RewardPool memory rp, uint256 weight) private view returns (RewardPool memory, uint256 released) {
        uint64 nowTime = block.timestamp.toUint64();
        if (weight == 0) {
            rp.lastAccruedAt = nowTime;
            return (rp, 0);
        }
        if (rp.currentBudget == 0 && rp.queuedReserve != 0) {
            rp.currentBudget = rp.queuedReserve;
            rp.queuedReserve = 0;
            rp.currentReleased = 0;
            rp.remainingActiveSeconds = uint64(RESERVE_RELEASE_DURATION);
        }
        uint256 elapsed = rp.lastAccruedAt == 0 ? 0 : block.timestamp - rp.lastAccruedAt;
        rp.lastAccruedAt = nowTime;
        // Only the current tranche and the single queued tranche can be released.
        for (uint256 i; i < 2 && rp.currentBudget != 0; ++i) {
            uint256 step = Math.min(elapsed, rp.remainingActiveSeconds);
            uint256 activeElapsed = RESERVE_RELEASE_DURATION - rp.remainingActiveSeconds + step;
            uint256 target = Math.mulDiv(rp.currentBudget, activeElapsed, RESERVE_RELEASE_DURATION);
            released += target - rp.currentReleased;
            rp.currentReleased = target;
            rp.remainingActiveSeconds -= uint64(step);
            elapsed -= step;
            if (rp.remainingActiveSeconds != 0) break;
            rp.currentBudget = 0;
            rp.currentReleased = 0;
            if (rp.queuedReserve == 0) break;
            rp.currentBudget = rp.queuedReserve;
            rp.queuedReserve = 0;
            rp.remainingActiveSeconds = uint64(RESERVE_RELEASE_DURATION);
        }
        return (rp, released);
    }

    function _indexRevenue(bytes32 postId, address rewardToken, uint256 amount, uint256 weight, bool fromReserve) private {
        RewardPool storage rp = rewardPools[postId][rewardToken];
        uint256 increment = _mulDivWithCarry(amount, ACC_REWARD_PRECISION, weight, rp.rewardRemainder);
        rp.rewardRemainder = _combinedRemainder(amount, ACC_REWARD_PRECISION, weight, rp.rewardRemainder);
        rp.accRewardPerWeight += increment;
        rp.totalAllocated += amount;
        emit RevenueAllocated(postId, rewardToken, amount, fromReserve);
    }

    function _requireRouter() private view returns (address token) {
        token = _tokenForRouter[msg.sender];
        if (!routers[msg.sender] || token == address(0) || routerForToken[token] != msg.sender || !paymentAssetConfigs[token].enabled) revert NotRouter();
    }

    function claim(bytes32 postId, address rewardToken) external nonReentrant { _claim(postId, msg.sender, rewardToken); }
    function claimFor(bytes32 postId, address curator, address rewardToken) external nonReentrant { _claim(postId, curator, rewardToken); }

    function _claim(bytes32 postId, address curator, address rewardToken) private {
        if (curator == address(0) || rewardToken == address(0)) revert ZeroAddress();
        if (!everPaymentAsset[rewardToken]) revert UnsupportedPaymentAsset();
        _accrue(postId, rewardToken);
        Position storage position = positions[postId][curator];
        RewardPosition storage rp = rewardPositions[postId][rewardToken][curator];
        if (position.state == PositionState.ACTIVE) _checkpoint(postId, rewardToken, curator, position);
        uint256 reward = rp.pendingRewards;
        if (position.state == PositionState.NONE && reward == 0) revert InvalidPositionState();
        rp.pendingRewards = 0;
        if (reward != 0) {
            rewardPools[postId][rewardToken].totalClaimed += reward;
            totalRewardReserve[rewardToken] -= reward;
            _sendExact(IERC20(rewardToken), curator, reward);
        }
        emit Claimed(postId, curator, rewardToken, reward);
    }

    function requestExit(bytes32 postId) external nonReentrant {
        Pool storage pool = pools[postId];
        Position storage position = positions[postId][msg.sender];
        if (position.state != PositionState.ACTIVE) revert InvalidPositionState();
        _accrueAll(postId);
        _checkpointAll(postId, msg.sender, position);
        pool.totalWeight -= position.weight;
        pool.activeStakerCount -= 1;
        position.weight = 0;
        position.withdrawalAvailableAt = (block.timestamp + withdrawalCooldown).toUint64();
        position.state = PositionState.WITHDRAWING;
        emit ExitRequested(postId, msg.sender, position.withdrawalAvailableAt);
    }

    function finalizeExit(bytes32 postId) external nonReentrant {
        Position storage position = positions[postId][msg.sender];
        if (position.state != PositionState.WITHDRAWING) revert InvalidPositionState();
        if (block.timestamp < position.withdrawalAvailableAt) revert WithdrawalNotReady();
        _returnPrincipal(postId, msg.sender, position, false);
    }

    function emergencyExit(bytes32 postId) external whenPaused nonReentrant {
        Pool storage pool = pools[postId];
        Position storage position = positions[postId][msg.sender];
        if (position.state == PositionState.ACTIVE) {
            _accrueAll(postId);
            _checkpointAll(postId, msg.sender, position);
            pool.totalWeight -= position.weight;
            pool.activeStakerCount -= 1;
        } else if (position.state != PositionState.WITHDRAWING) revert InvalidPositionState();
        _returnPrincipal(postId, msg.sender, position, true);
    }

    function _returnPrincipal(bytes32 postId, address curator, Position storage position, bool emergency) private {
        Pool storage pool = pools[postId];
        uint256 principal = position.amount;
        address stakeToken = pool.stakeToken;
        pool.totalPrincipal -= principal;
        totalPrincipalLiability[stakeToken] -= principal;
        delete positions[postId][curator];
        _sendExact(IERC20(stakeToken), curator, principal);
        if (emergency) emit EmergencyExited(postId, curator, stakeToken, principal);
        else emit Exited(postId, curator, stakeToken, principal);
    }

    function _checkpointAll(bytes32 postId, address curator, Position storage position) private {
        address[] storage tokens = _postRewardTokens[postId];
        for (uint256 i; i < tokens.length; ++i) _checkpoint(postId, tokens[i], curator, position);
    }

    function _checkpoint(bytes32 postId, address rewardToken, address curator, Position storage position) private {
        RewardPosition storage rp = rewardPositions[postId][rewardToken][curator];
        uint256 currentIndex = rewardPools[postId][rewardToken].accRewardPerWeight;
        uint256 deltaIndex = currentIndex - rp.indexPaid;
        uint256 remainder = mulmod(position.weight, deltaIndex, ACC_REWARD_PRECISION) + rp.fractionalCarry;
        rp.pendingRewards += Math.mulDiv(position.weight, deltaIndex, ACC_REWARD_PRECISION) + remainder / ACC_REWARD_PRECISION;
        rp.fractionalCarry = remainder % ACC_REWARD_PRECISION;
        rp.indexPaid = currentIndex;
    }

    function _pullExact(IERC20 token, address from, uint256 amount) private {
        uint256 beforeBalance = token.balanceOf(address(this));
        uint256 fromBefore = token.balanceOf(from);
        token.safeTransferFrom(from, address(this), amount);
        if (token.balanceOf(address(this)) - beforeBalance != amount || fromBefore - token.balanceOf(from) != amount) revert InexactTransfer();
    }

    function _sendExact(IERC20 token, address to, uint256 amount) private {
        uint256 beforeBalance = token.balanceOf(to);
        uint256 vaultBefore = token.balanceOf(address(this));
        token.safeTransfer(to, amount);
        if (token.balanceOf(to) - beforeBalance != amount || vaultBefore - token.balanceOf(address(this)) != amount) revert InexactTransfer();
    }

    function _mulDivWithCarry(uint256 x, uint256 y, uint256 denominator, uint256 carry) private pure returns (uint256 quotient) {
        quotient = Math.mulDiv(x, y, denominator);
        quotient += carry / denominator;
        uint256 productRemainder = mulmod(x, y, denominator);
        uint256 carryRemainder = carry % denominator;
        if (carryRemainder != 0 && productRemainder >= denominator - carryRemainder) quotient += 1;
    }

    function _combinedRemainder(uint256 x, uint256 y, uint256 denominator, uint256 carry) private pure returns (uint256) {
        uint256 productRemainder = mulmod(x, y, denominator);
        uint256 carryRemainder = carry % denominator;
        if (carryRemainder == 0) return productRemainder;
        if (productRemainder >= denominator - carryRemainder) return productRemainder - (denominator - carryRemainder);
        return productRemainder + carryRemainder;
    }
}
