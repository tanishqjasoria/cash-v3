// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { ICashModule, Mode, BinSponsor, Cashback } from "../../../../src/interfaces/ICashModule.sol";
import { IPendingHolds, Hold, HoldStatus } from "../../../../src/interfaces/IPendingHolds.sol";
import { ArrayDeDupLib } from "../../../../src/libraries/ArrayDeDupLib.sol";
import { CashVerificationLib } from "../../../../src/libraries/CashVerificationLib.sol";
import { SpendingLimitLib } from "../../../../src/libraries/SpendingLimitLib.sol";
import { CashModuleTestSetup, MessageHashUtils } from "./CashModuleTestSetup.t.sol";

contract PendingHoldsTest is CashModuleTestSetup {
    using MessageHashUtils for bytes32;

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
        vm.prank(_controller());
        cashModule.setDelays(1, 3600, 1, 7 days);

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
        vm.expectRevert(SpendingLimitLib.ExceededDailySpendingLimit.selector); // shadow 100 + 100 > 150
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("s2"), Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        vm.stopPrank();
    }

    /// @dev Funds usdc collateral (50% LTV gives ~500e6 max borrow) and switches the safe to Credit mode.
    ///      DebtManager already holds usdc borrow liquidity from the fixture. Leaves enough capacity for a
    ///      100e6 credit hold but not a 5000e6 one.
    function _enterCreditWithCapacity() internal {
        deal(address(usdc), address(safe), 1000e6);
        _setMode(Mode.Credit);
        vm.warp(cashModule.incomingModeStartTime(address(safe)) + 1);
    }

    function test_createHold_credit_bumpsCreditHeldUsd() public {
        _enterCreditWithCapacity();
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("c1"), Mode.Credit, _oneAddr(address(usdc)), _oneUint(100e6));
        assertEq(cashModule.getCreditHeldUsd(address(safe)), 100e6);
        assertEq(cashModule.getDebitHoldReservation(address(safe), address(usdc)), 0);
        Hold memory h = cashModule.getHold(keccak256("c1"));
        assertEq(uint8(h.mode), uint8(Mode.Credit));
        assertEq(h.usdAmount, 100e6);
    }

    function test_createHold_credit_revertsWhenOverCapacity() public {
        _enterCreditWithCapacity();
        // 1000e6 usdc collateral at 50% LTV gives ~500e6 max borrow. 5000e6 exceeds borrow
        // capacity while staying under the 10_000e6 daily spending limit, so the credit
        // feasibility check (not the spending-limit check) is what reverts.
        vm.prank(etherFiWallet);
        vm.expectRevert(IPendingHolds.HoldInsufficientBorrowCapacity.selector);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("c2"), Mode.Credit, _oneAddr(address(usdc)), _oneUint(5000e6));
    }

    function test_createHold_credit_revertsOnMultiTokenInCreditMode() public {
        _enterCreditWithCapacity();
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(weETH);
        uint256[] memory usd = new uint256[](2);
        usd[0] = 10e6;
        usd[1] = 10e6;
        vm.prank(etherFiWallet);
        vm.expectRevert(ICashModule.OnlyOneTokenAllowedInCreditMode.selector);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("c3"), Mode.Credit, tokens, usd);
    }

    function test_releaseHold_relayerFreesReservation() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 a = keccak256("r1");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        assertGt(cashModule.getDebitHoldReservation(address(safe), address(usdc)), 0);

        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).releaseHold(address(safe), a);
        assertEq(cashModule.getDebitHoldReservation(address(safe), address(usdc)), 0);
        assertEq(uint8(cashModule.getHold(a).status), uint8(HoldStatus.Released));
    }

    function test_releaseHold_permissionlessAfterExpiry() public {
        deal(address(usdc), address(safe), 1000e6);
        vm.prank(_controller());
        cashModule.setDelays(1, 3600, 1, 1 days); // holdDuration = 1 day
        bytes32 a = keccak256("r2");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));

        // random address cannot release before expiry
        vm.prank(address(0xBEEF));
        vm.expectRevert(IPendingHolds.HoldNotExpired.selector);
        IPendingHolds(address(cashModule)).releaseHold(address(safe), a);

        // after expiry, anyone can
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(address(0xBEEF));
        IPendingHolds(address(cashModule)).releaseHold(address(safe), a);
        assertEq(cashModule.getDebitHoldReservation(address(safe), address(usdc)), 0);
        assertEq(uint8(cashModule.getHold(a).status), uint8(HoldStatus.Released));
    }

    function test_releaseHold_revertsOnAlreadyResolved() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 a = keccak256("r3");
        vm.startPrank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        IPendingHolds(address(cashModule)).releaseHold(address(safe), a);
        vm.expectRevert(IPendingHolds.HoldAlreadyResolved.selector);
        IPendingHolds(address(cashModule)).releaseHold(address(safe), a);
        vm.stopPrank();
    }

    function test_updateHold_decreaseFreesReservation() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 a = keccak256("u1");
        vm.startPrank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        IPendingHolds(address(cashModule)).updateHold(address(safe), a, _oneAddr(address(usdc)), _oneUint(60e6));
        vm.stopPrank();
        assertEq(cashModule.getDebitHoldReservation(address(safe), address(usdc)), debtManager.convertUsdToCollateralToken(address(usdc), 60e6));
        assertEq(cashModule.getHold(a).usdAmount, 60e6);
        assertEq(uint8(cashModule.getHold(a).status), uint8(HoldStatus.Updated));
    }

    function test_updateHold_increaseRechecksFeasibilityAndReverts() public {
        deal(address(usdc), address(safe), 100e6); // only 100 available
        bytes32 a = keccak256("u1b");
        vm.startPrank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(80e6));
        vm.expectRevert(IPendingHolds.HoldInsufficientAvailable.selector);
        IPendingHolds(address(cashModule)).updateHold(address(safe), a, _oneAddr(address(usdc)), _oneUint(150e6)); // exceeds 100 balance
        vm.stopPrank();
        // original hold intact (the failed update rolled back)
        assertEq(cashModule.getHold(a).usdAmount, 80e6);
    }

    function test_updateHold_revertsAfterExpiry() public {
        deal(address(usdc), address(safe), 1000e6);
        vm.prank(_controller());
        cashModule.setDelays(1, 3600, 1, 1 days);
        bytes32 a = keccak256("u2");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(etherFiWallet);
        vm.expectRevert(IPendingHolds.HoldExpired.selector);
        IPendingHolds(address(cashModule)).updateHold(address(safe), a, _oneAddr(address(usdc)), _oneUint(60e6));
    }

    function test_debitHold_reducesCollateralAndMaxBorrow() public {
        deal(address(usdc), address(safe), 1000e6);
        uint256 maxBefore = debtManager.getMaxBorrowAmount(address(safe), true);
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("col"), Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        uint256 maxAfter = debtManager.getMaxBorrowAmount(address(safe), true);
        assertLt(maxAfter, maxBefore); // held tokens no longer back borrowing
    }

    function test_debitHold_overBalanceClampsNotReverts() public {
        deal(address(usdc), address(safe), 1000e6);
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("clamp"), Mode.Debit, _oneAddr(address(usdc)), _oneUint(1000e6));
        // drop balance below the reservation
        deal(address(usdc), address(safe), 999e6);
        // these must NOT revert:
        cashLens.getUserTotalCollateral(address(safe));
        assertEq(cashLens.getUserCollateralForToken(address(safe), address(usdc)), 0);
        // and maxBorrow must be computable (no revert)
        debtManager.getMaxBorrowAmount(address(safe), true);
    }

    function test_withdrawalCannotDrainHeldTokens() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 a = keccak256("w");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(1000e6));

        // Build owner-quorum signatures up front so the reverting call is the immediate next call.
        address[] memory tokens = _oneAddr(address(usdc));
        uint256[] memory amounts = _oneUint(1000e6);
        bytes32 digestHash = keccak256(abi.encodePacked(CashVerificationLib.REQUEST_WITHDRAWAL_METHOD, block.chainid, address(safe), safe.nonce(), abi.encode(tokens, amounts, withdrawRecipient))).toEthSignedMessageHash();

        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(owner1Pk, digestHash);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(owner2Pk, digestHash);

        address[] memory signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;

        bytes[] memory signatures = new bytes[](2);
        signatures[0] = abi.encodePacked(r1, s1, v1);
        signatures[1] = abi.encodePacked(r2, s2, v2);

        // an owner-quorum withdrawal for the full balance must now revert (held)
        vm.expectRevert(ICashModule.InsufficientBalance.selector);
        cashModule.requestWithdrawal(address(safe), tokens, amounts, withdrawRecipient, signers, signatures);
    }

    function test_withdrawalAllowedForUnheldPortion() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 a = keccak256("w2");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a, Mode.Debit, _oneAddr(address(usdc)), _oneUint(400e6));
        // withdrawing 600 (= 1000 - 400 held) should succeed
        _requestWithdrawal(_oneAddr(address(usdc)), _oneUint(600e6), withdrawRecipient);
        assertEq(cashModule.getPendingWithdrawalAmount(address(safe), address(usdc)), 600e6);
    }

    // ===== Task 3.1: credit holds count in DebtManager capacity/health, not liquidation =====

    function test_creditHold_shrinksRemainingCapacity() public {
        _enterCreditWithCapacity();
        uint256 capBefore = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        assertGt(capBefore, 100e6); // sanity: enough headroom for the hold

        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("cap1"), Mode.Credit, _oneAddr(address(usdc)), _oneUint(100e6));

        uint256 capAfter = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        assertEq(capAfter, capBefore - 100e6);
    }

    function test_creditHold_notCountedInLiquidatable() public {
        _enterCreditWithCapacity();
        // No real debt; a credit hold near the full LTV budget must NOT make the account liquidatable.
        uint256 cap = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        assertGt(cap, 0);

        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("liq1"), Mode.Credit, _oneAddr(address(usdc)), _oneUint(cap));

        assertEq(debtManager.remainingBorrowingCapacityInUSD(address(safe)), 0); // capacity exhausted by the hold
        assertFalse(debtManager.liquidatable(address(safe)));                    // but NOT liquidatable (no real debt)
    }

    function test_creditHolds_compoundAgainstCapacity() public {
        _enterCreditWithCapacity();
        uint256 cap = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        assertGt(cap, 0);

        // First hold consumes ~60% of capacity.
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("cmp1"), Mode.Credit, _oneAddr(address(usdc)), _oneUint((cap * 6) / 10));

        // A second hold for ~50% of the ORIGINAL capacity must now exceed remaining headroom and revert,
        // proving the first hold flows through _effectiveBorrowings into the capacity check createHold uses.
        vm.prank(etherFiWallet);
        vm.expectRevert(IPendingHolds.HoldInsufficientBorrowCapacity.selector);
        IPendingHolds(address(cashModule)).createHold(address(safe), keccak256("cmp2"), Mode.Credit, _oneAddr(address(usdc)), _oneUint((cap * 5) / 10));
    }

    // ===== Task 4: completeHold captured-mode settlement =====

    function _noCb() internal pure returns (Cashback[] memory) { return new Cashback[](0); }

    function test_completeHold_debit_equalCapture() public {
        deal(address(usdc), address(safe), 1000e6);
        uint256 dispBefore = usdc.balanceOf(address(settlementDispatcherReap));
        bytes32 auth = keccak256("d-eq");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        uint256 tokenAmt = debtManager.convertUsdToCollateralToken(address(usdc), 100e6);
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("d-eq-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(100e6), _noCb());
        assertEq(usdc.balanceOf(address(settlementDispatcherReap)), dispBefore + tokenAmt);
        assertEq(cashModule.getDebitHoldReservation(address(safe), address(usdc)), 0);
        assertEq(uint8(cashModule.getHold(auth).status), uint8(HoldStatus.Completed));
    }

    function test_completeHold_debit_underCapture() public {
        deal(address(usdc), address(safe), 1000e6);
        uint256 dispBefore = usdc.balanceOf(address(settlementDispatcherReap));
        bytes32 auth = keccak256("d-un");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        uint256 amt60 = debtManager.convertUsdToCollateralToken(address(usdc), 60e6);
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("d-un-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(60e6), _noCb());
        assertEq(usdc.balanceOf(address(settlementDispatcherReap)), dispBefore + amt60);
        assertEq(cashModule.getDebitHoldReservation(address(safe), address(usdc)), 0); // remainder freed
    }

    function test_completeHold_debit_overCapture() public {
        deal(address(usdc), address(safe), 1000e6);
        uint256 dispBefore = usdc.balanceOf(address(settlementDispatcherReap));
        bytes32 auth = keccak256("d-ov");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        uint256 amt150 = debtManager.convertUsdToCollateralToken(address(usdc), 150e6);
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("d-ov-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(150e6), _noCb());
        assertEq(usdc.balanceOf(address(settlementDispatcherReap)), dispBefore + amt150);
    }

    // proves _deactivate-before-settle: full-balance hold settles fully (else InsufficientBalance)
    function test_completeHold_debit_fullBalanceSelfReleases() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 auth = keccak256("d-full");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Debit, _oneAddr(address(usdc)), _oneUint(1000e6));
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("d-full-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(1000e6), _noCb());
        assertEq(usdc.balanceOf(address(safe)), 0);
    }

    function test_completeHold_credit_equalCapture() public {
        _enterCreditWithCapacity();
        bytes32 auth = keccak256("c-eq");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Credit, _oneAddr(address(usdc)), _oneUint(100e6));
        assertEq(cashModule.getCreditHeldUsd(address(safe)), 100e6);
        (, uint256 debtBefore) = debtManager.borrowingOf(address(safe));
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("c-eq-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(100e6), _noCb());
        assertEq(cashModule.getCreditHeldUsd(address(safe)), 0);            // hold released
        (, uint256 debtAfter) = debtManager.borrowingOf(address(safe));
        assertApproxEqAbs(debtAfter - debtBefore, 100e6, 1e3);              // real debt created (loosen tol only if rounding needs)
        assertEq(uint8(cashModule.getHold(auth).status), uint8(HoldStatus.Completed));
    }

    function test_completeHold_credit_underCapture() public {
        _enterCreditWithCapacity();
        bytes32 auth = keccak256("c-un");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Credit, _oneAddr(address(usdc)), _oneUint(100e6));
        (, uint256 debtBefore) = debtManager.borrowingOf(address(safe));
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("c-un-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(60e6), _noCb());
        assertEq(cashModule.getCreditHeldUsd(address(safe)), 0);
        (, uint256 debtAfter) = debtManager.borrowingOf(address(safe));
        assertApproxEqAbs(debtAfter - debtBefore, 60e6, 1e3);
    }

    function test_completeHold_revertsWhenAlreadyCompleted() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 auth = keccak256("g1");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("g1-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(100e6), _noCb());
        vm.prank(etherFiWallet);
        vm.expectRevert(IPendingHolds.HoldAlreadyResolved.selector);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("g1-tx2"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(100e6), _noCb());
    }

    function test_completeHold_revertsWhenReleased() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 auth = keccak256("g2");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).releaseHold(address(safe), auth);
        vm.prank(etherFiWallet);
        vm.expectRevert(IPendingHolds.HoldAlreadyResolved.selector);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("g2-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(100e6), _noCb());
    }

    function test_completeHold_debit_revertsOnDuplicateTokens() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 auth = keccak256("dup");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        address[] memory toks = new address[](2);
        toks[0] = address(usdc); toks[1] = address(usdc);
        uint256[] memory amts = new uint256[](2);
        amts[0] = 100e6; amts[1] = 100e6;
        vm.prank(etherFiWallet);
        vm.expectRevert(ArrayDeDupLib.DuplicateElementFound.selector);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("dup-tx"), BinSponsor.Reap, toks, amts, _noCb());
    }

    function test_completeHold_revertsOnReusedTxId() public {
        deal(address(usdc), address(safe), 1000e6);
        bytes32 a1 = keccak256("g3a");
        bytes32 a2 = keccak256("g3b");
        bytes32 sharedTx = keccak256("g3-tx");
        vm.startPrank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), a1, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        IPendingHolds(address(cashModule)).createHold(address(safe), a2, Mode.Debit, _oneAddr(address(usdc)), _oneUint(100e6));
        IPendingHolds(address(cashModule)).completeHold(address(safe), a1, sharedTx, BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(100e6), _noCb());
        vm.expectRevert(ICashModule.TransactionAlreadyCleared.selector);
        IPendingHolds(address(cashModule)).completeHold(address(safe), a2, sharedTx, BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(100e6), _noCb());
        vm.stopPrank();
    }

    // ===== Task 4.4: credit hold infeasible at completion (price-drift proxy) =====

    function test_completeHold_credit_revertsWhenFinalExceedsCapacity() public {
        _enterCreditWithCapacity();
        uint256 cap = debtManager.getMaxBorrowAmount(address(safe), true);
        assertGt(cap, 0);

        bytes32 auth = keccak256("drift-rev");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Credit, _oneAddr(address(usdc)), _oneUint((cap * 7) / 10));

        // Consume ~20% of capacity with a REAL credit borrow (fits: 70% hold + 20% real = 90% <= cap).
        vm.prank(etherFiWallet);
        cashModule.spend(address(safe), keccak256("drift-real"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint((cap * 2) / 10), _noCb());

        // Over-capture: free the 70% hold, then borrow 90% on top of the 20% real debt = 110% > cap -> ensureHealth reverts.
        vm.prank(etherFiWallet);
        vm.expectRevert(); // IDebtManager.AccountUnhealthy (borrow's ensureHealth)
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("drift-rev-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint((cap * 9) / 10), _noCb());

        // The hold must remain OPEN (revert rolled back _deactivate + status change) so it can be retried smaller.
        Hold memory h = cashModule.getHold(auth);
        assertTrue(uint8(h.status) == uint8(HoldStatus.Created) || uint8(h.status) == uint8(HoldStatus.Updated));
        assertEq(cashModule.getCreditHeldUsd(address(safe)), (cap * 7) / 10); // reservation intact
    }

    function test_completeHold_credit_settleSmallerSucceeds() public {
        _enterCreditWithCapacity();
        uint256 cap = debtManager.getMaxBorrowAmount(address(safe), true);

        bytes32 auth = keccak256("drift-fit");
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).createHold(address(safe), auth, Mode.Credit, _oneAddr(address(usdc)), _oneUint((cap * 7) / 10));

        vm.prank(etherFiWallet);
        cashModule.spend(address(safe), keccak256("drift-fit-real"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint((cap * 2) / 10), _noCb());

        (, uint256 debtBefore) = debtManager.borrowingOf(address(safe));
        // Settle-smaller: complete for 70% (= held). Frees 70% hold, borrows 70% on 20% real = 90% <= cap -> OK.
        uint256 fit = (cap * 7) / 10;
        vm.prank(etherFiWallet);
        IPendingHolds(address(cashModule)).completeHold(address(safe), auth, keccak256("drift-fit-tx"), BinSponsor.Reap, _oneAddr(address(usdc)), _oneUint(fit), _noCb());

        assertEq(cashModule.getCreditHeldUsd(address(safe)), 0);             // hold settled/freed
        (, uint256 debtAfter) = debtManager.borrowingOf(address(safe));
        assertApproxEqAbs(debtAfter - debtBefore, fit, 1e3);                 // borrowed the fitting amount
        assertEq(uint8(cashModule.getHold(auth).status), uint8(HoldStatus.Completed));
    }
}
