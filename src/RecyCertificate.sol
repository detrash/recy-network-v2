// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ERC721} from "lib/openzeppelin-contracts/contracts/token/ERC721/ERC721.sol";
import {ERC721URIStorage} from "lib/openzeppelin-contracts/contracts/token/ERC721/extensions/ERC721URIStorage.sol";
import {
    AccessControlDefaultAdminRules
} from "lib/openzeppelin-contracts/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {Strings} from "lib/openzeppelin-contracts/contracts/utils/Strings.sol";
import {Base64} from "lib/openzeppelin-contracts/contracts/utils/Base64.sol";

/**
 * @title RecyCertificate (V2 — Soulbound Impact Investment Certificate)
 * @notice Whitepaper Section 3.1 & 4.1: Mints soulbound ESG & Circularity NFTs strictly backed by cRECY TimeLock positions.
 */
contract RecyCertificate is ERC721, ERC721URIStorage, AccessControlDefaultAdminRules {
    using Strings for uint256;

    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    uint256 private _nextTokenId;

    address public immutable crecyToken;
    address public lockingContract;

    struct StoredCertificateMetadata {
        address locker;
        uint256 lockId;
        uint256 lockedCrecyAmount;
        uint256 unlockTimestamp;
    }

    mapping(uint256 => StoredCertificateMetadata) private _certificateDetails;

    event LockingContractUpdated(address indexed previousLockingContract, address indexed newLockingContract);
    event CertificateMinted(
        uint256 indexed tokenId,
        address indexed recipient,
        uint256 indexed lockId,
        uint256 lockedCrecyAmount,
        uint256 unlockTimestamp,
        string uri
    );

    error InvalidContractAddress();
    error ZeroRecipient();
    error ZeroLockAmount();
    error CertificateIsSoulbound();

    constructor(address initialAdmin, uint48 adminTransferDelay, address _crecyToken)
        ERC721("Impact Investment Certificate", "RECY-CERT")
        AccessControlDefaultAdminRules(adminTransferDelay, initialAdmin)
    {
        if (_crecyToken == address(0) || _crecyToken.code.length == 0) revert InvalidContractAddress();
        crecyToken = _crecyToken;
    }

    function nextTokenId() external view returns (uint256) {
        return _nextTokenId + 1;
    }

    function setLockingContract(address _lockingContract) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_lockingContract == address(0) || _lockingContract.code.length == 0) revert InvalidContractAddress();

        address previous = lockingContract;
        if (previous != address(0) && previous != _lockingContract) {
            _revokeRole(MINTER_ROLE, previous);
        }
        lockingContract = _lockingContract;
        _grantRole(MINTER_ROLE, _lockingContract);

        emit LockingContractUpdated(previous, _lockingContract);
    }

    /**
     * @notice Mints a soulbound certificate exclusively from the authorized TimeLock contract.
     * @dev Empty `uri` uses deterministic on-chain JSON metadata; non-empty `uri` must be EIP-712 verified by TimeLock.
     */
    function safeMintFromLock(
        address to,
        uint256 lockId,
        uint256 lockedAmount,
        uint256 unlockTimestamp,
        string calldata uri
    ) external onlyRole(MINTER_ROLE) returns (uint256 tokenId) {
        if (to == address(0)) revert ZeroRecipient();
        if (lockedAmount == 0) revert ZeroLockAmount();

        tokenId = ++_nextTokenId;

        // Effects first (CEI): finalize metadata and optional URI before _safeMint invokes onERC721Received
        _certificateDetails[tokenId] = StoredCertificateMetadata({
            locker: to, lockId: lockId, lockedCrecyAmount: lockedAmount, unlockTimestamp: unlockTimestamp
        });

        if (bytes(uri).length > 0) {
            _setTokenURI(tokenId, uri);
        }

        emit CertificateMinted(tokenId, to, lockId, lockedAmount, unlockTimestamp, uri);

        _safeMint(to, tokenId);
    }

    /// @notice Preserves exact 4-field ABI compatibility for indexers and frontends.
    function certificateDetails(uint256 tokenId)
        external
        view
        returns (uint256 lockId, uint256 lockedCrecyAmount, uint256 unlockTimestamp, string memory uri)
    {
        StoredCertificateMetadata memory meta = _certificateDetails[tokenId];
        string memory resolvedUri = _ownerOf(tokenId) != address(0) ? tokenURI(tokenId) : "";
        return (meta.lockId, meta.lockedCrecyAmount, meta.unlockTimestamp, resolvedUri);
    }

    function certificateLocker(uint256 tokenId) external view returns (address) {
        _requireOwned(tokenId);
        return _certificateDetails[tokenId].locker;
    }

    function tokenURI(uint256 tokenId) public view override(ERC721, ERC721URIStorage) returns (string memory) {
        _requireOwned(tokenId);
        string memory customUri = super.tokenURI(tokenId);
        if (bytes(customUri).length > 0) {
            return customUri;
        }
        return _buildOnChainTokenUri(tokenId);
    }

    function _buildOnChainTokenUri(uint256 tokenId) internal view returns (string memory) {
        StoredCertificateMetadata memory meta = _certificateDetails[tokenId];
        string memory json = string.concat(
            '{"name":"Recy Impact Investment Certificate #',
            tokenId.toString(),
            '","description":"Soulbound on-chain ESG & circularity certificate backed by time-locked cRECY.","attributes":[{"trait_type":"Locker","value":"',
            Strings.toHexString(uint160(meta.locker), 20),
            '"},{"display_type":"number","trait_type":"Lock ID","value":',
            meta.lockId.toString(),
            '},{"display_type":"number","trait_type":"Locked cRECY (wei)","value":',
            meta.lockedCrecyAmount.toString(),
            '},{"display_type":"date","trait_type":"Unlock Timestamp","value":',
            meta.unlockTimestamp.toString(),
            '},{"display_type":"number","trait_type":"Chain ID","value":',
            block.chainid.toString(),
            "}]}"
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    /// @dev Enforces strict soulbound semantics: mint-only, never transferable or burnable.
    function _update(address to, uint256 tokenId, address auth) internal override returns (address) {
        if (_ownerOf(tokenId) != address(0)) {
            revert CertificateIsSoulbound();
        }
        return super._update(to, tokenId, auth);
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC721, ERC721URIStorage, AccessControlDefaultAdminRules)
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }
}
