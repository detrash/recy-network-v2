// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "lib/forge-std/src/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {CRecy} from "../src/CRecy.sol";
import {RecyCertificate} from "../src/RecyCertificate.sol";
import {TimeLock} from "../src/TimeLock.sol";
import {RecyReportAttributes} from "../src/RecyReportAttributes.sol";
import {RecyReportSvg} from "../src/RecyReportSvg.sol";
import {RecyReportData} from "../src/RecyReportData.sol";
import {RecyReport} from "../src/RecyReport.sol";
import {RecyReportFactory} from "../src/RecyReportFactory.sol";
import {RecyConstants} from "../src/lib/RecyConstants.sol";
import {RecyTypes} from "../src/lib/RecyTypes.sol";

contract MaliciousSymbolToken is ERC20 {
    constructor() ERC20("Evil", 'cRECY","injected":"true') {}
}

contract MockStrayERC20 is ERC20 {
    constructor() ERC20("Stray", "STR") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract RecyReportUpgradeTarget is RecyReport {
    uint256 public migratedFlag;

    function migrateV2(uint256 flag) external reinitializer(2) onlyRole(DEFAULT_ADMIN_ROLE) {
        migratedFlag = flag;
    }
}

contract Batch2And3V2HardeningTest is Test {
    CRecy internal crecy;
    RecyCertificate internal cert;
    TimeLock internal timeLock;
    RecyReportAttributes internal attrs;
    RecyReportSvg internal svg;
    RecyReportData internal reportData;
    RecyReport internal reportImpl;
    RecyReportFactory internal factory;

    address internal protocolSafe = makeAddr("protocolSafe");
    address internal treasurySafe = makeAddr("treasurySafe");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal signerPk = 0xA11CE519;
    address internal metadataSigner;

    function setUp() public {
        metadataSigner = vm.addr(signerPk);

        crecy = new CRecy(treasurySafe, 500_000 ether);
        cert = new RecyCertificate(protocolSafe, 2 days, address(crecy));
        timeLock = new TimeLock(address(crecy), address(cert), protocolSafe, 2 days, 1_000 ether);

        vm.startPrank(protocolSafe);
        cert.setLockingContract(address(timeLock));
        timeLock.grantRole(timeLock.METADATA_SIGNER_ROLE(), metadataSigner);
        vm.stopPrank();

        attrs = new RecyReportAttributes(protocolSafe);
        svg = new RecyReportSvg();
        reportData = new RecyReportData(address(attrs), address(svg));
        reportImpl = new RecyReport();
        factory = new RecyReportFactory(protocolSafe, address(reportImpl), address(reportData));

        vm.prank(treasurySafe);
        crecy.transfer(alice, 10_000 ether);
    }

    // --- Batch 2 Tests ---

    function test_M10_CertificateAdminHasNoMinterRoleAndIsSoulbound() public {
        assertFalse(cert.hasRole(cert.MINTER_ROLE(), protocolSafe));
        assertTrue(cert.hasRole(cert.MINTER_ROLE(), address(timeLock)));

        vm.startPrank(alice);
        crecy.approve(address(timeLock), 1_000 ether);
        (, uint256 tokenId) = timeLock.lockForCertificate(1_000 ether);

        // Deterministic on-chain data URI populated without arbitrary user input
        string memory uri = cert.tokenURI(tokenId);
        assertGt(bytes(uri).length, 40);

        // Soulbound: transfers must revert
        vm.expectRevert(RecyCertificate.CertificateIsSoulbound.selector);
        cert.transferFrom(alice, bob, tokenId);
        vm.stopPrank();
    }

    function test_M10_ZeroThresholdRejectedAndEip712SignedUriVerified() public {
        vm.prank(protocolSafe);
        vm.expectRevert(TimeLock.InvalidThreshold.selector);
        timeLock.setMinimumComplianceThreshold(0);

        uint256 amount = 1_500 ether;
        string memory uri = "ipfs://QmAuditedEsgReportV2";
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        uint256 nonce = timeLock.metadataNonces(alice);

        bytes32 structHash = keccak256(
            abi.encode(timeLock.CERTIFICATE_METADATA_TYPEHASH(), alice, amount, keccak256(bytes(uri)), nonce, deadline)
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", timeLock.domainSeparator(), structHash));

        // Wrong signer must revert
        (uint8 badV, bytes32 badR, bytes32 badS) = vm.sign(0xBADBEEF, digest);
        bytes memory badSig = abi.encodePacked(badR, badS, badV);

        vm.startPrank(alice);
        crecy.approve(address(timeLock), 3_000 ether);

        vm.expectRevert(TimeLock.InvalidMetadataSignature.selector);
        timeLock.lockForCertificateWithSignedURI(amount, uri, deadline, badSig);

        // Authorized METADATA_SIGNER_ROLE succeeds
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, digest);
        bytes memory goodSig = abi.encodePacked(r, s, v);

        (, uint256 tokenId) = timeLock.lockForCertificateWithSignedURI(amount, uri, deadline, goodSig);
        assertEq(cert.tokenURI(tokenId), uri);

        // Replay of same signature must revert (nonce incremented)
        vm.expectRevert(TimeLock.InvalidMetadataSignature.selector);
        timeLock.lockForCertificateWithSignedURI(amount, uri, deadline, goodSig);
        vm.stopPrank();
    }

    function test_M10_IsCompliantExpiresAtUnlockTimestamp() public {
        uint256 t0 = vm.getBlockTimestamp();

        vm.startPrank(alice);
        crecy.approve(address(timeLock), 1_000 ether);
        timeLock.lock(1_000 ether, 30 days);
        vm.stopPrank();

        assertTrue(timeLock.isCompliant(alice));
        assertEq(timeLock.activeLockedBalanceOf(alice), 1_000 ether);

        // At exact expiry (even before unlock() is called), compliance drops to false
        vm.warp(t0 + 30 days);
        assertFalse(timeLock.isCompliant(alice));
        assertEq(timeLock.activeLockedBalanceOf(alice), 0);
        assertEq(timeLock.lockedBalanceOf(alice), 1_000 ether);
    }

    function test_L05_TimeLockRescueBlocksCrecyAllowsOtherERC20() public {
        MockStrayERC20 stray = new MockStrayERC20();
        stray.mint(address(timeLock), 25 ether);

        vm.prank(protocolSafe);
        vm.expectRevert(TimeLock.CannotRescueCrecy.selector);
        timeLock.rescueERC20(address(crecy), treasurySafe, 1 ether);

        vm.prank(protocolSafe);
        timeLock.rescueERC20(address(stray), treasurySafe, 25 ether);
        assertEq(stray.balanceOf(treasurySafe), 25 ether);
    }

    // --- Batch 3 Tests ---

    function test_M06_AttributesRejectsJsonAndSvgInjection() public {
        vm.startPrank(protocolSafe);
        vm.expectRevert(RecyReportAttributes.UnsafeCharacter.selector);
        attrs.addMaterial('Bad"Material', "M0 0h10");

        vm.expectRevert(RecyReportAttributes.UnsafeCharacter.selector);
        attrs.addMaterial("GoodMaterial", 'M0 0"/><script>alert(1)</script>');

        attrs.updateMaterial(5, "Cardboard", "M10 10h20");
        assertEq(attrs.getMaterial(5), "Cardboard");
        vm.stopPrank();
    }

    function test_M06_L03_ReportDataEscapesJsonAndFormatsSubOneCrecy() public {
        MaliciousSymbolToken evilToken = new MaliciousSymbolToken();

        RecyTypes.RecyReward memory rew = RecyTypes.RecyReward({
            rewardAmount: 2_815_328_847_000, // 0.000002815328847 cRECY (Stage 6)
            rewardUnlockDate: 1_800_000_000
        });
        RecyTypes.RecyInfo memory info = RecyTypes.RecyInfo({
            validator: bob,
            recycler: alice,
            recycleDate: 1_790_000_000,
            validationDate: 1_795_000_000,
            wasteAmount: 1_000_000
        });
        RecyTypes.RecyMaterials[] memory mats = new RecyTypes.RecyMaterials[](1);
        mats[0] = RecyTypes.RecyMaterials({
            material: 1, recycleType: 3, recycleShape: 1, disposalMethod: 3, amountRecycled: 1_000_000
        });

        string memory json = reportData.tokenJson(1, RecyConstants.RECYCLE_REWARDED, evilToken, rew, info, mats);

        // Must format exact decimal instead of truncating to 0
        assertTrue(_contains(json, '"value":0.000002815328847'));
        assertTrue(_contains(json, '"max_value":0.000002815328847'));
        // Must escape quotes inside malicious ERC-20 symbol
        assertTrue(_contains(json, 'cRECY\\",\\"injected\\":\\"true'));
    }

    function test_M07_L01_FactoryNoLingeringAdminAtomicUpgradeAndPagination() public {
        vm.prank(protocolSafe);
        address proxy =
            factory.deployProxy("Recy Hub Salvador", "RECY-SSA", address(crecy), protocolSafe, 7 days, 40, 20, 30, 10);

        RecyReport hub = RecyReport(proxy);

        // ProtocolSafe/caller does NOT receive lingering proxy-level roles; factory governs proxy exclusively
        assertTrue(hub.hasRole(hub.DEFAULT_ADMIN_ROLE(), address(factory)));
        assertFalse(hub.hasRole(hub.DEFAULT_ADMIN_ROLE(), protocolSafe));
        assertFalse(hub.hasRole(hub.RECYCLER_ROLE(), protocolSafe));

        // Atomic upgradeToAndCall via upgradeProxyAndCall executes reinitializer(2)
        RecyReportUpgradeTarget implV2 = new RecyReportUpgradeTarget();
        vm.prank(protocolSafe);
        factory.upgradeProxyAndCall(proxy, address(implV2), abi.encodeCall(RecyReportUpgradeTarget.migrateV2, (42)));
        assertEq(RecyReportUpgradeTarget(proxy).migratedFlag(), 42);

        // Pagination overflow check (L-01)
        (address[] memory page, uint256 total) = factory.getDeployedProxiesPaginated(1, type(uint256).max);
        assertEq(total, 1);
        assertEq(page.length, 0);
    }

    function _contains(string memory haystack, string memory needle) internal pure returns (bool) {
        bytes memory h = bytes(haystack);
        bytes memory n = bytes(needle);
        if (n.length == 0 || n.length > h.length) return false;
        for (uint256 i = 0; i <= h.length - n.length; i++) {
            bool matchFound = true;
            for (uint256 j = 0; j < n.length; j++) {
                if (h[i + j] != n[j]) {
                    matchFound = false;
                    break;
                }
            }
            if (matchFound) return true;
        }
        return false;
    }
}
