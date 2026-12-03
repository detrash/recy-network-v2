// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "lib/forge-std/src/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RecyV4SwapAdapter, ISwapRouter02Minimal} from "../src/RecyV4SwapAdapter.sol";
import {PoolKey} from "../src/interfaces/IUniswapV4Minimal.sol";

contract PlainERC20 is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract FeeOnTransferERC20 is ERC20 {
    constructor() ERC20("FoT", "FOT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100; // 1% transfer fee
            super._update(from, address(0xdead), fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}

contract DummyPoolManager {
    function unlock(bytes calldata) external pure returns (bytes memory) {
        return "";
    }
}

contract PartialFillV3Router is ISwapRouter02Minimal {
    uint256 public spendBps = 7_000; // spends only 70% of amountIn on partial fill

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        override
        returns (uint256 amountOut)
    {
        uint256 toSpend = (params.amountIn * spendBps) / 10_000;
        IERC20(params.tokenIn).transferFrom(msg.sender, address(this), toSpend);
        amountOut = toSpend;
        PlainERC20(params.tokenOut).mint(params.recipient, amountOut);
    }

    function exactOutputSingle(ExactOutputSingleParams calldata params)
        external
        payable
        override
        returns (uint256 amountIn)
    {
        amountIn = params.amountOut;
        IERC20(params.tokenIn).transferFrom(msg.sender, address(this), amountIn);
        PlainERC20(params.tokenOut).mint(params.recipient, params.amountOut);
    }
}

contract RecyV4SwapAdapterV2HardeningTest is Test {
    DummyPoolManager internal pm;
    PartialFillV3Router internal v3;
    RecyV4SwapAdapter internal adapter;
    PlainERC20 internal tokenA;
    PlainERC20 internal tokenB;
    FeeOnTransferERC20 internal fot;

    address internal protocolSafe = makeAddr("protocolSafe");
    address internal trader = makeAddr("trader");
    address internal recipient = makeAddr("recipient");

    function setUp() public {
        pm = new DummyPoolManager();
        v3 = new PartialFillV3Router();
        adapter = new RecyV4SwapAdapter(address(pm), address(v3), protocolSafe);
        tokenA = new PlainERC20("Token A", "TKA");
        tokenB = new PlainERC20("Token B", "TKB");
        fot = new FeeOnTransferERC20();
    }

    function test_M11_V3ExactInputPartialFillRefundsUnspentTokens() public {
        tokenA.mint(trader, 1_000 ether);
        // Also seed 50 residual tokens to ensure refunds never dip into adapter residuals
        tokenA.mint(address(adapter), 50 ether);

        vm.startPrank(trader);
        tokenA.approve(address(adapter), 1_000 ether);
        uint256 out = adapter.exactInputSingle(
            ISwapRouter02Minimal.ExactInputSingleParams({
                tokenIn: address(tokenA),
                tokenOut: address(tokenB),
                fee: 3000,
                recipient: recipient,
                amountIn: 1_000 ether,
                amountOutMinimum: 700 ether,
                sqrtPriceLimitX96: 123456
            })
        );
        vm.stopPrank();

        assertEq(out, 700 ether);
        assertEq(tokenB.balanceOf(recipient), 700 ether);
        // Unspent 300 ether refunded to trader; adapter keeps exact 50 ether residual
        assertEq(tokenA.balanceOf(trader), 300 ether);
        assertEq(tokenA.balanceOf(address(adapter)), 50 ether);
    }

    function test_M11_FeeOnTransferRejectedOnExactInputAndExactOutput() public {
        fot.mint(trader, 1_000 ether);

        vm.startPrank(trader);
        fot.approve(address(adapter), 1_000 ether);

        vm.expectRevert(RecyV4SwapAdapter.FeeOnTransferNotSupported.selector);
        adapter.exactInputSingle(
            ISwapRouter02Minimal.ExactInputSingleParams({
                tokenIn: address(fot),
                tokenOut: address(tokenB),
                fee: 3000,
                recipient: recipient,
                amountIn: 100 ether,
                amountOutMinimum: 1,
                sqrtPriceLimitX96: 0
            })
        );

        vm.expectRevert(RecyV4SwapAdapter.FeeOnTransferNotSupported.selector);
        adapter.exactOutputSingle(
            ISwapRouter02Minimal.ExactOutputSingleParams({
                tokenIn: address(fot),
                tokenOut: address(tokenB),
                fee: 3000,
                recipient: recipient,
                amountOut: 50 ether,
                amountInMaximum: 100 ether,
                sqrtPriceLimitX96: 0
            })
        );
        vm.stopPrank();
    }

    function test_M11_RegisterV4PoolEmitsRemovedBeforeReplacingRoute() public {
        bytes32 rKey = adapter.routeKeyFor(address(tokenA), address(tokenB), 3000);

        vm.startPrank(protocolSafe);
        adapter.registerV4Pool(address(tokenA), address(tokenB), 3000, 60, address(0));

        // Replacing same (c0, c1, fee) with new tickSpacing/hooks must emit V4PoolRemoved first
        vm.expectEmit(true, false, false, false, address(adapter));
        emit RecyV4SwapAdapter.V4PoolRemoved(rKey);
        adapter.registerV4Pool(address(tokenA), address(tokenB), 3000, 120, address(0x1234));

        PoolKey memory updated = adapter.getV4PoolKey(address(tokenA), address(tokenB), 3000);
        assertEq(updated.tickSpacing, 120);
        assertEq(updated.hooks, address(0x1234));

        adapter.removeV4Pool(address(tokenA), address(tokenB), 3000);
        vm.expectRevert(RecyV4SwapAdapter.NoRouteConfigured.selector);
        adapter.removeV4Pool(address(tokenA), address(tokenB), 3000);
        vm.stopPrank();
    }

    function test_L08_ConstructorAndSetterRejectEOAs() public {
        vm.expectRevert(RecyV4SwapAdapter.InvalidContractAddress.selector);
        new RecyV4SwapAdapter(address(0x9999), address(v3), protocolSafe);

        vm.expectRevert(RecyV4SwapAdapter.InvalidContractAddress.selector);
        new RecyV4SwapAdapter(address(pm), address(0x9999), protocolSafe);

        vm.prank(protocolSafe);
        vm.expectRevert(RecyV4SwapAdapter.InvalidContractAddress.selector);
        adapter.setFallbackV3Router(address(0x9999));

        // Disabling fallback router with address(0) remains allowed
        vm.prank(protocolSafe);
        adapter.setFallbackV3Router(address(0));
        assertEq(adapter.fallbackV3Router(), address(0));
    }
}
