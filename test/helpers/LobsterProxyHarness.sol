// SPDX-License-Identifier: GPL-3.0
pragma solidity =0.8.28;

import {LobsterProxy} from "../../src/LobsterProxy.sol";

/// @notice LobsterProxy plus one test-only function that writes the transient context
/// `modifyLiquidityV4` sets while it runs, so a test can ask `check` what it answers in the middle of
/// an operation. Same constructor arguments, same storage layout: etch its code over a deployed
/// LobsterProxy to keep that proxy's registry and settings, with
/// `vm.etch(address(proxy), address(new LobsterProxyHarness(factory, manager)).code)`.
/// The context lasts until the end of the transaction, or until a `modifyLiquidityV4` call overwrites
/// and clears it. A Foundry test runs as one transaction, except under `forge test --isolate`, where
/// every call from the test is its own and the context is gone before the next one: tests that use
/// this harness need the default, non-isolated mode.
contract LobsterProxyHarness is LobsterProxy {
    /// @dev UniswapV4LiquidityProxy's CONTEXT_SLOT, private there:
    /// keccak256("lobster.V4LiquidityProxy.context")
    uint256 private constant V4_CONTEXT_SLOT = 0xc99a7bc870431655f3b19b4b23bc3dc010e0d34c076f3ad995b7245c6c505391;

    constructor(address _uniV3Factory, address _poolManager) LobsterProxy(_uniV3Factory, _poolManager) {}

    /// @notice As if `modifyLiquidityV4` were running for `vault`, through `rolesModifier`; with
    /// `modifying`, as if it were making its own `modifyLiquidity` call right now. Zeros end it.
    function setV4Context(address vault, address rolesModifier, bool modifying) external {
        assembly ("memory-safe") {
            tstore(V4_CONTEXT_SLOT, vault)
            tstore(add(V4_CONTEXT_SLOT, 1), rolesModifier)
            tstore(add(V4_CONTEXT_SLOT, 4), modifying)
        }
    }
}
