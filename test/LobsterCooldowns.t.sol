// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.20;

import {BatchSwapFixture} from "./helpers/BatchSwapFixture.sol";
import {SwapCalldata} from "./helpers/SwapCalldata.sol";
import {MintParams} from "../src/interfaces/uniswapV3/IUniswapV3MintCallback.sol";
import {IProxyErrors} from "../src/interfaces/IProxyErrors.sol";
import {VaultSettings} from "../src/base/VaultSettings.sol";
import {PoolKey as ProxyPoolKey} from "../src/interfaces/uniswapV4/IPoolManagerMinimal.sol";

/// @notice The per-vault cooldowns ({VaultSettings}): one between `swap` calls, one between liquidity adds.
/// They are independent, so a rebalance (swap, burn, collect, mint) runs back to back; removing and
/// collecting never wait; a `swap` call that loops neither waits nor starts the swap cooldown, because
/// it must lose nothing, unless the vault turned the loss check off. The V4 add path is tested in LobsterV4Liquidity.t.sol.
contract LobsterCooldownsTest is BatchSwapFixture {
    uint32 constant SWAP_COOLDOWN = 1200;
    uint32 constant ADD_COOLDOWN = 1200;
    int24 constant LOWER = -600;
    int24 constant UPPER = 600;

    address other = makeAddr("other vault");
    address pusher = makeAddr("pusher");

    function setUp() public override {
        super.setUp();
        // The user may also mint on the V3 pool
        _allow(user, proxy.v3Key(address(v3Pool)), MINT | SWAP);
        // A second vault on the same proxy
        token0.mint(other, 1000e18);
        token1.mint(other, 1000e18);
        vm.startPrank(other);
        token0.approve(address(proxy), type(uint256).max);
        token1.approve(address(proxy), type(uint256).max);
        vm.stopPrank();
        _allow(other, proxy.v3Key(address(v3Pool)), SWAP);
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _setCooldowns(address vault, uint32 swapCooldown, uint32 addCooldown) internal {
        vm.prank(vault);
        proxy.setCooldowns(swapCooldown, addCooldown);
    }

    function _swap(address vault) internal {
        _swapAs(vault, _batch(_v3In(address(token0), address(token1), 1e18, 0)));
    }

    function _expectSwapWaits(address vault) internal {
        bytes memory data =
            SwapCalldata.encode(vm.getBlockTimestamp(), _batch(_v3In(address(token0), address(token1), 1e18, 0)));
        vm.prank(vault);
        vm.expectRevert(IProxyErrors.SwapCooldownActive.selector);
        proxy.swap(data);
    }

    function _mintParams() internal view returns (MintParams memory) {
        return MintParams({
            token0: address(token0),
            token1: address(token1),
            fee: FEE,
            tickLower: LOWER,
            tickUpper: UPPER,
            amount0Desired: 10e18,
            amount1Desired: 10e18,
            amount0Min: 0,
            amount1Min: 0,
            recipient: user,
            deadline: vm.getBlockTimestamp()
        });
    }

    function _mint() internal {
        vm.prank(user);
        proxy.mint(_mintParams());
    }

    function _expectMintWaits() internal {
        MintParams memory params = _mintParams();
        vm.prank(user);
        vm.expectRevert(IProxyErrors.AddCooldownActive.selector);
        proxy.mint(params);
    }

    /// @dev The vault exits its V3 position directly on the pool, as in production: burn, then collect
    function _burnAndCollect() internal {
        bytes32 positionKey = keccak256(abi.encodePacked(user, LOWER, UPPER));
        (uint128 liquidity,,,,) = v3Pool.positions(positionKey);
        vm.startPrank(user);
        v3Pool.burn(LOWER, UPPER, liquidity);
        v3Pool.collect(user, LOWER, UPPER, type(uint128).max, type(uint128).max);
        vm.stopPrank();
    }

    function _lastSwap(address vault) internal view returns (uint32 lastSwap) {
        (,, lastSwap,) = proxy.cooldownsOf(vault);
    }

    function _lastAdd(address vault) internal view returns (uint32 lastAdd) {
        (,,, lastAdd) = proxy.cooldownsOf(vault);
    }

    /// @dev Someone else buys token1 on the V4 pool, so token1 is dearer there than on V3: an arbitrage
    function _skewV4() internal {
        token0.mint(pusher, 100e18);
        vm.prank(pusher);
        token0.approve(address(proxy), type(uint256).max);
        _allow(pusher, proxy.v4Key(cleanKey), SWAP);
        _swapAs(pusher, _batch(_v4In(cleanKey, true, 100e18, 0)));
    }

    // ---------------------------------------------------------------------------------------------
    // Configuration
    // ---------------------------------------------------------------------------------------------

    /// @notice A vault sets its own cooldowns, and only its own
    function test_setCooldowns_storesTheCallersOnly() public {
        vm.expectEmit(true, false, false, true, address(proxy));
        emit VaultSettings.CooldownsSet(user, 1200, 600);
        _setCooldowns(user, 1200, 600);

        (uint32 swapCooldown, uint32 addCooldown, uint32 lastSwap, uint32 lastAdd) = proxy.cooldownsOf(user);
        assertEq(swapCooldown, 1200, "swap cooldown");
        assertEq(addCooldown, 600, "add cooldown");
        assertEq(lastSwap, 0, "lastSwap");
        assertEq(lastAdd, 0, "lastAdd");
        (swapCooldown, addCooldown,,) = proxy.cooldownsOf(other);
        assertEq(swapCooldown, 0, "another vault's swap cooldown changed");
        assertEq(addCooldown, 0, "another vault's add cooldown changed");
    }

    /// @notice No cooldown by default: swaps and mints run back to back, and nothing is recorded
    function test_noCooldownByDefault() public {
        _swap(user);
        _swap(user);
        _mint();
        _mint();
        assertEq(_lastSwap(user), 0, "a swap was recorded without a cooldown");
        assertEq(_lastAdd(user), 0, "an add was recorded without a cooldown");
    }

    // ---------------------------------------------------------------------------------------------
    // Swap cooldown
    // ---------------------------------------------------------------------------------------------

    /// @notice After a swap, the vault's next swap waits exactly the cooldown
    function test_swapCooldown_nextSwapWaits() public {
        _setCooldowns(user, SWAP_COOLDOWN, 0);
        uint256 t0 = vm.getBlockTimestamp();
        _swap(user);
        assertEq(_lastSwap(user), t0, "lastSwap");

        _expectSwapWaits(user);
        vm.warp(t0 + SWAP_COOLDOWN - 1);
        _expectSwapWaits(user);
        vm.warp(t0 + SWAP_COOLDOWN);
        _swap(user);
        assertEq(_lastSwap(user), t0 + SWAP_COOLDOWN, "lastSwap not moved on");
    }

    /// @notice A V4 swap and a V3 swap count the same: the cooldown is per vault, not per pool
    function test_swapCooldown_coversEveryPool() public {
        _setCooldowns(user, SWAP_COOLDOWN, 0);
        _swapAs(user, _batch(_v4In(cleanKey, true, 1e18, 0)));
        _expectSwapWaits(user);
    }

    /// @notice One vault's cooldown never holds back another vault
    function test_swapCooldown_isPerVault() public {
        _setCooldowns(user, SWAP_COOLDOWN, 0);
        _swap(user);
        _swap(other);
        _swap(other);
        _expectSwapWaits(user);
    }

    /// @notice A call that reverts starts no cooldown
    function test_swapCooldown_aFailedSwapStartsNone() public {
        _setCooldowns(user, SWAP_COOLDOWN, 0);
        bytes memory data =
            SwapCalldata.encode(vm.getBlockTimestamp(), _batch(_v3In(address(token0), address(token1), 1e18, 2e18)));
        vm.prank(user);
        vm.expectRevert(IProxyErrors.TooLittleReceived.selector);
        proxy.swap(data);
        _swap(user);
    }

    /// @notice Setting the cooldown to 0 lifts it at once; raising it applies from the last swap
    function test_swapCooldown_changesApplyFromTheLastSwap() public {
        _setCooldowns(user, SWAP_COOLDOWN, 0);
        uint256 t0 = vm.getBlockTimestamp();
        _swap(user);
        _setCooldowns(user, 0, 0);
        _swap(user);

        // The swap made with no cooldown was not recorded: the last recorded one is still at t0
        _setCooldowns(user, 600, 0);
        _expectSwapWaits(user);
        vm.warp(t0 + 600);
        _swap(user);
        _setCooldowns(user, 2 * SWAP_COOLDOWN, 0);
        vm.warp(t0 + 600 + SWAP_COOLDOWN);
        _expectSwapWaits(user);
        vm.warp(t0 + 600 + 2 * SWAP_COOLDOWN);
        _swap(user);
    }

    // ---------------------------------------------------------------------------------------------
    // Calls that loop: no cooldown, because they must lose nothing
    // ---------------------------------------------------------------------------------------------

    /// @notice An arbitrage runs during the swap cooldown and does not restart it
    function test_loopingCall_arbitrageSkipsTheCooldown() public {
        _setCooldowns(user, SWAP_COOLDOWN, 0);
        uint256 t0 = vm.getBlockTimestamp();
        _swap(user);
        _skewV4();

        vm.warp(t0 + 1);
        uint256 before0 = token0.balanceOf(user);
        _swapAs(user, _batch(_parkedV3(address(token0), address(token1), 5e18), _heldV4(cleanKey, false)));
        assertGt(token0.balanceOf(user), before0, "the arbitrage made no profit");
        assertEq(_lastSwap(user), t0, "the arbitrage restarted the cooldown");
        _expectSwapWaits(user);
    }

    /// @notice A loop that loses is still refused, by the loss check, cooldown or not
    function test_loopingCall_thatLosesIsStillRefused() public {
        _setCooldowns(user, SWAP_COOLDOWN, 0);
        _swap(user);
        bytes memory data = SwapCalldata.encode(
            vm.getBlockTimestamp(),
            _batch(_parkedV3(address(token0), address(token1), 1e18), _heldV3(address(token1), address(token0)))
        );
        vm.prank(user);
        vm.expectRevert(IProxyErrors.LossyLoop.selector);
        proxy.swap(data);
    }

    /// @notice With the loss check off, a looping call can lose, so it waits for the swap cooldown and
    /// restarts it like any other swap
    function test_loopingCall_withTheLossCheckOff_waitsForTheCooldown() public {
        _setCooldowns(user, SWAP_COOLDOWN, 0);
        vm.prank(user);
        proxy.setLoopCheck(false);
        uint256 t0 = vm.getBlockTimestamp();
        _swap(user);
        _skewV4();

        bytes memory arbitrage = SwapCalldata.encode(
            t0 + SWAP_COOLDOWN, _batch(_parkedV3(address(token0), address(token1), 5e18), _heldV4(cleanKey, false))
        );
        vm.warp(t0 + 1);
        vm.prank(user);
        vm.expectRevert(IProxyErrors.SwapCooldownActive.selector);
        proxy.swap(arbitrage);

        vm.warp(t0 + SWAP_COOLDOWN);
        vm.prank(user);
        proxy.swap(arbitrage);
        assertEq(_lastSwap(user), t0 + SWAP_COOLDOWN, "the looping call did not restart the cooldown");
    }

    function _parkedV3(
        address tokenIn,
        address tokenOut,
        uint256 amount
    )
        internal
        pure
        returns (SwapCalldata.Leg memory leg)
    {
        leg = _v3In(tokenIn, tokenOut, amount, 0);
        leg.park = true;
    }

    function _heldV3(address tokenIn, address tokenOut) internal pure returns (SwapCalldata.Leg memory leg) {
        leg = _v3In(tokenIn, tokenOut, 0, 0);
        leg.held = true;
    }

    function _heldV4(ProxyPoolKey memory key, bool zeroForOne) internal pure returns (SwapCalldata.Leg memory leg) {
        leg = _v4In(key, zeroForOne, 0, 0);
        leg.held = true;
    }

    // ---------------------------------------------------------------------------------------------
    // Add cooldown (V3 mint here; V4 adds in LobsterV4Liquidity.t.sol)
    // ---------------------------------------------------------------------------------------------

    /// @notice After a mint, the next mint waits, through either entry point
    function test_addCooldown_nextMintWaits() public {
        _setCooldowns(user, 0, ADD_COOLDOWN);
        uint256 t0 = vm.getBlockTimestamp();
        _mint();
        assertEq(_lastAdd(user), t0, "lastAdd");

        _expectMintWaits();
        MintParams memory params = _mintParams();
        vm.prank(user);
        vm.expectRevert(IProxyErrors.AddCooldownActive.selector);
        proxy.mintWithRecording(params);

        vm.warp(t0 + ADD_COOLDOWN - 1);
        _expectMintWaits();
        vm.warp(t0 + ADD_COOLDOWN);
        _mint();
    }

    /// @notice Burning and collecting never wait, and never start a cooldown
    function test_addCooldown_exitsNeverWait() public {
        _setCooldowns(user, SWAP_COOLDOWN, ADD_COOLDOWN);
        _mint();
        _burnAndCollect();
        _expectMintWaits();
        assertEq(_lastSwap(user), 0, "an exit started the swap cooldown");
    }

    // ---------------------------------------------------------------------------------------------
    // The two cooldowns are independent: a rebalance runs back to back
    // ---------------------------------------------------------------------------------------------

    /// @notice swap, burn, collect, mint in one go; the next rebalance waits for both cooldowns
    function test_rebalance_runsBackToBack_thenWaits() public {
        _setCooldowns(user, SWAP_COOLDOWN, ADD_COOLDOWN);
        _mint(); // the position to rebalance
        uint256 t1 = vm.getBlockTimestamp() + ADD_COOLDOWN;
        vm.warp(t1);

        // The rebalance, in one block
        _swap(user);
        _burnAndCollect();
        _mint();
        assertEq(_lastSwap(user), t1, "lastSwap");
        assertEq(_lastAdd(user), t1, "lastAdd");

        // Straight after: the exits still run, the swap and the mint wait
        _expectSwapWaits(user);
        _burnAndCollect();
        _expectMintWaits();

        // One cooldown later, the whole rebalance runs again
        vm.warp(t1 + SWAP_COOLDOWN);
        _swap(user);
        _mint();
    }

    /// @notice A swap does not hold back a mint, nor a mint a swap
    function test_swapAndAddCooldowns_areIndependent() public {
        _setCooldowns(user, SWAP_COOLDOWN, ADD_COOLDOWN);
        _mint();
        _swap(user);
        _expectMintWaits();
        _expectSwapWaits(user);
    }
}
