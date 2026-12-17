// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.24;

import {BatchSwapFixture} from "./helpers/BatchSwapFixture.sol";
import {SwapCalldata} from "./helpers/SwapCalldata.sol";
import {ScriptedHook} from "./Mocks/uniswapV4/ScriptedHook.sol";
import {IProxyErrors} from "../src/interfaces/IProxyErrors.sol";
import {PoolKey as ProxyPoolKey} from "../src/interfaces/uniswapV4/IPoolManagerMinimal.sol";
import {IUnlockCallback} from "../src/interfaces/uniswapV4/IUnlockCallback.sol";
import {TickMath} from "../src/libraries/uniswapV3/TickMath.sol";

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {CustomCurveHook} from "v4-core/src/test/CustomCurveHook.sol";
import {DynamicReturnFeeTestHook} from "v4-core/src/test/DynamicReturnFeeTestHook.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/// @notice `swap` on hooked V4 pools, against a real PoolManager: a registered one works like any pool, the
/// registry tells it from its hookless twin, and whatever its hook does (charge, set the fee, replace the
/// curve, move the price, re-enter) the vault never trades at a price outside its band.
/// V4 liquidity on hooked pools is in LobsterV4Liquidity.t.sol.
/// @dev On the shared fixture, plus hooked twins of its two V4 pools (same currencies, fee, tick spacing,
/// price and liquidity) with a {ScriptedHook}. Unlike the fixture's pools, which allow any price, the hooked
/// ones get the band a vault would really set: 10% each way around their price of 1.
contract LobsterV4HooksTest is BatchSwapFixture {
    /// @dev 1.0001^-1054 = 0.89997 and 1.0001^953 = 1.09998
    int24 constant MIN_TICK = -1054;
    int24 constant MAX_TICK = 953;

    ScriptedHook hook;
    ProxyPoolKey hookedKey; // token0 / token1
    ProxyPoolKey hookedNativeKey; // ETH / token1

    function setUp() public override {
        super.setUp();

        hook = ScriptedHook(payable(_hookAddress(0x4444, new ScriptedHook().FLAGS())));
        vm.etch(address(hook), address(new ScriptedHook()).code);
        hook.setManager(manager);
        token0.mint(address(hook), 100_000e18);
        token1.mint(address(hook), 100_000e18);
        vm.deal(address(hook), 100_000e18);

        hookedKey = _addPool(address(token0), FEE, IHooks(address(hook)), true);
        hookedNativeKey = _addPool(address(0), FEE, IHooks(address(hook)), true);
    }

    // ---------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------

    /// @dev An address whose low 14 bits are `flags`, which is how V4 reads a hook's callbacks
    function _hookAddress(uint160 salt, uint160 flags) internal pure returns (address) {
        return address((salt << 144) | flags);
    }

    /// @dev A (currency0, token1) pool with `hooks`, at a price of 1, registered for `user` with the band
    function _addPool(
        address currency0,
        uint24 fee,
        IHooks hooks,
        bool withLiquidity
    )
        internal
        returns (ProxyPoolKey memory proxyKey)
    {
        PoolKey memory key = _v4CoreKey(currency0, address(token1));
        (key.fee, key.hooks) = (fee, hooks);
        manager.initialize(key, SQRT_PRICE_1_1);
        if (withLiquidity) _addV4Liquidity(key, currency0 == address(0) ? 10_000e18 : 0);
        proxyKey = _toProxyKey(key);
        _allow(user, proxy.v4Key(proxyKey), SWAP);
        _setBand(proxyKey, MIN_TICK, MAX_TICK);
    }

    function _setBand(ProxyPoolKey memory key, int24 minTick, int24 maxTick) internal {
        bytes32 k = proxy.v4Key(key);
        vm.prank(user);
        proxy.setPriceBand(k, minTick, maxTick);
    }

    function _register(ProxyPoolKey memory key, uint8 permissions) internal {
        bytes32[] memory keys = new bytes32[](1);
        keys[0] = proxy.v4Key(key);
        uint8[] memory perms = new uint8[](1);
        perms[0] = permissions;
        vm.prank(user);
        proxy.setPools(keys, perms);
    }

    function _coreKey(ProxyPoolKey memory key) internal pure returns (PoolKey memory core) {
        bytes memory raw = abi.encode(key);
        return abi.decode(raw, (PoolKey));
    }

    function _slot0(ProxyPoolKey memory key) internal view returns (uint160 sqrtPriceX96, int24 tick) {
        (sqrtPriceX96, tick,,) = StateLibrary.getSlot0(manager, PoolId.wrap(keccak256(abi.encode(key))));
    }

    function _encoded(SwapCalldata.Leg[] memory legs) internal view returns (bytes memory) {
        return SwapCalldata.encode(vm.getBlockTimestamp(), legs);
    }

    /// @dev `legs`, run by the user with `value`, revert with exactly `selector`
    function _assertRefused(SwapCalldata.Leg[] memory legs, uint256 value, bytes4 selector) internal {
        uint256[6] memory before = _holdings();
        bytes memory data = _encoded(legs);
        vm.prank(user);
        vm.expectRevert(selector);
        proxy.swap{value: value}(data);
        _assertHoldingsEq(_holdings(), before, "refused call");
    }

    /// @dev The four ways to trade 1e18 on `key`: exact input then exact output, each selling then buying
    /// currency0
    function _fourKinds(ProxyPoolKey memory key) internal pure returns (SwapCalldata.Leg[4] memory legs) {
        legs[0] = _v4In(key, true, 1e18, 0);
        legs[1] = _v4In(key, false, 1e18, 0);
        legs[2] = _v4Out(key, true, 1e18, type(uint128).max);
        legs[3] = _v4Out(key, false, 1e18, type(uint128).max);
    }

    /// @dev Runs `leg` (token0 / token1, no value) and checks that the user's balances moved by exactly what
    /// it paid and received, and that its returned amount is one of them
    function _runAndMeasure(SwapCalldata.Leg memory leg) internal returns (uint256 paid, uint256 received) {
        bool sells0 = leg.tokenIn == address(token0);
        (uint256 before0, uint256 before1) = (token0.balanceOf(user), token1.balanceOf(user));
        uint256 amount = _swapAs(user, _batch(leg))[0];
        (uint256 after0, uint256 after1) = (token0.balanceOf(user), token1.balanceOf(user));
        (paid, received) = sells0 ? (before0 - after0, after1 - before1) : (before1 - after1, after0 - before0);
        assertEq(amount, leg.exactOut ? paid : received, "returned amount");
        assertEq(leg.exactOut ? received : paid, leg.amount, "the specified amount");
        _assertProxyHoldsNothing();
    }

    // ---------------------------------------------------------------------------
    // A hooked pool works like any other
    // ---------------------------------------------------------------------------

    /// @notice With a hook that changes nothing, every kind of swap gives what the hookless twin, in the same
    /// state, gives; it runs on the hooked pool, and the hook sees the proxy as sender and no hook data
    function test_quietHook_swapsLikeTheHooklessTwin() public {
        SwapCalldata.Leg[4] memory hooked = _fourKinds(hookedKey);
        SwapCalldata.Leg[4] memory hookless = _fourKinds(cleanKey);
        (uint160 hookedStart,) = _slot0(hookedKey);
        (uint160 cleanStart,) = _slot0(cleanKey);
        for (uint256 i = 0; i < 4; i++) {
            uint256 snap = vm.snapshotState();
            (uint256 expectedPaid, uint256 expectedReceived) = _runAndMeasure(hookless[i]);
            vm.revertToState(snap);
            uint256 befores = hook.befores();
            uint256 afters = hook.afters();

            (uint256 paid, uint256 received) = _runAndMeasure(hooked[i]);

            assertEq(paid, expectedPaid, "paid");
            assertEq(received, expectedReceived, "received");
            assertEq(hook.befores(), befores + 1, "beforeSwap did not run once");
            assertEq(hook.afters(), afters + 1, "afterSwap did not run once");
            assertEq(hook.lastSender(), address(proxy), "sender");
            (uint160 hookedPrice,) = _slot0(hookedKey);
            (uint160 cleanPrice,) = _slot0(cleanKey);
            assertNotEq(hookedPrice, hookedStart, "the hooked pool did not trade");
            assertEq(cleanPrice, cleanStart, "the hookless pool traded");
            vm.revertToStateAndDelete(snap);
        }
        _runAndMeasure(hooked[0]);
        assertEq(hook.longestHookData(), 0, "hook data was sent");
    }

    /// @notice Native ETH in, with change, and out
    function test_nativeEth() public {
        bytes memory data = _encoded(_batch(_v4In(hookedNativeKey, true, 1e18, 0)));
        uint256 ethBefore = user.balance;
        uint256 befores = hook.befores();
        vm.prank(user);
        uint256 out = proxy.swap{value: 3e18}(data)[0];
        assertGt(out, 0.99e18, "no output");
        assertEq(user.balance, ethBefore - 1e18, "change not refunded");

        ethBefore = user.balance;
        out = _swapAs(user, _batch(_v4In(hookedNativeKey, false, 1e18, 0)))[0];
        assertEq(user.balance, ethBefore + out, "ETH not delivered");
        assertEq(hook.befores(), befores + 2, "the hook did not run on both swaps");
        _assertProxyHoldsNothing();
    }

    /// @notice Hooked legs chain and split like others: V3 parks token1, a hooked V4 leg spends a share of it
    /// and a hookless one the rest; then a hooked leg parks what a V3 leg spends
    function test_chainsAndSplits() public {
        SwapCalldata.Leg memory first = _v3In(address(token0), address(token1), 1e18, 0);
        first.park = true;
        SwapCalldata.Leg memory share = _v4In(hookedNativeKey, false, 1 << 127, 0); // half
        (share.held, share.share) = (true, true);
        SwapCalldata.Leg memory rest = _v4In(nativeKey, false, 0, 0);
        rest.held = true;
        SwapCalldata.Leg[] memory legs = new SwapCalldata.Leg[](3);
        (legs[0], legs[1], legs[2]) = (first, share, rest);
        uint256 ethBefore = user.balance;

        uint256[] memory amounts = _swapAs(user, legs);

        assertEq(user.balance, ethBefore + amounts[1] + amounts[2], "ETH not delivered");
        assertApproxEqRel(amounts[1], amounts[2], 0.001e18, "not split in half");
        _assertProxyHoldsNothing();

        SwapCalldata.Leg memory parks = _v4In(hookedNativeKey, true, 1e18, 0);
        parks.park = true;
        SwapCalldata.Leg memory spends = _v3In(address(token1), address(token0), 0, 0);
        spends.held = true;
        uint256 token0Before = token0.balanceOf(user);
        bytes memory data = _encoded(_batch(parks, spends));
        vm.prank(user);
        amounts = proxy.swap{value: 1e18}(data);
        assertEq(token0.balanceOf(user), token0Before + amounts[1], "token0 not delivered");
        _assertProxyHoldsNothing();
    }

    /// @notice A price limit sits after the hook in the leg: the swap stops there
    function test_priceLimit() public {
        SwapCalldata.Leg memory leg = _v4In(hookedKey, true, 1000e18, 0);
        leg.sqrtPriceLimitX96 = TickMath.getSqrtRatioAtTick(-500);
        uint256 before = token0.balanceOf(user);
        _swapAs(user, _batch(leg));
        (uint160 price,) = _slot0(hookedKey);
        assertEq(price, leg.sqrtPriceLimitX96, "did not stop at the limit");
        assertLt(before - token0.balanceOf(user), 1000e18, "spent everything");
    }

    // ---------------------------------------------------------------------------
    // Registry and tick band: as on any pool
    // ---------------------------------------------------------------------------

    /// @notice A pool and its hooked twin, or the same pool with another hook, are separate entries
    function test_registryTellsHooksApart() public {
        _register(cleanKey, 0);
        _assertRefused(_batch(_v4In(cleanKey, true, 1e18, 0)), 0, IProxyErrors.PoolNotAllowed.selector);
        _swapAs(user, _batch(_v4In(hookedKey, true, 1e18, 0)));

        _register(cleanKey, SWAP);
        _register(hookedKey, 0);
        _assertRefused(_batch(_v4In(hookedKey, true, 1e18, 0)), 0, IProxyErrors.PoolNotAllowed.selector);
        _swapAs(user, _batch(_v4In(cleanKey, true, 1e18, 0)));

        _register(hookedKey, SWAP);
        SwapCalldata.Leg memory otherHook = _v4In(hookedKey, true, 1e18, 0);
        otherHook.hooks = _hookAddress(0x5555, hook.FLAGS());
        _assertRefused(_batch(otherHook), 0, IProxyErrors.PoolNotAllowed.selector);
    }

    /// @notice Each leg runs on the pool it was checked for: a leg without a hook, after one with a hook on the
    /// same tokens, fee and tick spacing, trades on the hookless twin, and the other way round
    function test_eachLegKeepsItsOwnHook() public {
        (uint160 cleanStart,) = _slot0(cleanKey);
        (uint160 hookedStart,) = _slot0(hookedKey);
        SwapCalldata.Leg memory withHook = _v4In(hookedKey, true, 1e18, 0);
        SwapCalldata.Leg memory without = _v4In(cleanKey, true, 2e18, 0);
        uint256 snap = vm.snapshotState();
        uint256 hookedAlone = _swapAs(user, _batch(withHook))[0];
        (uint160 hookedEnd,) = _slot0(hookedKey);
        uint256 cleanAlone = _swapAs(user, _batch(without))[0];
        (uint160 cleanEnd,) = _slot0(cleanKey);
        assertTrue(hookedEnd != hookedStart && cleanEnd != cleanStart, "fixture: a pool did not trade");

        for (uint256 i = 0; i < 2; i++) {
            vm.revertToState(snap);
            uint256[] memory amounts = _swapAs(user, i == 0 ? _batch(withHook, without) : _batch(without, withHook));
            assertEq(amounts[i], hookedAlone, "hooked leg's output");
            assertEq(amounts[1 - i], cleanAlone, "hookless leg's output");
            (uint160 hookedNow,) = _slot0(hookedKey);
            (uint160 cleanNow,) = _slot0(cleanKey);
            assertEq(hookedNow, hookedEnd, "the hooked pool did not trade its own leg only");
            assertEq(cleanNow, cleanEnd, "the hookless pool did not trade its own leg only");
        }
    }

    /// @notice HOOKS with address(0) is another way to write a hookless leg: it runs on the hookless pool and
    /// needs that pool registered, whatever hooked pool is
    function test_hooksFlagWithAddressZero_isTheHooklessPool() public {
        // header 5, two tokens 40, then flags, tokens, fee and tick spacing 9: the hook is at 54
        bytes memory data = _encoded(_batch(_v4In(hookedKey, true, 1e18, 0)));
        for (uint256 i = 54; i < 74; i++) {
            data[i] = 0;
        }
        uint256 snap = vm.snapshotState();
        uint256 expected = _swapAs(user, _batch(_v4In(cleanKey, true, 1e18, 0)))[0];
        vm.revertToState(snap);

        uint256 befores = hook.befores();
        vm.prank(user);
        assertEq(proxy.swap(data)[0], expected, "not the hookless pool's output");
        assertEq(hook.befores(), befores, "the hook ran");
        vm.revertToStateAndDelete(snap);

        _register(cleanKey, 0);
        vm.prank(user);
        vm.expectRevert(IProxyErrors.PoolNotAllowed.selector);
        proxy.swap(data);
    }

    /// @notice MINT alone does not allow swapping, and neither does a registration without a band
    function test_needsSwapPermissionAndBand() public {
        _register(hookedKey, MINT);
        _assertRefused(_batch(_v4In(hookedKey, true, 1e18, 0)), 0, IProxyErrors.PoolNotAllowed.selector);
        _register(hookedKey, SWAP);
        _setBand(hookedKey, 0, 0);
        _assertRefused(_batch(_v4In(hookedKey, true, 1e18, 0)), 0, IProxyErrors.PriceBandNotSet.selector);
    }

    /// @notice The tick must be inside the band before and after the leg
    function test_tickOutsideTheBand() public {
        _setBand(hookedKey, 1, 100);
        _assertRefused(_batch(_v4In(hookedKey, false, 1e18, 0)), 0, IProxyErrors.PriceOutOfBand.selector);
        _setBand(hookedKey, -10, 100);
        _assertRefused(_batch(_v4In(hookedKey, true, 10e18, 0)), 0, IProxyErrors.PriceOutOfBand.selector);
    }

    /// @notice A hook that trades first on its own pool and pushes the price out of the band: refused, though
    /// the tick was inside the band when the leg started
    function test_hookPushesThePriceOutOfTheBand() public {
        hook.tradeNext(
            _coreKey(hookedKey),
            IPoolManager.SwapParams({
                zeroForOne: true, amountSpecified: -10_000e18, sqrtPriceLimitX96: TickMath.getSqrtRatioAtTick(-1500)
            })
        );
        _assertRefused(_batch(_v4In(hookedKey, true, 1e18, 0)), 0, IProxyErrors.PriceOutOfBand.selector);
    }

    // ---------------------------------------------------------------------------
    // The price really paid must be inside the band
    // ---------------------------------------------------------------------------

    /// @notice The executor sets no bound, and the hook charges without moving the tick. Up to what the band
    /// allows it passes, and the returned amounts include it; beyond, it is refused. Every kind of swap.
    function test_hookCharge_isLimitedByTheBand() public {
        SwapCalldata.Leg[4] memory legs = _fourKinds(hookedKey);
        for (uint256 i = 0; i < 4; i++) {
            uint256 snap = vm.snapshotState();
            (uint256 quietPaid, uint256 quietReceived) = _runAndMeasure(legs[i]);
            vm.revertToState(snap);

            hook.chargeSwaps(0.05e18);
            (uint256 paid, uint256 received) = _runAndMeasure(legs[i]);
            assertEq(paid, quietPaid + (legs[i].exactOut ? 0.05e18 : 0), "charge on the input");
            assertEq(received, quietReceived - (legs[i].exactOut ? 0 : 0.05e18), "charge on the output");
            vm.revertToState(snap);

            hook.chargeSwaps(0.15e18);
            _assertRefused(_batch(legs[i]), 0, IProxyErrors.PriceOutOfBand.selector);
            vm.revertToStateAndDelete(snap);
        }
    }

    /// @notice The same charge, on a chain whose last leg is hookless and has no bound either
    function test_hookCharge_isLimitedOnParkedOutputsToo() public {
        SwapCalldata.Leg memory parks = _v4In(hookedNativeKey, true, 1e18, 0);
        parks.park = true;
        SwapCalldata.Leg memory spends = _v4In(cleanKey, false, 0, 0);
        spends.held = true;
        hook.chargeSwaps(0.15e18);
        _assertRefused(_batch(parks, spends), 1e18, IProxyErrors.PriceOutOfBand.selector);
    }

    /// @notice The caller's own bound still applies on top, to what is left after the charge
    function test_hookCharge_countsAgainstTheBound() public {
        hook.chargeSwaps(0.05e18);
        _assertRefused(_batch(_v4In(hookedKey, true, 1e18, 0.95e18)), 0, IProxyErrors.TooLittleReceived.selector);
        _assertRefused(_batch(_v4Out(hookedKey, true, 1e18, 1.05e18)), 0, IProxyErrors.TooMuchRequested.selector);
    }

    /// @notice A hook that keeps more than the whole output would have the vault pay both tokens
    function test_hookTakesMoreThanTheOutput() public {
        _setBand(hookedKey, TickMath.MIN_TICK, TickMath.MAX_TICK); // any price, so the band is not what refuses
        hook.chargeSwaps(5e18);
        _assertRefused(_batch(_v4In(hookedKey, true, 1e18, 0)), 0, IProxyErrors.UnexpectedDelta.selector);
        _assertRefused(_batch(_v4In(hookedKey, false, 1e18, 0)), 0, IProxyErrors.UnexpectedDelta.selector);
    }

    /// @notice A hook may give the vault a better price than the band's
    function test_hookGivesABetterPrice() public {
        hook.chargeSwaps(-0.5e18);
        (uint256 paid, uint256 received) = _runAndMeasure(_v4In(hookedKey, true, 1e18, 0));
        assertGt(received, paid * 14 / 10, "the gift did not reach the vault");
        (paid, received) = _runAndMeasure(_v4Out(hookedKey, true, 1e18, type(uint128).max));
        assertLt(paid, received * 6 / 10, "the gift did not reach the vault");
    }

    /// @notice A dynamic-fee pool: its hook sets the fee of each swap, which the tick does not show either
    function test_dynamicFee_isLimitedByTheBand() public {
        address at = _hookAddress(0x6666, Hooks.BEFORE_SWAP_FLAG);
        vm.etch(at, address(new DynamicReturnFeeTestHook()).code);
        ProxyPoolKey memory key = _addPool(address(token0), LPFeeLibrary.DYNAMIC_FEE_FLAG, IHooks(at), true);
        SwapCalldata.Leg[4] memory legs = _fourKinds(key);
        for (uint256 i = 0; i < 4; i++) {
            uint256 snap = vm.snapshotState();
            DynamicReturnFeeTestHook(at).setFee(50_000); // 5%
            (uint256 paid, uint256 received) = _runAndMeasure(legs[i]);
            assertApproxEqRel(received, paid * 95 / 100, 0.002e18, "the 5% fee");
            vm.revertToState(snap);
            DynamicReturnFeeTestHook(at).setFee(150_000); // 15%
            _assertRefused(_batch(legs[i]), 0, IProxyErrors.PriceOutOfBand.selector);
            vm.revertToStateAndDelete(snap);
        }
    }

    /// @notice A hook with its own curve (here 1:1) on a pool with no liquidity: the pool's tick says nothing
    /// about its price, the amounts do
    function test_customCurve() public {
        address at = _hookAddress(0x7777, Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG);
        deployCodeTo("CustomCurveHook.sol:CustomCurveHook", abi.encode(address(manager)), at);
        token0.mint(at, 100e18);
        token1.mint(at, 100e18);
        ProxyPoolKey memory key = _addPool(address(token0), FEE, IHooks(at), false);
        SwapCalldata.Leg[4] memory legs = _fourKinds(key);
        for (uint256 i = 0; i < 4; i++) {
            (uint256 paid, uint256 received) = _runAndMeasure(legs[i]);
            assertEq(paid, 1e18, "paid");
            assertEq(received, 1e18, "received");
        }

        // The tick, 0, is inside these bands; the curve's price of 1 is on their wrong side for one direction
        _setBand(key, 0, 100);
        _runAndMeasure(legs[0]); // sells token0 at 1, the least the band accepts: inclusive
        _setBand(key, -100, 0);
        _runAndMeasure(legs[1]); // buys it at 1, the most the band accepts
    }

    /// @notice Whatever a hook charges or gives, a swap either goes through at a price inside the band, with
    /// balances moved by exactly the amounts it reports, or reverts. The price is computed here from the
    /// band's decimal prices, not the way the contract does it.
    /// forge-config: default.fuzz.runs = 512
    function testFuzz_priceAlwaysInsideTheBand(uint256 amount, int256 charge, uint8 kind) public {
        SwapCalldata.Leg memory leg = _fourKinds(hookedKey)[kind % 4];
        amount = bound(amount, 1e9, 20e18);
        leg.amount = SafeCast.toUint128(amount);
        int256 most = SafeCast.toInt256(amount / 4);
        charge = bound(charge, -most, most);
        hook.chargeSwaps(SafeCast.toInt128(charge));
        bool sells0 = leg.tokenIn == address(token0);

        // What it would give in a band that allows any price
        uint256 snap = vm.snapshotState();
        _setBand(hookedKey, TickMath.MIN_TICK, TickMath.MAX_TICK);
        (uint256 paid, uint256 received) = _runAndMeasure(leg);
        (, int24 tick) = _slot0(hookedKey);
        vm.revertToStateAndDelete(snap);

        (uint256 amount0, uint256 amount1) = sells0 ? (paid, received) : (received, paid);
        uint256 price = amount1 * 1e18 / amount0;
        uint256 limit = sells0 ? 0.899969207302662e18 : 1.099983561187473e18;
        // Too close to the edge for this rounding to tell
        vm.assume(price > limit ? price - limit > 1e10 : limit - price > 1e10);
        bool inside = (sells0 ? price > limit : price < limit) && tick >= MIN_TICK && tick <= MAX_TICK;

        if (inside) {
            (uint256 paidInBand, uint256 receivedInBand) = _runAndMeasure(leg);
            assertEq(paidInBand, paid, "paid");
            assertEq(receivedInBand, received, "received");
        } else {
            _assertRefused(_batch(leg), 0, IProxyErrors.PriceOutOfBand.selector);
        }
    }

    // ---------------------------------------------------------------------------
    // A hostile hook gains nothing from running inside the call
    // ---------------------------------------------------------------------------

    /// @notice A loop through a hooked pool must still lose nothing, the hook's charge included
    function test_loop_countsTheHooksCharge() public {
        SwapCalldata.Leg[] memory legs = _batch(_v4In(cleanKey, true, 1e18, 0), _v4In(hookedKey, false, 0.9e18, 0)); // spends less token1
        hook.chargeSwaps(-0.2e18); // gives 0.2 token0: the loop gains, so it passes
        _swapAs(user, legs);
        hook.chargeSwaps(0.01e18);
        _assertRefused(legs, 0, IProxyErrors.LossyLoop.selector);
    }

    /// @notice While a hook runs, the proxy holds parked funds and the vault's lock. Calling back in gets it
    /// nothing: entry points are locked, and each callback knows who may call it
    function test_hookCannotReenterTheProxy() public {
        bytes memory swapCall = _call(_batch(_v4In(hookedKey, true, 1e18, 0)));
        _assertHookCallFails(address(proxy), swapCall, IProxyErrors.ReentrancyGuardReentrantCall.selector);
        bytes memory payload = abi.encodeCall(IUnlockCallback.unlockCallback, (hex"01"));
        _assertHookCallFails(address(proxy), payload, IProxyErrors.NotPoolManager.selector);
        bytes memory v3Callback = abi.encodeCall(
            proxy.uniswapV3SwapCallback, (1e18, -1e18, abi.encodePacked(address(token0), uint8(0), uint256(0)))
        );
        _assertHookCallFails(address(proxy), v3Callback, IProxyErrors.UnexpectedCallback.selector);
        bytes memory bands = abi.encodeCall(proxy.setPriceBand, (bytes32(uint256(1)), 0, 0));
        _assertHookCallFails(address(proxy), bands, IProxyErrors.ReentrancyGuardReentrantCall.selector);
    }

    /// @dev The hook makes this call in the middle of a chain that has token1 parked; the call fails with
    /// `selector` and the chain is unaffected
    function _assertHookCallFails(address target, bytes memory data, bytes4 selector) internal {
        uint256 made = hook.callsMade();
        hook.callNext(target, data);
        SwapCalldata.Leg memory parks = _v3In(address(token0), address(token1), 1e18, 0);
        parks.park = true;
        SwapCalldata.Leg memory spends = _v4In(hookedNativeKey, false, 0, 0);
        spends.held = true;
        uint256 token0Before = token0.balanceOf(user);
        uint256 token1Before = token1.balanceOf(user);

        _swapAs(user, _batch(parks, spends));

        assertEq(hook.callsMade(), made + 1, "the hook did not call; proves nothing");
        assertFalse(hook.callSucceeded(), "the hook's call went through");
        assertEq(bytes4(hook.callReturned()), selector, "refused for another reason");
        assertEq(token0.balanceOf(user), token0Before - 1e18, "paid something else");
        assertEq(token1.balanceOf(user), token1Before, "token1 moved");
        _assertProxyHoldsNothing();
    }

    /// @notice A hook that takes the currency the call parked in the PoolManager only runs up its own debt,
    /// which the PoolManager refuses to leave open
    function test_hookCannotTakeParkedCredit() public {
        hook.callNext(
            address(manager), abi.encodeCall(manager.take, (Currency.wrap(address(token1)), address(hook), 0.5e18))
        );
        SwapCalldata.Leg memory parks = _v3In(address(token0), address(token1), 1e18, 0);
        parks.park = true;
        SwapCalldata.Leg memory spends = _v4In(hookedNativeKey, false, 0, 0);
        spends.held = true;
        _assertRefused(_batch(parks, spends), 0, IPoolManager.CurrencyNotSettled.selector);
    }

    /// @notice A hook that trades on a later leg's pool is held by that pool's own band
    function test_hookMovesALaterLegsPool_isHeldByThatPoolsBand() public {
        _setBand(cleanKey, MIN_TICK, MAX_TICK);
        SwapCalldata.Leg[] memory legs = _batch(_v4In(hookedNativeKey, false, 1e18, 0), _v4In(cleanKey, false, 1e18, 0));
        uint256 snap = vm.snapshotState();
        _swapAs(user, legs); // without the hook's trade, fine
        vm.revertToStateAndDelete(snap);

        hook.tradeNext(
            _coreKey(cleanKey),
            IPoolManager.SwapParams({
                zeroForOne: false, amountSpecified: -10_000e18, sqrtPriceLimitX96: TickMath.getSqrtRatioAtTick(1500)
            })
        );
        _assertRefused(legs, 0, IProxyErrors.PriceOutOfBand.selector);
    }
}
