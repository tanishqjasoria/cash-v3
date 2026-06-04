// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IPendingHolds } from "../../../../src/interfaces/IPendingHolds.sol";
import { Mode } from "../../../../src/interfaces/ICashModule.sol";
import { ModuleCheckBalance } from "../../../../src/modules/ModuleCheckBalance.sol";
import { CashModuleTestSetup } from "./CashModuleTestSetup.t.sol";

contract MCBHarness is ModuleCheckBalance {
    constructor(address dp) ModuleCheckBalance(dp) {}
    function avail(address safe, address asset) external view returns (uint256) { return _getAvailableAmount(safe, asset); }
}

contract ModuleCheckBalanceHoldsTest is CashModuleTestSetup {
    MCBHarness harness;

    function _oneAddr(address a) internal pure returns (address[] memory r) { r = new address[](1); r[0] = a; }
    function _oneUint(uint256 a) internal pure returns (uint256[] memory r) { r = new uint256[](1); r[0] = a; }

    function _setUpHarness() internal { harness = new MCBHarness(address(dataProvider)); }

    function test_debitHold_reducesModuleAvailable() public {
        _setUpHarness();
        deal(address(usdc), address(safe), 1000e6);
        uint256 before = harness.avail(address(safe), address(usdc));
        assertEq(before, 1000e6);

        bytes32 a = keccak256("av");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));

        uint256 reserved = debtManager.convertUsdToCollateralToken(address(usdc), 100e6);
        assertEq(harness.avail(address(safe), address(usdc)), 1000e6 - reserved);
    }

    function test_debitHold_overBalanceClampsToZero() public {
        _setUpHarness();
        deal(address(usdc), address(safe), 100e6);
        bytes32 a = keccak256("av2");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        // drop balance below the reservation
        deal(address(usdc), address(safe), 99e6);
        assertEq(harness.avail(address(safe), address(usdc)), 0); // clamps, does not underflow/revert
    }
}
