// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4;

/// @title Every custom error LobsterProxy and its mixins revert with
/// @dev One place, so integrators decode a single error ABI. Inherited through {Deadline}, the root
/// of every mixin. The vendored Uniswap libraries (TransferHelper's `STF`/`ST`/`SA`/`STE`,
/// TickMath's `T`/`R`) keep their short revert strings, the swap path's own token transfers revert with
/// the same `STF`/`ST`, and Uniswap's own errors (V3 pools, the V4 PoolManager) surface unchanged.
interface IProxyErrors {
    // --- Every entry point
    /// @notice `block.timestamp` is past the call's `deadline`
    error TransactionTooOld();
    /// @notice A constructor argument is the zero address
    error ZeroAddress();
    /// @notice An entry point was called while another one is running (OpenZeppelin's selector)
    error ReentrancyGuardReentrantCall();
    /// @notice `mint`'s recipient is not the caller
    error RecipientMustBeCaller();

    // --- Pool registry
    /// @notice The caller has not registered this pool with the permission the call needs
    error PoolNotAllowed();
    /// @notice `setPools` got arrays of different lengths
    error LengthMismatch();
    /// @notice `setPools` got bits other than PERMISSION_MINT and PERMISSION_SWAP
    error InvalidPermissions();

    // --- Price bands
    /// @notice `setPriceBand` got minTick >= maxTick, or a tick outside the range Uniswap allows
    error InvalidPriceBand();
    /// @notice Adding liquidity to, or swapping on, a pool the caller has set no price band for
    error PriceBandNotSet();
    /// @notice Adding liquidity or swapping while the pool's current tick is outside the caller's price
    /// band, a swap (or a hook, on an add) that would leave it outside, or a swap on a hooked V4 pool whose
    /// amounts, the hook's share and fees included, make a worse price than the band allows
    error PriceOutOfBand();

    // --- Swaps and mint
    /// @notice Less output than `amountOutMinimum` (swaps), or than `amount0Limit` / `amount1Limit`
    /// when removing V4 liquidity or collecting fees
    error TooLittleReceived();
    /// @notice A swap consumed more than `amountIn` or `amountInMaximum`, or adding V4 liquidity would
    /// deposit more than `amount0Limit` / `amount1Limit` into the position
    error TooMuchRequested();
    /// @notice `mint` deposited less than `amount0Min` / `amount1Min`
    error PriceSlippageCheck();
    /// @notice `unlockCallback` called by someone other than the PoolManager
    error NotPoolManager();
    /// @notice A pool or the PoolManager returned deltas of an impossible sign, or a V3 swap paid nothing.
    /// Also a V4 hook that took more than a swap's whole output.
    error UnexpectedDelta();

    // --- swap
    /// @notice `swap` data that does not follow the packed format (see SwapFlags)
    error MalformedSwap();
    /// @notice A V3 leg's pool address has no pool deployed
    error NotAPool();
    /// @notice A callback the proxy did not expect: a V3 swap callback from anyone but the pool being
    /// called, or an unlock that is neither a swap nor a liquidity unlock
    error UnexpectedCallback();
    /// @notice The PoolManager settled a different amount than the proxy paid it
    error UnexpectedSettlement();
    /// @notice The call ended with parked funds not spent
    error FundsLeftInProxy();
    /// @notice A HELD leg found nothing parked to spend, or its SHARE of what is parked rounds to nothing
    error NothingHeld();
    /// @notice A swap call looped (a leg's output is a token an earlier leg spent) and left the caller
    /// with less of some token than it paid in. A loop is allowed only when it loses nothing, as an
    /// arbitrage does. Only for a caller that left the check on (`setLoopCheck`, on by default).
    error LossyLoop();

    // --- Cooldowns
    /// @notice A `swap` call before the caller's swap cooldown has run out. A call that loops does not
    /// wait while the caller keeps the loss check on.
    error SwapCooldownActive();
    /// @notice Adding liquidity once the caller has made all the adds in a row its add cooldown allows
    /// (`addsPerCooldown`, one by default), before that cooldown has run out since the last
    error AddCooldownActive();
    /// @notice The first call of a transaction (`swap`, `mint`, `modifyLiquidityV4` or a recording variant)
    /// before the caller's global cooldown, in blocks, has run out since its last transaction
    error GlobalCooldownActive();

    // --- V4 liquidity
    /// @notice The caller has not configured its Roles modifier with `setV4Roles`
    error V4RolesNotSet();
    /// @notice The Roles modifier's avatar or target is not the caller
    error RolesModifierNotTheVaults();
    /// @notice msg.value does not cover the ETH the vault owes
    error NotEnoughEthSent();
    /// @notice A liquidity unlock that `modifyLiquidityV4` did not open
    error NoLiquidityOperation();
    /// @notice The vault's Roles modifier reported a failed call without reverting
    error RolesCallFailed();
    /// @notice Adding liquidity to a V4 pool whose hook may change what a liquidity operation costs or
    /// pays: its address has v4-core's `AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG` or
    /// `AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG`
    error HookChargesLiquidity();
}
