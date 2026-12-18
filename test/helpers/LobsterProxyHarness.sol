// SPDX-License-Identifier: GPL-3.0
pragma solidity =0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {LobsterProxy} from "../../src/LobsterProxy.sol";

/// @notice LobsterProxy plus one test-only function that makes a call while the transient context
/// `modifyLiquidityV4` sets is in place, so a test can see what `check` answers in the middle of an
/// operation. Same constructor arguments, same storage layout: etch its code over a deployed
/// LobsterProxy to keep that proxy's registry and settings, with
/// `vm.etch(address(proxy), address(new LobsterProxyHarness(factory, manager)).code)`.
/// Transient storage lasts one transaction, and Foundry runs every call a test makes as its own
/// transaction for it, so a context written by one call of the test is gone by the next. Hence
/// {callInContext} writes the context, makes the call and clears the context, all in one call.
contract LobsterProxyHarness is LobsterProxy {
    /// @dev Foundry's cheatcode address, for `prank`
    Vm private constant VM = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    /// @dev UniswapV4LiquidityProxy's CONTEXT_SLOT, private there:
    /// keccak256("lobster.V4LiquidityProxy.context")
    uint256 private constant V4_CONTEXT_SLOT = 0xc99a7bc870431655f3b19b4b23bc3dc010e0d34c076f3ad995b7245c6c505391;

    constructor(address _uniV3Factory, address _poolManager) LobsterProxy(_uniV3Factory, _poolManager) {}

    /// @notice As if `modifyLiquidityV4` were running for `vault`, through `rolesModifier` (with
    /// `pinnedCall` nonzero, as if it were making its own `modifyLiquidity` call, the calldata of which
    /// hashes to `pinnedCall`, right now), `sender` calls `target` with `data`. Returns what that call
    /// returned, without reverting.
    function callInContext(
        address vault,
        address rolesModifier,
        bytes32 pinnedCall,
        address sender,
        address target,
        bytes calldata data
    )
        external
        returns (bool ok, bytes memory ret)
    {
        _writeContext(vault, rolesModifier, pinnedCall);
        VM.prank(sender);
        (ok, ret) = target.call(data);
        _writeContext(address(0), address(0), bytes32(0));
    }

    function _writeContext(address vault, address rolesModifier, bytes32 pinnedCall) private {
        assembly ("memory-safe") {
            tstore(V4_CONTEXT_SLOT, vault)
            tstore(add(V4_CONTEXT_SLOT, 1), rolesModifier)
            tstore(add(V4_CONTEXT_SLOT, 4), pinnedCall)
        }
    }
}
