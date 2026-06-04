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

    function test_setDelays_setsHoldDuration() public {
        vm.prank(_controller());
        cashModule.setDelays(1, 3600, 1, 7 days);
        assertEq(cashModule.getHoldDuration(), 7 days);
    }

    function _controller() internal view returns (address) {
        return owner;
    }
}
