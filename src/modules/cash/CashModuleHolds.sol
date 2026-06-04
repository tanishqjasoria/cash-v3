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

    /// @notice CREDIT hold virtual-borrow total for a safe, 6-dec USD. O(1).
    function getCreditHeldUsd(address safe) public view returns (uint256) {
        return _getCashModuleStorage().creditHeldUsd[safe];
    }

    /// @notice Hold duration in seconds.
    function getHoldDuration() public view returns (uint64) {
        return _getCashModuleStorage().holdDuration;
    }

    /// @notice Fetches a hold record.
    function getHold(bytes32 authId) public view returns (Hold memory) {
        return _getCashModuleStorage().holds[authId];
    }

    /**
     * @notice Clears pending cashback for users
     * @param users Addresses of users to clear the pending cashback for
     * @param tokens Addresses of cashback tokens
     */
    function clearPendingCashback(address[] calldata users, address[] calldata tokens) external nonReentrant whenNotPaused {
        uint256 len = users.length;
        if (len == 0) revert InvalidInput();
        if (tokens.length > 1) tokens.checkDuplicates();
        if (len > 1) users.checkDuplicates();

        for (uint256 i = 0; i < len; ) {
            if (users[i] == address(0)) revert InvalidInput();

            for(uint256 j = 0; j < tokens.length; ) {
                if (tokens[j] == address(0)) revert InvalidInput();

                _retrievePendingCashback(users[i], tokens[j]);
                unchecked {
                    ++j;
                }
            }

            unchecked {
                ++i;
            }
        }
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

    /**
     * @notice Settles a pending hold (card capture): releases the reservation and spends the final
     *         amount in the hold's CAPTURED mode. Over/under-capture allowed.
     * @dev Captured-mode (Variant 1): a Credit-authorized hold borrows at completion even if the safe
     *      later switched to Debit, and vice-versa. The reservation is removed via `_deactivate` BEFORE
     *      re-spending so the hold never blocks its own settlement (debit: frees held tokens; credit:
     *      frees virtual-borrow capacity so the real borrow's health check does not double-count it).
     *      Completion is allowed regardless of expiry; if the hold was already permissionlessly released
     *      after expiry it is Released and this reverts HoldAlreadyResolved. Scheme A: the spending limit
     *      is charged here (it was only cap-checked, not charged, at auth).
     * @param safe Address of the EtherFi Safe
     * @param authId Authorization id of the hold to complete
     * @param txId Settlement transaction id (idempotency key)
     * @param binSponsor Settlement bin sponsor
     * @param tokens DEBIT: tokens to spend; CREDIT: single borrow token
     * @param amountsInUsd Final settled USD (6-dec) per token
     * @param cashbacks Cashback distributions for the settled spend
     * @custom:throws HoldDoesNotExist if no hold exists for authId on this safe
     * @custom:throws HoldAlreadyResolved if the hold is already Completed or Released
     * @custom:throws TransactionAlreadyCleared if txId was already used
     */
    function completeHold(
        address safe,
        bytes32 authId,
        bytes32 txId,
        BinSponsor binSponsor,
        address[] calldata tokens,
        uint256[] calldata amountsInUsd,
        Cashback[] calldata cashbacks
    ) external whenNotPaused nonReentrant onlyEtherFiWallet onlyEtherFiSafe(safe) {
        CashModuleStorage storage $ = _getCashModuleStorage();
        Mode mode = _validateCompleteHold($, safe, authId, txId, tokens, amountsInUsd);

        // Release the reservation FIRST so the hold never blocks its own settlement.
        _deactivate($, authId);
        $.holds[authId].status = HoldStatus.Completed;

        _completeHold($, safe, authId, txId, mode, binSponsor, tokens, amountsInUsd, cashbacks);
    }

    /// @dev Charges the spending limit (Scheme A), re-spends in the captured mode, pays cashback,
    ///      and emits HoldCompleted. Split out of completeHold to keep the top frame's stack small.
    function _completeHold(
        CashModuleStorage storage $, address safe, bytes32 authId, bytes32 txId, Mode mode, BinSponsor binSponsor,
        address[] calldata tokens, uint256[] calldata amountsInUsd, Cashback[] calldata cashbacks
    ) internal {
        uint256 finalUsd = _sumUsd(amountsInUsd);
        if (finalUsd == 0) revert AmountZero();

        // Scheme A: charge the spending limit at completion for the final settled amount.
        $.safeCashConfig[safe].transactionCleared[txId] = true;
        $.safeCashConfig[safe].spendingLimit.spend(finalUsd);

        // Re-spend in the captured mode, then pay cashback on the settled amount.
        _settleHold($, safe, txId, mode, binSponsor, tokens, amountsInUsd, finalUsd);
        _cashback($, safe, finalUsd, cashbacks);

        $.cashEventEmitter.emitHoldCompleted(safe, authId, txId, finalUsd);
    }

    /// @dev Validates a completeHold call and returns the hold's captured mode.
    function _validateCompleteHold(
        CashModuleStorage storage $, address safe, bytes32 authId, bytes32 txId,
        address[] calldata tokens, uint256[] calldata amountsInUsd
    ) internal view returns (Mode mode) {
        Hold storage h = $.holds[authId];
        if (h.status == HoldStatus.None || h.safe != safe) revert IPendingHolds.HoldDoesNotExist();
        if (h.status == HoldStatus.Completed || h.status == HoldStatus.Released) revert IPendingHolds.HoldAlreadyResolved();
        if (tokens.length != amountsInUsd.length || tokens.length == 0) revert ArrayLengthMismatch();
        if ($.safeCashConfig[safe].transactionCleared[txId]) revert TransactionAlreadyCleared();
        mode = h.mode;
        if (mode == Mode.Credit) {
            if (tokens.length > 1) revert OnlyOneTokenAllowedInCreditMode();
        } else if (tokens.length > 1) {
            tokens.checkDuplicates();
        }
    }

    /// @dev Sums a calldata USD array.
    function _sumUsd(uint256[] calldata amountsInUsd) internal pure returns (uint256 total) {
        uint256 len = amountsInUsd.length;
        for (uint256 i = 0; i < len;) { total += amountsInUsd[i]; unchecked { ++i; } }
    }

    /// @dev Dispatches settlement on the hold's CAPTURED mode (not the safe's current mode).
    function _settleHold(
        CashModuleStorage storage $, address safe, bytes32 txId, Mode mode, BinSponsor binSponsor,
        address[] calldata tokens, uint256[] calldata amountsInUsd, uint256 finalUsd
    ) internal {
        if (mode == Mode.Credit) _settleCredit($, safe, txId, binSponsor, tokens, amountsInUsd, finalUsd);
        else _settleDebit($, safe, txId, binSponsor, tokens, amountsInUsd, finalUsd);
    }

    /// @dev DEBIT settlement: transfer settled tokens to the dispatcher. Reservation already freed.
    function _settleDebit(
        CashModuleStorage storage $, address safe, bytes32 txId, BinSponsor binSponsor,
        address[] calldata tokens, uint256[] calldata amountsInUsd, uint256 finalUsd
    ) internal {
        uint256[] memory amounts = new uint256[](tokens.length);
        for (uint256 i = 0; i < tokens.length;) {
            if (!_isBorrowToken($.debtManager, tokens[i])) revert UnsupportedToken();
            amounts[i] = $.debtManager.convertUsdToCollateralToken(tokens[i], amountsInUsd[i]);
            if (amounts[i] == 0) revert AmountZero();
            uint256 bal = IERC20(tokens[i]).balanceOf(safe);
            uint256 held = getDebitHoldReservation(safe, tokens[i]); // excludes the just-freed hold
            if (amounts[i] + held > bal) revert InsufficientBalance();
            _cancelWithdrawalRequestIfNecessary(safe, tokens[i], amounts[i]);
            unchecked { ++i; }
        }
        _executeDebitTransfers(safe, binSponsor, tokens, amounts);
        $.cashEventEmitter.emitSpend(safe, txId, binSponsor, tokens, amounts, amountsInUsd, finalUsd, Mode.Debit);
        try $.debtManager.ensureHealth(safe) {}
        catch { _cancelOldWithdrawal(safe); $.debtManager.ensureHealth(safe); }
    }

    /// @dev CREDIT settlement: borrow the settled amount. Reservation (virtual borrow) already freed.
    function _settleCredit(
        CashModuleStorage storage $, address safe, bytes32 txId, BinSponsor binSponsor,
        address[] calldata tokens, uint256[] calldata amountsInUsd, uint256 finalUsd
    ) internal {
        if (!_isBorrowToken($.debtManager, tokens[0])) revert UnsupportedToken();
        uint256 amount = $.debtManager.convertUsdToCollateralToken(tokens[0], amountsInUsd[0]);
        if (amount == 0) revert AmountZero();

        address[] memory to = new address[](1);
        bytes[] memory data = new bytes[](1);
        uint256[] memory values = new uint256[](1);
        to[0] = address($.debtManager);
        data[0] = abi.encodeWithSelector(IDebtManager.borrow.selector, binSponsor, tokens[0], amount);

        try IEtherFiSafe(safe).execTransactionFromModule(to, values, data) {}
        catch { _cancelOldWithdrawal(safe); IEtherFiSafe(safe).execTransactionFromModule(to, values, data); }

        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        $.cashEventEmitter.emitSpend(safe, txId, binSponsor, tokens, amounts, amountsInUsd, finalUsd, Mode.Credit);
    }
}
