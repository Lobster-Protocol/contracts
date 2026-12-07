// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.20;

import {BatchSwapFixture} from "./helpers/BatchSwapFixture.sol";
import {SwapCalldata} from "./helpers/SwapCalldata.sol";
import {SwapFlags} from "../src/libraries/SwapFlags.sol";
import {IProxyErrors} from "../src/interfaces/IProxyErrors.sol";
import {VaultSettings} from "../src/base/VaultSettings.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/// @notice The loss check on loops ({UniswapSwapProxy-_requireNoLossOnLoop}). A `swap` call loops when a
/// leg's output is a token an earlier leg spent. Such a call must leave the caller with at least as much
/// of every token as it paid in: an arbitrage passes, while churning a pool's fee (A -> B -> A ...) and
/// buying high in one pool to sell low in another, inside one call, revert with `LossyLoop`. Calls
/// without a loop are not affected. The check is on by default, and each vault can turn it off for
/// itself (`setLoopCheck`).
/// @dev Pools start at price 1 (fixture). `_skewV4` makes token1 dearer on the V4 pool than on the V3
/// pool, which opens a real arbitrage: buy token1 on V3, sell it on V4.
contract LobsterLoopLossTest is BatchSwapFixture {
    address constant ETH = address(0);
    address pusher = makeAddr("pusher");

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    /// @dev Someone else buys token1 with token0 on the V4 pool, so token1 is worth about 1.21 token0
    /// there and still 1 on V3
    function _skewV4() internal {
        token0.mint(pusher, 100e18);
        vm.prank(pusher);
        token0.approve(address(proxy), type(uint256).max);
        _allow(pusher, proxy.v4Key(cleanKey), SWAP);
        _swapAs(pusher, _batch(_v4In(cleanKey, true, 100e18, 0)));
    }

    function _parked(SwapCalldata.Leg memory leg) internal pure returns (SwapCalldata.Leg memory) {
        leg.park = true;
        return leg;
    }

    function _held(SwapCalldata.Leg memory leg) internal pure returns (SwapCalldata.Leg memory) {
        leg.held = true;
        return leg;
    }

    function _legs(
        SwapCalldata.Leg memory a,
        SwapCalldata.Leg memory b,
        SwapCalldata.Leg memory c
    )
        internal
        pure
        returns (SwapCalldata.Leg[] memory legs)
    {
        legs = new SwapCalldata.Leg[](3);
        legs[0] = a;
        legs[1] = b;
        legs[2] = c;
    }

    function _expectLossyLoop(SwapCalldata.Leg[] memory legs, uint256 value) internal {
        bytes memory data = SwapCalldata.encode(block.timestamp, legs);
        vm.prank(user);
        vm.expectRevert(IProxyErrors.LossyLoop.selector);
        proxy.swap{value: value}(data);
    }

    function _swapValue(SwapCalldata.Leg[] memory legs, uint256 value) internal returns (uint256[] memory) {
        bytes memory data = SwapCalldata.encode(block.timestamp, legs);
        vm.prank(user);
        return proxy.swap{value: value}(data);
    }

    /// @dev `swap` data with an explicit token table, so a token can be listed twice
    function _raw(address[] memory table, bytes memory legs) internal view returns (bytes memory data) {
        data = bytes.concat(bytes4(SafeCast.toUint32(block.timestamp)), bytes1(SafeCast.toUint8(table.length)));
        for (uint256 i = 0; i < table.length; i++) {
            data = bytes.concat(data, bytes20(table[i]));
        }
        data = bytes.concat(data, legs);
    }

    function _table3(address a, address b, address c) internal pure returns (address[] memory t) {
        t = new address[](3);
        t[0] = a;
        t[1] = b;
        t[2] = c;
    }

    // ---------------------------------------------------------------------------------------------
    // Attack A: churning a pool's fee inside one call
    // ---------------------------------------------------------------------------------------------

    /// @notice token0 -> token1 -> token0 on one pool, through the proxy (PARK then HELD)
    function test_roundTripOnePool_parked_reverts() public {
        _expectLossyLoop(
            _batch(
                _parked(_v3In(address(token0), address(token1), 1e18, 0)),
                _held(_v3In(address(token1), address(token0), 0, 0))
            ),
            0
        );
    }

    /// @notice The same round trip, each leg paid by and delivered to the vault itself
    function test_roundTripOnePool_throughTheVault_reverts() public {
        _expectLossyLoop(
            _batch(
                _v3In(address(token0), address(token1), 1e18, 0), _v3In(address(token1), address(token0), 0.99e18, 0)
            ),
            0
        );
    }

    /// @notice The audit's churn: 100 legs back and forth on one pool, bound 0 (it lost 26% before)
    function test_churn100Legs_reverts() public {
        SwapCalldata.Leg[] memory legs = new SwapCalldata.Leg[](100);
        legs[0] = _parked(_v3In(address(token0), address(token1), 100e18, 0));
        for (uint256 i = 1; i < 100; i++) {
            (address tin, address tout) =
                i % 2 == 1 ? (address(token1), address(token0)) : (address(token0), address(token1));
            legs[i] = _held(_v3In(tin, tout, 0, 0));
            legs[i].park = i < 99;
        }
        _expectLossyLoop(legs, 0);
    }

    /// @notice Any size of round trip on one pool loses its fee, so it always reverts
    function testFuzz_roundTripOnePool_alwaysReverts(uint256 amount) public {
        amount = bound(amount, 1e6, 100e18);
        _expectLossyLoop(
            _batch(
                _parked(_v3In(address(token0), address(token1), amount, 0)),
                _held(_v3In(address(token1), address(token0), 0, 0))
            ),
            0
        );
    }

    // ---------------------------------------------------------------------------------------------
    // Attack B: buying in one pool and selling in another, inside one call
    // ---------------------------------------------------------------------------------------------

    /// @notice Buy token1 on V3, sell it on V4, both at the same price: the loop loses the fees
    function test_crossPoolCycle_reverts() public {
        _expectLossyLoop(
            _batch(_parked(_v3In(address(token0), address(token1), 10e18, 0)), _held(_v4In(cleanKey, false, 0, 0))), 0
        );
    }

    /// @notice Ten rounds of the cycle in one call (98% lost at a +-20% band before)
    function test_crossPoolCycle_tenRounds_reverts() public {
        SwapCalldata.Leg[] memory legs = new SwapCalldata.Leg[](20);
        for (uint256 i = 0; i < 10; i++) {
            legs[2 * i] = _parked(_v3In(address(token0), address(token1), i == 0 ? 10e18 : 0, 0));
            legs[2 * i].held = i > 0;
            legs[2 * i + 1] = _held(_v4In(cleanKey, false, 0, 0));
            legs[2 * i + 1].park = i < 9;
        }
        _expectLossyLoop(legs, 0);
    }

    /// @notice The cycle against the price the arbitrage below exploits, run the losing way: buy token1
    /// where it is dear (V4), sell it where it is cheap (V3)
    function test_buyHighSellLow_reverts() public {
        _skewV4();
        _expectLossyLoop(
            _batch(_parked(_v4In(cleanKey, true, 5e18, 0)), _held(_v3In(address(token1), address(token0), 0, 0))), 0
        );
    }

    // ---------------------------------------------------------------------------------------------
    // Arbitrage still works
    // ---------------------------------------------------------------------------------------------

    /// @notice Buy token1 where it is cheap (V3), sell it where it is dear (V4): the vault ends with more
    /// token0 and the same token1, so the loop passes
    function test_arbitrage_passes() public {
        _skewV4();
        uint256 t0 = token0.balanceOf(user);
        uint256 t1 = token1.balanceOf(user);
        _swapValue(
            _batch(_parked(_v3In(address(token0), address(token1), 5e18, 0)), _held(_v4In(cleanKey, false, 0, 0))), 0
        );
        assertGt(token0.balanceOf(user), t0, "the arbitrage made no profit");
        assertEq(token1.balanceOf(user), t1, "token1 changed");
        _assertProxyHoldsNothing();
    }

    /// @notice The same arbitrage with each leg paid by and delivered to the vault: the vault sells back
    /// a little less token1 than it bought (4.9 of about 4.98), so token1 ends higher too, and it passes
    function test_arbitrage_throughTheVault_passes() public {
        _skewV4();
        uint256 t0 = token0.balanceOf(user);
        uint256 t1 = token1.balanceOf(user);
        _swapValue(_batch(_v3In(address(token0), address(token1), 5e18, 0), _v4In(cleanKey, false, 4.9e18, 0)), 0);
        assertGt(token0.balanceOf(user), t0, "the arbitrage made no profit");
        assertGt(token1.balanceOf(user), t1, "token1 ended lower");
    }

    /// @notice ...but selling back more token1 than the call bought is a loss of token1, so it reverts,
    /// even though token0 ends higher
    function test_arbitrage_sellingMoreThanBought_reverts() public {
        _skewV4();
        _expectLossyLoop(_batch(_v3In(address(token0), address(token1), 5e18, 0), _v4In(cleanKey, false, 6e18, 0)), 0);
    }

    /// @notice A profitable loop cannot carry a loss elsewhere in the same call: here the call also
    /// spends native ETH for token1, so ETH ends lower and the whole call reverts
    function test_profitableLoop_withALossElsewhere_reverts() public {
        _skewV4();
        _expectLossyLoop(
            _legs(
                _parked(_v3In(address(token0), address(token1), 5e18, 0)),
                _held(_v4In(cleanKey, false, 0, 0)),
                _v4In(nativeKey, true, 1e18, 0)
            ),
            1e18
        );
    }

    // ---------------------------------------------------------------------------------------------
    // Tokens are compared by address
    // ---------------------------------------------------------------------------------------------

    /// @notice token0 listed at index 0 and again at index 2: the round trip 0 -> 1 -> 2 is still a loop
    function test_duplicateTableEntry_cannotHideALoop() public {
        bytes memory legs = bytes.concat(
            SwapCalldata.encodeLeg(_parked(_v3In(address(token0), address(token1), 1e18, 0)), 0, 1),
            SwapCalldata.encodeLeg(_held(_v3In(address(token1), address(token0), 0, 0)), 1, 2)
        );
        bytes memory data = _raw(_table3(address(token0), address(token1), address(token0)), legs);
        vm.prank(user);
        vm.expectRevert(IProxyErrors.LossyLoop.selector);
        proxy.swap(data);
    }

    /// @notice ...and what is paid under one entry and received under the other is summed per token, so
    /// a profitable arbitrage written that way passes
    function test_duplicateTableEntry_profitableLoopPasses() public {
        _skewV4();
        bytes memory legs = bytes.concat(
            SwapCalldata.encodeLeg(_parked(_v3In(address(token0), address(token1), 5e18, 0)), 0, 1),
            SwapCalldata.encodeLeg(_held(_v4In(cleanKey, false, 0, 0)), 1, 2)
        );
        bytes memory data = _raw(_table3(address(token0), address(token1), address(token0)), legs);
        uint256 t0 = token0.balanceOf(user);
        vm.prank(user);
        proxy.swap(data);
        assertGt(token0.balanceOf(user), t0, "the arbitrage made no profit");
        _assertProxyHoldsNothing();
    }

    // ---------------------------------------------------------------------------------------------
    // Native ETH
    // ---------------------------------------------------------------------------------------------

    /// @notice ETH -> token1 -> ETH, paid from msg.value: what is refunded of msg.value is not counted
    /// as received, only what the second leg delivered
    function test_nativeEthRoundTrip_reverts() public {
        _expectLossyLoop(_batch(_parked(_v4In(nativeKey, true, 1e18, 0)), _held(_v4In(nativeKey, false, 0, 0))), 2e18);
    }

    // ---------------------------------------------------------------------------------------------
    // Calls without a loop are not affected
    // ---------------------------------------------------------------------------------------------

    /// @notice A chain token0 -> token1 -> ETH with bound 0 pays two fees and runs: no token comes back
    function test_chainWithoutLoop_runs() public {
        uint256 eth = user.balance;
        _swapValue(
            _batch(_parked(_v3In(address(token0), address(token1), 1e18, 0)), _held(_v4In(nativeKey, false, 0, 0))), 0
        );
        assertGt(user.balance, eth, "no ETH received");
    }

    /// @notice Two independent trades through a shared token. Selling token1 first and then buying token1
    /// brings token1 back after it was spent: a loop, and token0 ends lower, so it reverts. The same two
    /// trades the other way round (buy token1, then sell token1) are a chain and run.
    function test_sharedTokenOrder_matters() public {
        _expectLossyLoop(_batch(_v4In(nativeKey, false, 1e18, 0), _v3In(address(token0), address(token1), 1e18, 0)), 0);
        _swapValue(_batch(_v3In(address(token0), address(token1), 1e18, 0), _v4In(nativeKey, false, 1e18, 0)), 0);
    }

    /// @notice A split of one input over two pools of the same pair is not a loop
    function test_splitOverTwoPools_runs() public {
        _swapValue(_batch(_v3In(address(token0), address(token1), 1e18, 0), _v4In(cleanKey, true, 1e18, 0)), 0);
    }

    // ---------------------------------------------------------------------------------------------
    // Turning the check off, per vault
    // ---------------------------------------------------------------------------------------------

    function _setLoopCheck(address vault, bool enabled) internal {
        vm.prank(vault);
        proxy.setLoopCheck(enabled);
    }

    /// @dev token0 -> token1 -> token0 on the V3 pool, through the proxy: a loop that loses the fee twice
    function _roundTrip() internal view returns (SwapCalldata.Leg[] memory) {
        return _batch(
            _parked(_v3In(address(token0), address(token1), 1e18, 0)),
            _held(_v3In(address(token1), address(token0), 0, 0))
        );
    }

    /// @notice Every vault has the check on until it turns it off
    function test_loopCheck_isOnByDefault() public view {
        assertTrue(proxy.loopCheckOf(user), "off for the user");
        assertTrue(proxy.loopCheckOf(pusher), "off for another vault");
    }

    /// @notice A vault turns the check off and on for itself only
    function test_setLoopCheck_storesTheCallersOnly() public {
        vm.expectEmit(address(proxy));
        emit VaultSettings.LoopCheckSet(user, false);
        _setLoopCheck(user, false);
        assertFalse(proxy.loopCheckOf(user), "still on for the user");
        assertTrue(proxy.loopCheckOf(pusher), "turned off for another vault");

        vm.expectEmit(address(proxy));
        emit VaultSettings.LoopCheckSet(user, true);
        _setLoopCheck(user, true);
        assertTrue(proxy.loopCheckOf(user), "not back on");
    }

    /// @notice With the check off, a loop that loses runs (and loses); turned back on, it reverts again
    function test_loopCheckOff_lossyLoopRuns_andOnAgainReverts() public {
        _setLoopCheck(user, false);
        uint256 t0 = token0.balanceOf(user);
        uint256 t1 = token1.balanceOf(user);
        _swapValue(_roundTrip(), 0);
        assertLt(token0.balanceOf(user), t0, "the round trip lost nothing");
        assertEq(token1.balanceOf(user), t1, "token1 changed");
        _assertProxyHoldsNothing();

        _setLoopCheck(user, true);
        _expectLossyLoop(_roundTrip(), 0);
    }

    /// @notice The check off also covers a loop with a V4 leg (the setting rides through the unlock)
    function test_loopCheckOff_crossPoolCycleRuns() public {
        _setLoopCheck(user, false);
        uint256 t0 = token0.balanceOf(user);
        _swapValue(
            _batch(_parked(_v3In(address(token0), address(token1), 10e18, 0)), _held(_v4In(cleanKey, false, 0, 0))), 0
        );
        assertLt(token0.balanceOf(user), t0, "the cycle lost nothing");
        _assertProxyHoldsNothing();
    }

    /// @notice One vault turning the check off leaves every other vault's on
    function test_loopCheckOff_isPerVault() public {
        _setLoopCheck(pusher, false);
        _expectLossyLoop(_roundTrip(), 0);
    }

    /// @notice With the check off, a profitable arbitrage still runs
    function test_loopCheckOff_arbitrageStillRuns() public {
        _skewV4();
        _setLoopCheck(user, false);
        uint256 t0 = token0.balanceOf(user);
        _swapValue(
            _batch(_parked(_v3In(address(token0), address(token1), 5e18, 0)), _held(_v4In(cleanKey, false, 0, 0))), 0
        );
        assertGt(token0.balanceOf(user), t0, "the arbitrage made no profit");
    }
}
