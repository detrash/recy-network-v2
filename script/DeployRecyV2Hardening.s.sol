// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Script, console2} from "lib/forge-std/src/Script.sol";
import {HelperConfig} from "./HelperConfig.s.sol";
import {cRECYStaking} from "../src/cRECYStaking.sol";
import {RecyDistribution} from "../src/RecyDistribution.sol";
import {DetrashDirectOTC} from "../src/DetrashDirectOTC.sol";
import {RecyCertificate} from "../src/RecyCertificate.sol";
import {TimeLock} from "../src/TimeLock.sol";
import {RecyReportAttributes} from "../src/RecyReportAttributes.sol";
import {RecyReportSvg} from "../src/RecyReportSvg.sol";
import {RecyReportData} from "../src/RecyReportData.sol";
import {RecyReport} from "../src/RecyReport.sol";
import {RecyReportFactory} from "../src/RecyReportFactory.sol";
import {RecyV4SwapAdapter} from "../src/RecyV4SwapAdapter.sol";
import {RecyTraceabilityCertificate} from "../src/RecyTraceabilityCertificate.sol";

interface IOldOTCView {
    function currentCommercialTermsHash() external view returns (bytes32);
}

interface IOldTimeLockView {
    function minimumComplianceThreshold() external view returns (uint256);
}

