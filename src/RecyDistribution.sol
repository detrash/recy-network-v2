// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Ownable} from "lib/openzeppelin-contracts/contracts/access/Ownable.sol";
import {Ownable2Step} from "lib/openzeppelin-contracts/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

interface IRecyReportRewardView {
    function rewardTotal() external view returns (uint256);
    function rewardClaimed() external view returns (uint256);
}

interface ICRecyMintable {
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function MAX_SUPPLY() external view returns (uint256);
    function mint(address to, uint256 amount) external;
}

/**
 * @title RecyDistribution (V2 — Capped Per-Hub Minting & Fault-Isolated Batching)
 * @notice Manages cRECY emissions from the 22M hard cap to registered RecyReport hub proxies.
 */
contract RecyDistribution is Ownable2Step, ReentrancyGuard {
    ICRecyMintable public immutable token;

    address[] public reportContracts;
    mapping(address => bool) public isRegisteredReport;
    mapping(address => uint256) public totalMintedToReport;
    mapping(address => uint256) public hubMintCap;
    mapping(address => bool) public blacklistedReports;

    event TokensMinted(address indexed reportContract, uint256 amount);
    event ReportContractAdded(address indexed reportContract, uint256 mintCap);
    event ReportContractBlacklisted(address indexed reportContract);
    event ReportContractWhitelisted(address indexed reportContract, uint256 mintCap);
    event HubMintCapUpdated(address indexed reportContract, uint256 previousCap, uint256 newCap);
    event ReportMintSkipped(address indexed reportContract, string reason);

    error InvalidTokenContract();
    error InvalidOwner();
    error InvalidReportContract();
    error IncompatibleReportInterface();
    error ZeroMintCap();
    error ReportNotFound();
    error ReportAlreadyBlacklisted();
    error ReportIsBlacklisted();
    error NoTokensToMint();
    error StartOutOfBounds();

    constructor(address _token, address _initialOwner) Ownable(_initialOwner) {
        if (_token == address(0) || _token.code.length == 0) revert InvalidTokenContract();
        if (_initialOwner == address(0)) revert InvalidOwner();
        token = ICRecyMintable(_token);
    }

    function whitelistReportContract(address _reportContract, uint256 _mintCap) external onlyOwner {
        if (_reportContract == address(0) || _reportContract.code.length == 0) revert InvalidReportContract();
        if (_mintCap == 0) revert ZeroMintCap();

        // Probe required reward view interface before registering
        IRecyReportRewardView report = IRecyReportRewardView(_reportContract);
        try report.rewardTotal() returns (uint256) {
            try report.rewardClaimed() returns (uint256) {}
            catch {
                revert IncompatibleReportInterface();
            }
        } catch {
            revert IncompatibleReportInterface();
        }

        if (!isRegisteredReport[_reportContract]) {
            isRegisteredReport[_reportContract] = true;
            reportContracts.push(_reportContract);
            hubMintCap[_reportContract] = _mintCap;
            emit ReportContractAdded(_reportContract, _mintCap);
        } else {
            blacklistedReports[_reportContract] = false;
            uint256 previousCap = hubMintCap[_reportContract];
            hubMintCap[_reportContract] = _mintCap;
            if (previousCap != _mintCap) {
                emit HubMintCapUpdated(_reportContract, previousCap, _mintCap);
            }
        }

        emit ReportContractWhitelisted(_reportContract, _mintCap);
    }

    function setHubMintCap(address _reportContract, uint256 _newMintCap) external onlyOwner {
        if (!isRegisteredReport[_reportContract]) revert ReportNotFound();
        uint256 previousCap = hubMintCap[_reportContract];
        hubMintCap[_reportContract] = _newMintCap;
        emit HubMintCapUpdated(_reportContract, previousCap, _newMintCap);
    }

    function blacklistReportContract(address _reportContract) external onlyOwner {
        if (_reportContract == address(0)) revert InvalidReportContract();
        if (!isRegisteredReport[_reportContract]) revert ReportNotFound();
        if (blacklistedReports[_reportContract]) revert ReportAlreadyBlacklisted();

        blacklistedReports[_reportContract] = true;
        emit ReportContractBlacklisted(_reportContract);
    }

    function _remainingMintableSupply() internal view returns (uint256) {
        uint256 maxSup = token.MAX_SUPPLY();
        uint256 curSup = token.totalSupply();
        return maxSup > curSup ? maxSup - curSup : 0;
    }

    function _remainingHubCap(address _reportContract) internal view returns (uint256) {
        uint256 cap = hubMintCap[_reportContract];
        uint256 minted = totalMintedToReport[_reportContract];
        return cap > minted ? cap - minted : 0;
    }

    function _tryComputeShortfall(address _reportContract) internal view returns (bool ok, uint256 shortfall) {
        IRecyReportRewardView report = IRecyReportRewardView(_reportContract);
        try report.rewardTotal() returns (uint256 totalRewards) {
            try report.rewardClaimed() returns (uint256 claimedRewards) {
                uint256 shouldHave = totalRewards > claimedRewards ? totalRewards - claimedRewards : 0;
                uint256 contractBalance = token.balanceOf(_reportContract);
                shortfall = shouldHave > contractBalance ? shouldHave - contractBalance : 0;
                return (true, shortfall);
            } catch {
                return (false, 0);
            }
        } catch {
            return (false, 0);
        }
    }

    function calculateTokensToMint(address _reportContract) public view returns (uint256 tokensToMint) {
        if (!isRegisteredReport[_reportContract]) revert ReportNotFound();
        if (blacklistedReports[_reportContract]) revert ReportIsBlacklisted();

        (bool ok, uint256 shortfall) = _tryComputeShortfall(_reportContract);
        if (!ok) revert IncompatibleReportInterface();

        uint256 hubCapLeft = _remainingHubCap(_reportContract);
        uint256 supplyLeft = _remainingMintableSupply();

        tokensToMint = shortfall;
        if (tokensToMint > hubCapLeft) tokensToMint = hubCapLeft;
        if (tokensToMint > supplyLeft) tokensToMint = supplyLeft;
    }

    function mintTokensToReport(address _reportContract) external nonReentrant onlyOwner {
        uint256 tokensToMint = calculateTokensToMint(_reportContract);
        if (tokensToMint == 0) revert NoTokensToMint();

        totalMintedToReport[_reportContract] += tokensToMint;
        emit TokensMinted(_reportContract, tokensToMint);

        token.mint(_reportContract, tokensToMint);
    }

    function mintTokensToAllReports() external nonReentrant onlyOwner {
        _mintRange(0, reportContracts.length);
    }

    /**
     * @notice Overflow-safe paginated batch minting keeping gas below Ethereum Mainnet EIP-7825 cap.
     */
    function mintTokensToReportsRange(uint256 startIndex, uint256 limit) external nonReentrant onlyOwner {
        uint256 len = reportContracts.length;
        if (startIndex >= len) revert StartOutOfBounds();

        uint256 remainingSlots = len - startIndex;
        uint256 count = limit < remainingSlots ? limit : remainingSlots;
        _mintRange(startIndex, startIndex + count);
    }

    function _mintRange(uint256 startIndex, uint256 endIndex) internal {
        uint256 totalMinted = 0;
        uint256 remainingSupply = _remainingMintableSupply();

        for (uint256 i = startIndex; i < endIndex && remainingSupply > 0; i++) {
            address reportContract = reportContracts[i];
            if (blacklistedReports[reportContract]) continue;

            (bool ok, uint256 shortfall) = _tryComputeShortfall(reportContract);
            if (!ok) {
                emit ReportMintSkipped(reportContract, "Hub reward view reverted");
                continue;
            }

            uint256 hubCapLeft = _remainingHubCap(reportContract);
            uint256 tokensToMint = shortfall;
            if (tokensToMint > hubCapLeft) tokensToMint = hubCapLeft;
            if (tokensToMint > remainingSupply) tokensToMint = remainingSupply;

            if (tokensToMint > 0) {
                totalMintedToReport[reportContract] += tokensToMint;
                try token.mint(reportContract, tokensToMint) {
                    remainingSupply -= tokensToMint;
                    totalMinted += tokensToMint;
                    emit TokensMinted(reportContract, tokensToMint);
                } catch {
                    totalMintedToReport[reportContract] -= tokensToMint;
                    emit ReportMintSkipped(reportContract, "Token mint reverted");
                }
            }
        }

        if (totalMinted == 0) revert NoTokensToMint();
    }

    /**
     * @notice Fault-tolerant aggregate unminted shortfall across all active hubs (capped to remaining supply).
     */
    function getGlobalUnmintedShortfall() external view returns (uint256 totalShortfall) {
        uint256 remainingSupply = _remainingMintableSupply();
        uint256 len = reportContracts.length;

        for (uint256 i = 0; i < len && totalShortfall < remainingSupply; i++) {
            address reportContract = reportContracts[i];
            if (blacklistedReports[reportContract]) continue;

            (bool ok, uint256 shortfall) = _tryComputeShortfall(reportContract);
            if (!ok) continue;

            uint256 hubCapLeft = _remainingHubCap(reportContract);
            if (shortfall > hubCapLeft) shortfall = hubCapLeft;

            uint256 room = remainingSupply - totalShortfall;
            totalShortfall += shortfall > room ? room : shortfall;
        }
    }

    function getAllReportContracts() external view returns (address[] memory) {
        return reportContracts;
    }

    function getActiveReportContractsPaginated(uint256 offset, uint256 limit)
        external
        view
        returns (address[] memory page, uint256 totalRegistered)
    {
        totalRegistered = reportContracts.length;
        if (offset >= totalRegistered) return (new address[](0), totalRegistered);

        uint256 remaining = totalRegistered - offset;
        uint256 scanCount = limit < remaining ? limit : remaining;

        uint256 activeInWindow = 0;
        for (uint256 i = 0; i < scanCount; i++) {
            if (!blacklistedReports[reportContracts[offset + i]]) {
                activeInWindow++;
            }
        }

        page = new address[](activeInWindow);
        uint256 idx = 0;
        for (uint256 i = 0; i < scanCount; i++) {
            address hub = reportContracts[offset + i];
            if (!blacklistedReports[hub]) {
                page[idx++] = hub;
            }
        }
    }

    function getActiveReportContracts() external view returns (address[] memory) {
        uint256 activeCount = 0;
        uint256 len = reportContracts.length;
        for (uint256 i = 0; i < len; i++) {
            if (!blacklistedReports[reportContracts[i]]) activeCount++;
        }

        address[] memory activeContracts = new address[](activeCount);
        uint256 index = 0;
        for (uint256 i = 0; i < len; i++) {
            if (!blacklistedReports[reportContracts[i]]) {
                activeContracts[index++] = reportContracts[i];
            }
        }
        return activeContracts;
    }

    function getReportContractCount() external view returns (uint256) {
        return reportContracts.length;
    }

    function getActiveReportContractCount() external view returns (uint256) {
        uint256 activeCount = 0;
        uint256 len = reportContracts.length;
        for (uint256 i = 0; i < len; i++) {
            if (!blacklistedReports[reportContracts[i]]) activeCount++;
        }
        return activeCount;
    }
}
