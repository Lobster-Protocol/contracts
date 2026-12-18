// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.20;

import {BatchSwapFixture} from "./helpers/BatchSwapFixture.sol";
import {SwapCalldata} from "./helpers/SwapCalldata.sol";
import {MintParams} from "../src/interfaces/uniswapV3/IUniswapV3MintCallback.sol";
import {IProxyErrors} from "../src/interfaces/IProxyErrors.sol";
import {VaultSettings} from "../src/base/VaultSettings.sol";
import {PoolKey as ProxyPoolKey} from "../src/interfaces/uniswapV4/IPoolManagerMinimal.sol";

/// @dev {VaultSettings} alone, to drive the add cooldown with nothing else in the way
contract AddCooldownHarness is VaultSettings {
    function useAddCooldown() external {
        _useAddCooldown(msg.sender);
    }
}

/// @notice The per-vault cooldowns ({VaultSettings}): one between `swap` calls, one between liquidity adds.
/// They are independent, so a rebalance (swap, burn, collect, mint) runs back to back; removing and
/// collecting never wait; a `swap` call that loops neither waits nor starts the swap cooldown, because
/// it must lose nothing, unless the vault turned the loss check off. A vault may allow a row of several
/// adds per add cooldown. The V4 add path is tested in LobsterV4Liquidity.t.sol.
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
        _setCooldowns(vault, swapCooldown, addCooldown, 0);
    }

    function _setCooldowns(address vault, uint32 swapCooldown, uint32 addCooldown, uint8 addsPerCooldown) internal {
        vm.prank(vault);
        proxy.setCooldowns(swapCooldown, addCooldown, addsPerCooldown);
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
        (,, lastSwap,,,) = proxy.cooldownsOf(vault);
    }

    function _lastAdd(address vault) internal view returns (uint32 lastAdd) {
        (,,, lastAdd,,) = proxy.cooldownsOf(vault);
    }

    function _recentAdds(address vault) internal view returns (uint8 recentAdds) {
        (,,,,, recentAdds) = proxy.cooldownsOf(vault);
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
        emit VaultSettings.CooldownsSet(user, 1200, 600, 3);
        _setCooldowns(user, 1200, 600, 3);

        (
            uint32 swapCooldown,
            uint32 addCooldown,
            uint32 lastSwap,
            uint32 lastAdd,
            uint8 addsPerCooldown,
            uint8 recentAdds
        ) = proxy.cooldownsOf(user);
        assertEq(swapCooldown, 1200, "swap cooldown");
        assertEq(addCooldown, 600, "add cooldown");
        assertEq(lastSwap, 0, "lastSwap");
        assertEq(lastAdd, 0, "lastAdd");
        assertEq(addsPerCooldown, 3, "adds per cooldown");
        assertEq(recentAdds, 0, "recentAdds");
        (swapCooldown, addCooldown,,, addsPerCooldown,) = proxy.cooldownsOf(other);
        assertEq(swapCooldown, 0, "another vault's swap cooldown changed");
        assertEq(addCooldown, 0, "another vault's add cooldown changed");
        assertEq(addsPerCooldown, 0, "another vault's adds per cooldown changed");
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
    // Adds per cooldown: a row of adds, then the cooldown
    // ---------------------------------------------------------------------------------------------

    /// @notice With 3 adds per cooldown, one batch mints 3 times; the 4th add waits the cooldown from
    /// the last, then starts a new row
    function test_addsPerCooldown_allowsARowOfAdds_thenWaits() public {
        _setCooldowns(user, 0, ADD_COOLDOWN, 3);
        uint256 t0 = vm.getBlockTimestamp();
        _mint();
        _mint();
        _mint();
        assertEq(_recentAdds(user), 3, "recentAdds");
        assertEq(_lastAdd(user), t0, "lastAdd");
        _expectMintWaits();

        vm.warp(t0 + ADD_COOLDOWN - 1);
        _expectMintWaits();
        vm.warp(t0 + ADD_COOLDOWN);
        _mint();
        assertEq(_recentAdds(user), 1, "a whole cooldown without an add did not start a new row");
    }

    /// @notice 0, the default, and 1 both allow one add per cooldown
    function test_addsPerCooldown_zeroAndOneAllowOneAdd() public {
        _setCooldowns(user, 0, ADD_COOLDOWN, 0);
        uint256 t0 = vm.getBlockTimestamp();
        _mint();
        _expectMintWaits();

        vm.warp(t0 + ADD_COOLDOWN);
        _setCooldowns(user, 0, ADD_COOLDOWN, 1);
        _mint();
        _expectMintWaits();
    }

    /// @notice A row goes on while adds come less than a cooldown apart, so a new row never starts
    /// right where the last one began: that would allow twice the adds in a burst, across the boundary
    function test_addsPerCooldown_aRowEndsOnlyAfterAWholePause() public {
        _setCooldowns(user, 0, ADD_COOLDOWN, 2);
        uint256 t0 = vm.getBlockTimestamp();
        _mint();
        vm.warp(t0 + ADD_COOLDOWN - 1);
        _mint();

        // A cooldown after the row's first add, its last is still too recent
        vm.warp(t0 + ADD_COOLDOWN);
        _expectMintWaits();
        vm.warp(t0 + 2 * ADD_COOLDOWN - 2);
        _expectMintWaits();
        vm.warp(t0 + 2 * ADD_COOLDOWN - 1);
        _mint();
        _mint();
        _expectMintWaits();
    }

    /// @notice New values apply to the current row: lowering below what it holds stops it, raising
    /// lets it go on at once
    function test_addsPerCooldown_changesApplyToTheCurrentRow() public {
        _setCooldowns(user, 0, ADD_COOLDOWN, 3);
        _mint();
        _mint();
        _setCooldowns(user, 0, ADD_COOLDOWN, 1);
        _expectMintWaits();
        _setCooldowns(user, 0, ADD_COOLDOWN, 3);
        _mint();
        _expectMintWaits();
    }

    /// @notice Without an add cooldown, adds are neither limited nor counted
    function test_addsPerCooldown_withoutACooldown_countsNothing() public {
        _setCooldowns(user, 0, 0, 1);
        _mint();
        _mint();
        _mint();
        assertEq(_recentAdds(user), 0, "recentAdds");
        assertEq(_lastAdd(user), 0, "lastAdd");
    }

    /// @notice Whatever the timing, and with the settings changed at any point, the add cooldown turned off
    /// included: an add passes exactly when the vault's current row (adds each less than `addCooldown`
    /// after the one before) is not full yet, and with the same settings, no period of `addCooldown`
    /// seconds holds more adds than a row may
    function testFuzz_addsPerCooldown_passesExactlyWhileTheRowIsNotFull(
        uint8[2] memory addsPerCooldown,
        uint32[2] memory addCooldown,
        uint32[24] memory gaps,
        uint256 changeAt
    )
        public
    {
        // The settings before the change, and after it; the first ones always have an add cooldown
        for (uint256 k = 0; k < 2; k++) {
            addsPerCooldown[k] = uint8(bound(addsPerCooldown[k], 0, 4));
            addCooldown[k] = uint32(bound(addCooldown[k], k == 0 ? 1 : 0, 1 days));
        }
        changeAt = bound(changeAt, 0, gaps.length); // gaps.length: no change
        AddCooldownHarness settings = new AddCooldownHarness();
        vm.prank(user);
        settings.setCooldowns(0, addCooldown[0], addsPerCooldown[0]);

        uint256[] memory passed = new uint256[](gaps.length);
        uint256 count;
        uint256 passedBeforeTheChange;
        // The model: how many adds the current row holds, and when the last counted one ran (0: none)
        uint256 row;
        uint256 last;
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i = 0; i < gaps.length; i++) {
            if (i == changeAt) {
                vm.prank(user);
                settings.setCooldowns(0, addCooldown[1], addsPerCooldown[1]);
                passedBeforeTheChange = count;
            }
            uint256 k = i < changeAt ? 0 : 1;
            // Two gaps in three shorter than the cooldown, so that rows fill up
            t += bound(gaps[i], 0, uint256(addCooldown[k] == 0 ? 1 hours : addCooldown[k]) * 3 / 2);
            vm.warp(t);

            // Without an add cooldown, every add passes and nothing is counted
            bool counted = addCooldown[k] != 0;
            if (counted && (last == 0 || t >= last + addCooldown[k])) row = 0;
            bool rowFull = counted && row >= (addsPerCooldown[k] == 0 ? 1 : addsPerCooldown[k]);

            vm.prank(user);
            try settings.useAddCooldown() {
                assertFalse(rowFull, "passed with the row full");
                if (counted) (row, last) = (row + 1, t);
                passed[count++] = t;
            } catch (bytes memory reason) {
                assertEq(bytes4(reason), IProxyErrors.AddCooldownActive.selector, "unexpected revert");
                assertTrue(rowFull, "refused with the row not full");
            }
            (,,, uint32 lastAdd,, uint8 recentAdds) = settings.cooldownsOf(user);
            assertEq(recentAdds, row, "recentAdds");
            assertEq(lastAdd, last, "lastAdd");
        }
        if (changeAt == gaps.length) passedBeforeTheChange = count;

        _assertNoPeriodHoldsMore(passed, 0, passedBeforeTheChange, addCooldown[0], addsPerCooldown[0]);
        _assertNoPeriodHoldsMore(passed, passedBeforeTheChange, count, addCooldown[1], addsPerCooldown[1]);
    }

    /// @dev No `addCooldown` seconds in `passed[from:to]` hold more adds than a row of `addsPerCooldown`
    /// (0: one) may; with no add cooldown, nothing to check. The busiest period starts at an add.
    function _assertNoPeriodHoldsMore(
        uint256[] memory passed,
        uint256 from,
        uint256 to,
        uint32 addCooldown,
        uint8 addsPerCooldown
    )
        internal
        pure
    {
        if (addCooldown == 0) return;
        uint256 rowSize = addsPerCooldown == 0 ? 1 : addsPerCooldown;
        for (uint256 i = from; i < to; i++) {
            uint256 inPeriod = 0;
            for (uint256 j = i; j < to && passed[j] < passed[i] + addCooldown; j++) {
                inPeriod++;
            }
            assertLe(inPeriod, rowSize, "more adds in one cooldown than a row may hold");
        }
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