contract DeployRecyV2Hardening is Script {
    // Immutable Mainnet Anchor (UNTOUCHED)
    address public constant CRECY_MAINNET = 0x48568467c9eD0898B006B7d24f628b78106B94A5;

    // Existing UUPS Proxies (UPGRADED IN PLACE VIA PROTOCOL_SAFE — DO NOT REDEPLOY)
    address public constant GENESIS_REPORT_PROXY = 0x597886502Ed0E544CA56926f35F5EC2BAa6e87Ae;
    address public constant CERT_PROXY = 0xB7A182edFA8cAA2463D5abCAD1DFF4CC752645B6;

    // Retired Mainnet Contracts (queried for live params before replacement)
    address public constant OLD_OTC = 0x43D29dAA7ac44bcd762DbC7c683c57BfdbbCFC6B;
    address public constant OLD_TIMELOCK = 0xc31031bFe4DDF1d6F9e60FE0334AbB0f4198dB18;

    uint48 public constant ADMIN_TRANSFER_DELAY = 2 days;
    uint256 public constant DEFAULT_MAX_TOTAL_STAKED = 500_000 ether;

    struct DeployedV2 {
        address staking;
        address distribution;
        address otc;
        address certificate;
        address timeLock;
        address reportAttributes;
        address reportSvg;
        address reportData;
        address reportImplV120;
        address reportFactory;
        address v4SwapAdapter;
        address traceabilityCertImplV4;
    }

    function run() external returns (DeployedV2 memory d) {
        require(block.chainid == 1, "DeployRecyV2Hardening: Ethereum Mainnet (chainid 1) only");

        HelperConfig helper = new HelperConfig();
        HelperConfig.NetworkConfig memory cfg = helper.getActiveNetworkConfig();

        address protocolSafe = cfg.protocolAdmin;
        address treasurySafe = cfg.treasury;

        bytes32 activeTermsHash = IOldOTCView(OLD_OTC).currentCommercialTermsHash();
        require(activeTermsHash != bytes32(0), "Zero OTC terms hash");

        uint256 activeComplianceThreshold = IOldTimeLockView(OLD_TIMELOCK).minimumComplianceThreshold();
        if (activeComplianceThreshold == 0) {
            activeComplianceThreshold = vm.envOr("MIN_COMPLIANCE_THRESHOLD", uint256(1_000 ether));
        }
        uint256 maxTotalStaked = vm.envOr("MAX_TOTAL_STAKED", DEFAULT_MAX_TOTAL_STAKED);

        vm.startBroadcast();

        // --- Batch 1: Core Economic, Minting & OTC ---
        d.staking = address(new cRECYStaking(CRECY_MAINNET, protocolSafe, ADMIN_TRANSFER_DELAY, maxTotalStaked));
        d.distribution = address(new RecyDistribution(CRECY_MAINNET, protocolSafe));
        d.otc = address(new DetrashDirectOTC(protocolSafe, CRECY_MAINNET, treasurySafe, treasurySafe, activeTermsHash));

        // --- Batch 2: Soulbound Impact Certificates & TimeLock ---
        d.certificate = address(new RecyCertificate(protocolSafe, ADMIN_TRANSFER_DELAY, CRECY_MAINNET));
        d.timeLock = address(
            new TimeLock(CRECY_MAINNET, d.certificate, protocolSafe, ADMIN_TRANSFER_DELAY, activeComplianceThreshold)
        );

        // --- Batch 3: Report Metadata, V1.2.0 Hub Implementation, Factory & V4 Adapter ---
        d.reportAttributes = address(new RecyReportAttributes(protocolSafe));
        d.reportSvg = address(new RecyReportSvg());
        d.reportData = address(new RecyReportData(d.reportAttributes, d.reportSvg));
        d.reportImplV120 = address(new RecyReport());
        d.reportFactory = address(new RecyReportFactory(protocolSafe, d.reportImplV120, d.reportData));
        d.v4SwapAdapter =
            address(new RecyV4SwapAdapter(cfg.uniswapV4PoolManager, cfg.fallbackSwapRouter02, protocolSafe));

        // --- UUPS Upgrade Implementation: Traceability Certificate V4 ---
        d.traceabilityCertImplV4 = address(new RecyTraceabilityCertificate());

        vm.stopBroadcast();

        console2.log("=== Recy V2 Hardening Deployment Complete (Solc 0.8.39) ===");
        console2.log("cRECYStaking V2:               ", d.staking);
        console2.log("RecyDistribution V2:           ", d.distribution);
        console2.log("DetrashDirectOTC V2:           ", d.otc);
        console2.log("RecyCertificate V2:            ", d.certificate);
        console2.log("TimeLock V2:                   ", d.timeLock);
        console2.log("RecyReportAttributes V2:       ", d.reportAttributes);
        console2.log("RecyReportSvg (0.8.39):        ", d.reportSvg);
        console2.log("RecyReportData V2:             ", d.reportData);
        console2.log("RecyReport Impl V1.2.0:        ", d.reportImplV120);
        console2.log("RecyReportFactory V2:          ", d.reportFactory);
        console2.log("RecyV4SwapAdapter V2:          ", d.v4SwapAdapter);
        console2.log("TraceabilityCert Impl V4:      ", d.traceabilityCertImplV4);

        string memory root = "v2";
        vm.serializeAddress(root, "crecyToken", CRECY_MAINNET);
        vm.serializeAddress(root, "genesisReportProxy", GENESIS_REPORT_PROXY);
        vm.serializeAddress(root, "traceabilityCertProxy", CERT_PROXY);
        vm.serializeAddress(root, "cRECYStaking", d.staking);
        vm.serializeAddress(root, "recyDistribution", d.distribution);
        vm.serializeAddress(root, "detrashDirectOTC", d.otc);
        vm.serializeAddress(root, "recyCertificate", d.certificate);
        vm.serializeAddress(root, "timeLock", d.timeLock);
        vm.serializeAddress(root, "recyReportAttributes", d.reportAttributes);
        vm.serializeAddress(root, "recyReportSvg", d.reportSvg);
        vm.serializeAddress(root, "recyReportData", d.reportData);
        vm.serializeAddress(root, "recyReportImplV120", d.reportImplV120);
        vm.serializeAddress(root, "recyReportFactory", d.reportFactory);
        vm.serializeAddress(root, "recyV4SwapAdapter", d.v4SwapAdapter);
        string memory json = vm.serializeAddress(root, "traceabilityCertImplV4", d.traceabilityCertImplV4);
        vm.writeJson(json, "./mainnet/deployments/recy-eth-mainnet-v2-hardened.json");
    }
}
