// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {
    AccessControlDefaultAdminRules
} from "lib/openzeppelin-contracts/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {ReentrancyGuard} from "lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "lib/openzeppelin-contracts/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "lib/openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {RecyCertificate} from "./RecyCertificate.sol";

/**
 * @title TimeLock (V2 — Timestamp-Aware Compliance & EIP-712 / On-Chain Certificate Metadata)
 * @notice Whitepaper Section 3.1: Locks cRECY for >=30-day compliance or 730-day (24-month) soulbound Certificate issuance.
 */
contract TimeLock is AccessControlDefaultAdminRules, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    bytes32 public constant METADATA_SIGNER_ROLE = keccak256("METADATA_SIGNER_ROLE");
    bytes32 public constant CERTIFICATE_METADATA_TYPEHASH = keccak256(
        "CertificateMetadataPermit(address account,uint256 amount,bytes32 metadataUriHash,uint256 nonce,uint256 deadline)"
    );

    struct LockPosition {
        uint256 amount;
        uint256 unlockTimestamp;
        uint256 certificateTokenId;
        bool unlocked;
    }

    IERC20 public immutable crecyToken;
    RecyCertificate public immutable certificateContract;

    uint256 public minimumComplianceThreshold;
    uint256 public constant MINIMUM_COMPLIANCE_DURATION = 30 days;
    uint256 public constant CERTIFICATE_LOCK_DURATION = 730 days; // 24 months
    uint256 public constant MAX_LOCK_DURATION = 10 * 365 days;
    uint256 public constant MAX_LOCKS_PER_USER = 100;

    mapping(address => uint256) public lockedBalanceOf;
    mapping(address => uint256) public metadataNonces;
    mapping(address => LockPosition[]) private _userLocks;

    event Locked(
        address indexed account,
        uint256 indexed lockId,
        uint256 amount,
        uint256 unlockTimestamp,
        uint256 certificateTokenId
    );
    event Unlocked(address indexed account, uint256 indexed lockId, uint256 amount);
    event MinimumComplianceThresholdUpdated(uint256 previousThreshold, uint256 newThreshold);
    event AccidentalERC20Rescued(address indexed token, address indexed recipient, uint256 amount);

    error InvalidContractAddress();
    error ZeroAddress();
    error InvalidThreshold();
    error InvalidLockParameters();
    error MaxLocksReached();
    error BelowComplianceThreshold(uint256 provided, uint256 required);
    error EmptyMetadataUri();
    error PermitExpired(uint256 deadline, uint256 currentTime);
    error InvalidMetadataSignature();
    error CertificateIdMismatch(uint256 actualId, uint256 expectedId);
    error InvalidLockId();
    error LockStillActive();
    error AlreadyUnlocked();
    error CannotRescueCrecy();
    error ZeroAmount();

    constructor(
        address _crecyToken,
        address _certificateContract,
        address initialAdmin,
        uint48 adminTransferDelay,
        uint256 _minimumComplianceThreshold
    ) AccessControlDefaultAdminRules(adminTransferDelay, initialAdmin) EIP712("RecyTimeLock", "2") {
        if (_crecyToken == address(0) || _crecyToken.code.length == 0) revert InvalidContractAddress();
        if (_certificateContract == address(0) || _certificateContract.code.length == 0) {
            revert InvalidContractAddress();
        }
        if (_minimumComplianceThreshold == 0) revert InvalidThreshold();

        crecyToken = IERC20(_crecyToken);
        certificateContract = RecyCertificate(_certificateContract);
        minimumComplianceThreshold = _minimumComplianceThreshold;

        _grantRole(METADATA_SIGNER_ROLE, initialAdmin);
    }

    function setMinimumComplianceThreshold(uint256 newThreshold) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newThreshold == 0) revert InvalidThreshold();
        uint256 previous = minimumComplianceThreshold;
        minimumComplianceThreshold = newThreshold;
        emit MinimumComplianceThresholdUpdated(previous, newThreshold);
    }

    function lock(uint256 amount, uint256 durationSeconds) external nonReentrant returns (uint256 lockId) {
        if (amount == 0 || durationSeconds < MINIMUM_COMPLIANCE_DURATION || durationSeconds > MAX_LOCK_DURATION) {
            revert InvalidLockParameters();
        }
        if (_userLocks[msg.sender].length >= MAX_LOCKS_PER_USER) revert MaxLocksReached();

        uint256 unlockTimestamp = block.timestamp + durationSeconds;
        lockId = _userLocks[msg.sender].length;

        _userLocks[msg.sender].push(
            LockPosition({amount: amount, unlockTimestamp: unlockTimestamp, certificateTokenId: 0, unlocked: false})
        );
        lockedBalanceOf[msg.sender] += amount;

        emit Locked(msg.sender, lockId, amount, unlockTimestamp, 0);

        crecyToken.safeTransferFrom(msg.sender, address(this), amount);
    }

    /**
     * @notice Permissionless 24-month certificate lock using tamper-proof deterministic on-chain JSON metadata.
     */
    function lockForCertificate(uint256 amount)
        external
        nonReentrant
        returns (uint256 lockId, uint256 certificateTokenId)
    {
        return _lockForCertificate(msg.sender, amount, "");
    }

    /**
     * @notice 24-month certificate lock attaching an EIP-712 signed external metadata URI (e.g., audited R2/IPFS dossier).
     */
    function lockForCertificateWithSignedURI(
        uint256 amount,
        string calldata metadataUri,
        uint256 deadline,
        bytes calldata signature
    ) external nonReentrant returns (uint256 lockId, uint256 certificateTokenId) {
        if (bytes(metadataUri).length == 0) revert EmptyMetadataUri();
        if (block.timestamp > deadline) revert PermitExpired(deadline, block.timestamp);

        uint256 nonce = metadataNonces[msg.sender]++;
        bytes32 structHash = keccak256(
            abi.encode(
                CERTIFICATE_METADATA_TYPEHASH, msg.sender, amount, keccak256(bytes(metadataUri)), nonce, deadline
            )
        );
        address signer = ECDSA.recover(_hashTypedDataV4(structHash), signature);
        if (!hasRole(METADATA_SIGNER_ROLE, signer)) revert InvalidMetadataSignature();

        return _lockForCertificate(msg.sender, amount, metadataUri);
    }

    function _lockForCertificate(address account, uint256 amount, string memory metadataUri)
        internal
        returns (uint256 lockId, uint256 certificateTokenId)
    {
        uint256 threshold = minimumComplianceThreshold;
        if (amount == 0 || amount < threshold) revert BelowComplianceThreshold(amount, threshold);
        if (_userLocks[account].length >= MAX_LOCKS_PER_USER) revert MaxLocksReached();

        uint256 unlockTimestamp = block.timestamp + CERTIFICATE_LOCK_DURATION;
        lockId = _userLocks[account].length;
        uint256 expectedTokenId = certificateContract.nextTokenId();

        // Effects first (CEI): commit lock state before external transfer and ERC-721 safeMint callback
        _userLocks[account].push(
            LockPosition({
                amount: amount, unlockTimestamp: unlockTimestamp, certificateTokenId: expectedTokenId, unlocked: false
            })
        );
        lockedBalanceOf[account] += amount;

        emit Locked(account, lockId, amount, unlockTimestamp, expectedTokenId);

        crecyToken.safeTransferFrom(account, address(this), amount);

        certificateTokenId = certificateContract.safeMintFromLock(account, lockId, amount, unlockTimestamp, metadataUri);
        if (certificateTokenId != expectedTokenId) {
            revert CertificateIdMismatch(certificateTokenId, expectedTokenId);
        }
    }

    function unlock(uint256 lockId) external nonReentrant {
        if (lockId >= _userLocks[msg.sender].length) revert InvalidLockId();
        LockPosition storage pos = _userLocks[msg.sender][lockId];
        if (pos.unlocked) revert AlreadyUnlocked();
        if (block.timestamp < pos.unlockTimestamp) revert LockStillActive();

        uint256 amount = pos.amount;
        pos.unlocked = true;
        lockedBalanceOf[msg.sender] -= amount;

        emit Unlocked(msg.sender, lockId, amount);

        crecyToken.safeTransfer(msg.sender, amount);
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

    function getLockPosition(address account, uint256 lockId)
        external
        view
        returns (uint256 amount, uint256 unlockTimestamp, uint256 certificateTokenId, bool unlocked)
    {
        if (lockId >= _userLocks[account].length) revert InvalidLockId();
        LockPosition memory pos = _userLocks[account][lockId];
        return (pos.amount, pos.unlockTimestamp, pos.certificateTokenId, pos.unlocked);
    }

    function getUserLockCount(address account) external view returns (uint256) {
        return _userLocks[account].length;
    }

    /**
     * @notice Returns total cRECY currently locked in unexpired, un-withdrawn positions.
     */
    function activeLockedBalanceOf(address account) public view returns (uint256 activeTotal) {
        LockPosition[] storage locks = _userLocks[account];
        uint256 len = locks.length;
        for (uint256 i = 0; i < len; i++) {
            LockPosition memory pos = locks[i];
            if (!pos.unlocked && pos.unlockTimestamp > block.timestamp) {
                activeTotal += pos.amount;
            }
        }
    }

    /**
     * @notice Compliance requires active (unexpired) locked cRECY >= minimumComplianceThreshold.
     */
    function isCompliant(address account) external view returns (bool) {
        uint256 threshold = minimumComplianceThreshold;
        return threshold > 0 && activeLockedBalanceOf(account) >= threshold;
    }

    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }
}
