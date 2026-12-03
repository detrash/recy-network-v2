// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {CRecy} from "../src/CRecy.sol";
import {cRECYStaking} from "../src/cRECYStaking.sol";
import {RecyDistribution} from "../src/RecyDistribution.sol";
import {DetrashDirectOTC} from "../src/DetrashDirectOTC.sol";

contract MockToken is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory name_, string memory symbol_, uint8 dec_) ERC20(name_, symbol_) {
        _dec = dec_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockReportHub {
    uint256 public total;
    uint256 public claimed;
    bool public shouldRevert;

    function setRewards(uint256 _total, uint256 _claimed) external {
        total = _total;
        claimed = _claimed;
    }

    function setShouldRevert(bool _shouldRevert) external {
        shouldRevert = _shouldRevert;
    }

    function rewardTotal() external view returns (uint256) {
        require(!shouldRevert, "Hub broken");
        return total;
    }

    function rewardClaimed() external view returns (uint256) {
        require(!shouldRevert, "Hub broken");
        return claimed;
    }
}

contract Batch1V2HardeningTest is Test {
    CRecy internal crecy;
    MockToken internal usdc;
    MockToken internal strayToken;
    cRECYStaking internal staking;
    RecyDistribution internal dist;
    DetrashDirectOTC internal otc;

    address internal protocolSafe = makeAddr("protocolSafe");
    address internal treasurySafe = makeAddr("treasurySafe");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    bytes32 internal constant TERMS_V1 = keccak256("DETRASH_OTC_TERMS_V1");
    bytes32 internal constant TERMS_V2 = keccak256("DETRASH_OTC_TERMS_V2");

    function setUp() public {
        crecy = new CRecy(treasurySafe, 500_000 ether);
        usdc = new MockToken("USD Coin", "USDC", 6);
        strayToken = new MockToken("Stray", "STR", 18);

        staking = new cRECYStaking(address(crecy), protocolSafe, 2 days, 100_000 ether);
        dist = new RecyDistribution(address(crecy), protocolSafe);
        otc = new DetrashDirectOTC(protocolSafe, address(crecy), treasurySafe, treasurySafe, TERMS_V1);

        crecy.setMinter(address(dist), true);

        vm.startPrank(treasurySafe);
        crecy.transfer(alice, 20_000 ether);
        crecy.transfer(bob, 20_000 ether);
        crecy.transfer(protocolSafe, 10_000 ether);
        crecy.approve(address(otc), 50_000 ether);
        vm.stopPrank();
    }

    function test_H04_NoUnfundedDebtAndNoFirstClaimerBankRun() public {
        vm.startPrank(alice);
        crecy.approve(address(staking), 10_000 ether);
        staking.stake(10_000 ether);
        vm.stopPrank();

        vm.startPrank(bob);
        crecy.approve(address(staking), 10_000 ether);
        staking.stake(10_000 ether);
        vm.stopPrank();

        // Zero reserve => zero unfunded emissions
        vm.warp(block.timestamp + 30 days);
        assertEq(staking.pendingRewards(alice), 0);
        assertEq(staking.pendingRewards(bob), 0);

        // Fund reserve with 2,200 cRECY (splits 1,500 base / 700 milestone)
        vm.startPrank(protocolSafe);
        crecy.approve(address(staking), 2_200 ether);
        staking.notifyRewardAmount(2_200 ether);
        vm.stopPrank();

        // Advance 365 days: both earn identical pro-rata rewards
        vm.warp(block.timestamp + 365 days);

        uint256 aliceBefore = crecy.balanceOf(alice);
        vm.prank(alice);
        staking.claimRewards();
        uint256 alicePaid = crecy.balanceOf(alice) - aliceBefore;

        uint256 bobBefore = crecy.balanceOf(bob);
        vm.prank(bob);
        staking.claimRewards();
        uint256 bobPaid = crecy.balanceOf(bob) - bobBefore;

        assertGt(alicePaid, 0);
        assertEq(alicePaid, bobPaid);
        assertGe(
            crecy.balanceOf(address(staking)),
            staking.totalStaked() + staking.rewardReserve() + staking.allocatedRewards()
        );
    }

    function test_H04_StakingCapAndPauseAllowUnstake() public {
        vm.prank(protocolSafe);
        staking.setMaxTotalStaked(15_000 ether);

        vm.startPrank(alice);
        crecy.approve(address(staking), 20_000 ether);
        vm.expectRevert(abi.encodeWithSelector(cRECYStaking.ExceedsStakingCap.selector, 20_000 ether, 15_000 ether));
        staking.stake(20_000 ether);

        staking.stake(10_000 ether);
        vm.stopPrank();

        vm.prank(protocolSafe);
        staking.pause();

        // Unstaking stays open even while paused
        vm.prank(alice);
        staking.unstake(10_000 ether);
        assertEq(staking.stakedBalanceOf(alice), 0);
    }

    function test_M09_UnstakeTranchePreservesChronologicalLIFO() public {
        uint256 t0 = vm.getBlockTimestamp();

        vm.startPrank(alice);
        crecy.approve(address(staking), 600 ether);
        staking.stake(100 ether);

        vm.warp(t0 + 10 days);
        staking.stake(200 ether);

        vm.warp(t0 + 20 days);
        staking.stake(300 ether);

        // Remove middle tranche (index 1)
        staking.unstakeTranche(1, 200 ether);

        cRECYStaking.StakeTranche[] memory tranches = staking.getUserTranches(alice);
        assertEq(tranches.length, 2);
        assertEq(tranches[0].depositTime, t0);
        assertEq(tranches[1].depositTime, t0 + 20 days);

        // LIFO unstake must deduct from newest tranche (t0 + 20 days), keeping oldest intact
        staking.unstake(50 ether);
        tranches = staking.getUserTranches(alice);
        assertEq(tranches[0].amount, 100 ether);
        assertEq(tranches[1].amount, 250 ether);
        vm.stopPrank();
    }

    function test_L05_StakingRescueBlocksCrecyAllowsOtherERC20() public {
        strayToken.mint(address(staking), 50 ether);

        vm.prank(protocolSafe);
        vm.expectRevert(cRECYStaking.CannotRescueCrecy.selector);
        staking.rescueERC20(address(crecy), treasurySafe, 1 ether);

        vm.prank(protocolSafe);
        staking.rescueERC20(address(strayToken), treasurySafe, 50 ether);
        assertEq(strayToken.balanceOf(treasurySafe), 50 ether);
    }

    function test_M08_L01_DistributionCapFaultIsolationAndPagination() public {
        MockReportHub goodHub = new MockReportHub();
        MockReportHub badHub = new MockReportHub();
        goodHub.setRewards(100_000 ether, 0);

        vm.startPrank(protocolSafe);
        dist.whitelistReportContract(address(goodHub), 10_000 ether);
        dist.whitelistReportContract(address(badHub), 10_000 ether);

        // Simulate one bricked hub
        badHub.setShouldRevert(true);

        // Batch mint isolates badHub and caps goodHub at 10,000 cRECY
        dist.mintTokensToAllReports();
        vm.stopPrank();

        assertEq(crecy.balanceOf(address(goodHub)), 10_000 ether);
        assertEq(crecy.balanceOf(address(badHub)), 0);

        // Pagination overflow check (L-01)
        (address[] memory page, uint256 total) = dist.getActiveReportContractsPaginated(1, type(uint256).max);
        assertEq(total, 2);
        assertEq(page.length, 1);
    }

    function test_M05_L01_OTCReenforcesUpdatedFloorAndTermsAtSettlement() public {
        vm.prank(protocolSafe);
        otc.configurePaymentToken(address(usdc), true, 100e6, 500_000); // $0.50 floor

        usdc.mint(alice, 1_000e6);
        vm.startPrank(alice);
        usdc.approve(address(otc), 1_000e6);
        uint256 propId = otc.createProposal(
            address(usdc), 500e6, 1_000 ether, uint64(block.timestamp + 2 days), TERMS_V1, bytes32("KYC-001")
        );
        vm.stopPrank();

        // Raise floor to $0.88/cRECY
        vm.prank(protocolSafe);
        otc.configurePaymentToken(address(usdc), true, 100e6, 880_000);

        (bool settleable,) = otc.canSettleProposal(propId);
        assertFalse(settleable);

        vm.prank(treasurySafe);
        vm.expectRevert(abi.encodeWithSelector(DetrashDirectOTC.BelowMinimumFloorPrice.selector, 500e6, 880e6));
        otc.acceptProposal(propId);

        // Restore floor, update terms hash => settlement must still revert
        vm.startPrank(protocolSafe);
        otc.configurePaymentToken(address(usdc), true, 100e6, 500_000);
        otc.setCommercialTermsHash(TERMS_V2);
        vm.stopPrank();

        vm.prank(treasurySafe);
        vm.expectRevert(abi.encodeWithSelector(DetrashDirectOTC.InvalidTermsHash.selector, TERMS_V1, TERMS_V2));
        otc.acceptProposal(propId);

        // Pagination overflow check (L-01)
        (uint256[] memory page, uint256 total) = otc.getBuyerProposalsPaginated(alice, 1, type(uint256).max);
        assertEq(total, 1);
        assertEq(page.length, 0);
    }
}
