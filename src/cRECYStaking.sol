// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "lib/openzeppelin-contracts/contracts/utils/math/Math.sol";
import {
    AccessControlDefaultAdminRules
} from "lib/openzeppelin-contracts/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {ReentrancyGuard} from "lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "lib/openzeppelin-contracts/contracts/utils/Pausable.sol";

/**
 * @title cRECYStaking (V2 — Reserve-Backed Pro-Rata Yield + 90-Day Milestone Cliff)
 * @notice 15.00% Max Liquid Base APY + 7.00% Max Milestone Bonus APY (vesting every 90 days) = 22.00% Max APY.
 * @dev Strictly solvent at every block: emissions never exceed funded reserves (`baseUnallocated` + `milestoneUnallocated`),
 *      eliminating unfunded protocol debt and first-claimer bank-run drain.
 */
contract cRECYStaking is AccessControlDefaultAdminRules, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    bytes32 public constant REWARD_DISTRIBUTOR_ROLE = keccak256("REWARD_DISTRIBUTOR_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    uint256 public constant PRECISION = 1e18;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant YEAR = 365 days;
    uint256 public constant MILESTONE_PERIOD = 90 days;
    uint256 public constant MAX_BASE_YIELD_BPS = 1_500; // 15.00% APY hard ceiling
    uint256 public constant MAX_MILESTONE_ANNUAL_BPS = 700; // 7.00% APY hard ceiling (22.00% combined max)
    uint256 public constant MAX_TRANCHES_PER_USER = 50;

    struct StakeTranche {
        uint256 amount;
        uint256 depositTime;
        uint256 lastMilestoneTimestamp;
        uint256 baseRewardPerTokenPaid;
        uint256 milestoneRewardPerTokenPaid;
        uint256 pendingMilestoneLocked;
    }

    IERC20 public immutable crecyToken;

    uint256 public totalStaked;
    uint256 public maxTotalStaked;

    uint256 public baseYieldBps = MAX_BASE_YIELD_BPS;
    uint256 public milestoneAnnualBps = MAX_MILESTONE_ANNUAL_BPS;

    uint256 public baseUnallocated;
    uint256 public milestoneUnallocated;
    uint256 public allocatedRewards;

    uint256 public baseRewardPerTokenStored;
    uint256 public milestoneRewardPerTokenStored;
    uint256 public lastUpdateTime;

    mapping(address => uint256) public stakedBalanceOf;
    mapping(address => uint256) public accruedRewards;
    mapping(address => StakeTranche[]) private _userTranches;

    event Staked(address indexed account, uint256 indexed trancheIndex, uint256 amount, uint256 timestamp);
    event Unstaked(address indexed account, uint256 amount, uint256 remainingStaked);
    event RewardsClaimed(address indexed account, uint256 paidAmount);
    event RewardNotified(
        address indexed distributor, uint256 amount, uint256 newBaseUnallocated, uint256 newMilestoneUnallocated
    );
    event RewardReserveSynced(uint256 syncedAmount, uint256 newBaseUnallocated, uint256 newMilestoneUnallocated);
    event MilestoneForfeited(address indexed account, uint256 recycledAmount);
    event MaxTotalStakedUpdated(uint256 previousCap, uint256 newCap);
    event YieldRatesUpdated(uint256 newBaseYieldBps, uint256 newMilestoneAnnualBps);
    event AccidentalERC20Rescued(address indexed token, address indexed recipient, uint256 amount);

    error InvalidTokenContract();
    error ZeroAddress();
    error ZeroAmount();
    error ExceedsStakingCap(uint256 requestedTotal, uint256 maxCap);
    error MaxTranchesReached();
    error InsufficientStake();
    error InvalidTrancheIndex();
    error YieldRateTooHigh();
    error NoRewardsAvailable();
    error CannotRescueCrecy();
    error AccountingMismatch();

    constructor(address _crecyToken, address _initialAdmin, uint48 _adminTransferDelay, uint256 _maxTotalStaked)
        AccessControlDefaultAdminRules(_adminTransferDelay, _initialAdmin)
    {
        if (_crecyToken == address(0) || _crecyToken.code.length == 0) revert InvalidTokenContract();
        if (_maxTotalStaked == 0) revert ZeroAmount();

        crecyToken = IERC20(_crecyToken);
        maxTotalStaked = _maxTotalStaked;
        lastUpdateTime = block.timestamp;

        _grantRole(REWARD_DISTRIBUTOR_ROLE, _initialAdmin);
        _grantRole(PAUSER_ROLE, _initialAdmin);
    }

    /**
     * @notice Credits any cRECY sent directly to this contract (e.g., Uniswap V4 buybacks)
     *         into unallocated reward pools without touching user principal or allocated claims.
     */
    function syncRewardReserve() public returns (uint256 synced) {
        uint256 actualBalance = crecyToken.balanceOf(address(this));
        uint256 accounted = totalStaked + baseUnallocated + milestoneUnallocated + allocatedRewards;
        if (actualBalance > accounted) {
            synced = actualBalance - accounted;
            _allocateIncomingToPools(synced);
            emit RewardReserveSynced(synced, baseUnallocated, milestoneUnallocated);
        }
    }

    function _allocateIncomingToPools(uint256 amount) internal {
        uint256 totalRate = baseYieldBps + milestoneAnnualBps;
        if (totalRate == 0) {
            baseUnallocated += amount;
        } else {
            uint256 toBase = (amount * baseYieldBps) / totalRate;
            uint256 toMilestone = amount - toBase;
            baseUnallocated += toBase;
            milestoneUnallocated += toMilestone;
        }
    }

    function _computeUpdatedIndices()
        internal
        view
        returns (uint256 nextBaseIndex, uint256 nextMilestoneIndex, uint256 baseConsumed, uint256 milestoneConsumed)
    {
        nextBaseIndex = baseRewardPerTokenStored;
        nextMilestoneIndex = milestoneRewardPerTokenStored;

        uint256 ts = totalStaked;
        if (ts == 0 || block.timestamp <= lastUpdateTime) {
            return (nextBaseIndex, nextMilestoneIndex, 0, 0);
        }

        uint256 elapsed = block.timestamp - lastUpdateTime;

        if (baseUnallocated > 0 && baseYieldBps > 0) {
            uint256 rawBase = Math.mulDiv(ts * baseYieldBps, elapsed, BPS_DENOMINATOR * YEAR);
            uint256 capBase = rawBase > baseUnallocated ? baseUnallocated : rawBase;
            if (capBase > 0) {
                uint256 baseDelta = Math.mulDiv(capBase, PRECISION, ts);
                if (baseDelta > 0) {
                    nextBaseIndex += baseDelta;
                    baseConsumed = Math.mulDiv(baseDelta, ts, PRECISION, Math.Rounding.Ceil);
                }
            }
        }

        if (milestoneUnallocated > 0 && milestoneAnnualBps > 0) {
            uint256 rawMilestone = Math.mulDiv(ts * milestoneAnnualBps, elapsed, BPS_DENOMINATOR * YEAR);
            uint256 capMilestone = rawMilestone > milestoneUnallocated ? milestoneUnallocated : rawMilestone;
            if (capMilestone > 0) {
                uint256 milestoneDelta = Math.mulDiv(capMilestone, PRECISION, ts);
                if (milestoneDelta > 0) {
                    nextMilestoneIndex += milestoneDelta;
                    milestoneConsumed = Math.mulDiv(milestoneDelta, ts, PRECISION, Math.Rounding.Ceil);
                }
            }
        }
    }

    function _updateGlobalReward() internal {
        (uint256 nextBaseIndex, uint256 nextMilestoneIndex, uint256 baseConsumed, uint256 milestoneConsumed) =
            _computeUpdatedIndices();

        if (baseConsumed > 0) {
            baseRewardPerTokenStored = nextBaseIndex;
            baseUnallocated -= baseConsumed;
            allocatedRewards += baseConsumed;
        }
        if (milestoneConsumed > 0) {
            milestoneRewardPerTokenStored = nextMilestoneIndex;
            milestoneUnallocated -= milestoneConsumed;
            allocatedRewards += milestoneConsumed;
        }
        lastUpdateTime = block.timestamp;
    }

    function _settleTranche(address account, StakeTranche storage tranche) internal {
        uint256 amt = tranche.amount;
        if (amt == 0) return;

        uint256 baseDelta = baseRewardPerTokenStored - tranche.baseRewardPerTokenPaid;
        uint256 earnedBase = Math.mulDiv(amt, baseDelta, PRECISION);
        tranche.baseRewardPerTokenPaid = baseRewardPerTokenStored;
        if (earnedBase > 0) {
            accruedRewards[account] += earnedBase;
        }

        uint256 milestoneDelta = milestoneRewardPerTokenStored - tranche.milestoneRewardPerTokenPaid;
        uint256 earnedMilestone = Math.mulDiv(amt, milestoneDelta, PRECISION);
        tranche.milestoneRewardPerTokenPaid = milestoneRewardPerTokenStored;

        uint256 pendingLocked = tranche.pendingMilestoneLocked + earnedMilestone;
        uint256 elapsedSinceMilestone = block.timestamp - tranche.lastMilestoneTimestamp;
        uint256 completedQuarters = elapsedSinceMilestone / MILESTONE_PERIOD;

        if (completedQuarters > 0) {
            uint256 completedDuration = completedQuarters * MILESTONE_PERIOD;
            uint256 vested =
                pendingLocked > 0 ? Math.mulDiv(pendingLocked, completedDuration, elapsedSinceMilestone) : 0;
            if (vested > 0) {
                accruedRewards[account] += vested;
            }
            tranche.pendingMilestoneLocked = pendingLocked - vested;
            tranche.lastMilestoneTimestamp += completedDuration;
        } else {
            tranche.pendingMilestoneLocked = pendingLocked;
        }
    }

    function _forfeitUnvestedMilestone(address account, StakeTranche storage tranche, uint256 unstakedPortion)
        internal
    {
        uint256 locked = tranche.pendingMilestoneLocked;
        if (locked == 0) return;

        uint256 forfeited =
            (unstakedPortion == tranche.amount) ? locked : Math.mulDiv(locked, unstakedPortion, tranche.amount);

        if (forfeited > 0) {
            tranche.pendingMilestoneLocked = locked - forfeited;
            allocatedRewards -= forfeited;
            milestoneUnallocated += forfeited;
            emit MilestoneForfeited(account, forfeited);
        }
    }

    function _settleAll(address account) internal {
        StakeTranche[] storage tranches = _userTranches[account];
        uint256 len = tranches.length;
        for (uint256 i = 0; i < len; i++) {
            _settleTranche(account, tranches[i]);
        }
    }

    function stake(uint256 amount) external nonReentrant whenNotPaused {
        if (amount == 0) revert ZeroAmount();
        if (totalStaked + amount > maxTotalStaked) {
            revert ExceedsStakingCap(totalStaked + amount, maxTotalStaked);
        }

        StakeTranche[] storage tranches = _userTranches[msg.sender];
        if (tranches.length >= MAX_TRANCHES_PER_USER) revert MaxTranchesReached();

        syncRewardReserve();
        _updateGlobalReward();

        uint256 trancheIndex = tranches.length;
        tranches.push(
            StakeTranche({
                amount: amount,
                depositTime: block.timestamp,
                lastMilestoneTimestamp: block.timestamp,
                baseRewardPerTokenPaid: baseRewardPerTokenStored,
                milestoneRewardPerTokenPaid: milestoneRewardPerTokenStored,
                pendingMilestoneLocked: 0
            })
        );
        stakedBalanceOf[msg.sender] += amount;
        totalStaked += amount;

        emit Staked(msg.sender, trancheIndex, amount, block.timestamp);
        crecyToken.safeTransferFrom(msg.sender, address(this), amount);
    }

    /**
     * @notice Unstakes `amount` in LIFO order (newest tranches first) so older tranches keep
     *         their 90-day milestone progress. Always callable even when paused.
     */
    function unstake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (stakedBalanceOf[msg.sender] < amount) revert InsufficientStake();

        syncRewardReserve();
        _updateGlobalReward();

        StakeTranche[] storage tranches = _userTranches[msg.sender];
        uint256 remaining = amount;

        while (remaining > 0 && tranches.length > 0) {
            uint256 lastIdx = tranches.length - 1;
            StakeTranche storage tranche = tranches[lastIdx];

            _settleTranche(msg.sender, tranche);

            if (tranche.amount <= remaining) {
                uint256 fullAmt = tranche.amount;
                _forfeitUnvestedMilestone(msg.sender, tranche, fullAmt);
                remaining -= fullAmt;
                tranches.pop();
            } else {
                _forfeitUnvestedMilestone(msg.sender, tranche, remaining);
                tranche.amount -= remaining;
                remaining = 0;
            }
        }

        if (remaining != 0) revert AccountingMismatch();

        stakedBalanceOf[msg.sender] -= amount;
        totalStaked -= amount;

        emit Unstaked(msg.sender, amount, stakedBalanceOf[msg.sender]);
        crecyToken.safeTransfer(msg.sender, amount);
    }

    /**
     * @notice Unstakes a specific tranche by index while preserving chronological array order for LIFO `unstake()`.
     *         Always callable even when paused.
     */
    function unstakeTranche(uint256 trancheIndex, uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();

        StakeTranche[] storage tranches = _userTranches[msg.sender];
        uint256 len = tranches.length;
        if (trancheIndex >= len) revert InvalidTrancheIndex();
        if (tranches[trancheIndex].amount < amount) revert InsufficientStake();

        syncRewardReserve();
        _updateGlobalReward();

        StakeTranche storage tranche = tranches[trancheIndex];
        _settleTranche(msg.sender, tranche);
        _forfeitUnvestedMilestone(msg.sender, tranche, amount);

        if (tranche.amount == amount) {
            // Order-preserving shift (bounded to MAX_TRANCHES_PER_USER = 50) keeps LIFO intact
            uint256 lastIdx = len - 1;
            for (uint256 i = trancheIndex; i < lastIdx; i++) {
                tranches[i] = tranches[i + 1];
            }
            tranches.pop();
        } else {
            tranche.amount -= amount;
        }

        stakedBalanceOf[msg.sender] -= amount;
        totalStaked -= amount;

        emit Unstaked(msg.sender, amount, stakedBalanceOf[msg.sender]);
        crecyToken.safeTransfer(msg.sender, amount);
    }

    function claimRewards() external nonReentrant {
        syncRewardReserve();
        _updateGlobalReward();
        _settleAll(msg.sender);

        uint256 payout = accruedRewards[msg.sender];
        if (payout == 0) revert NoRewardsAvailable();

        accruedRewards[msg.sender] = 0;
        allocatedRewards -= payout;

        emit RewardsClaimed(msg.sender, payout);
        crecyToken.safeTransfer(msg.sender, payout);
    }

    function notifyRewardAmount(uint256 reward) external nonReentrant onlyRole(REWARD_DISTRIBUTOR_ROLE) {
        if (reward == 0) revert ZeroAmount();

        syncRewardReserve();
        _updateGlobalReward();
        _allocateIncomingToPools(reward);

        emit RewardNotified(msg.sender, reward, baseUnallocated, milestoneUnallocated);
        crecyToken.safeTransferFrom(msg.sender, address(this), reward);
    }

    // --- Governance ---

    function setMaxTotalStaked(uint256 _newCap) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_newCap == 0) revert ZeroAmount();
        uint256 previous = maxTotalStaked;
        maxTotalStaked = _newCap;
        emit MaxTotalStakedUpdated(previous, _newCap);
    }

    function setYieldRates(uint256 _newBaseYieldBps, uint256 _newMilestoneAnnualBps)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (_newBaseYieldBps > MAX_BASE_YIELD_BPS || _newMilestoneAnnualBps > MAX_MILESTONE_ANNUAL_BPS) {
            revert YieldRateTooHigh();
        }
        syncRewardReserve();
        _updateGlobalReward();

        baseYieldBps = _newBaseYieldBps;
        milestoneAnnualBps = _newMilestoneAnnualBps;
        emit YieldRatesUpdated(_newBaseYieldBps, _newMilestoneAnnualBps);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    function rescueERC20(address token, address recipient, uint256 amount)
        external
        nonReentrant
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (token == address(0) || recipient == address(0)) revert ZeroAddress();
        if (token == address(crecyToken)) revert CannotRescueCrecy();
        if (amount == 0) revert ZeroAmount();

        emit AccidentalERC20Rescued(token, recipient, amount);
        IERC20(token).safeTransfer(recipient, amount);
    }

    // --- View Helpers & Backwards-Compatible Getters ---

    function rewardReserve() external view returns (uint256) {
        return baseUnallocated + milestoneUnallocated;
    }

    function baseYieldRate() external view returns (uint256) {
        return baseYieldBps;
    }

    function pendingRewards(address account) public view returns (uint256 totalClaimable) {
        (uint256 nextBaseIndex, uint256 nextMilestoneIndex,,) = _computeUpdatedIndices();
        totalClaimable = accruedRewards[account];

        StakeTranche[] storage tranches = _userTranches[account];
        uint256 len = tranches.length;
        for (uint256 i = 0; i < len; i++) {
            StakeTranche memory t = tranches[i];
            if (t.amount == 0) continue;

            totalClaimable += Math.mulDiv(t.amount, nextBaseIndex - t.baseRewardPerTokenPaid, PRECISION);

            uint256 pendingLocked = t.pendingMilestoneLocked
                + Math.mulDiv(t.amount, nextMilestoneIndex - t.milestoneRewardPerTokenPaid, PRECISION);
            uint256 elapsedSinceMilestone = block.timestamp - t.lastMilestoneTimestamp;
            uint256 completedQuarters = elapsedSinceMilestone / MILESTONE_PERIOD;
            if (completedQuarters > 0 && pendingLocked > 0) {
                totalClaimable += Math.mulDiv(
                    pendingLocked, completedQuarters * MILESTONE_PERIOD, elapsedSinceMilestone
                );
            }
        }
    }

    function pendingLockedMilestoneRewards(address account) external view returns (uint256 totalLocked) {
        (, uint256 nextMilestoneIndex,,) = _computeUpdatedIndices();
        StakeTranche[] storage tranches = _userTranches[account];
        uint256 len = tranches.length;

        for (uint256 i = 0; i < len; i++) {
            StakeTranche memory t = tranches[i];
            if (t.amount == 0) continue;

            uint256 pendingLocked = t.pendingMilestoneLocked
                + Math.mulDiv(t.amount, nextMilestoneIndex - t.milestoneRewardPerTokenPaid, PRECISION);
            uint256 elapsedSinceMilestone = block.timestamp - t.lastMilestoneTimestamp;
            uint256 completedQuarters = elapsedSinceMilestone / MILESTONE_PERIOD;
            if (completedQuarters > 0 && pendingLocked > 0) {
                uint256 vested = Math.mulDiv(pendingLocked, completedQuarters * MILESTONE_PERIOD, elapsedSinceMilestone);
                totalLocked += (pendingLocked - vested);
            } else {
                totalLocked += pendingLocked;
            }
        }
    }

    function getUserTranches(address account) external view returns (StakeTranche[] memory) {
        return _userTranches[account];
    }

    function getUserTrancheCount(address account) external view returns (uint256) {
        return _userTranches[account].length;
    }

    function userStakeTime(address account) external view returns (uint256 latestDeposit) {
        StakeTranche[] storage tranches = _userTranches[account];
        for (uint256 i = 0; i < tranches.length; i++) {
            if (tranches[i].depositTime > latestDeposit) {
                latestDeposit = tranches[i].depositTime;
            }
        }
    }

    function lastMilestoneTimestamp(address account) external view returns (uint256 earliestClock) {
        StakeTranche[] storage tranches = _userTranches[account];
        if (tranches.length == 0) return 0;
        earliestClock = tranches[0].lastMilestoneTimestamp;
        for (uint256 i = 1; i < tranches.length; i++) {
            if (tranches[i].lastMilestoneTimestamp < earliestClock) {
                earliestClock = tranches[i].lastMilestoneTimestamp;
            }
        }
    }
}
