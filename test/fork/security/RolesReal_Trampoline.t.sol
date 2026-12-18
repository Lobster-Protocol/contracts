// SPDX-License-Identifier: GPL-3.0
pragma solidity =0.8.28;

// The V4 trampoline against the REAL Zodiac Roles v2 mastercopies (deployed through the canonical
// ModuleProxyFactory) and REAL Safe 1.4.1 / 1.5.0 singletons, on a mainnet fork with the real
// V4 PoolManager. No mocks of Roles or Safe anywhere in this file. Every test runs twice:
// - RolesRealTrampolineTest: 0xF2964CE6161ce0e75964Fe7927cE114cb0B283D5, the mastercopy the vaults'
//   Roles modifiers are deployed from;
// - RolesRealTrampolineV21Test: 0x9646fDAD06d3e24444381f44362a3B0eB343D337 (v2.1.0), which older
//   vaults may run on.
//
// Run: forge test --match-path test/fork/security/RolesReal_Trampoline.t.sol
// Needs `RPC` in .env: an Ethereum mainnet RPC that serves block 26,435,000 (archive).

import "forge-std/Test.sol";
import {LobsterProxy} from "../../../src/LobsterProxy.sol";
import {V4LiquidityOp, UniswapV4LiquidityProxy} from "../../../src/UniswapV4LiquidityProxy.sol";
import {
    PoolKey as PPoolKey,
    Currency as PCurrency,
    IHooks as PIHooks,
    IPoolManagerMinimal,
    ModifyLiquidityParams as PMLParams
} from "../../../src/interfaces/uniswapV4/IPoolManagerMinimal.sol";
import {IProxyErrors} from "../../../src/interfaces/IProxyErrors.sol";
import {LobsterProxyHarness} from "../../helpers/LobsterProxyHarness.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";

// ----------------------------------------------------------------------------------------------
// Minimal ABIs of the real deployed contracts (enums as uint8: same ABI encoding / selectors)
// ----------------------------------------------------------------------------------------------
struct ConditionFlat {
    uint8 parent;
    uint8 paramType;
    uint8 operator;
    bytes compValue;
}

interface IRolesV21 {
    function assignRoles(address module, bytes32[] calldata roleKeys, bool[] calldata memberOf) external;
    function scopeTarget(bytes32 roleKey, address targetAddress) external;
    function allowTarget(bytes32 roleKey, address targetAddress, uint8 options) external;
    function allowFunction(bytes32 roleKey, address targetAddress, bytes4 selector, uint8 options) external;
    function scopeFunction(
        bytes32 roleKey,
        address targetAddress,
        bytes4 selector,
        ConditionFlat[] calldata conditions,
        uint8 options
    )
        external;
    function setAllowance(
        bytes32 key,
        uint128 balance,
        uint128 maxRefill,
        uint128 refill,
        uint64 period,
        uint64 timestamp
    )
        external;
    function allowances(bytes32)
        external
        view
        returns (uint128 refill, uint128 maxRefill, uint64 period, uint128 balance, uint64 timestamp);
    function setDefaultRole(address module, bytes32 roleKey) external;
    function setAvatar(address) external;
    function avatar() external view returns (address);
    function target() external view returns (address);
    function isModuleEnabled(address) external view returns (bool);
    function execTransactionWithRole(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        bytes32 roleKey,
        bool shouldRevert
    )
        external
        returns (bool);
    function execTransactionWithRoleReturnData(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        bytes32 roleKey,
        bool shouldRevert
    )
        external
        returns (bool, bytes memory);
    function execTransactionFromModule(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation
    )
        external
        returns (bool);
    function execTransactionFromModuleReturnData(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation
    )
        external
        returns (bool, bytes memory);
}

interface ISafe {
    function setup(
        address[] calldata _owners,
        uint256 _threshold,
        address to,
        bytes calldata data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address payable paymentReceiver
    )
        external;
    function enableModule(address module) external;
    function VERSION() external view returns (string memory);
    function execTransactionFromModuleReturnData(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation
    )
        external
        returns (bool success, bytes memory returnData);
}

interface ISafeProxyFactory {
    function createProxyWithNonce(
        address _singleton,
        bytes memory initializer,
        uint256 saltNonce
    )
        external
        returns (address proxy);
}

interface IModuleProxyFactory {
    function deployModule(
        address masterCopy,
        bytes memory initializer,
        uint256 saltNonce
    )
        external
        returns (address proxy);
}

// Roles v2.1 errors (deployed source contracts/PermissionChecker.sol:766-776, Roles.sol:38,
// zodiac core/Modifier.sol:23)
interface IRolesErrors {
    error NoMembership();
    error ConditionViolation(uint8 status, bytes32 info);
    error ModuleTransactionFailed();
    error NotAuthorized(address sender);
}

/// @notice A contract the vault's owners make a member of some role, to drive Roles directly
contract RoleMember {
    function call(
        address roles,
        address to,
        bytes calldata data,
        bytes32 roleKey,
        bool shouldRevert
    )
        external
        returns (bool)
    {
        return IRolesV21(roles).execTransactionWithRole(to, 0, data, 0, roleKey, shouldRevert);
    }
}

/// @notice Custom condition that reports, through the `info` of the ConditionViolation Roles reverts
/// with, how Roles called it
contract SpyCondition {
    bytes32 public expectedDataHash;
    uint256 internal sink;

    function setExpected(bytes32 h) external {
        expectedDataHash = h;
    }

    function poke() external {
        sink = 1;
    }

    function check(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 location,
        uint256 size,
        bytes12
    )
        external
        returns (bool, bytes32)
    {
        // Under STATICCALL the nested SSTORE fails
        (bool wrote,) = address(this).call{gas: 30000}(abi.encodeCall(this.poke, ()));
        uint256 info = uint256(uint160(msg.sender)) << 96;
        info |= uint256(wrote ? 1 : 0) << 88;
        info |= uint256(keccak256(data) == expectedDataHash ? 1 : 0) << 80;
        info |= uint256(to == 0x000000000004444c5dc75cB358380D2e3dE08A90 ? 1 : 0) << 72;
        info |= uint256(value == 0 ? 1 : 0) << 64;
        info |= uint256(operation) << 56;
        info |= (data.length & 0xffff) << 40;
        info |= (location & 0xffff) << 24;
        info |= (size & 0xffff) << 8;
        return (false, bytes32(info));
    }
}

