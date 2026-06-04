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

    /**
     * @notice Creates a pending hold reserving funds for a card authorization
     * @dev DEBIT holds reserve token amounts; CREDIT holds reserve USD borrow capacity (virtual borrow).
     *      The hold mode must match the safe's current mode. Aggregates are bumped via `_activate`.
     * @param safe Address of the EtherFi Safe
     * @param authId Unique authorization id for this hold
     * @param mode Mode captured at authorization (must match the safe's current mode)
     * @param tokens DEBIT: tokens to reserve; CREDIT: single settle token
     * @param amountsInUsd USD (6-dec) amount per token
     * @custom:throws HoldAlreadyExists if a hold for authId already exists
     * @custom:throws HoldModeMismatch if mode does not match the safe's current mode
     * @custom:throws HoldInsufficientAvailable if a DEBIT reservation exceeds available balance
     * @custom:throws HoldInsufficientBorrowCapacity if a CREDIT virtual borrow exceeds max borrow
     */
    function createHold(address safe, bytes32 authId, Mode mode, address[] calldata tokens, uint256[] calldata amountsInUsd)
        external whenNotPaused nonReentrant onlyEtherFiWallet onlyEtherFiSafe(safe)
    {
        CashModuleStorage storage $ = _getCashModuleStorage();
        Hold storage h = $.holds[authId];
        if (h.status != HoldStatus.None) revert IPendingHolds.HoldAlreadyExists();
        if (tokens.length != amountsInUsd.length || tokens.length == 0) revert ArrayLengthMismatch();

        _setCurrentMode($.safeCashConfig[safe]);
        if (mode != $.safeCashConfig[safe].mode) revert IPendingHolds.HoldModeMismatch();

        uint256 usdTotal;
        for (uint256 i = 0; i < amountsInUsd.length;) { usdTotal += amountsInUsd[i]; unchecked { ++i; } }
        if (usdTotal == 0) revert AmountZero();

        $.safeCashConfig[safe].spendingLimit.checkAvailableForHold($.openHoldUsdTotal[safe], usdTotal);

        h.safe = safe;
        h.mode = mode;
        h.status = HoldStatus.Created;
        h.createdAt = uint64(block.timestamp);
        h.expiry = uint64(block.timestamp) + $.holdDuration;
        h.usdAmount = uint128(usdTotal);

        if (mode == Mode.Credit) {
            if (tokens.length > 1) revert OnlyOneTokenAllowedInCreditMode();
            h.tokens.push(tokens[0]);
            h.amounts.push(0);
            _checkCreditFeasibility($, safe, usdTotal, tokens[0]);
        } else {
            if (tokens.length > 1) tokens.checkDuplicates();
            for (uint256 i = 0; i < tokens.length;) {
                if (!_isBorrowToken($.debtManager, tokens[i])) revert UnsupportedToken();
                uint256 tokenAmt = $.debtManager.convertUsdToCollateralToken(tokens[i], amountsInUsd[i]);
                if (tokenAmt == 0) revert AmountZero();
                h.tokens.push(tokens[i]);
                h.amounts.push(tokenAmt);
                _checkDebitFeasibility(safe, tokens[i], tokenAmt);
                unchecked { ++i; }
            }
        }

        _activate($, authId);
        $.cashEventEmitter.emitHoldCreated(safe, authId, mode, h.tokens, h.amounts, usdTotal, h.expiry);
    }

    /**
     * @notice Updates an open hold's reserved amount, keeping the captured mode
     * @dev The relayer (ETHER_FI_WALLET_ROLE) may resize an open (Created/Updated) hold before it
     *      expires. The old reservation is removed from the aggregates via `_deactivate`, the hold's
     *      tokens/amounts are rebuilt for the new USD amount in the SAME captured mode, feasibility is
     *      re-checked (an increase must fit; a decrease always fits since the old reservation is freed
     *      first), and the new reservation is re-applied via `_activate`. A revert anywhere rolls the
     *      whole tx back, leaving the original hold intact.
     * @param safe Address of the EtherFi Safe
     * @param authId Authorization id of the hold to update
     * @param tokens DEBIT: tokens to reserve; CREDIT: single settle token
     * @param amountsInUsd USD (6-dec) amount per token
     * @custom:throws HoldDoesNotExist if no hold exists for authId on this safe
     * @custom:throws HoldAlreadyResolved if the hold is already Completed or Released
     * @custom:throws HoldExpired if the hold has expired
     * @custom:throws HoldInsufficientAvailable if a DEBIT reservation exceeds available balance
     * @custom:throws HoldInsufficientBorrowCapacity if a CREDIT virtual borrow exceeds max borrow
     */
    function updateHold(address safe, bytes32 authId, address[] calldata tokens, uint256[] calldata amountsInUsd)
        external whenNotPaused nonReentrant onlyEtherFiWallet onlyEtherFiSafe(safe)
    {
        CashModuleStorage storage $ = _getCashModuleStorage();
        Hold storage h = $.holds[authId];
        if (h.status == HoldStatus.None || h.safe != safe) revert IPendingHolds.HoldDoesNotExist();
        if (h.status == HoldStatus.Completed || h.status == HoldStatus.Released) revert IPendingHolds.HoldAlreadyResolved();
        if (block.timestamp > h.expiry) revert IPendingHolds.HoldExpired();
        if (tokens.length != amountsInUsd.length || tokens.length == 0) revert ArrayLengthMismatch();

        _deactivate($, authId);

        uint256 newUsd;
        for (uint256 i = 0; i < amountsInUsd.length;) { newUsd += amountsInUsd[i]; unchecked { ++i; } }
        if (newUsd == 0) revert AmountZero();

        $.safeCashConfig[safe].spendingLimit.checkAvailableForHold($.openHoldUsdTotal[safe], newUsd);

        delete h.tokens;
        delete h.amounts;
        h.usdAmount = uint128(newUsd);
        h.status = HoldStatus.Updated;

        if (h.mode == Mode.Credit) {
            if (tokens.length > 1) revert OnlyOneTokenAllowedInCreditMode();
            h.tokens.push(tokens[0]);
            h.amounts.push(0);
            _checkCreditFeasibility($, safe, newUsd, tokens[0]);
        } else {
            if (tokens.length > 1) tokens.checkDuplicates();
            for (uint256 i = 0; i < tokens.length;) {
                if (!_isBorrowToken($.debtManager, tokens[i])) revert UnsupportedToken();
                uint256 tokenAmt = $.debtManager.convertUsdToCollateralToken(tokens[i], amountsInUsd[i]);
                if (tokenAmt == 0) revert AmountZero();
                h.tokens.push(tokens[i]);
                h.amounts.push(tokenAmt);
                _checkDebitFeasibility(safe, tokens[i], tokenAmt);
                unchecked { ++i; }
            }
        }

        _activate($, authId);
        $.cashEventEmitter.emitHoldUpdated(safe, authId, newUsd);
    }

    /**
     * @notice Releases an open hold, freeing its reservation
     * @dev The relayer (ETHER_FI_WALLET_ROLE) may release an open hold at any time. Anyone may
     *      release it once it has expired (block.timestamp > h.expiry). Releasing reverses the
     *      reservation via `_deactivate` and marks the hold Released.
     * @param safe Address of the EtherFi Safe
     * @param authId Authorization id of the hold to release
     * @custom:throws HoldDoesNotExist if no hold exists for authId on this safe
     * @custom:throws HoldAlreadyResolved if the hold is already Completed or Released
     * @custom:throws HoldNotExpired if a non-relayer releases before expiry
     */
    function releaseHold(address safe, bytes32 authId) external whenNotPaused nonReentrant onlyEtherFiSafe(safe) {
        CashModuleStorage storage $ = _getCashModuleStorage();
        Hold storage h = $.holds[authId];
        if (h.status == HoldStatus.None || h.safe != safe) revert IPendingHolds.HoldDoesNotExist();
        if (h.status == HoldStatus.Completed || h.status == HoldStatus.Released) revert IPendingHolds.HoldAlreadyResolved();
        if (!roleRegistry().hasRole(ETHER_FI_WALLET_ROLE, msg.sender) && block.timestamp <= h.expiry) revert IPendingHolds.HoldNotExpired();
        _deactivate($, authId);
        h.status = HoldStatus.Released;
        $.cashEventEmitter.emitHoldReleased(safe, authId);
    }

    /// @dev DEBIT feasibility: new reservation must fit balance - pendingWithdrawal - existing debit holds.
    function _checkDebitFeasibility(address safe, address token, uint256 newTokenAmt) internal view {
        uint256 bal = IERC20(token).balanceOf(safe);
        uint256 reserved = _pendingWithdrawalAmount(safe, token) + getDebitHoldReservation(safe, token);
        if (newTokenAmt + reserved > bal) revert IPendingHolds.HoldInsufficientAvailable();
    }

    /// @dev CREDIT feasibility: effective borrowings + usd <= max borrow.
    function _checkCreditFeasibility(CashModuleStorage storage $, address safe, uint256 usd, address token) internal view {
        if (!_isBorrowToken($.debtManager, token)) revert UnsupportedToken();
        (, uint256 totalBorrowings) = $.debtManager.borrowingOf(safe);
        uint256 effective = totalBorrowings + getCreditHeldUsd(safe) + usd;
        if (effective > $.debtManager.getMaxBorrowAmount(safe, true)) revert IPendingHolds.HoldInsufficientBorrowCapacity();
    }
}
