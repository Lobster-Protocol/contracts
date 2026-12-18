// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.24;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta, toBalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {BaseTestHooks} from "v4-core/src/test/BaseTestHooks.sol";
import {CurrencySettler} from "v4-core/test/utils/CurrencySettler.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/// @notice A V4 hook on swaps and liquidity that does what a test scripts: charge or give currency, refuse,
/// trade on a pool, or call anything. Scripts nothing by default, and then changes nothing.
/// @dev A hook's address says which callbacks it has: put this code at an address ending in {FLAGS}
/// (`vm.etch`; it has no constructor and no immutables), call {setManager}, and fund it with the currencies
/// it must give or trade.
contract ScriptedHook is BaseTestHooks {
    using CurrencySettler for Currency;

    /// @dev Every swap and liquidity callback (v4-core `Hooks`: bits 6 to 11), each with the right to return
    /// a delta (bits 0 to 3)
    uint160 public constant FLAGS = 0xfcf;

    error Refused();

    IPoolManager public manager;

    /// @dev On a swap: taken (> 0) or given (< 0) in the unspecified currency, the output of an exact-input
    /// swap and the input of an exact-output one
    int128 public swapCharge;
    /// @dev On an add or a removal (and a collect): taken (> 0) or given (< 0) in each currency
    int128 public liquidityCharge0;
    int128 public liquidityCharge1;
    /// @dev Refuse every removal and collect
    bool public removalsRefused;

    /// @dev A swap the hook makes for itself in its next `before` callback
    bool private tradeArmed;
    PoolKey private tradeKey;
    IPoolManager.SwapParams private tradeParams;

    /// @dev A call the hook makes in its next `before` callback, and how it went
    address private callTarget;
    bytes private callData;
    uint256 public callsMade;
    bool public callSucceeded;
    bytes public callReturned;

    uint256 public befores;
    uint256 public afters;
    address public lastSender;
    uint256 public longestHookData;

    receive() external payable {}

    // --- Scripting

    function setManager(IPoolManager m) external {
        manager = m;
    }

    function chargeSwaps(int128 amount) external {
        swapCharge = amount;
    }

    function chargeLiquidity(int128 amount0, int128 amount1) external {
        (liquidityCharge0, liquidityCharge1) = (amount0, amount1);
    }

    function refuseRemovals(bool refused) external {
        removalsRefused = refused;
    }

    function tradeNext(PoolKey calldata key, IPoolManager.SwapParams calldata params) external {
        (tradeArmed, tradeKey, tradeParams) = (true, key, params);
    }

    function callNext(address target, bytes calldata data) external {
        (callTarget, callData) = (target, data);
    }

    // --- Callbacks

    function beforeSwap(
        address sender,
        PoolKey calldata,
        IPoolManager.SwapParams calldata,
        bytes calldata hookData
    )
        external
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        _before(sender, hookData);
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(0, 0), 0);
    }

    function afterSwap(
        address,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta,
        bytes calldata
    )
        external
        override
        returns (bytes4, int128)
    {
        afters++;
        bool unspecifiedIs1 = params.zeroForOne == (params.amountSpecified < 0);
        _charge(unspecifiedIs1 ? key.currency1 : key.currency0, swapCharge);
        return (IHooks.afterSwap.selector, swapCharge);
    }

    function beforeAddLiquidity(
        address sender,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata hookData
    )
        external
        override
        returns (bytes4)
    {
        _before(sender, hookData);
        return IHooks.beforeAddLiquidity.selector;
    }

    function beforeRemoveLiquidity(
        address sender,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata hookData
    )
        external
        override
        returns (bytes4)
    {
        if (removalsRefused) revert Refused();
        _before(sender, hookData);
        return IHooks.beforeRemoveLiquidity.selector;
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata key,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    )
        external
        override
        returns (bytes4, BalanceDelta)
    {
        return (IHooks.afterAddLiquidity.selector, _chargeLiquidity(key));
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata key,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    )
        external
        override
        returns (bytes4, BalanceDelta)
    {
        return (IHooks.afterRemoveLiquidity.selector, _chargeLiquidity(key));
    }

    // --- Doing it

    function _before(address sender, bytes calldata hookData) private {
        befores++;
        lastSender = sender;
        if (hookData.length > longestHookData) longestHookData = hookData.length;
        if (tradeArmed) {
            tradeArmed = false;
            BalanceDelta delta = manager.swap(tradeKey, tradeParams, "");
            // What it receives is positive here, where a charge is
            _charge(tradeKey.currency0, delta.amount0());
            _charge(tradeKey.currency1, delta.amount1());
        }
        if (callTarget != address(0)) {
            address target = callTarget;
            callTarget = address(0);
            callsMade++;
            (callSucceeded, callReturned) = target.call(callData);
        }
    }

    function _chargeLiquidity(PoolKey calldata key) private returns (BalanceDelta) {
        afters++;
        _charge(key.currency0, liquidityCharge0);
        _charge(key.currency1, liquidityCharge1);
        return toBalanceDelta(liquidityCharge0, liquidityCharge1);
    }

    /// @dev Moves now what the returned delta will book: takes a positive amount, pays a negative one
    function _charge(Currency currency, int128 amount) private {
        if (amount > 0) currency.take(manager, address(this), SafeCast.toUint256(amount), false);
        else if (amount < 0) currency.settle(manager, address(this), SafeCast.toUint256(-int256(amount)), false);
    }
}
