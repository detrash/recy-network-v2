// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Script, console2} from "lib/forge-std/src/Script.sol";
import {SafeCast} from "lib/openzeppelin-contracts/contracts/utils/math/SafeCast.sol";
import {RecyReport} from "../../src/RecyReport.sol";
import {RecyReportData} from "../../src/RecyReportData.sol";
import {RecyReportAttributes} from "../../src/RecyReportAttributes.sol";

/**
 * @title DeployRecyReportsBatch
 * @notice Foundry EOA batch broadcaster for Recy Reports on Ethereum Mainnet (chainId 1).
 *
 * Workflow:
 *   1. Generate the deployment plan JSON from Cloudflare R2 public evidence URLs:
 *        node mainnet/scripts/deploy-recy-reports-from-r2.mjs --input <r2-urls.txt> --mode plan --admin <ADMIN_EOA>
 *   2. Dry-run (simulation):
 *        forge script mainnet/scripts/DeployRecyReportsBatch.s.sol:DeployRecyReportsBatch \
 *          --rpc-url "$ETH_MAINNET_RPC_URL" --private-key "$ADMIN_PRIVATE_KEY"
 *   3. Live Mainnet broadcast:
 *        forge script mainnet/scripts/DeployRecyReportsBatch.s.sol:DeployRecyReportsBatch \
 *          --rpc-url "$ETH_MAINNET_RPC_URL" --private-key "$ADMIN_PRIVATE_KEY" --broadcast
 *
 * Optional environment variables:
 *   REPORTS_PLAN_PATH    Path inside ./mainnet/deployments (default: ./mainnet/deployments/cooperguary-solos-reports-plan.json)
 *   START_INDEX          0-based start index for resuming partial runs (default: 0)
 *   MAX_REPORTS          Max number of reports to mint in this run (default: 0 = all remaining)
 */
contract DeployRecyReportsBatch is Script {
    uint256 public constant ETH_MAINNET_CHAIN_ID = 1;
    string public constant DEFAULT_PLAN_PATH = "./mainnet/deployments/cooperguary-solos-reports-plan.json";

    function run() external {
        require(block.chainid == ETH_MAINNET_CHAIN_ID, "DeployRecyReportsBatch: Ethereum Mainnet (chainId 1) only");

        string memory planPath = vm.envOr("REPORTS_PLAN_PATH", DEFAULT_PLAN_PATH);
        string memory json = vm.readFile(planPath);

        address proxyAddr = vm.parseJsonAddress(json, ".proxy");
        uint32 recycleTypeId = SafeCast.toUint32(vm.parseJsonUint(json, ".recycleTypeId"));
        uint32 recycleShapeId = SafeCast.toUint32(vm.parseJsonUint(json, ".recycleShapeId"));
        uint32 disposalMethodId = SafeCast.toUint32(vm.parseJsonUint(json, ".disposalMethodId"));

        string[] memory evidenceUrls = vm.parseJsonStringArray(json, ".evidenceUrls");
        string[] memory fileNames = vm.parseJsonStringArray(json, ".fileNames");
        uint256[] memory materialIds = vm.parseJsonUintArray(json, ".materialIds");
        uint256[] memory wasteAmountsMg = vm.parseJsonUintArray(json, ".wasteAmountsMg");
        uint256[] memory recycleDates = vm.parseJsonUintArray(json, ".recycleDates");

        uint256 totalCount = evidenceUrls.length;
        require(totalCount > 0, "DeployRecyReportsBatch: empty plan");
        require(
            fileNames.length == totalCount && materialIds.length == totalCount && wasteAmountsMg.length == totalCount
                && recycleDates.length == totalCount,
            "DeployRecyReportsBatch: plan array length mismatch"
        );

        RecyReport report = RecyReport(proxyAddr);
        require(!report.paused(), "DeployRecyReportsBatch: target RecyReport proxy is paused");

        // Verify live on-chain attributes match admin rules
        RecyReportAttributes attrs = RecyReportData(report.dataContract()).attributes();
        require(
            keccak256(bytes(attrs.getRecycleType(recycleTypeId))) == keccak256(bytes("Mechanical Recycling")),
            "DeployRecyReportsBatch: recycleTypeId is not Mechanical Recycling"
        );
        require(
            keccak256(bytes(attrs.getRecycleShape(recycleShapeId))) == keccak256(bytes("Scraps")),
            "DeployRecyReportsBatch: recycleShapeId is not Scraps"
        );
        require(
            keccak256(bytes(attrs.getDisposalMethod(disposalMethodId))) == keccak256(bytes("Recycling")),
            "DeployRecyReportsBatch: disposalMethodId is not Recycling"
        );

        uint256 startIdx = vm.envOr("START_INDEX", uint256(0));
        uint256 maxReports = vm.envOr("MAX_REPORTS", uint256(0));
        require(startIdx < totalCount, "DeployRecyReportsBatch: START_INDEX out of bounds");
        uint256 endIdx = maxReports == 0 ? totalCount : startIdx + maxReports;
        if (endIdx > totalCount) endIdx = totalCount;

        vm.startBroadcast();
        (, address admin,) = vm.readCallers();

        // Enforce Recycler == Generator == Admin and verify RECYCLER_ROLE on-chain
        require(
            report.hasRole(report.RECYCLER_ROLE(), admin),
            "DeployRecyReportsBatch: broadcaster lacks RECYCLER_ROLE on target proxy"
        );

        console2.log("=== DeployRecyReportsBatch (Ethereum Mainnet) ===");
        console2.log("Proxy                :", proxyAddr);
        console2.log("Admin (Rec & Gen)    :", admin);
        console2.log("Range                :", startIdx, "to", endIdx - 1);
        console2.log("Starting nftNextId   :", report.nftNextId());

        uint32[] memory matArr = new uint32[](1);
        uint128[] memory amtArr = new uint128[](1);
        uint32[] memory typeArr = new uint32[](1);
        uint32[] memory shapeArr = new uint32[](1);
        typeArr[0] = recycleTypeId;
        shapeArr[0] = recycleShapeId;

        for (uint256 i = startIdx; i < endIdx; i++) {
            uint256 tokenId = report.nftNextId();
            uint128 amountMg = SafeCast.toUint128(wasteAmountsMg[i]);
            uint64 rDate = SafeCast.toUint64(recycleDates[i]);
            if (rDate == 0 || rDate > block.timestamp) {
                rDate = SafeCast.toUint64(block.timestamp);
            }

            matArr[0] = SafeCast.toUint32(materialIds[i]);
            amtArr[0] = amountMg;

            report.mintRecyReportResult(admin, rDate, amountMg, matArr, amtArr, typeArr, shapeArr, disposalMethodId);

            console2.log("Minted tokenId       :", tokenId);
            console2.log("  File               :", fileNames[i]);
            console2.log("  Evidence R2 URL    :", evidenceUrls[i]);
            console2.log("  Waste Amount (mg)  :", uint256(amountMg));
            console2.log("  Recycle Date       :", uint256(rDate));
        }

        vm.stopBroadcast();
        console2.log("Final nftNextId      :", report.nftNextId());
    }
}
