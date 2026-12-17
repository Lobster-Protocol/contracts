// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.27;

import {PoolManagerBase} from "./base/PoolManagerBase.sol";
import {PoolRegistry} from "./base/PoolRegistry.sol";
import {VaultSettings} from "./base/VaultSettings.sol";
import {PositionRecorder, Range} from "./base/PositionRecorder.sol";
import {
    IPoolManagerMinimal,
    Currency,
    BalanceDelta,
    PoolKey,
    ModifyLiquidityParams
} from "./interfaces/uniswapV4/IPoolManagerMinimal.sol";
import {IRoles, ICustomCondition, Operation} from "./interfaces/zodiac/IRoles.sol";
import {BalanceDeltaLibrary} from "./libraries/uniswapV4/BalanceDeltaLibrary.sol";
import {TransferHelper} from "./libraries/uniswapV3/TransferHelper.sol";

/// @notice One liquidity operation on a V4 position owned by the vault
struct V4LiquidityOp {
    /// @dev With or without a hook. A hook always gets empty hook data.
    PoolKey key;
    int24 tickLower;
    int24 tickUpper;
    /// @dev > 0 adds liquidity (needs `PERMISSION_MINT` on the pool), < 0 removes it, 0 only
    /// collects fees
    int256 liquidityDelta;
    /// @dev The vault's free choice; lets it hold several positions over the same range
    bytes32 salt;
    /// @dev Adding: the most the vault deposits of currency0 into the position, not counting the fees
    /// the position is paid out at the same time. Removing or collecting: the least it receives, fees
    /// included.
    uint128 amount0Limit;
    /// @dev Same, for currency1
    uint128 amount1Limit;
}

