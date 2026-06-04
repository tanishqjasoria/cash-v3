// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { ICashModule } from "../../../../src/interfaces/ICashModule.sol";
import { CashModuleTestSetup } from "./CashModuleTestSetup.t.sol";

contract PendingHoldsTest is CashModuleTestSetup {
    function test_aggregates_defaultToZero() public view {
        assertEq(cashModule.getDebitHoldReservation(address(safe), address(usdc)), 0);
        assertEq(cashModule.getCreditHeldUsd(address(safe)), 0);
        assertEq(cashModule.getHoldDuration(), 0);
    }
}