/// @notice A module enabled directly on the Safe, to read the Safe's raw
/// execTransactionFromModuleReturnData output for PoolManager.modifyLiquidity (item e)
contract SafeReturnDataProbe {
    IPoolManager constant PM = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    bytes32 constant PROBE_SALT = "probe";
    address public safe;
    bytes public rdAdd;
    bytes public rdRemove;
    int256 public dAdd0;
    int256 public dAdd1;
    int256 public dRem0;
    int256 public dRem1;
    PoolKey internal key;

    constructor(address _safe) {
        safe = _safe;
    }

    function run(PoolKey calldata _key) external {
        key = _key;
        PM.unlock("");
    }

    function _delta(address c) internal view returns (int256) {
        return int256(uint256(PM.exttload(keccak256(abi.encode(safe, c)))));
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        address c0 = Currency.unwrap(key.currency0);
        address c1 = Currency.unwrap(key.currency1);
        bytes memory add = abi.encodeCall(
            IPoolManager.modifyLiquidity, (key, IPoolManager.ModifyLiquidityParams(-600, 600, 1e18, PROBE_SALT), "")
        );
        int256 b0 = _delta(c0);
        int256 b1 = _delta(c1);
        (bool ok, bytes memory rd) = ISafe(safe).execTransactionFromModuleReturnData(address(PM), 0, add, 0);
        require(ok, "add failed");
        rdAdd = rd;
        dAdd0 = _delta(c0) - b0;
        dAdd1 = _delta(c1) - b1;
        bytes memory rem = abi.encodeCall(
            IPoolManager.modifyLiquidity, (key, IPoolManager.ModifyLiquidityParams(-600, 600, -1e18, PROBE_SALT), "")
        );
        b0 = _delta(c0);
        b1 = _delta(c1);
        (ok, rd) = ISafe(safe).execTransactionFromModuleReturnData(address(PM), 0, rem, 0);
        require(ok, "remove failed");
        rdRemove = rd;
        dRem0 = _delta(c0) - b0;
        dRem1 = _delta(c1) - b1;
        // settle the rounding dust the Safe owes (add rounds up, remove down), from this probe's tokens
        _settle(c0);
        _settle(c1);
        return "";
    }

    function _settle(address c) internal {
        int256 d = _delta(c);
        if (d < 0) {
            PM.sync(Currency.wrap(c));
            require(MockERC20(c).transfer(address(PM), SafeCast.toUint256(-d)), "transfer failed");
            PM.settleFor(safe);
        }
    }
}