/// @title Uniswap V4 liquidity for vaults that own their positions
/// @notice Lets a vault (a Safe) add and remove Uniswap V4 liquidity and collect fees, with the
/// positions owned by the vault itself in the PoolManager, exactly like its V3 positions. No
/// PositionManager, no NFT, and the proxy never holds a position or funds between transactions.
/// @dev THE PROBLEM. In V4 a position belongs to whoever calls `PoolManager.modifyLiquidity`, and that
/// call only works while the PoolManager is unlocked, i.e. from inside some contract's
/// `unlockCallback`. A Safe cannot implement that callback.
///
/// THE TRAMPOLINE. `modifyLiquidityV4`, called by the vault:
/// 1. checks the operations, then opens an unlock;
/// 2. inside the callback, makes the VAULT ITSELF call `modifyLiquidity`, through the vault's own
///    Zodiac Roles modifier, on which this contract holds a dedicated role. `onlyWhenUnlocked` only
///    checks that the manager is unlocked, not by whom, and deltas are booked per caller, so the
///    position and its deltas are the vault's;
/// 3. reads the vault's resulting deltas from the PoolManager itself, never from return data. It pays
///    what the vault owes (`sync`, `transferFrom(vault)`, `settleFor(vault)`; native ETH with
///    `settleFor{value}` from msg.value), then has the vault `take` what it is owed, through Roles.
///
/// WHO CAN DO WHAT.
/// - Only the vault can start an operation on its own positions: the modifier used is the one the
///   vault configured for itself ({setV4Roles}), re-checked on every call to have the vault as both
///   avatar and target. No caller can point this contract at another vault's modifier.
/// - Only an unlock opened by `modifyLiquidityV4` reaches the liquidity branch of `unlockCallback`:
///   the call must come from the PoolManager, carry `LIQUIDITY_TAG`, and find the context
///   `modifyLiquidityV4` stored in transient storage.
/// - Only this contract's own calls can use its role to modify liquidity: {check}, the role's condition
///   on `modifyLiquidity`, allows a call only while `modifyLiquidityV4` is making one, through the
///   modifier that operation runs through. Any other member of the role is refused, even mid-operation,
///   unless its code runs inside that call: a guard the owners installed on the modifier or the Safe,
///   or the pool's hook. Never make such a guard, or a hook, a member of the role.
/// - Adding liquidity needs `PERMISSION_MINT` on the pool's V4 key (its PoolId) in the vault's own
///   {PoolRegistry} entries, and the pool's current tick inside the vault's price band for that key.
///   Removing and collecting never depend on the registry or the band: a vault can always exit, even
///   a pool it has de-registered.
///
/// HOOKS. A hooked pool is registered like any other: its PoolId covers its hook, so the vault's owners
/// accept that very hook. What they accept with it:
/// - the hook runs outside code in the middle of the operation, and may trade on any pool. So the band is
///   checked again for each add when it runs, and on a hooked pool once more after it. What a hook does
///   to its own pool's price and then undoes, inside one add, is not seen;
/// - the hook may charge the vault on an add, and keep part of what a removal or a collect pays. Both are
///   in the amounts the limits apply to, and nothing else caps them: give every operation on a hooked
///   pool real limits;
/// - THE HOOK CAN BLOCK EXITS. It may refuse a removal, or charge more of a currency than it pays out
///   (`TooLittleReceived`), and no check here can undo that.
/// An operation that removes or collects may name a pool the vault never registered, with any hook. That
/// hook then runs, but the vault has no position there, so the PoolManager reverts the whole call.
///
/// SETUP, per vault:
/// - the vault approves this contract for the ERC20s it will provide as liquidity;
/// - the vault's owners call `setV4Roles(modifier, roleKey)` from the Safe;
/// - on the vault's Roles modifier (configured by the backend):
///   - the executor's role: `allowFunction(this, modifyLiquidityV4)`, and the same for
///     `modifyLiquidityV4WithRecording` if it is used, with Send allowed if the vault should pay
///     native ETH. NEVER `setV4Roles`;
///   - this contract: enabled as a module (`enableModule`), and the only member of a dedicated role
///     (`assignRoles(this, [roleKey], [true])`) that allows exactly:
///     - `PoolManager.modifyLiquidity`, with a Custom condition pointing at this contract's {check};
///     - `PoolManager.take`, with `to` (its 2nd parameter) EqualToAvatar;
///     - nothing else: no value, no token transfers. Payments go through `transferFrom` (the
///       approval above) and `settleFor`.
///
/// Abstract on purpose: this is a mixin combined into {LobsterProxy}. Deploy that rather than this.
abstract contract UniswapV4LiquidityProxy is
    PoolManagerBase,
    PoolRegistry,
    VaultSettings,
    PositionRecorder,
    ICustomCondition
{
    using BalanceDeltaLibrary for BalanceDelta;

    /// @dev Transient context of the operation in progress: keccak256("lobster.V4LiquidityProxy.context")
    /// and the next three slots hold the vault, its Roles modifier, the role key and msg.value. Read by
    /// the callback and by {check}; zero outside an operation. The slot after them is 1 only while
    /// {_modifyAsVault} makes its Roles call ({check}).
    uint256 private constant CONTEXT_SLOT = 0xc99a7bc870431655f3b19b4b23bc3dc010e0d34c076f3ad995b7245c6c505391;

    /// @dev `modifyLiquidity(PoolKey,ModifyLiquidityParams,bytes)` with empty hook data: selector, five
    /// words of key, four of params, the bytes offset and the bytes length
    uint256 private constant MODIFY_LIQUIDITY_CALLDATA_LENGTH = 4 + 11 * 32;

    struct V4Roles {
        address rolesModifier;
        bytes32 roleKey;
    }

    mapping(address vault => V4Roles) private _v4Roles;

    event V4RolesSet(address indexed vault, address indexed rolesModifier, bytes32 roleKey);

    // ---------------------------------------------------------------------------------------------
    // Configuration (the vault's owners, never the executor)
    // ---------------------------------------------------------------------------------------------

    /// @notice Sets the Roles modifier, and the role on it, through which this contract makes the
    /// caller call the PoolManager. `address(0)` clears it.
    /// @dev The modifier must have the caller as both avatar and target, so a vault can only ever
    /// point this contract at its own modifier.
    function setV4Roles(address rolesModifier, bytes32 roleKey) external nonReentrant {
        if (rolesModifier != address(0)) _requireRolesOf(rolesModifier, msg.sender);
        _v4Roles[msg.sender] = V4Roles({rolesModifier: rolesModifier, roleKey: roleKey});
        emit V4RolesSet(msg.sender, rolesModifier, roleKey);
    }

    /// @notice The Roles modifier and role key `vault` configured; zero if none
    function v4RolesOf(address vault) external view returns (address rolesModifier, bytes32 roleKey) {
        V4Roles memory roles = _v4Roles[vault];
        return (roles.rolesModifier, roles.roleKey);
    }

    // ---------------------------------------------------------------------------------------------
    // The entry point (the vault: msg.sender is the Safe)
    // ---------------------------------------------------------------------------------------------

    /// @notice Adds or removes liquidity and collects fees on the caller's own V4 positions, in one
    /// unlock. Operations run in order and are settled together, so a rebalance (remove one range,
    /// add another) only moves the net amounts.
    /// @dev Payable for native-ETH pools: what the vault owes in ETH is paid from msg.value, and the
    /// rest of msg.value is refunded to the caller.
    /// @return amounts0 Per operation, the vault's currency0 delta, fees included: negative = paid,
    /// positive = received
    /// @return amounts1 Same, for currency1
    function modifyLiquidityV4(
        V4LiquidityOp[] calldata ops,
        uint256 deadline
    )
        external
        payable
        nonReentrant
        checkDeadline(deadline)
        returns (int256[] memory amounts0, int256[] memory amounts1)
    {
        return _modifyLiquidityV4(ops, false);
    }

    /// @notice {modifyLiquidityV4}, which also records the range of every operation that adds
    /// liquidity in the caller's list for that pool, and deletes the ranges of that list that are now
    /// empty ({PositionRecorder}). Operations that remove or collect touch no list.
    function modifyLiquidityV4WithRecording(
        V4LiquidityOp[] calldata ops,
        uint256 deadline
    )
        external
        payable
        nonReentrant
        checkDeadline(deadline)
        returns (int256[] memory amounts0, int256[] memory amounts1)
    {
        return _modifyLiquidityV4(ops, true);
    }

    /// @dev The body of both entry points. With `record`, records each add's range once every operation
    /// has run and been settled, so the cleanup sees the positions as the batch left them, and before
    /// the caller's change is refunded.
    function _modifyLiquidityV4(
        V4LiquidityOp[] calldata ops,
        bool record
    )
        private
        returns (int256[] memory amounts0, int256[] memory amounts1)
    {
        // What the proxy held before msg.value arrived: no operation may spend it
        uint256 heldBefore = address(this).balance - msg.value;
        V4Roles memory roles = _v4Roles[msg.sender];
        require(roles.rolesModifier != address(0), V4RolesNotSet());
        _requireRolesOf(roles.rolesModifier, msg.sender);

        // Refuses a bad add before anything runs. Each add is checked again when it runs ({_modifyAsVault}).
        bool adds = false;
        for (uint256 i = 0; i < ops.length; i++) {
            if (ops[i].liquidityDelta > 0) {
                adds = true;
                _requireAddAllowed(msg.sender, ops[i].key);
            }
        }
        // A call that adds liquidity counts once against the add cooldown, however many ranges it adds
        // to; removing and collecting never do ({VaultSettings})
        if (adds) _useAddCooldown(msg.sender);

        _setContext(msg.sender, roles.rolesModifier, roles.roleKey, msg.value);
        bytes memory result = POOL_MANAGER.unlock(bytes.concat(LIQUIDITY_TAG, abi.encode(ops)));
        _setContext(address(0), address(0), bytes32(0), 0);

        (amounts0, amounts1) = abi.decode(result, (int256[], int256[]));

        if (record) {
            for (uint256 i = 0; i < ops.length; i++) {
                V4LiquidityOp calldata op = ops[i];
                if (op.liquidityDelta > 0) {
                    _recordRange(
                        msg.sender,
                        keccak256(abi.encode(op.key)),
                        Range({tickLower: op.tickLower, tickUpper: op.tickUpper, salt: op.salt}),
                        _isEmptyV4
                    );
                }
            }
        }

        // Unspent msg.value is the caller's change: the PoolManager pays what the vault is owed to the
        // vault directly, never to the proxy (see {PoolManagerBase-_refundExcessNative})
        _refundExcessNative(heldBefore);
    }

    // ---------------------------------------------------------------------------------------------
    // The callback
    // ---------------------------------------------------------------------------------------------

    /// @inheritdoc PoolManagerBase
    /// @dev {PoolManagerBase-unlockCallback} has checked that the PoolManager is the caller and that
    /// the data carries `LIQUIDITY_TAG`; `data` is what follows the tag.
    function _liquidityCallback(bytes calldata data) internal override returns (bytes memory) {
        (address vault, address rolesModifier, bytes32 roleKey, uint256 value) = _context();
        require(vault != address(0), NoLiquidityOperation());

        V4LiquidityOp[] memory ops = abi.decode(data, (V4LiquidityOp[]));
        uint256 n = ops.length;
        int256[] memory amounts0 = new int256[](n);
        int256[] memory amounts1 = new int256[](n);
        // Each operation touches two currencies
        address[] memory currencies = new address[](2 * n);
        uint256 count = 0;

        // 1. The vault modifies its own positions
        for (uint256 i = 0; i < n; i++) {
            (amounts0[i], amounts1[i]) = _modifyAsVault(vault, rolesModifier, roleKey, ops[i]);
            count = _addCurrency(currencies, count, Currency.unwrap(ops[i].key.currency0));
            count = _addCurrency(currencies, count, Currency.unwrap(ops[i].key.currency1));
        }

        // 2. Settle the vault's net deltas, as the PoolManager books them. Payments first, then
        // takes, which re-read each delta after any payment.
        for (uint256 i = 0; i < count; i++) {
            int256 delta = _deltaOf(vault, currencies[i]);
            // forge-lint: disable-next-line(unsafe-typecast)
            if (delta < 0) _payFor(vault, currencies[i], uint256(-delta), value);
        }
        for (uint256 i = 0; i < count; i++) {
            int256 delta = _deltaOf(vault, currencies[i]);
            // forge-lint: disable-next-line(unsafe-typecast)
            if (delta > 0) _takeAsVault(rolesModifier, roleKey, vault, currencies[i], uint256(delta));
        }

        // 3. Every delta, the vault's and this contract's, must now be zero; the PoolManager reverts
        // the whole unlock otherwise (`CurrencyNotSettled`).
        return abi.encode(amounts0, amounts1);
    }

    // The unlock runs the vault's operations, then settles each currency, in loops: one call to the
    // vault's own Roles modifier or to the PoolManager per operation or currency, and any failure
    // reverts the whole rebalance, which is all or nothing.
    // forge-lint: disable-start(require-revert-in-loop, calls-loop)
    /// @dev The vault calls `modifyLiquidity` through its Roles modifier; checks the op's limits, and for an
    /// add the registry and the band
    function _modifyAsVault(
        address vault,
        address rolesModifier,
        bytes32 roleKey,
        V4LiquidityOp memory op
    )
        private
        returns (int256 amount0, int256 amount1)
    {
        // Checked again, not only up front: an earlier operation's hook may have moved this pool's price
        if (op.liquidityDelta > 0) _requireAddAllowed(vault, op.key);
        // {check} says yes only while this flag is set. Until the call returns, the only code that runs
        // is the vault's own modifier and Safe (with any guard its owners installed), the PoolManager
        // and the pool's hook, if it has one: no token.
        _setModifying(true);
        (bool success, bytes memory returnData) = IRoles(rolesModifier)
            .execTransactionWithRoleReturnData(
                address(POOL_MANAGER),
                0,
                abi.encodeCall(
                    IPoolManagerMinimal.modifyLiquidity,
                    (
                        op.key,
                        ModifyLiquidityParams({
                            tickLower: op.tickLower,
                            tickUpper: op.tickUpper,
                            liquidityDelta: op.liquidityDelta,
                            salt: op.salt
                        }),
                        ""
                    )
                ),
                Operation.Call,
                roleKey,
                true
            );
        _setModifying(false);
        // `shouldRevert` makes Roles revert on failure; a modifier that reports one without reverting is
        // refused too
        require(success, RolesCallFailed());
        // Adding liquidity never moves a pool's price, but the pool's own hook may have
        if (op.liquidityDelta > 0 && address(op.key.hooks) != address(0)) _requireAddAllowed(vault, op.key);
        // callerDelta = the position's principal + the fees it was paid out (v4-core PoolManager), less
        // what the pool's hook took, if it has one
        (BalanceDelta callerDelta, BalanceDelta feesAccrued) = abi.decode(returnData, (BalanceDelta, BalanceDelta));
        amount0 = callerDelta.amount0();
        amount1 = callerDelta.amount1();
        _checkLimit(op.liquidityDelta, amount0, feesAccrued.amount0(), op.amount0Limit);
        _checkLimit(op.liquidityDelta, amount1, feesAccrued.amount1(), op.amount1Limit);
    }

    /// @dev Reverts unless `vault` registered the pool with `PERMISSION_MINT` and its current tick is inside
    /// the vault's band for it
    function _requireAddAllowed(address vault, PoolKey memory key) private view {
        bytes32 poolId = keccak256(abi.encode(key));
        (int24 minTick, int24 maxTick) = _requireAllowed(vault, poolId, PERMISSION_MINT);
        _requireInBand(_currentTick(poolId), minTick, maxTick);
    }

    /// @dev The vault takes what it is owed, to itself, through its Roles modifier
    function _takeAsVault(
        address rolesModifier,
        bytes32 roleKey,
        address vault,
        address currency,
        uint256 amount
    )
        private
    {
        bool success = IRoles(rolesModifier)
            .execTransactionWithRole(
                address(POOL_MANAGER),
                0,
                abi.encodeCall(IPoolManagerMinimal.take, (Currency.wrap(currency), vault, amount)),
                Operation.Call,
                roleKey,
                true
            );
        require(success, RolesCallFailed());
    }

    /// @dev Pays `owed` of `currency` to the PoolManager on the vault's behalf
    function _payFor(address vault, address currency, uint256 owed, uint256 value) private {
        if (currency == address(0)) {
            require(owed <= value, NotEnoughEthSent());
            // Native settlement needs no synced currency; reset whatever may be there
            POOL_MANAGER.sync(Currency.wrap(address(0)));
            require(POOL_MANAGER.settleFor{value: owed}(vault) == owed, UnexpectedSettlement());
        } else {
            POOL_MANAGER.sync(Currency.wrap(currency));
            // `vault` is the caller of modifyLiquidityV4 (the transient context it set): the
            // operation is paid by the account that made the call, never by one named in calldata
            // forge-lint: disable-next-line(arbitrary-send-erc20)
            TransferHelper.safeTransferFrom(currency, vault, address(POOL_MANAGER), owed);
            require(POOL_MANAGER.settleFor(vault) == owed, UnexpectedSettlement());
        }
    }

    /// @dev Adding: `limit` is the most the vault deposits into the position. That is `amount` without
    /// `fees`, the fees the position was paid out at the same time, which would otherwise offset the
    /// deposit and loosen the limit. Removing or collecting: the least it receives, fees included.
    function _checkLimit(int256 liquidityDelta, int256 amount, int256 fees, uint128 limit) private pure {
        if (liquidityDelta > 0) {
            // Both are int128 values, so the difference cannot overflow
            int256 deposit = amount - fees;
            // forge-lint: disable-next-line(unsafe-typecast)
            if (deposit < 0) require(uint256(-deposit) <= limit, TooMuchRequested());
        } else {
            // forge-lint: disable-next-line(unsafe-typecast)
            require(amount >= 0 && uint256(amount) >= limit, TooLittleReceived());
        }
    }

    /// @dev The vault's current delta in `currency`, as the PoolManager books it (v4-core
    /// `TransientStateLibrary.currencyDelta`)
    function _deltaOf(address vault, address currency) private view returns (int256) {
        return int256(uint256(POOL_MANAGER.exttload(keccak256(abi.encode(vault, currency)))));
    }

    // forge-lint: disable-end(require-revert-in-loop, calls-loop)

    /// @dev Whether the vault's position over `range` in the pool `poolId` holds no liquidity. A V4
    /// position is paid all its fees whenever its liquidity changes, so one with none has nothing left
    /// to collect either. Reads `pools[poolId].positions[positionKey].liquidity` (v4-core
    /// `StateLibrary.getPositionLiquidity`: `positions` is at offset 6 of a pool's state, the position
    /// key is `Position.calculatePositionKey`).
    function _isEmptyV4(address vault, bytes32 poolId, Range memory range) private view returns (bool) {
        bytes32 positionKey = keccak256(abi.encodePacked(vault, range.tickLower, range.tickUpper, range.salt));
        bytes32 slot = keccak256(abi.encode(positionKey, uint256(_poolStateSlot(poolId)) + 6));
        return uint128(uint256(POOL_MANAGER.extsload(slot))) == 0;
    }

    function _addCurrency(address[] memory currencies, uint256 count, address currency) private pure returns (uint256) {
        for (uint256 i = 0; i < count; i++) {
            if (currencies[i] == currency) return count;
        }
        currencies[count] = currency;
        return count + 1;
    }

    function _requireRolesOf(address rolesModifier, address vault) private view {
        require(
            IRoles(rolesModifier).avatar() == vault && IRoles(rolesModifier).target() == vault,
            RolesModifierNotTheVaults()
        );
    }

    function _setContext(address vault, address rolesModifier, bytes32 roleKey, uint256 value) private {
        assembly ("memory-safe") {
            tstore(CONTEXT_SLOT, vault)
            tstore(add(CONTEXT_SLOT, 1), rolesModifier)
            tstore(add(CONTEXT_SLOT, 2), roleKey)
            tstore(add(CONTEXT_SLOT, 3), value)
        }
    }

    function _context() private view returns (address vault, address rolesModifier, bytes32 roleKey, uint256 value) {
        assembly ("memory-safe") {
            vault := tload(CONTEXT_SLOT)
            rolesModifier := tload(add(CONTEXT_SLOT, 1))
            roleKey := tload(add(CONTEXT_SLOT, 2))
            value := tload(add(CONTEXT_SLOT, 3))
        }
    }

    function _setModifying(bool modifying) private {
        assembly ("memory-safe") {
            tstore(add(CONTEXT_SLOT, 4), modifying)
        }
    }

    function _modifying() private view returns (bool modifying) {
        assembly ("memory-safe") {
            modifying := tload(add(CONTEXT_SLOT, 4))
        }
    }

    // ---------------------------------------------------------------------------------------------
    // The Roles custom condition
    // ---------------------------------------------------------------------------------------------

    /// @notice Roles custom condition for this contract's `PoolManager.modifyLiquidity` permission
    /// @dev Called by a vault's Roles modifier (msg.sender) while it authorizes the vault's
    /// `modifyLiquidity` call, i.e. in the middle of `modifyLiquidityV4`: deliberately `view` and not
    /// behind the reentrancy lock. Decodes the whole calldata itself and never reverts, whatever the
    /// input. Allows the call only if:
    /// - it is this contract's own: made while `modifyLiquidityV4` runs, from {_modifyAsVault}, and
    ///   msg.sender is the modifier that operation runs through (its transient context). The role
    ///   exists for this contract's calls only: any other member of it, such as a helper contract or
    ///   the executor added by mistake, is refused, removals included, even if an operation in
    ///   progress hands it control (through a token that runs outside code). The one exception is
    ///   code that runs inside this contract's call itself, a guard the owners installed on the
    ///   modifier or the Safe, or the pool's hook: never make either a member of the role. Without this
    ///   check, such a member could add the vault's liquidity at a price outside the band or during the
    ///   add cooldown;
    /// - it is a plain call of `modifyLiquidity` on the PoolManager, with no value and empty hook data;
    /// - when it adds liquidity, the vault of that operation has `PERMISSION_MINT` on the pool.
    function check(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256,
        uint256,
        bytes12
    )
        external
        view
        override
        returns (bool, bytes32)
    {
        // Zero outside an operation. `_modifyLiquidityV4` checked, before setting it, that the modifier
        // has the vault as both avatar and target.
        (address vault, address rolesModifier,,) = _context();
        if (vault == address(0) || msg.sender != rolesModifier || !_modifying()) {
            return (false, "Not the proxy's call");
        }

        if (to != address(POOL_MANAGER)) return (false, "Not the PoolManager");
        if (value != 0) return (false, "Value not allowed");
        if (operation != uint8(Operation.Call)) return (false, "Not a call");
        if (data.length != MODIFY_LIQUIDITY_CALLDATA_LENGTH) return (false, "Malformed calldata");
        if (bytes4(data[:4]) != IPoolManagerMinimal.modifyLiquidity.selector) return (false, "Not modifyLiquidity");

        // key: currency0, currency1, fee, tickSpacing, hooks; params: tickLower, tickUpper,
        // liquidityDelta, salt; then the hook data's offset and length
        if (
            !_isAddress(_calldataWord(data, 0)) || !_isAddress(_calldataWord(data, 1))
                || _calldataWord(data, 2) >> 24 != 0 || !_isInt24(_calldataWord(data, 3))
                || !_isAddress(_calldataWord(data, 4)) || !_isInt24(_calldataWord(data, 5))
                || !_isInt24(_calldataWord(data, 6))
        ) return (false, "Malformed calldata");
        if (_calldataWord(data, 9) != 0x140 || _calldataWord(data, 10) != 0) return (false, "Hook data not empty");

        // forge-lint: disable-next-line(unsafe-typecast)
        if (int256(_calldataWord(data, 7)) > 0) {
            // The PoolId: keccak256 of the five key words, validated above, hence canonical
            if (!_hasPermission(vault, keccak256(data[4:164]), PERMISSION_MINT)) return (false, "Pool not allowed");
        }
        return (true, bytes32(0));
    }

    /// @dev The `i`-th 32-byte word after the selector. The caller has checked the length.
    function _calldataWord(bytes calldata data, uint256 i) private pure returns (uint256) {
        return uint256(bytes32(data[4 + 32 * i:36 + 32 * i]));
    }

    function _isAddress(uint256 word) private pure returns (bool) {
        return word >> 160 == 0;
    }

    function _isInt24(uint256 word) private pure returns (bool) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return int256(word) == int256(int24(int256(word)));
    }
}
