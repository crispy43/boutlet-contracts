// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @title RevenueRouterProxy
/// @notice ERC-1967 proxy whose implementation is upgraded through RevenueRouter's UUPS logic.
/// @dev `initializationData` must encode RevenueRouter.initialize so that ownership and
///      treasury configuration are set atomically during construction.
contract RevenueRouterProxy is ERC1967Proxy {
    constructor(
        address implementation,
        bytes memory initializationData
    ) ERC1967Proxy(implementation, initializationData) {}
}
