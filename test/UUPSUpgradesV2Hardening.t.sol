// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "lib/forge-std/src/Test.sol";
import {ERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {CRecy} from "../src/CRecy.sol";
import {cRECYStaking} from "../src/cRECYStaking.sol";
import {RecyDistribution} from "../src/RecyDistribution.sol";
import {RecyReport} from "../src/RecyReport.sol";
import {RecyReportAttributes} from "../src/RecyReportAttributes.sol";
import {RecyReportSvg} from "../src/RecyReportSvg.sol";
import {RecyReportData} from "../src/RecyReportData.sol";
import {RecyReportFactory} from "../src/RecyReportFactory.sol";
import {RecyTraceabilityCertificate, ISwapRouter02} from "../src/RecyTraceabilityCertificate.sol";
import {RecyReward} from "../src/lib/RecyReward.sol";

contract MockUSDC is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract PartialFillBuybackRouter is ISwapRouter02 {
    IERC20 public immutable usdc;
    CRecy public immutable crecy;
    uint256 public spendBps = 6_000; // simulates 60% partial fill on V4 tick boundary

    constructor(address _usdc, address _crecy) {
        usdc = IERC20(_usdc);
        crecy = CRecy(_crecy);
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        override
        returns (uint256 amountOut)
    {
        uint256 actualIn = (params.amountIn * spendBps) / 10_000;
        usdc.transferFrom(msg.sender, address(this), actualIn);
        // Mint 10 cRECY per 1 USDC spent (6 dec -> 18 dec)
        amountOut = actualIn * 10 * 1e12;
        crecy.mint(params.recipient, amountOut);
    }

    function exactOutputSingle(ExactOutputSingleParams calldata) external payable override returns (uint256) {
        revert("Not implemented");
    }
}

contract UUPSUpgradesV2HardeningTest is Test {
    CRecy internal crecy;
    MockUSDC internal usdc;
    cRECYStaking internal staking;
    RecyDistribution internal dist;
    RecyReportAttributes internal attrs;
    RecyReportSvg internal svg;
    RecyReportData internal reportData;
    RecyReport internal reportImpl;
    RecyReportFactory internal factory;
    RecyReport internal hub1;
    RecyReport internal hub2;
    RecyTraceabilityCertificate internal cert;
    PartialFillBuybackRouter internal router;

    address internal protocolSafe = makeAddr("protocolSafe");
    address internal treasurySafe = makeAddr("treasurySafe");
    address internal generator = makeAddr("generator");
    address internal recycler = makeAddr("recycler");
    address internal reportAuditor = makeAddr("reportAuditor");
    address internal certAuditor = makeAddr("certAuditor");

    function setUp() public {
        vm.warp(1_796_200_000);

        crecy = new CRecy(treasurySafe, 2_138_427 ether); // 1 cRECY below FIRST_EPOCH boundary
        usdc = new MockUSDC();
        staking = new cRECYStaking(address(crecy), protocolSafe, 2 days, 5_000_000 ether);
        dist = new RecyDistribution(address(crecy), protocolSafe);
        router = new PartialFillBuybackRouter(address(usdc), address(crecy));

        crecy.setMinter(address(dist), true);
        crecy.setMinter(address(router), true);

        attrs = new RecyReportAttributes(protocolSafe);
        svg = new RecyReportSvg();
        reportData = new RecyReportData(address(attrs), address(svg));
        reportImpl = new RecyReport();
        factory = new RecyReportFactory(protocolSafe, address(reportImpl), address(reportData));

        vm.startPrank(protocolSafe);
        address p1 = factory.deployProxy("Hub 1", "H1", address(crecy), protocolSafe, 0, 40, 20, 30, 10);
        address p2 = factory.deployProxy("Hub 2", "H2", address(crecy), protocolSafe, 0, 40, 20, 30, 10);
        hub1 = RecyReport(p1);
        hub2 = RecyReport(p2);

        factory.grantAdminRole(p1, protocolSafe);
        factory.grantAdminRole(p2, protocolSafe);
        factory.grantRecyclerRole(p1, recycler);
        factory.grantAuditorRole(p1, reportAuditor);
        factory.grantRecyclerRole(p2, recycler);
        factory.grantAuditorRole(p2, reportAuditor);

        hub1.initializeV2(address(dist));
        hub2.initializeV2(address(dist));

        dist.whitelistReportContract(p1, 10_000_000 ether);
        dist.whitelistReportContract(p2, 10_000_000 ether);
        vm.stopPrank();

        RecyTraceabilityCertificate certImpl = new RecyTraceabilityCertificate();
        RecyTraceabilityCertificate.SplitConfig memory split =
            RecyTraceabilityCertificate.SplitConfig({adminBps: 3_000, auditorBps: 2_000, buybackBps: 5_000});
        bytes memory initData = abi.encodeCall(
            RecyTraceabilityCertificate.initialize,
            (
                protocolSafe,
                address(factory),
                address(usdc),
                address(crecy),
                address(router),
                treasurySafe,
                address(staking),
                3000,
                1, // Landfill = 1
                100e6, // $100 flat
                split
            )
        );
        cert = RecyTraceabilityCertificate(address(new ERC1967Proxy(address(certImpl), initData)));

        vm.prank(protocolSafe);
        cert.grantRole(keccak256("AUDITOR_ROLE"), certAuditor);

        usdc.mint(generator, 10_000e6);
    }

    function test_H02_PiecewiseEpochAndCrossHubSupplySync() public {
        uint64 ts = uint64(vm.getBlockTimestamp() - 1 days);
        uint32[] memory mats = new uint32[](1);
        mats[0] = 1; // Plastic
        uint128[] memory amts = new uint128[](1);
        amts[0] = 1_000_000_000_000; // 1,000,000 kg in mg
        uint32[] memory rTypes = new uint32[](1);
        rTypes[0] = 3;
        uint32[] memory rShapes = new uint32[](1);
        rShapes[0] = 1;

        // Hub 1 validates 1,000,000 kg starting 1 cRECY below FIRST_EPOCH:
        // 1 kg @ 1 cRECY/kg + 999,999 kg @ 0.5 cRECY/kg = 500,000.5 cRECY (NOT 1,000,000 cRECY)
        vm.prank(recycler);
        hub1.mintRecyReportResult(generator, ts, 1_000_000_000_000, mats, amts, rTypes, rShapes, 3);
        vm.prank(reportAuditor);
        hub1.validateRecyReport(0);

        (uint128 r1,) = hub1.reward(0);
        assertEq(r1, 500_000.5 ether);

        // BEFORE RecyDistribution mints, Hub 2 validates 1,000,000 kg:
        // Effective supply already includes Hub 1's unminted 500,000.5 cRECY => strictly Epoch 2 (0.5 cRECY/kg)
        vm.prank(recycler);
        hub2.mintRecyReportResult(generator, ts, 1_000_000_000_000, mats, amts, rTypes, rShapes, 3);
        vm.prank(reportAuditor);
        hub2.validateRecyReport(0);

        (uint128 r2,) = hub2.reward(0);
        assertEq(r2, 500_000 ether);

        // Hard cap clamping check: reward near 22M never exceeds remaining cap
        uint128 nearCap = RecyReward.calculateReward(type(uint128).max, RecyReward.SIXTH_EPOCH - 5 ether);
        assertEq(nearCap, 5 ether);
    }

    function test_M06_ReportRejectsUndefinedAttributesFutureDateAndGeneratorInvalidation() public {
        uint64 nowTs = uint64(vm.getBlockTimestamp());
        uint32[] memory mats = new uint32[](1);
        uint128[] memory amts = new uint128[](1);
        amts[0] = 1_000_000;
        uint32[] memory rTypes = new uint32[](1);
        rTypes[0] = 3;
        uint32[] memory rShapes = new uint32[](1);
        rShapes[0] = 1;

        vm.startPrank(recycler);
        // Undefined material (0) rejected
        mats[0] = 0;
        vm.expectRevert(RecyReport.InvalidAttributeId.selector);
        hub1.mintRecyReportResult(generator, nowTs - 10, 1_000_000, mats, amts, rTypes, rShapes, 3);

        // Future recycleDate rejected
        mats[0] = 1;
        vm.expectRevert(RecyReport.InvalidRecycleDate.selector);
        hub1.mintRecyReportResult(generator, nowTs + 100, 1_000_000, mats, amts, rTypes, rShapes, 3);

        // Undefined disposalMethod (0) rejected
        vm.expectRevert(RecyReport.InvalidAttributeId.selector);
        hub1.mintRecyReportResult(generator, nowTs - 10, 1_000_000, mats, amts, rTypes, rShapes, 0);

        // Valid report created
        hub1.mintRecyReportResult(generator, nowTs - 10, 1_000_000, mats, amts, rTypes, rShapes, 3);
        vm.stopPrank();

        // Grant auditor role to generator => generator cannot invalidate own report
        vm.prank(protocolSafe);
        factory.grantAuditorRole(address(hub1), generator);

        vm.prank(generator);
        vm.expectRevert(RecyReport.AuditorCannotBeGenerator.selector);
        hub1.invalidateRecyReport(0);
    }

    function test_H01_H03_M01_M02_M03_M04_CertificateFullHardening() public {
        uint64 nowTs = uint64(vm.getBlockTimestamp());
        uint64 reportTs = nowTs - 1 days;

        // Multi-material report: 10 kg Plastic (1) + 90 kg Hazardous (9), disposal = Recycling (3)
        uint32[] memory mats = new uint32[](2);
        mats[0] = 1;
        mats[1] = 9;
        uint128[] memory amts = new uint128[](2);
        amts[0] = 10_000_000;
        amts[1] = 90_000_000;
        uint32[] memory rTypes = new uint32[](2);
        rTypes[0] = 3;
        rTypes[1] = 3;
        uint32[] memory rShapes = new uint32[](2);
        rShapes[0] = 1;
        rShapes[1] = 1;

        vm.prank(recycler);
        hub1.mintRecyReportResult(generator, reportTs, 100_000_000, mats, amts, rTypes, rShapes, 3);
        vm.prank(reportAuditor);
        hub1.validateRecyReport(0);

        RecyTraceabilityCertificate.ReportRef[] memory refs = new RecyTraceabilityCertificate.ReportRef[](1);
        refs[0] = RecyTraceabilityCertificate.ReportRef({reportProxy: address(hub1), reportId: 0});

        vm.startPrank(generator);
        usdc.approve(address(cert), 1_000e6);

        // M-02: Expired deadline reverts
        vm.expectRevert(
            abi.encodeWithSelector(RecyTraceabilityCertificate.TransactionExpired.selector, nowTs - 1, nowTs)
        );
        cert.mintCertificate(reportTs - 100, nowTs, refs, address(usdc), 0, 100e6, nowTs - 1);

        // M-03: Direct USDC price above maxPayTokenIn reverts
        vm.expectRevert(abi.encodeWithSelector(RecyTraceabilityCertificate.PriceExceedsMaximum.selector, 100e6, 50e6));
        cert.mintCertificate(reportTs - 100, nowTs, refs, address(usdc), 0, 50e6, nowTs + 1 hours);

        // Valid mint: H-01 defers 50 USDC buyback instead of spot swapping
        uint256 certId = cert.mintCertificate(reportTs - 100, nowTs, refs, address(usdc), 0, 100e6, nowTs + 1 hours);

        // M-01: Shifting period by 1 second CANNOT double-consolidate the same report
        vm.expectRevert(
            abi.encodeWithSelector(
                RecyTraceabilityCertificate.ReportAlreadyConsolidatedByIssuer.selector, generator, address(hub1), 0
            )
        );
        cert.mintCertificate(reportTs - 99, nowTs, refs, address(usdc), 0, 100e6, nowTs + 1 hours);
        vm.stopPrank();

        // H-03: Volume matrix accurately separates 10,000 g Plastic and 90,000 g Hazardous
        RecyTraceabilityCertificate.WasteTreatmentVolume[] memory breakdown = cert.getCertificateVolumeBreakdown(certId);
        assertEq(breakdown.length, 2);
        assertEq(breakdown[0].wasteType, 1);
        assertEq(breakdown[0].volumeGrams, 10_000);
        assertEq(breakdown[1].wasteType, 9);
        assertEq(breakdown[1].volumeGrams, 90_000);

        // H-01 & M-02: 50 USDC queued; 60% partial fill spends 30 USDC and re-credits 20 USDC back to pending
        assertEq(cert.pendingBuybackUsdc(address(usdc)), 50e6);
        vm.prank(protocolSafe);
        cert.executePendingBuyback(address(usdc), 50e6, 100 ether, nowTs + 1 hours);
        assertEq(cert.pendingBuybackUsdc(address(usdc)), 20e6);

        // M-03: setPricingConfig resets active volumetric pricing
        vm.startPrank(protocolSafe);
        cert.setVolumetricPricingConfig(address(usdc), 5e6, 20e6);
        assertEq(cert.calculateCertificatePrice(100_000), 500e6);
        cert.setPricingConfig(address(usdc), 75e6);
        assertEq(cert.calculateCertificatePrice(100_000), 75e6);

        // M-04: Pause blocks validateCertificate; expired escrow (180d) reclaimable by issuer
        cert.pause();
        vm.stopPrank();

        vm.prank(certAuditor);
        vm.expectRevert();
        cert.validateCertificate(certId);

        vm.warp(vm.getBlockTimestamp() + 180 days);
        uint256 genBefore = usdc.balanceOf(generator);
        vm.prank(generator);
        cert.reclaimExpiredAuditorEscrow(certId);
        assertEq(usdc.balanceOf(generator) - genBefore, 20e6);
    }
}
