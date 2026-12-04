// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.20;

import {BatchSwapFixture} from "./helpers/BatchSwapFixture.sol";
import {SwapCalldata} from "./helpers/SwapCalldata.sol";
import {IProxyErrors} from "../src/interfaces/IProxyErrors.sol";
import {MintParams} from "../src/interfaces/uniswapV3/IUniswapV3MintCallback.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";

/// @notice What the proxy does with the answers of the PoolManager and of V3 pools.
/// Mocked answers stand in for a PoolManager or pool that misbehaves: the real ones never answer like
/// this, so these are checks on the proxy's own handling, not on anything an attacker can reach.
contract LobsterCallResultsTest is BatchSwapFixture {
    bytes4 constant EXTSLOAD = bytes4(keccak256("extsload(bytes32)"));
    bytes4 constant SLOT0 = bytes4(keccak256("slot0()"));

    /// @dev An error longer than the 64-byte scratch space, so passing it up from offset 0 would run
    /// over the free memory pointer
    bytes longError = abi.encodeWithSignature(
        "Error(string)",
        "a revert reason long enough to run past the 64 bytes of scratch space and the free memory pointer"
    );

    function _data(SwapCalldata.Leg memory leg) internal view returns (bytes memory) {
        return SwapCalldata.encode(block.timestamp, _batch(leg));
    }

    function _expectLongError(bytes memory data, uint256 value) internal {
        vm.prank(user);
        vm.expectRevert(longError);
        proxy.swap{value: value}(data);
    }

    // ---------------------------------------------------------------------------------------------
    // Results the proxy reads are checked
    // ---------------------------------------------------------------------------------------------

    /// @notice A `swap` that returns nothing reverts, with no error data, before anything reads its
    /// result: memory slot 0 would still hold what the band check's tick read left there
    function test_v4Swap_revertsIfSwapReturnsNothing() public {
        vm.mockCall(address(manager), abi.encodeWithSelector(IPoolManager.swap.selector), "");
        bytes memory data = _data(_v4In(cleanKey, true, 1e18, 0));
        vm.prank(user);
        (bool ok, bytes memory ret) = address(proxy).call(abi.encodeCall(proxy.swap, (data)));
        assertFalse(ok, "swap went through");
        assertEq(ret.length, 0, "read a stale slot as the swap result");
    }

    /// @notice Paying in native ETH, the amount the PoolManager credits must be what the proxy sent, as
    /// for an ERC20
    function test_settleNative_revertsIfTheManagerCreditsLessThanPaid() public {
        vm.mockCall(
            address(manager), abi.encodeWithSelector(IPoolManager.settle.selector), abi.encode(uint256(1e18 - 1))
        );
        bytes memory data = _data(_v4In(nativeKey, true, 1e18, 0));
        vm.prank(user);
        vm.expectRevert(IProxyErrors.UnexpectedSettlement.selector);
        proxy.swap{value: 1e18}(data);
    }

    /// @notice Control: with the real PoolManager the native settlement matches and the swap runs
    function test_settleNative_passesWithTheRealManager() public {
        uint256 eth = user.balance;
        uint256 token1Balance = token1.balanceOf(user);
        vm.prank(user);
        proxy.swap{value: 1e18}(_data(_v4In(nativeKey, true, 1e18, 0)));
        assertEq(eth - user.balance, 1e18, "ETH paid");
        assertGt(token1.balanceOf(user), token1Balance, "nothing received");
    }

    // ---------------------------------------------------------------------------------------------
    // A failed call's error is passed up whole, from each of the six places that pass one up
    // ---------------------------------------------------------------------------------------------

    /// @notice `_sync` (UniswapSwapProxy), paying an ERC20 into the PoolManager
    function test_syncError_passesUpWhole() public {
        vm.mockCallRevert(address(manager), abi.encodeWithSelector(IPoolManager.sync.selector), longError);
        _expectLongError(_data(_v4In(cleanKey, true, 1e18, 0)), 0);
    }

    /// @notice `_settle` (UniswapSwapProxy), paying an ERC20 into the PoolManager
    function test_settleError_passesUpWhole() public {
        vm.mockCallRevert(address(manager), abi.encodeWithSelector(IPoolManager.settle.selector), longError);
        _expectLongError(_data(_v4In(cleanKey, true, 1e18, 0)), 0);
    }

    /// @notice `_settle` with ETH attached (UniswapSwapProxy), paying native ETH into the PoolManager
    function test_settleNativeError_passesUpWhole() public {
        vm.mockCallRevert(address(manager), abi.encodeWithSelector(IPoolManager.settle.selector), longError);
        _expectLongError(_data(_v4In(nativeKey, true, 1e18, 0)), 1e18);
    }

    /// @notice `_tickAt` (PoolManagerBase), the V4 band check's tick read
    function test_v4TickReadError_passesUpWhole() public {
        vm.mockCallRevert(address(manager), abi.encodeWithSelector(EXTSLOAD), longError);
        _expectLongError(_data(_v4In(cleanKey, true, 1e18, 0)), 0);
    }

    /// @notice `_v3Tick` (UniswapSwapProxy), the V3 band check's tick read on a swap
    function test_v3SwapTickReadError_passesUpWhole() public {
        vm.mockCallRevert(address(v3Pool), abi.encodeWithSelector(SLOT0), longError);
        _expectLongError(_data(_v3In(address(token0), address(token1), 1e18, 0)), 0);
    }

    /// @notice `_slot0` (UniswapV3ProxyBase), the V3 band check's price read on a mint
    function test_v3MintSlot0Error_passesUpWhole() public {
        vm.mockCallRevert(address(v3Pool), abi.encodeWithSelector(SLOT0), longError);
        vm.expectRevert(longError);
        proxy.mint(
            MintParams({
                token0: address(token0),
                token1: address(token1),
                fee: FEE,
                tickLower: -TICK_RANGE,
                tickUpper: TICK_RANGE,
                amount0Desired: 1e18,
                amount1Desired: 1e18,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(this),
                deadline: block.timestamp
            })
        );
    }
}
