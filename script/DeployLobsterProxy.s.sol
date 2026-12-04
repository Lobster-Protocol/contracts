// SPDX-License-Identifier: GPL-3.0
pragma solidity =0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {LobsterProxy} from "../src/LobsterProxy.sol";
import {IUniswapV3FactoryMinimal} from "../src/interfaces/uniswapV3/IUniswapV3FactoryMinimal.sol";
import {PoolAddress} from "../src/libraries/uniswapV3/PoolAddress.sol";

/// @title Deploys LobsterProxy on Ethereum mainnet, Arbitrum One, Base or Sepolia
/// @notice The Uniswap V3 factory and V4 PoolManager are fixed here for each chain, never passed in,
/// and the script refuses any other chain. Before deploying it checks that both have code, and that
/// the proxy computes V3 pool addresses as this chain's factory deploys them (one known pool). After
/// deploying, it reads both addresses back from the new contract.
///
/// Simulate first; nothing is sent without `--broadcast`:
///   forge script script/DeployLobsterProxy.s.sol --rpc-url sepolia
/// Deploy and verify the source (`--rpc-url` is `sepolia`, `mainnet`, `arb1` or `base`, see foundry.toml):
///   forge script script/DeployLobsterProxy.s.sol --rpc-url sepolia --account deployer --broadcast \
///     --verify --etherscan-api-key $ETHERSCAN_API_KEY
/// `--account` names a keystore made once with `cast wallet import deployer --interactive`;
/// `--private-key` works too. Foundry records each run in broadcast/DeployLobsterProxy.s.sol/<chain id>/.
contract DeployLobsterProxy is Script {
    /// @dev What the proxy needs on one chain, and a V3 pool known to exist there (two tokens and a fee)
    struct Uniswap {
        address v3Factory;
        address poolManager;
        address tokenA;
        address tokenB;
        uint24 fee;
    }

    function run() external returns (LobsterProxy proxy) {
        Uniswap memory uniswap = uniswapOf(block.chainid);
        _checkUniswap(uniswap);

        vm.startBroadcast();
        proxy = new LobsterProxy(uniswap.v3Factory, uniswap.poolManager);
        vm.stopBroadcast();

        require(proxy.UNI_V3_FACTORY() == uniswap.v3Factory, "deployed with another V3 factory");
        require(address(proxy.POOL_MANAGER()) == uniswap.poolManager, "deployed with another PoolManager");
        console.log("Chain id:", block.chainid);
        console.log("LobsterProxy:", address(proxy));
    }

    /// @notice The Uniswap deployments on `chainId`; reverts for any chain but the four supported
    function uniswapOf(uint256 chainId) public pure returns (Uniswap memory) {
        if (chainId == 1) {
            // Reference pool: WETH / USDC 0.05%
            return Uniswap({
                v3Factory: 0x1F98431c8aD98523631AE4a59f267346ea31F984,
                poolManager: 0x000000000004444c5dc75cB358380D2e3dE08A90,
                tokenA: 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2,
                tokenB: 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48,
                fee: 500
            });
        }
        if (chainId == 42_161) {
            // Reference pool: WETH / USDC (native) 0.05%
            return Uniswap({
                v3Factory: 0x1F98431c8aD98523631AE4a59f267346ea31F984,
                poolManager: 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32,
                tokenA: 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1,
                tokenB: 0xaf88d065e77c8cC2239327C5EDb3A432268e5831,
                fee: 500
            });
        }
        if (chainId == 8453) {
            // Reference pool: WETH / USDC (native) 0.05%
            return Uniswap({
                v3Factory: 0x33128a8fC17869897dcE68Ed026d694621f6FDfD,
                poolManager: 0x498581fF718922c3f8e6A244956aF099B2652b2b,
                tokenA: 0x4200000000000000000000000000000000000006,
                tokenB: 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913,
                fee: 500
            });
        }
        if (chainId == 11_155_111) {
            // Reference pool: WETH / USDC 0.3%
            return Uniswap({
                v3Factory: 0x0227628f3F023bb0B980b67D528571c95c6DaC1c,
                poolManager: 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543,
                tokenA: 0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14,
                tokenB: 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238,
                fee: 3000
            });
        }
        revert("unsupported chain: only Ethereum mainnet (1), Arbitrum One (42161), Base (8453) and Sepolia (11155111)");
    }

    function _checkUniswap(Uniswap memory uniswap) internal view {
        require(uniswap.v3Factory.code.length != 0, "no code at the V3 factory");
        require(uniswap.poolManager.code.length != 0, "no code at the PoolManager");
        address pool = IUniswapV3FactoryMinimal(uniswap.v3Factory).getPool(uniswap.tokenA, uniswap.tokenB, uniswap.fee);
        require(pool != address(0), "reference V3 pool not found");
        PoolAddress.PoolKey memory key = PoolAddress.getPoolKey(uniswap.tokenA, uniswap.tokenB, uniswap.fee);
        require(
            PoolAddress.computeAddress(uniswap.v3Factory, key) == pool,
            "this chain's V3 factory uses another init code hash: V3 calls would fail"
        );
    }
}
