// SPDX-License-Identifier: GPL-3.0
pragma solidity >=0.8.27;

import {Guards} from "./Guards.sol";

/// @title Per-vault settings: the loss check on loops, cooldowns between swaps and between adds, and a
/// global cooldown between transactions
/// @notice Each vault (in practice its owners, through the Safe) sets for itself:
/// - with `setLoopCheck`, whether its `swap` calls that loop (a leg's output is a token an earlier leg
///   spent) must leave it with at least as much of every token as they paid in ({UniswapSwapProxy}).
///   On by default;
/// - with `setCooldowns`, three waiting times and how many adds one add cooldown allows. After a `swap`
///   call, the vault's next `swap` call must wait `swapCooldown` seconds. Adds (V3 `mint` or
///   `mintWithRecording`, or a `modifyLiquidityV4` call with at least one adding operation) may run
///   back to back up to `addsPerCooldown` in a row (0 or 1: one); the next one then waits `addCooldown`
///   seconds after the last. A pause of `addCooldown` seconds between two adds starts a new row, so no
///   period of `addCooldown` seconds holds more than `addsPerCooldown` adds. 0, the default for both
///   waiting times, means no cooldown. And `globalCooldown`, in blocks: after a transaction in which
///   the vault called `swap`, `mint`, `mintWithRecording`, `modifyLiquidityV4` or
///   `modifyLiquidityV4WithRecording`, its next such transaction must wait `globalCooldown` blocks. It
///   counts every one of those calls, removals, collects and loops included, but a transaction only
///   once, however many of them it makes: a whole rebalance runs in one. 0, the default, means none.
///   Blocks are `block.number`, which on Arbitrum is Ethereum's block number (about 12 seconds), not
///   Arbitrum's own; V3 `burn` and `collect`, made by the vault on the pool itself, are not counted.
/// The swap and add cooldowns are independent, so a rebalance (swap, remove, collect, add) runs back to
/// back; the global cooldown applies on top of both.
/// Removing liquidity and collecting fees never wait for, nor start, the swap or add cooldown (V4 ones
/// do count against the global cooldown, like any `modifyLiquidityV4` call). A `swap` call that
/// loops while the loss check is on neither waits nor starts the swap cooldown, since it cannot lose
/// value; with the check off, it is a swap like any other and does both.
/// @dev Why: the band limits the price of each trade or add, and the loss check on loops stops a single
/// call from churning or cycling, but a compromised executor working with an accomplice can still lose a
/// slice of value per call (one trade, or one add, at a pushed in-band price). The cooldowns limit how
/// often, which gives monitoring time to revoke the executor. The global cooldown limits how many
/// transactions the executor can make at all, whatever they do. The adds are counted against time, never
/// per transaction or per batch: the proxy cannot tell a batch apart from adds the accomplice's trades
/// are interleaved with, in one block or, through an executor with EIP-7702 code, in one transaction.
/// Every add a row may hold is one more such slice, and a whole row can run at once, before monitoring
/// can react: a longer add cooldown only slows the rows after it. So keep `addsPerCooldown` as low as the
/// vault's strategy allows, and narrow its bands in proportion when it is above one. The executor can
/// also use up the current row ahead of a Safe transaction that lowers it. Turning the loss check off gives
/// the churning and cycling back, inside one call, to whoever holds the executor's role, so leave it on
/// unless the vault needs loops that may lose. The owners' own calls through this contract count against
/// every cooldown too: to act at once, set them to 0 in the same Safe transaction. Like the registry, a
/// vault's settings are written only by the
/// vault itself: the executor's role must never include `setLoopCheck` or `setCooldowns`, or it could
/// switch the protections off. One storage slot per vault; a configured cooldown costs one SLOAD and one
/// SSTORE per call, anything else a single SLOAD.
abstract contract VaultSettings is Guards {
    /// @dev Everything for one vault, in one storage slot. Timestamps are uint32 (until 2106), like the
    /// `swap` deadline.
    struct Settings {
        uint32 swapCooldown;
        uint32 addCooldown;
        /// @dev When the vault's last cooled-down swap call ran; 0 if none
        uint32 lastSwap;
        /// @dev When the vault's last liquidity add ran; 0 if none
        uint32 lastAdd;
        /// @dev The vault turned the loss check on loops off. Stored inverted so that the default, a
        /// vault that never set it, has the check on.
        bool loopCheckOff;
        /// @dev How many adds a row may hold; 0 and 1 both mean one
        uint8 addsPerCooldown;
        /// @dev How many adds the vault's current row holds: adds each less than `addCooldown` after the
        /// one before. Counted only while the vault has an add cooldown.
        uint8 recentAdds;
        /// @dev How many blocks the vault's next transaction must wait after its last; 0 for none
        uint32 globalCooldown;
        /// @dev The block of the vault's last transaction counted against the global cooldown; 0 if none
        uint40 lastTxBlock;
    }

    mapping(address vault => Settings) private _settings;

    /// @dev keccak256("lobster.VaultSettings.globalCooldown"). Transient slot keccak256(abi.encode(vault,
    /// TX_ADMITTED_SEED)) is 1 once a call of the vault's current transaction was admitted under its global
    /// cooldown.
    uint256 private constant TX_ADMITTED_SEED = 0x8b96d20e12eb624722507d44492ee96568568fd69bc799342f5a44e1ea1d55dd;

    event CooldownsSet(
        address indexed vault, uint32 swapCooldown, uint32 addCooldown, uint8 addsPerCooldown, uint32 globalCooldown
    );
    event LoopCheckSet(address indexed vault, bool enabled);

    /// @notice Turns the loss check on loops on or off for the caller. On by default.
    /// @dev Writes only `msg.sender`'s settings. Meant for the vault's owners, never its executor.
    function setLoopCheck(bool enabled) external nonReentrant {
        _settings[msg.sender].loopCheckOff = !enabled;
        emit LoopCheckSet(msg.sender, enabled);
    }

    /// @notice Whether `vault`'s `swap` calls that loop must pass the loss check
    function loopCheckOf(address vault) external view returns (bool enabled) {
        return !_settings[vault].loopCheckOff;
    }

    /// @notice Sets the caller's waiting times, in seconds, between two `swap` calls and between two rows
    /// of liquidity adds, how many adds a row may hold (0 or 1: one), and its global cooldown, in blocks,
    /// between two transactions. A waiting time of 0 means no cooldown.
    /// @dev Writes only `msg.sender`'s settings and keeps when it last swapped, added and made a
    /// transaction, and how many adds its current row holds, so new values apply from there. Meant for the
    /// vault's owners, never its executor.
    function setCooldowns(
        uint32 swapCooldown,
        uint32 addCooldown,
        uint8 addsPerCooldown,
        uint32 globalCooldown
    )
        external
        nonReentrant
    {
        Settings storage settings = _settings[msg.sender];
        settings.swapCooldown = swapCooldown;
        settings.addCooldown = addCooldown;
        settings.addsPerCooldown = addsPerCooldown;
        settings.globalCooldown = globalCooldown;
        emit CooldownsSet(msg.sender, swapCooldown, addCooldown, addsPerCooldown, globalCooldown);
    }

    /// @notice `vault`'s waiting times, when it last swapped and last added liquidity (0 if never), how
    /// many adds a row may hold (0 or 1: one), and how many its current row holds. The next swap is
    /// allowed from `lastSwap + swapCooldown`. The next add is allowed straight away while `recentAdds`
    /// is below `addsPerCooldown`, otherwise from `lastAdd + addCooldown`; from then on `recentAdds` is
    /// stale until the next add resets it. The next transaction is allowed from block
    /// `lastTxBlock + globalCooldown`.
    function cooldownsOf(address vault)
        external
        view
        returns (
            uint32 swapCooldown,
            uint32 addCooldown,
            uint32 lastSwap,
            uint32 lastAdd,
            uint8 addsPerCooldown,
            uint8 recentAdds,
            uint32 globalCooldown,
            uint40 lastTxBlock
        )
    {
        Settings memory settings = _settings[vault];
        return (
            settings.swapCooldown,
            settings.addCooldown,
            settings.lastSwap,
            settings.lastAdd,
            settings.addsPerCooldown,
            settings.recentAdds,
            settings.globalCooldown,
            settings.lastTxBlock
        );
    }

    /// @dev Admits a call by `vault` under its global cooldown. The first such call of a transaction
    /// reverts unless `globalCooldown` blocks have passed since the vault's last transaction, and records
    /// this one; every later call of the same transaction passes. Nothing is written when the vault set no
    /// global cooldown.
    function _useGlobalCooldown(address vault) internal {
        Settings storage settings = _settings[vault];
        uint32 globalCooldown = settings.globalCooldown;
        if (globalCooldown == 0) return;
        uint256 slot;
        bool admitted;
        assembly ("memory-safe") {
            mstore(0, vault)
            mstore(0x20, TX_ADMITTED_SEED)
            slot := keccak256(0, 0x40)
            admitted := tload(slot)
        }
        if (admitted) return;
        uint40 lastTxBlock = settings.lastTxBlock;
        // lastTxBlock is 0 until the vault's first recorded transaction, which never waits
        require(lastTxBlock == 0 || block.number >= uint256(lastTxBlock) + globalCooldown, GlobalCooldownActive());
        // forge-lint: disable-next-line(unsafe-typecast)
        settings.lastTxBlock = uint40(block.number);
        assembly ("memory-safe") {
            tstore(slot, 1)
        }
    }

    /// @dev Admits a `swap` call by `vault` that loops or not (`loops`), and returns whether it must pass
    /// the loss check on loops: when it loops and the vault left the check on. Such a call cannot lose
    /// value, so it neither waits for nor starts the swap cooldown. Any other call reverts if the
    /// vault's swap cooldown has not run out, else is recorded; nothing is written when the vault set no
    /// swap cooldown.
    function _admitSwap(address vault, bool loops) internal returns (bool checkLoss) {
        Settings storage settings = _settings[vault];
        if (loops && !settings.loopCheckOff) return true;
        uint32 swapCooldown = settings.swapCooldown;
        if (swapCooldown == 0) return false;
        uint32 lastSwap = settings.lastSwap;
        // lastSwap is 0 until the vault's first recorded swap, which never waits
        require(
            // Cooldowns are wall-clock by design, like deadlines
            // forge-lint: disable-next-line(block-timestamp)
            lastSwap == 0 || block.timestamp >= uint256(lastSwap) + swapCooldown,
            SwapCooldownActive()
        );
        // forge-lint: disable-next-line(unsafe-typecast)
        settings.lastSwap = uint32(block.timestamp);
        return false;
    }

    /// @dev Reverts if `vault`'s current row of adds is full and the add cooldown has not run out since
    /// its last add, else records this add in the row. Nothing is written when the vault set no add
    /// cooldown.
    function _useAddCooldown(address vault) internal {
        Settings storage settings = _settings[vault];
        uint32 addCooldown = settings.addCooldown;
        if (addCooldown == 0) return;
        uint32 lastAdd = settings.lastAdd;
        uint8 recentAdds = settings.recentAdds;
        // A pause of a whole cooldown since the last add starts a new row. lastAdd is 0 until the vault's
        // first recorded add, which never waits.
        // Cooldowns are wall-clock by design, like deadlines
        // forge-lint: disable-next-line(block-timestamp)
        if (lastAdd == 0 || block.timestamp >= uint256(lastAdd) + addCooldown) recentAdds = 0;
        // The first add of a row always passes, so that 0 allows one add like 1
        require(recentAdds == 0 || recentAdds < settings.addsPerCooldown, AddCooldownActive());
        // forge-lint: disable-next-line(unsafe-typecast)
        settings.lastAdd = uint32(block.timestamp);
        // At most 254 here (0, or below addsPerCooldown): no overflow
        settings.recentAdds = recentAdds + 1;
    }
}
