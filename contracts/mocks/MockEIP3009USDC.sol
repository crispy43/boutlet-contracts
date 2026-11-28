// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {MockPaymentAsset} from "./MockPaymentAsset.sol";

contract MockEIP3009USDC is MockPaymentAsset {
    constructor() MockPaymentAsset("Mock USD Coin", "mUSDC", 6) {}
}
