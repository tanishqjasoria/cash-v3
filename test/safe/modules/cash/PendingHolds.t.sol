// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { ICashModule, Mode } from "../../../../src/interfaces/ICashModule.sol";
import { IPendingHolds, Hold, HoldStatus } from "../../../../src/interfaces/IPendingHolds.sol";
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

    function _oneAddr(address a) internal pure returns (address[] memory r) { r = new address[](1); r[0] = a; }
    function _oneUint(uint256 a) internal pure returns (uint256[] memory r) { r = new uint256[](1); r[0] = a; }

    function test_createHold_debit_reservesTokensAndBumpsAggregate() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 authId = keccak256("auth-1");

        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), authId, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));

        uint256 reserved = debtManager.convertUsdToCollateralToken(address(usdc), 100e6);
        assertEq(cashModule.getDebitHoldReservation(address(safe), address(usdc)), reserved);

        Hold memory h = cashModule.getHold(authId);
        assertEq(uint8(h.status), uint8(HoldStatus.Created));
        assertEq(uint8(h.mode), uint8(Mode.Debit));
        assertEq(h.usdAmount, 100e6);
        assertEq(h.safe, address(safe));
        assertEq(h.expiry, uint64(block.timestamp) + cashModule.getHoldDuration());
    }

    function test_createHold_revertsOnDuplicateAuthId() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 authId = keccak256("auth-1");
        vm.startPrank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), authId, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        vm.expectRevert(IPendingHolds.HoldAlreadyExists.selector);
        IPendingHolds(address(cashModule)).createHold(address(safe), authId, Mode.Debit, _oneAddr(address(usdc)), _oneUint(50e6));
        vm.stopPrank();
    }

    function test_createHold_debit_revertsWhenExceedsBalance() public {
        deal(address(usdc), address(safe), 50e6); // only 50 available
        vm.prank(etherFiWallet);
        vm.expectRevert(IPendingHolds.HoldInsufficientAvailable.selector);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("a2"), Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
    }

    function test_createHold_revertsWhenShadowExceedsDailyLimit() public {
        // Fixture default daily limit is 10_000e6. Decreases are delayed by spendLimitDelay (3600s),
        // so lower the daily limit to 150e6 and warp past the delay to activate it.
        deal(address(usdc), address(safe), 1000e6);
        _updateSpendingLimit(150e6, 1_000_000e6);
        (, uint64 spendLimitDelay,) = cashModule.getDelays();
        vm.warp(block.timestamp + spendLimitDelay + 1);

        vm.startPrank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("s1"), Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        vm.expectRevert(); // ExceededDailySpendingLimit (shadow 100 + 100 > 150)
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("s2"), Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        vm.stopPrank();
    }
}
