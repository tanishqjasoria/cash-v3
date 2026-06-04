// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Mode } from "../../../../src/interfaces/ICashModule.sol";
import { CashEventEmitter } from "../../../../src/modules/cash/CashEventEmitter.sol";
import { CashModuleTestSetup } from "./CashModuleTestSetup.t.sol";

contract CashEventEmitterHoldsTest is CashModuleTestSetup {
    CashEventEmitter eventEmitter;

    function setUp() public override {
        super.setUp();
        eventEmitter = CashEventEmitter(address(cashEventEmitter));
    }

    function test_emitHoldCreated_onlyCashModule_emits() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 100e6;
        bytes32 authId = keccak256("e1");

        vm.expectEmit(true, true, false, true, address(eventEmitter));
        emit CashEventEmitter.HoldCreated(address(safe), authId, Mode.Debit, tokens, amounts, 100e6, uint64(block.timestamp + 1 days));

        vm.prank(address(cashModule));
        eventEmitter.emitHoldCreated(address(safe), authId, Mode.Debit, tokens, amounts, 100e6, uint64(block.timestamp + 1 days));
    }

    function test_emitHoldCreated_revertsForNonCashModule() public {
        address[] memory tokens = new address[](0);
        uint256[] memory amounts = new uint256[](0);
        vm.expectRevert();
        vm.prank(address(0xBEEF));
        eventEmitter.emitHoldCreated(address(safe), keccak256("x"), Mode.Debit, tokens, amounts, 0, 0);
    }

    function test_emitHoldUpdated_onlyCashModule_emits() public {
        bytes32 authId = keccak256("e2");

        vm.expectEmit(true, true, false, true, address(eventEmitter));
        emit CashEventEmitter.HoldUpdated(address(safe), authId, 250e6);

        vm.prank(address(cashModule));
        eventEmitter.emitHoldUpdated(address(safe), authId, 250e6);
    }

    function test_emitHoldUpdated_revertsForNonCashModule() public {
        vm.expectRevert();
        vm.prank(address(0xBEEF));
        eventEmitter.emitHoldUpdated(address(safe), keccak256("x"), 1);
    }

    function test_emitHoldCompleted_onlyCashModule_emits() public {
        bytes32 authId = keccak256("e3");
        bytes32 completedTxId = keccak256("tx3");

        vm.expectEmit(true, true, false, true, address(eventEmitter));
        emit CashEventEmitter.HoldCompleted(address(safe), authId, completedTxId, 90e6);

        vm.prank(address(cashModule));
        eventEmitter.emitHoldCompleted(address(safe), authId, completedTxId, 90e6);
    }

    function test_emitHoldCompleted_revertsForNonCashModule() public {
        vm.expectRevert();
        vm.prank(address(0xBEEF));
        eventEmitter.emitHoldCompleted(address(safe), keccak256("x"), keccak256("tx"), 1);
    }

    function test_emitHoldReleased_onlyCashModule_emits() public {
        bytes32 authId = keccak256("e4");

        vm.expectEmit(true, true, false, true, address(eventEmitter));
        emit CashEventEmitter.HoldReleased(address(safe), authId);

        vm.prank(address(cashModule));
        eventEmitter.emitHoldReleased(address(safe), authId);
    }

    function test_emitHoldReleased_revertsForNonCashModule() public {
        vm.expectRevert();
        vm.prank(address(0xBEEF));
        eventEmitter.emitHoldReleased(address(safe), keccak256("x"));
    }
}