contract RolesRealTrampolineTest is Test {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    // --- mainnet deployments -----------------------------------------------------------------
    address constant PM = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant V3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    /// @dev The Roles mastercopy the vaults' modifiers are deployed from
    address constant ROLES_MASTERCOPY_PROD = 0xF2964CE6161ce0e75964Fe7927cE114cb0B283D5;
    /// @dev Roles v2.1.0, which older vaults may run on
    address constant ROLES_MASTERCOPY_V2_1 = 0x9646fDAD06d3e24444381f44362a3B0eB343D337;
    address constant MODULE_PROXY_FACTORY = 0x000000000000aDdB49795b0f9bA5BC298cDda236;

    // `check`'s reasons for refusing, as Roles reports them (ConditionViolation's info)
    bytes32 constant NOT_PROXYS_CALL = "Not the proxy's call";
    address constant SAFE_141 = 0x41675C099F32341bf84BFc5382aF534df5C7461a;
    address constant SAFE_FACTORY_141 = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    address constant SAFE_150 = 0xFf51A5898e281Db6DfC7855790607438dF2ca44b;
    address constant SAFE_FACTORY_150 = 0x14F2982D601c9458F93bd70B218933A6f8165e7b;
    address constant SAFE_L2_141 = 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
    address constant SAFE_L2_150 = 0xEdd160fEBBD92E350D4D398fb636302fccd67C7e;

    // --- Roles v2.1 enums --------------------------------------------------------------------
    uint8 constant T_NONE = 0;
    uint8 constant T_STATIC = 1;
    uint8 constant T_DYNAMIC = 2;
    uint8 constant T_TUPLE = 3;
    uint8 constant T_CALLDATA = 5;
    uint8 constant OP_PASS = 0;
    uint8 constant OP_MATCHES = 5;
    uint8 constant OP_EQUAL_TO_AVATAR = 15;
    uint8 constant OP_CUSTOM = 22;
    uint8 constant OP_ETHER_WITHIN_ALLOWANCE = 29;
    uint8 constant OP_CALL_WITHIN_ALLOWANCE = 30;
    uint8 constant OPT_NONE = 0;
    uint8 constant OPT_SEND = 1;
    uint8 constant S_FUNCTION_NOT_ALLOWED = 3;
    uint8 constant S_PARAMETER_NOT_ALLOWED = 7;
    uint8 constant S_CUSTOM_VIOLATION = 16;
    uint8 constant S_CALL_ALLOWANCE_EXCEEDED = 18;

    bytes32 constant ROLE_PROXY = keccak256("LOBSTER_V4_LIQUIDITY");
    bytes32 constant ROLE_EXEC = keccak256("LOBSTER_EXECUTOR");
    bytes32 constant ROLE_SPY_ROOT = keccak256("SPY_ROOT");
    bytes32 constant ROLE_SPY_CHILD = keccak256("SPY_CHILD");
    bytes32 constant ALLOWANCE_K = keccak256("CALLS");
    bytes32 constant ALLOWANCE_ETH = keccak256("ETH");
    int24 constant LOWER = -600;
    int24 constant UPPER = 600;

    LobsterProxy proxy;
    MockERC20 tokenA;
    MockERC20 tokenB;
    PoolKey key; // tokenA/tokenB hookless
    PoolKey nativeKey; // ETH/tokenB hookless
    PoolKey unregKey; // registered for nobody
    PoolSwapTest swapRouter;

    struct Vault {
        address safe;
        IRolesV21 roles;
        address executor;
    }

    /// @dev The Roles mastercopy the vaults' modifiers are deployed from
    function _rolesMastercopy() internal pure virtual returns (address) {
        return ROLES_MASTERCOPY_PROD;
    }

    function setUp() public {
        vm.createSelectFork(vm.envString("RPC"), 26_435_000);
        proxy = new LobsterProxy(V3_FACTORY, PM);
        tokenA = new MockERC20("A", "A", 18);
        tokenB = new MockERC20("B", "B", 18);
        if (address(tokenA) > address(tokenB)) (tokenA, tokenB) = (tokenB, tokenA);
        key = PoolKey(Currency.wrap(address(tokenA)), Currency.wrap(address(tokenB)), 3000, 60, IHooks(address(0)));
        nativeKey = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(tokenB)), 3000, 60, IHooks(address(0)));
        unregKey = PoolKey(Currency.wrap(address(tokenA)), Currency.wrap(address(tokenB)), 500, 10, IHooks(address(0)));
        IPoolManager(PM).initialize(key, TickMath.getSqrtPriceAtTick(0));
        IPoolManager(PM).initialize(nativeKey, TickMath.getSqrtPriceAtTick(0));
        IPoolManager(PM).initialize(unregKey, TickMath.getSqrtPriceAtTick(0));
        swapRouter = new PoolSwapTest(IPoolManager(PM));
    }

    // =========================================================================================
    // Fixture: a real Safe + a real Roles v2.1 modifier, configured as the docs prescribe
    // =========================================================================================

    function _deployVault(address singleton, address safeFactory, uint256 salt) internal returns (Vault memory v) {
        address[] memory owners = new address[](1);
        owners[0] = makeAddr("owner");
        bytes memory init =
            abi.encodeCall(ISafe.setup, (owners, 1, address(0), "", address(0), address(0), 0, payable(address(0))));
        v.safe = ISafeProxyFactory(safeFactory).createProxyWithNonce(singleton, init, salt);
        v.roles = IRolesV21(
            IModuleProxyFactory(MODULE_PROXY_FACTORY)
                .deployModule(
                    _rolesMastercopy(),
                    abi.encodeWithSignature("setUp(bytes)", abi.encode(v.safe, v.safe, v.safe)),
                    salt
                )
        );
        v.executor = makeAddr(string.concat("executor", vm.toString(salt)));

        vm.startPrank(v.safe);
        ISafe(v.safe).enableModule(address(v.roles));
        // proxy's role: modifyLiquidity behind check(), take with to == avatar, nothing else
        v.roles.assignRoles(address(proxy), _one(ROLE_PROXY), _yes());
        v.roles.scopeTarget(ROLE_PROXY, PM);
        v.roles
            .scopeFunction(
                ROLE_PROXY, PM, IPoolManagerMinimal.modifyLiquidity.selector, _mlCustomAtRoot(address(proxy)), OPT_NONE
            );
        v.roles.scopeFunction(ROLE_PROXY, PM, IPoolManagerMinimal.take.selector, _takeConditions(false), OPT_NONE);
        // executor's role: modifyLiquidityV4 with Send
        v.roles.assignRoles(v.executor, _one(ROLE_EXEC), _yes());
        v.roles.scopeTarget(ROLE_EXEC, address(proxy));
        v.roles.allowFunction(ROLE_EXEC, address(proxy), UniswapV4LiquidityProxy.modifyLiquidityV4.selector, OPT_SEND);
        // proxy registry (owners)
        proxy.setV4Roles(address(v.roles), ROLE_PROXY);
        bytes32[] memory keys = new bytes32[](2);
        keys[0] = proxy.v4Key(_p(key));
        keys[1] = proxy.v4Key(_p(nativeKey));
        uint8[] memory perms = new uint8[](2);
        perms[0] = 1;
        perms[1] = 1;
        proxy.setPools(keys, perms);
        proxy.setPriceBand(keys[0], -6000, 6000);
        proxy.setPriceBand(keys[1], -6000, 6000);
        tokenA.approve(address(proxy), type(uint256).max);
        tokenB.approve(address(proxy), type(uint256).max);
        vm.stopPrank();

        tokenA.mint(v.safe, 1e24);
        tokenB.mint(v.safe, 1e24);
        vm.deal(v.safe, 100 ether);
    }

    function _one(bytes32 k) internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = k;
    }

    function _yes() internal pure returns (bool[] memory a) {
        a = new bool[](1);
        a[0] = true;
    }

    function _c(uint8 parent, uint8 t, uint8 op, bytes memory v) internal pure returns (ConditionFlat memory) {
        return ConditionFlat(parent, t, op, v);
    }

    /// modifyLiquidity(PoolKey,ModifyLiquidityParams,bytes): Custom at the Calldata root, children only
    /// describe the type tree
    function _mlCustomAtRoot(address adapter) internal pure returns (ConditionFlat[] memory c) {
        c = new ConditionFlat[](13);
        c[0] = _c(0, T_CALLDATA, OP_CUSTOM, abi.encodePacked(adapter, bytes12(0)));
        c[1] = _c(0, T_TUPLE, OP_PASS, "");
        c[2] = _c(0, T_TUPLE, OP_PASS, "");
        c[3] = _c(0, T_DYNAMIC, OP_PASS, "");
        for (uint256 i = 4; i < 9; i++) {
            c[i] = _c(1, T_STATIC, OP_PASS, "");
        }
        for (uint256 i = 9; i < 13; i++) {
            c[i] = _c(2, T_STATIC, OP_PASS, "");
        }
    }

    /// Same type tree, Custom placed on the params tuple (2nd parameter) instead of the root
    function _mlCustomAtChild(address adapter) internal pure returns (ConditionFlat[] memory c) {
        c = new ConditionFlat[](13);
        c[0] = _c(0, T_CALLDATA, OP_MATCHES, "");
        c[1] = _c(0, T_TUPLE, OP_PASS, "");
        c[2] = _c(0, T_TUPLE, OP_CUSTOM, abi.encodePacked(adapter, bytes12(uint96(0xAB))));
        c[3] = _c(0, T_DYNAMIC, OP_PASS, "");
        for (uint256 i = 4; i < 9; i++) {
            c[i] = _c(1, T_STATIC, OP_PASS, "");
        }
        for (uint256 i = 9; i < 13; i++) {
            c[i] = _c(2, T_STATIC, OP_PASS, "");
        }
    }

    /// take(Currency,address,uint256) with `to` EqualToAvatar; optionally a CallWithinAllowance(K)
    function _takeConditions(bool withAllowance) internal pure returns (ConditionFlat[] memory c) {
        c = new ConditionFlat[](withAllowance ? 5 : 4);
        c[0] = _c(0, T_CALLDATA, OP_MATCHES, "");
        c[1] = _c(0, T_STATIC, OP_PASS, "");
        c[2] = _c(0, T_STATIC, OP_EQUAL_TO_AVATAR, "");
        c[3] = _c(0, T_STATIC, OP_PASS, "");
        if (withAllowance) c[4] = _c(0, T_NONE, OP_CALL_WITHIN_ALLOWANCE, abi.encode(ALLOWANCE_K));
    }

    /// modifyLiquidityV4(V4LiquidityOp[],uint256) for the executor, with one allowance node
    function _execAllowance(uint8 op, bytes32 k) internal pure returns (ConditionFlat[] memory c) {
        c = new ConditionFlat[](4);
        c[0] = _c(0, T_CALLDATA, OP_MATCHES, "");
        c[1] = _c(0, T_STATIC, OP_PASS, ""); // the ops offset word
        c[2] = _c(0, T_STATIC, OP_PASS, ""); // deadline
        c[3] = _c(0, T_NONE, op, abi.encode(k));
    }

    function _p(PoolKey memory k) internal pure returns (PPoolKey memory) {
        return PPoolKey(
            PCurrency.wrap(Currency.unwrap(k.currency0)),
            PCurrency.wrap(Currency.unwrap(k.currency1)),
            k.fee,
            k.tickSpacing,
            PIHooks(address(k.hooks))
        );
    }

    function _ops(
        PoolKey memory k,
        int256 liq,
        uint128 l0,
        uint128 l1
    )
        internal
        pure
        returns (V4LiquidityOp[] memory ops)
    {
        ops = new V4LiquidityOp[](1);
        ops[0] = V4LiquidityOp(_p(k), LOWER, UPPER, liq, bytes32(0), l0, l1);
    }

    /// executor -> Roles(ROLE_EXEC) -> Safe -> proxy.modifyLiquidityV4
    function _exec(
        Vault memory v,
        uint256 value,
        V4LiquidityOp[] memory ops,
        bool shouldRevert
    )
        internal
        returns (bool ok, int256[] memory a0, int256[] memory a1)
    {
        bytes memory data = abi.encodeCall(UniswapV4LiquidityProxy.modifyLiquidityV4, (ops, block.timestamp + 100));
        vm.prank(v.executor);
        bytes memory rd;
        (ok, rd) = v.roles.execTransactionWithRoleReturnData(address(proxy), value, data, 0, ROLE_EXEC, shouldRevert);
        if (ok) (a0, a1) = abi.decode(rd, (int256[], int256[]));
    }

    function _mlCalldata(PoolKey memory k, int256 liq, bytes memory hookData) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IPoolManagerMinimal.modifyLiquidity,
            (_p(k), PMLParams({tickLower: LOWER, tickUpper: UPPER, liquidityDelta: liq, salt: 0}), hookData)
        );
    }

    function _posLiq(address owner, PoolKey memory k) internal view returns (uint128) {
        return
            IPoolManager(PM)
                .getPositionLiquidity(k.toId(), keccak256(abi.encodePacked(owner, LOWER, UPPER, bytes32(0))));
    }

    function _bal(address who, PoolKey memory k) internal view returns (int256 b0, int256 b1) {
        address c0 = Currency.unwrap(k.currency0);
        b0 = int256(c0 == address(0) ? who.balance : MockERC20(c0).balanceOf(who));
        b1 = int256(MockERC20(Currency.unwrap(k.currency1)).balanceOf(who));
    }

    function _swapFees(PoolKey memory k) internal {
        address trader = makeAddr("trader");
        tokenA.mint(trader, 1e24);
        tokenB.mint(trader, 1e24);
        vm.startPrank(trader);
        tokenA.approve(address(swapRouter), type(uint256).max);
        tokenB.approve(address(swapRouter), type(uint256).max);
        PoolSwapTest.TestSettings memory s = PoolSwapTest.TestSettings(false, false);
        swapRouter.swap(k, IPoolManager.SwapParams(true, -1e17, TickMath.MIN_SQRT_PRICE + 1), s, "");
        swapRouter.swap(k, IPoolManager.SwapParams(false, -1e17, TickMath.MAX_SQRT_PRICE - 1), s, "");
        vm.stopPrank();
    }

    function _revertData(address target, bytes memory data) internal returns (bytes memory) {
        (bool ok, bytes memory rd) = target.call(data);
        assertFalse(ok, "expected a revert");
        return rd;
    }

    /// @dev `_revertData`, with the call made while `v`'s `modifyLiquidityV4` runs (`pinnedCall`: the hash of
    /// the `modifyLiquidity` calldata the proxy is sending right now, zero between its calls), through the
    /// harness etched over the proxy
    function _revertDataDuring(
        Vault memory v,
        bytes32 pinnedCall,
        address target,
        bytes memory data
    )
        internal
        returns (bytes memory)
    {
        (bool ok, bytes memory rd) = LobsterProxyHarness(address(proxy))
            .callInContext(v.safe, address(v.roles), pinnedCall, address(this), target, data);
        assertFalse(ok, "expected a revert");
        return rd;
    }

    /// @dev The selector of an error: the first four bytes of its revert data
    function _selector(bytes memory rd) internal pure returns (bytes4) {
        // Keeping only the first four bytes is the point
        // forge-lint: disable-next-line(unsafe-typecast)
        return bytes4(rd);
    }

    function _decodeViolation(bytes memory rd) internal pure returns (uint8 status, bytes32 info) {
        require(rd.length == 68 && _selector(rd) == IRolesErrors.ConditionViolation.selector, "not ConditionViolation");
        assembly {
            status := mload(add(rd, 36))
            info := mload(add(rd, 68))
        }
    }

    // =========================================================================================
    // Sanity: the instances are the real ones
    // =========================================================================================

    function test_00_realDeployments() public {
        Vault memory v = _deployVault(SAFE_141, SAFE_FACTORY_141, 1);
        assertEq(ISafe(v.safe).VERSION(), "1.4.1");
        Vault memory w = _deployVault(SAFE_150, SAFE_FACTORY_150, 2);
        assertEq(ISafe(w.safe).VERSION(), "1.5.0");
        assertEq(v.roles.avatar(), v.safe);
        assertEq(v.roles.target(), v.safe);
        // ModuleProxyFactory minimal proxy pointing at the mastercopy under test
        bytes memory code = address(v.roles).code;
        assertEq(code.length, 45);
        address impl;
        assembly {
            impl := shr(96, mload(add(code, 42)))
        }
        assertEq(impl, _rolesMastercopy());
    }

    // =========================================================================================
    // (e) + positive path: Safe 1.4.1 and 1.5.0, ERC20 and native pools, fees
    // =========================================================================================

    function _roundTrip(Vault memory v) internal {
        // ADD
        (int256 s0, int256 s1) = _bal(v.safe, key);
        (bool ok, int256[] memory a0, int256[] memory a1) =
            _exec(v, 0, _ops(key, 1e20, type(uint128).max, type(uint128).max), true);
        assertTrue(ok);
        (int256 e0, int256 e1) = _bal(v.safe, key);
        assertEq(e0 - s0, a0[0], "add: amount0 == Safe balance change");
        assertEq(e1 - s1, a1[0], "add: amount1 == Safe balance change");
        assertLt(a0[0], 0);
        assertEq(_posLiq(v.safe, key), 1e20, "position is the Safe's");
        assertEq(_posLiq(address(proxy), key), 0);
        assertEq(_posLiq(address(v.roles), key), 0);

        // fees accrue, then COLLECT (liquidityDelta 0): callerDelta == feesAccrued here
        _swapFees(key);
        (s0, s1) = _bal(v.safe, key);
        (ok, a0, a1) = _exec(v, 0, _ops(key, 0, 1, 1), true);
        (e0, e1) = _bal(v.safe, key);
        assertEq(e0 - s0, a0[0], "collect: amount0 == balance change");
        assertEq(e1 - s1, a1[0], "collect: amount1 == balance change");
        assertGt(a0[0], 0);
        assertGt(a1[0], 0);

        // more fees, then REMOVE: callerDelta (principal + fees) != feesAccrued; decode must pick word 0
        _swapFees(key);
        (s0, s1) = _bal(v.safe, key);
        (ok, a0, a1) = _exec(v, 0, _ops(key, -1e20, 0, 0), true);
        (e0, e1) = _bal(v.safe, key);
        assertEq(e0 - s0, a0[0], "remove: amount0 == balance change");
        assertEq(e1 - s1, a1[0], "remove: amount1 == balance change");
        assertEq(_posLiq(v.safe, key), 0);
        assertEq(tokenA.balanceOf(address(proxy)), 0);
        assertEq(tokenB.balanceOf(address(proxy)), 0);

        // NATIVE pool, executor sends 5 ETH from the Safe; the Safe pays exactly -amount0 net.
        // (the proxy's address happens to hold pre-existing mainnet dust ETH: it must stay untouched)
        uint256 proxyEth = address(proxy).balance;
        (s0, s1) = _bal(v.safe, nativeKey);
        (ok, a0, a1) = _exec(v, 5 ether, _ops(nativeKey, 1e18, type(uint128).max, type(uint128).max), true);
        assertTrue(ok);
        (e0, e1) = _bal(v.safe, nativeKey);
        assertEq(e0 - s0, a0[0], "native add: ETH change == amount0 (refund reached the Safe)");
        assertEq(e1 - s1, a1[0]);
        assertEq(address(proxy).balance, proxyEth, "proxy's pre-existing ETH untouched");
        (s0, s1) = _bal(v.safe, nativeKey);
        (ok, a0, a1) = _exec(v, 0, _ops(nativeKey, -1e18, 0, 0), true);
        (e0, e1) = _bal(v.safe, nativeKey);
        assertEq(e0 - s0, a0[0], "native remove: ETH reaches the Safe via take");
        assertEq(e1 - s1, a1[0]);
    }

    function test_E_roundTrip_Safe141() public {
        _roundTrip(_deployVault(SAFE_141, SAFE_FACTORY_141, 11));
    }

    function test_E_roundTrip_Safe150() public {
        _roundTrip(_deployVault(SAFE_150, SAFE_FACTORY_150, 12));
    }

    function test_E_roundTrip_SafeL2_141() public {
        _roundTrip(_deployVault(SAFE_L2_141, SAFE_FACTORY_141, 15));
    }

    function test_E_roundTrip_SafeL2_150() public {
        _roundTrip(_deployVault(SAFE_L2_150, SAFE_FACTORY_150, 16));
    }

    /// Raw Safe output: execTransactionFromModuleReturnData returns exactly the 64 bytes
    /// abi.encode(callerDelta, feesAccrued) of PoolManager.modifyLiquidity, word 0 == the delta booked
    function _rawReturnData(address singleton, address factory, uint256 salt) internal {
        Vault memory v = _deployVault(singleton, factory, salt);
        SafeReturnDataProbe probe = new SafeReturnDataProbe(v.safe);
        vm.prank(v.safe);
        ISafe(v.safe).enableModule(address(probe));
        tokenA.mint(address(probe), 1e18);
        tokenB.mint(address(probe), 1e18);
        // give the Safe's position some fees first, so feesAccrued != 0 on the remove: add via the
        // probe, swap, then remove happens in the same unlock => feesAccrued 0; so instead check
        // add + remove word layout, and that word 0 equals the delta the PoolManager booked.
        probe.run(key);
        bytes memory ra = probe.rdAdd();
        bytes memory rr = probe.rdRemove();
        assertEq(ra.length, 64, "add returnData is exactly 2 words");
        assertEq(rr.length, 64, "remove returnData is exactly 2 words");
        // Word 0 is a BalanceDelta: amount0 in its upper 128 bits, amount1 in its lower 128
        (BalanceDelta w0, int256 w1) = abi.decode(ra, (BalanceDelta, int256));
        assertEq(w0.amount0(), probe.dAdd0(), "word0.amount0 == booked delta0");
        assertEq(w0.amount1(), probe.dAdd1(), "word0.amount1 == booked delta1");
        assertEq(w1, 0, "feesAccrued 0 for a fresh position");
        (w0, w1) = abi.decode(rr, (BalanceDelta, int256));
        assertEq(w0.amount0(), probe.dRem0());
        assertEq(w0.amount1(), probe.dRem1());
    }

    function test_E_rawSafeReturnData_141() public {
        _rawReturnData(SAFE_141, SAFE_FACTORY_141, 13);
    }

    function test_E_rawSafeReturnData_150() public {
        _rawReturnData(SAFE_150, SAFE_FACTORY_150, 14);
    }

    // =========================================================================================
    // (a) take: `to` EqualToAvatar, reading `avatar` not `target`
    // =========================================================================================

    function test_A_takeToOtherRejected_avatarNotTarget() public {
        Vault memory v = _deployVault(SAFE_141, SAFE_FACTORY_141, 21);
        // test-only configuration: a second member of the proxy's role, to call take directly
        RoleMember m = new RoleMember();
        vm.prank(v.safe);
        v.roles.assignRoles(address(m), _one(ROLE_PROXY), _yes());
        address attacker = makeAddr("attacker");
        address c = address(tokenA);

        // to != avatar -> ConditionViolation(ParameterNotAllowed)
        bytes memory rd = _revertData(
            address(m),
            abi.encodeCall(
                RoleMember.call,
                (
                    address(v.roles),
                    PM,
                    abi.encodeCall(IPoolManagerMinimal.take, (PCurrency.wrap(c), attacker, 1)),
                    ROLE_PROXY,
                    true
                )
            )
        );
        (uint8 st,) = _decodeViolation(rd);
        assertEq(st, S_PARAMETER_NOT_ALLOWED, "take to attacker rejected by EqualToAvatar");

        // dirty upper bits on `to` (low 160 bits == Safe): rejected too (keccak of the full word)
        bytes memory dirty = abi.encodeWithSelector(
            IPoolManagerMinimal.take.selector, c, uint256(uint160(v.safe)) | (uint256(1) << 200), uint256(1)
        );
        rd = _revertData(address(m), abi.encodeCall(RoleMember.call, (address(v.roles), PM, dirty, ROLE_PROXY, true)));
        (st,) = _decodeViolation(rd);
        assertEq(st, S_PARAMETER_NOT_ALLOWED, "dirty-bits to rejected");

        // to == avatar passes the condition; PoolManager is locked so the Safe call fails
        rd = _revertData(
            address(m),
            abi.encodeCall(
                RoleMember.call,
                (
                    address(v.roles),
                    PM,
                    abi.encodeCall(IPoolManagerMinimal.take, (PCurrency.wrap(c), v.safe, 1)),
                    ROLE_PROXY,
                    true
                )
            )
        );
        assertEq(_selector(rd), IRolesErrors.ModuleTransactionFailed.selector, "condition passed for to == avatar");

        // owners point avatar elsewhere (target stays the Safe): EqualToAvatar now follows `avatar`
        address other = makeAddr("otherAvatar");
        vm.prank(v.safe);
        v.roles.setAvatar(other);
        rd = _revertData(
            address(m),
            abi.encodeCall(
                RoleMember.call,
                (
                    address(v.roles),
                    PM,
                    abi.encodeCall(IPoolManagerMinimal.take, (PCurrency.wrap(c), v.safe, 1)),
                    ROLE_PROXY,
                    true
                )
            )
        );
        (st,) = _decodeViolation(rd);
        assertEq(st, S_PARAMETER_NOT_ALLOWED, "to == target but != avatar: rejected => reads avatar");
        rd = _revertData(
            address(m),
            abi.encodeCall(
                RoleMember.call,
                (
                    address(v.roles),
                    PM,
                    abi.encodeCall(IPoolManagerMinimal.take, (PCurrency.wrap(c), other, 1)),
                    ROLE_PROXY,
                    true
                )
            )
        );
        assertEq(_selector(rd), IRolesErrors.ModuleTransactionFailed.selector, "to == avatar passes");

        // ...and the proxy refuses to run with such a modifier (avatar != target)
        bytes memory data = abi.encodeCall(
            UniswapV4LiquidityProxy.modifyLiquidityV4,
            (_ops(key, 1e18, type(uint128).max, type(uint128).max), block.timestamp)
        );
        vm.prank(v.executor);
        vm.expectRevert(IRolesErrors.ModuleTransactionFailed.selector);
        v.roles.execTransactionWithRole(address(proxy), 0, data, 0, ROLE_EXEC, true);
        vm.prank(v.executor);
        (bool ok, bytes memory ret) =
            v.roles.execTransactionWithRoleReturnData(address(proxy), 0, data, 0, ROLE_EXEC, false);
        assertFalse(ok);
        assertEq(_selector(ret), IProxyErrors.RolesModifierNotTheVaults.selector);
    }

    // =========================================================================================
    // (b) membership: only members can use a role key; module status gives the proxy nothing extra
    // =========================================================================================

    function test_B_onlyMembersCanUseProxyRole() public {
        Vault memory v = _deployVault(SAFE_150, SAFE_FACTORY_150, 31);
        bytes memory take = abi.encodeCall(IPoolManagerMinimal.take, (PCurrency.wrap(address(tokenA)), v.safe, 1));
        bytes memory ml = _mlCalldata(key, -1, "");
        address outsider = makeAddr("outsider");

        // executor (an enabled module of the modifier, member of ROLE_EXEC only) with the proxy's key
        vm.prank(v.executor);
        vm.expectRevert(IRolesErrors.NoMembership.selector);
        v.roles.execTransactionWithRole(PM, 0, take, 0, ROLE_PROXY, true);
        vm.prank(v.executor);
        vm.expectRevert(IRolesErrors.NoMembership.selector);
        v.roles.execTransactionWithRoleReturnData(PM, 0, ml, 0, ROLE_PROXY, true);

        // outsider (not a module)
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(IRolesErrors.NotAuthorized.selector, outsider));
        v.roles.execTransactionWithRole(PM, 0, take, 0, ROLE_PROXY, true);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(IRolesErrors.NotAuthorized.selector, outsider));
        v.roles.execTransactionWithRoleReturnData(PM, 0, ml, 0, ROLE_PROXY, true);

        // default-role path: unset default role (0) is never authorized
        vm.prank(v.executor);
        vm.expectRevert(IRolesErrors.NoMembership.selector);
        v.roles.execTransactionFromModule(PM, 0, take, 0);
        vm.prank(address(proxy));
        vm.expectRevert(IRolesErrors.NoMembership.selector);
        v.roles.execTransactionFromModule(PM, 0, take, 0);

        // even if owners set the executor's DEFAULT role to the proxy's key, membership is still required
        vm.prank(v.safe);
        v.roles.setDefaultRole(v.executor, ROLE_PROXY);
        vm.prank(v.executor);
        vm.expectRevert(IRolesErrors.NoMembership.selector);
        v.roles.execTransactionFromModule(PM, 0, take, 0);

        // the executor's own role cannot reach PoolManager or the owner-only proxy functions
        vm.prank(v.executor);
        bytes memory rd;
        {
            (bool ok, bytes memory r) = address(v.roles)
                .call(abi.encodeCall(IRolesV21.execTransactionWithRole, (PM, 0, take, 0, ROLE_EXEC, true)));
            assertFalse(ok);
            rd = r;
        }
        (uint8 st,) = _decodeViolation(rd);
        assertEq(st, 2, "TargetAddressNotAllowed");
        vm.prank(v.executor);
        {
            (bool ok, bytes memory r) = address(v.roles)
                .call(
                    abi.encodeCall(
                        IRolesV21.execTransactionWithRole,
                        (
                            address(proxy),
                            0,
                            abi.encodeCall(UniswapV4LiquidityProxy.setV4Roles, (address(v.roles), ROLE_EXEC)),
                            0,
                            ROLE_EXEC,
                            true
                        )
                    )
                );
            assertFalse(ok);
            rd = r;
        }
        (st,) = _decodeViolation(rd);
        assertEq(st, S_FUNCTION_NOT_ALLOWED);
    }

    // =========================================================================================
    // (c) how real Roles calls a custom condition
    // =========================================================================================

    function _spy(
        bytes32 role,
        ConditionFlat[] memory conds,
        SpyCondition spy,
        Vault memory v,
        RoleMember m
    )
        internal
        returns (bytes32 info)
    {
        vm.startPrank(v.safe);
        v.roles.assignRoles(address(m), _one(role), _yes());
        v.roles.scopeTarget(role, PM);
        v.roles.scopeFunction(role, PM, IPoolManagerMinimal.modifyLiquidity.selector, conds, OPT_NONE);
        vm.stopPrank();
        bytes memory ml = _mlCalldata(key, 7, "");
        spy.setExpected(keccak256(ml));
        bytes memory rd =
            _revertData(address(m), abi.encodeCall(RoleMember.call, (address(v.roles), PM, ml, role, true)));
        uint8 st;
        (st, info) = _decodeViolation(rd);
        assertEq(st, S_CUSTOM_VIOLATION);
        assertEq(address(uint160(uint256(info) >> 96)), address(v.roles), "msg.sender of check() is the modifier");
        assertEq((uint256(info) >> 88) & 1, 0, "check() runs under STATICCALL (nested SSTORE failed)");
        assertEq((uint256(info) >> 80) & 1, 1, "data == the FULL modifyLiquidity calldata");
        assertEq((uint256(info) >> 72) & 1, 1, "to == PoolManager");
        assertEq((uint256(info) >> 64) & 1, 1, "value == 0");
        assertEq((uint256(info) >> 56) & 0xff, 0, "operation == Call");
        assertEq((uint256(info) >> 40) & 0xffff, 4 + 11 * 32, "data.length == 356");
    }

    function test_C_customConditionCallShape() public {
        Vault memory v = _deployVault(SAFE_141, SAFE_FACTORY_141, 41);
        RoleMember m = new RoleMember();
        SpyCondition spy = new SpyCondition();
        // control: a plain CALL to the spy does let the nested SSTORE through
        (, bytes32 ctl) = spy.check(PM, 0, "", 0, 0, 0, bytes12(0));
        assertEq((uint256(ctl) >> 88) & 1, 1, "control: non-static call detected as such");
        bytes32 info = _spy(ROLE_SPY_ROOT, _mlCustomAtRoot(address(spy)), spy, v, m);
        emit log_named_bytes32("root placement info", info);
        assertEq((uint256(info) >> 24) & 0xffff, 0, "root: location 0");
        assertEq((uint256(info) >> 8) & 0xffff, 356, "root: size = data.length");
        info = _spy(ROLE_SPY_CHILD, _mlCustomAtChild(address(spy)), spy, v, m);
        emit log_named_bytes32("child placement info", info);
        assertEq((uint256(info) >> 24) & 0xffff, 4 + 5 * 32, "child: location of params");
        assertEq((uint256(info) >> 8) & 0xffff, 128, "child: size of params");
    }

    function test_C_realCheckThroughRealRoles() public {
        Vault memory v = _deployVault(SAFE_141, SAFE_FACTORY_141, 42);
        Vault memory w = _deployVault(SAFE_141, SAFE_FACTORY_141, 43);
        // test-only configuration: a member of the proxy's role that is not the proxy, on both modifiers
        RoleMember m = new RoleMember();
        vm.prank(v.safe);
        v.roles.assignRoles(address(m), _one(ROLE_PROXY), _yes());
        vm.prank(w.safe);
        w.roles.assignRoles(address(m), _one(ROLE_PROXY), _yes());

        // No operation of the proxy is running: check() refuses everything, even a removal, and an add
        // on a registered pool
        bytes memory rd = _revertData(
            address(m),
            abi.encodeCall(RoleMember.call, (address(v.roles), PM, _mlCalldata(key, 1e18, ""), ROLE_PROXY, true))
        );
        (uint8 st, bytes32 info) = _decodeViolation(rd);
        assertEq(st, S_CUSTOM_VIOLATION);
        assertEq(info, NOT_PROXYS_CALL);
        rd = _revertData(
            address(m),
            abi.encodeCall(RoleMember.call, (address(v.roles), PM, _mlCalldata(key, -1, ""), ROLE_PROXY, true))
        );
        (st, info) = _decodeViolation(rd);
        assertEq(st, S_CUSTOM_VIOLATION);
        assertEq(info, NOT_PROXYS_CALL);

        // From here, as if modifyLiquidityV4 were running for v and making its own modifyLiquidity call, an
        // add on the registered pool: the harness, etched over the proxy, keeps its registry and writes the
        // transient context the real call sets, around each call ({LobsterProxyHarness-callInContext})
        vm.etch(address(proxy), address(new LobsterProxyHarness(V3_FACTORY, PM)).code);
        bytes32 pinned = keccak256(_mlCalldata(key, 1e18, ""));

        // any other call, here an add on a pool the Safe did not register: refused
        rd = _revertDataDuring(
            v,
            pinned,
            address(m),
            abi.encodeCall(RoleMember.call, (address(v.roles), PM, _mlCalldata(unregKey, 1e18, ""), ROLE_PROXY, true))
        );
        (st, info) = _decodeViolation(rd);
        assertEq(st, S_CUSTOM_VIOLATION);
        assertEq(info, NOT_PROXYS_CALL);

        // the same add with hook data: refused
        rd = _revertDataDuring(
            v,
            pinned,
            address(m),
            abi.encodeCall(RoleMember.call, (address(v.roles), PM, _mlCalldata(key, 1e18, hex"01"), ROLE_PROXY, true))
        );
        (st, info) = _decodeViolation(rd);
        assertEq(info, NOT_PROXYS_CALL);

        // the very call the proxy is making: the condition passes (locked PoolManager makes the Safe call fail)
        rd = _revertDataDuring(
            v,
            pinned,
            address(m),
            abi.encodeCall(RoleMember.call, (address(v.roles), PM, _mlCalldata(key, 1e18, ""), ROLE_PROXY, true))
        );
        assertEq(_selector(rd), IRolesErrors.ModuleTransactionFailed.selector);

        // v's own modifier while v's operation is between the proxy's calls (settling): refused
        rd = _revertDataDuring(
            v,
            bytes32(0),
            address(m),
            abi.encodeCall(RoleMember.call, (address(v.roles), PM, _mlCalldata(key, 1e18, ""), ROLE_PROXY, true))
        );
        (st, info) = _decodeViolation(rd);
        assertEq(st, S_CUSTOM_VIOLATION);
        assertEq(info, NOT_PROXYS_CALL);

        // a DIFFERENT vault's modifier, while v's operation runs: refused, although w registered the pool
        rd = _revertDataDuring(
            v,
            pinned,
            address(m),
            abi.encodeCall(RoleMember.call, (address(w.roles), PM, _mlCalldata(key, 1e18, ""), ROLE_PROXY, true))
        );
        (st, info) = _decodeViolation(rd);
        assertEq(st, S_CUSTOM_VIOLATION);
        assertEq(info, NOT_PROXYS_CALL);
    }

    // =========================================================================================
    // (d) nested execTransactionWithRole and allowance accounting
    // =========================================================================================

    function _allowanceOf(IRolesV21 r, bytes32 k) internal view returns (uint128 bal) {
        (,,, bal,) = r.allowances(k);
    }

    function test_D_nestedAllowanceAccounting() public {
        Vault memory v = _deployVault(SAFE_141, SAFE_FACTORY_141, 51);
        vm.startPrank(v.safe);
        // executor's call counted by K; the proxy's takes ALSO counted by K (shared key, worst case)
        v.roles
            .scopeFunction(
                ROLE_EXEC,
                address(proxy),
                UniswapV4LiquidityProxy.modifyLiquidityV4.selector,
                _execAllowance(OP_CALL_WITHIN_ALLOWANCE, ALLOWANCE_K),
                OPT_SEND
            );
        v.roles.scopeFunction(ROLE_PROXY, PM, IPoolManagerMinimal.take.selector, _takeConditions(true), OPT_NONE);
        v.roles.setAllowance(ALLOWANCE_K, 10, 0, 0, 0, 0);
        vm.stopPrank();

        (bool ok,,) = _exec(v, 0, _ops(key, 1e20, type(uint128).max, type(uint128).max), true);
        assertTrue(ok);
        assertEq(_allowanceOf(v.roles, ALLOWANCE_K), 9, "add: 1 outer call, no take");

        vm.recordLogs();
        (ok,,) = _exec(v, 0, _ops(key, -1e19, 0, 0), true);
        assertTrue(ok);
        assertEq(_allowanceOf(v.roles, ALLOWANCE_K), 6, "remove: 1 outer + 2 nested takes");
        // ConsumeAllowance(bytes32 allowanceKey, uint128 consumed, uint128 newBalance): the OUTER event
        // (emitted last) reports newBalance from its own pre-call snapshot, i.e. it ignores the nested
        // consumptions (cosmetic: storage is right)
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("ConsumeAllowance(bytes32,uint128,uint128)");
        uint256 lastNewBalance;
        uint256 n;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(v.roles) && logs[i].topics[0] == topic) {
                (,, uint128 nb) = abi.decode(logs[i].data, (bytes32, uint128, uint128));
                emit log_named_uint("ConsumeAllowance newBalance", nb);
                lastNewBalance = nb;
                n++;
            }
        }
        assertEq(n, 3);
        assertEq(lastNewBalance, 8, "outer event says 8 while storage holds 6");

        // inner consumption exceeds the allowance mid-call: outer shouldRevert=false
        vm.prank(v.safe);
        v.roles.setAllowance(ALLOWANCE_K, 2, 0, 0, 0, 0); // outer 1 + take#1 1 => take#2 exceeds
        uint128 liqBefore = _posLiq(v.safe, key);
        (int256 s0, int256 s1) = _bal(v.safe, key);
        (ok,,) = _exec(v, 0, _ops(key, -1e19, 0, 0), false);
        assertFalse(ok, "Safe call failed, Roles reported it");
        assertEq(_allowanceOf(v.roles, ALLOWANCE_K), 2, "restored to the pre-call balance, not lower or higher");
        assertEq(_posLiq(v.safe, key), liqBefore, "nothing happened");
        (int256 e0, int256 e1) = _bal(v.safe, key);
        assertEq(e0, s0);
        assertEq(e1, s1);
        // and with shouldRevert=true the whole thing reverts
        vm.prank(v.executor);
        vm.expectRevert(IRolesErrors.ModuleTransactionFailed.selector);
        v.roles
            .execTransactionWithRole(
                address(proxy),
                0,
                abi.encodeCall(UniswapV4LiquidityProxy.modifyLiquidityV4, (_ops(key, -1e19, 0, 0), block.timestamp)),
                0,
                ROLE_EXEC,
                true
            );
        assertEq(_allowanceOf(v.roles, ALLOWANCE_K), 2);

        // with 3 the same remove fits exactly
        vm.prank(v.safe);
        v.roles.setAllowance(ALLOWANCE_K, 3, 0, 0, 0, 0);
        (ok,,) = _exec(v, 0, _ops(key, -1e19, 0, 0), false);
        assertTrue(ok);
        assertEq(_allowanceOf(v.roles, ALLOWANCE_K), 0, "exactly 1 + 2 consumed");
    }

    function test_D_etherAllowanceOnExecutorSend() public {
        Vault memory v = _deployVault(SAFE_150, SAFE_FACTORY_150, 52);
        vm.startPrank(v.safe);
        v.roles
            .scopeFunction(
                ROLE_EXEC,
                address(proxy),
                UniswapV4LiquidityProxy.modifyLiquidityV4.selector,
                _execAllowance(OP_ETHER_WITHIN_ALLOWANCE, ALLOWANCE_ETH),
                OPT_SEND
            );
        v.roles.setAllowance(ALLOWANCE_ETH, 3 ether, 0, 0, 0, 0);
        vm.stopPrank();
        (int256 s0,) = _bal(v.safe, nativeKey);
        (bool ok, int256[] memory a0,) =
            _exec(v, 2 ether, _ops(nativeKey, 1e18, type(uint128).max, type(uint128).max), true);
        assertTrue(ok);
        (int256 e0,) = _bal(v.safe, nativeKey);
        assertEq(e0 - s0, a0[0], "Safe paid exactly amount0; the rest of the 2 ETH came back");
        assertEq(_allowanceOf(v.roles, ALLOWANCE_ETH), 1 ether, "allowance counts the gross value sent");
        // over the allowance: rejected before anything runs
        vm.prank(v.executor);
        (bool ok2, bytes memory rd) = address(v.roles)
            .call(
                abi.encodeCall(
                    IRolesV21.execTransactionWithRole,
                    (
                        address(proxy),
                        2 ether,
                        abi.encodeCall(
                            UniswapV4LiquidityProxy.modifyLiquidityV4,
                            (_ops(nativeKey, 1e18, type(uint128).max, type(uint128).max), block.timestamp)
                        ),
                        0,
                        ROLE_EXEC,
                        true
                    )
                )
            );
        assertFalse(ok2);
        (uint8 st,) = _decodeViolation(rd);
        assertEq(st, 19, "EtherAllowanceExceeded");
    }
}

/// @notice Every test above, against the Roles v2.1.0 mastercopy
contract RolesRealTrampolineV21Test is RolesRealTrampolineTest {
    function _rolesMastercopy() internal pure override returns (address) {
        return ROLES_MASTERCOPY_V2_1;
    }
}
