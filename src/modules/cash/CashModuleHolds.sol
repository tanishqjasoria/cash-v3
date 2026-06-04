// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { EnumerableSetLib } from "solady/utils/EnumerableSetLib.sol";

import { BinSponsor, Cashback, Mode } from "../../interfaces/ICashModule.sol";
import { Hold, HoldStatus, IPendingHolds } from "../../interfaces/IPendingHolds.sol";
import { IDebtManager } from "../../interfaces/IDebtManager.sol";
import { IEtherFiSafe } from "../../interfaces/IEtherFiSafe.sol";
import { SpendingLimit, SpendingLimitLib } from "../../libraries/SpendingLimitLib.sol";
import { ArrayDeDupLib } from "../../libraries/ArrayDeDupLib.sol";
import { CashModuleStorageContract } from "./CashModuleStorageContract.sol";

/// @title CashModuleHolds
/// @notice Pending-holds facet of the CashModule. Reached via CashModuleCore's fallback
///         (CashModuleSetters inherits this contract). Shares CashModuleStorage.
contract CashModuleHolds is CashModuleStorageContract {
    using EnumerableSetLib for EnumerableSetLib.AddressSet;
    using EnumerableSetLib for EnumerableSetLib.Bytes32Set;
    using SpendingLimitLib for SpendingLimit;
    using ArrayDeDupLib for address[];

    constructor(address _etherFiDataProvider) CashModuleStorageContract(_etherFiDataProvider) {
        _disableInitializers();
    }
}
