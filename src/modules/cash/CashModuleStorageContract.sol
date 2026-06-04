// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { EnumerableSetLib } from "solady/utils/EnumerableSetLib.sol";
import { IBridgeModule } from "../../interfaces/IBridgeModule.sol";
import { ICashEventEmitter } from "../../interfaces/ICashEventEmitter.sol";
import { BinSponsor, Cashback, CashbackTokens, Mode, SafeCashConfig, SafeData, SafeTiers, WithdrawalRequest } from "../../interfaces/ICashModule.sol";
import { ICashbackDispatcher } from "../../interfaces/ICashbackDispatcher.sol";
import { IDebtManager } from "../../interfaces/IDebtManager.sol";
import { IEtherFiDataProvider } from "../../interfaces/IEtherFiDataProvider.sol";
import { IEtherFiSafe } from "../../interfaces/IEtherFiSafe.sol";
import { Hold, HoldStatus } from "../../interfaces/IPendingHolds.sol";
import { ArrayDeDupLib } from "../../libraries/ArrayDeDupLib.sol";
import { CashVerificationLib } from "../../libraries/CashVerificationLib.sol";
import { SignatureUtils } from "../../libraries/SignatureUtils.sol";
import { SpendingLimit, SpendingLimitLib } from "../../libraries/SpendingLimitLib.sol";
import { UpgradeableProxy } from "../../utils/UpgradeableProxy.sol";
import { ModuleBase } from "../ModuleBase.sol";

/**
 * @title CashModule
 * @notice Cash features for EtherFi Safe accounts
 * @author ether.fi
 */
contract CashModuleStorageContract is UpgradeableProxy, ModuleBase {
    using EnumerableSetLib for EnumerableSetLib.AddressSet;
    using SpendingLimitLib for SpendingLimit;
    using MessageHashUtils for bytes32;
    using ArrayDeDupLib for address[];
    using EnumerableSetLib for EnumerableSetLib.Bytes32Set;

    /**
     * @dev Storage structure for CashModule using ERC-7201 namespaced diamond storage pattern
     * @custom:storage-location erc7201:etherfi.storage.CashModuleStorage
     */
    struct CashModuleStorage {
        /// @notice Safe Cash Config for each safe
        mapping(address safe => SafeCashConfig cashConfig) safeCashConfig;
        /// @notice Instance of the DebtManager for borrowing and repayment operations
        IDebtManager debtManager;
        /// @notice Address of the SettlementDispatcher for Reap 
        address settlementDispatcherReap;
        /// @notice Delay in seconds before a withdrawal request can be finalized
        uint64 withdrawalDelay;
        /// @notice Delay in seconds before spending limit changes take effect
        uint64 spendLimitDelay;
        /// @notice Delay in seconds before a mode change (particularly to Credit mode) takes effect
        uint64 modeDelay;
        /// @notice Mapping of safe tiers to cashback percentages in basis points (100 = 1%)
        mapping(SafeTiers tier => uint256 cashbackPercentage) DEPRECATED_tierCashbackPercentage;
        /// @notice Tracks pending cashback amounts in USD for each account (safe or spender)
        mapping(address account => uint256 pendingCashback) DEPRECATED_pendingCashbackInUsd;
        /// @notice Reference to the cashback dispatcher contract that processes cashback rewards
        ICashbackDispatcher cashbackDispatcher;
        /// @notice Reference to the event emitter contract that standardizes event emissions
        ICashEventEmitter cashEventEmitter;
        /// @notice Address of cash module setters contract
        address cashModuleSetters;
        /// @notice Cashback percentage for referrer in bps
        uint64 DEPRECATED_referrerCashbackPercentageInBps;
        /// @notice Address of the SettlementDispatcher for Rain 
        address settlementDispatcherRain;
        /// @notice Address of tokens that can be withdrawn from the safe
        EnumerableSetLib.AddressSet whitelistedWithdrawAssets;
        /// @notice Tracks pending cashback amounts for a token in USD for each account (safe or spender)
        mapping(address account => mapping(address token => uint256 pendingCashback)) pendingCashbackForTokenInUsd;
        /// @notice Addresses of modules that can request withdrawals on behalf of safes
        EnumerableSetLib.AddressSet whitelistedModulesCanRequestWithdraw;
        /// @notice Address of the SettlementDispatcher for PIX
        address settlementDispatcherPix;
        /// @notice Address of the SettlementDispatcher for CardOrder
        address settlementDispatcherCardOrder;
        /// @notice Per-authId pending hold records
        mapping(bytes32 authId => Hold hold) holds;
        /// @notice Running sum of active DEBIT hold reservations per (safe, token), token units
        mapping(address safe => mapping(address token => uint256 reserved)) debitHeld;
        /// @notice Running sum of active CREDIT hold virtual borrows per safe, 6-dec USD
        mapping(address safe => uint256 creditUsd) creditHeldUsd;
        /// @notice Running sum of OPEN hold usdAmount per safe (spending-limit shadow)
        mapping(address safe => uint256 openUsd) openHoldUsdTotal;
        /// @notice Set of open authIds per safe (off-hot-path: sweeps + views)
        mapping(address safe => EnumerableSetLib.Bytes32Set ids) openHoldIds;
        /// @notice Delay in seconds before a hold expires (days-scale)
        uint64 holdDuration;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.CashModuleStorage")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant CashModuleStorageLocation = 0xe000c7adec5855bcf51f74b73aa86172d0a325bc54c3f73cb406d259df90ea00;

    /// @notice Role identifier for EtherFi wallet access control
    bytes32 public constant ETHER_FI_WALLET_ROLE = keccak256("ETHER_FI_WALLET_ROLE");
    /// @notice Role identifier for Cash Moudle controller access control
    bytes32 public constant CASH_MODULE_CONTROLLER_ROLE = keccak256("CASH_MODULE_CONTROLLER_ROLE");
    /// @notice Limit for maximum cashback percentage at 10%
    uint256 public constant MAX_CASHBACK_PERCENTAGE = 1000; // 10%
    /// @notice 100% in bps
    uint256 public constant HUNDRED_PERCENT_IN_BPS = 10_000;

    /// @notice Error thrown when a transaction has already been cleared
    error TransactionAlreadyCleared();

    /// @notice Error thrown when a non-EtherFi wallet tries to access restricted functions
    error OnlyEtherFiWallet();

    /// @notice Error thrown when an unsupported token is used
    error UnsupportedToken();

    /// @notice Error thrown when a token that is not a borrow token is used in certain operations
    error OnlyBorrowToken();

    /// @notice Error thrown when an operation amount is zero
    error AmountZero();

    /// @notice Error thrown when a balance is insufficient for an operation
    error InsufficientBalance();

    /// @notice Error thrown when borrowings would exceed maximum allowed after a spending operation
    error BorrowingsExceedMaxBorrowAfterSpending();

    /// @notice Error thrown when a recipient address is set to zero
    error RecipientCannotBeAddressZero();

    /// @notice Error thrown when a function restricted to the Cash Module Controller is called by another address
    error OnlyCashModuleController();

    /// @notice Error thrown when attempting to process a withdrawal before the delay period has elapsed
    error CannotWithdrawYet();

    /// @notice Error thrown when transaction or withdrawal signatures are invalid or unauthorized
    error InvalidSignatures();

    /// @notice Error thrown when attempting to set a mode that is already active
    error ModeAlreadySet();

    /// @notice Error thrown when a function restricted to the Debt Manager is called by another address
    error OnlyDebtManager();

    /// @notice Error thrown when trying to change a safe's tier to its current tier
    /// @param index The index of the safe for which tier that is the same
    error AlreadyInSameTier(uint256 index);

    /// @notice Error thrown when a cashback percentage exceeds the maximum allowed value
    error CashbackPercentageGreaterThanMaxAllowed();

    /// @notice Error thrown when attempting to set a split ratio that is identical to the current split
    error SplitAlreadyTheSame();

    /// @notice Error thrown when trying to use multiple tokens in credit mode
    error OnlyOneTokenAllowedInCreditMode();

    /// @notice Error thrown when Settlement Dispatcher address is not set for the bin sponsor
    error SettlementDispatcherNotSetForBinSponsor();

    /// @notice Error thrown when trying to withdraw an non whitelisted asset
    /// @param asset The address of the invalid asset
    error InvalidWithdrawAsset(address asset);

    /// @notice Error thrown when a withdrawal request is made by a module that is not whitelisted
    error OnlyWhitelistedModuleCanRequestWithdraw();

    /// @notice Error thrown when a module tries to process a withdrawal that was not requested by it
    error OnlyModuleThatRequestedCanWithdraw();

    /// @notice Error thrown when a module tries to cancel a withdrawal that was not requested by it
    error OnlyModuleThatRequestedCanCancel();

    /// @notice Error thrown when a withdrawal request does not exist for a safe
    error WithdrawalDoesNotExist();

    /// @notice Error thrown when a module is not whitelisted on the data provider
    error ModuleNotWhitelistedOnDataProvider();

    /// @notice Error thrown when a withdrawal request is made by an invalid address or to an invalid recipient
    error InvalidWithdrawRequest();

    constructor(address _etherFiDataProvider) ModuleBase(_etherFiDataProvider) { 
        _disableInitializers();
    }

    /**
     * @dev Returns the storage struct for CashModule
     * @return $ Reference to the CashModuleStorage struct
     */
    function _getCashModuleStorage() internal pure returns (CashModuleStorage storage $) {
        assembly {
            $.slot := CashModuleStorageLocation
        }
    }

    /**
     * @notice Gets the debt manager contract
     * @return IDebtManager instance
     */
    function _getDebtManager() internal view returns (IDebtManager) {
        return _getCashModuleStorage().debtManager;
    }

    /**
     * @notice Gets the settlement dispatcher address for a bin sponsor
     * @param binSponsor Bin sponsor for which the settlement dispatcher needs to be returned
     * @return settlementDispatcher The address of the settlement dispatcher
     * @custom:throws SettlementDispatcherNotSetForBinSponsor If the settlement dispatcher is address(0) for the bin sponsor
     */
    function _getSettlementDispatcher(BinSponsor binSponsor) internal view returns (address settlementDispatcher) {
        CashModuleStorage storage $ = _getCashModuleStorage();
        if (binSponsor == BinSponsor.Rain) settlementDispatcher = $.settlementDispatcherRain;
        else if (binSponsor == BinSponsor.PIX) settlementDispatcher = $.settlementDispatcherPix;
        else if (binSponsor == BinSponsor.CardOrder) settlementDispatcher = $.settlementDispatcherCardOrder;
        else settlementDispatcher = $.settlementDispatcherReap;
        if (settlementDispatcher == address(0)) revert SettlementDispatcherNotSetForBinSponsor();
    }

    /// @notice DEBIT hold reservation for a (safe, token), token units. O(1).
    function getDebitHoldReservation(address safe, address token) public view returns (uint256) {
        return _getCashModuleStorage().debitHeld[safe][token];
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

    /// @dev Adds an active hold's reservation to the running aggregates and open-id set.
    function _activate(CashModuleStorage storage $, bytes32 authId) internal {
        Hold storage h = $.holds[authId];
        if (h.mode == Mode.Credit) $.creditHeldUsd[h.safe] += h.usdAmount;
        else {
            uint256 len = h.tokens.length;
            for (uint256 i = 0; i < len;) {
                $.debitHeld[h.safe][h.tokens[i]] += h.amounts[i];
                unchecked { ++i; }
            }
        }
        $.openHoldUsdTotal[h.safe] += h.usdAmount;
        $.openHoldIds[h.safe].add(authId);
    }

    /// @dev Removes a hold's reservation from the running aggregates and open-id set.
    function _deactivate(CashModuleStorage storage $, bytes32 authId) internal {
        Hold storage h = $.holds[authId];
        if (h.mode == Mode.Credit) $.creditHeldUsd[h.safe] -= h.usdAmount;
        else {
            uint256 len = h.tokens.length;
            for (uint256 i = 0; i < len;) {
                $.debitHeld[h.safe][h.tokens[i]] -= h.amounts[i];
                unchecked { ++i; }
            }
        }
        $.openHoldUsdTotal[h.safe] -= h.usdAmount;
        $.openHoldIds[h.safe].remove(authId);
    }

    /**
     * @dev Cancels pending withdrawal requests for a Safe
     * @param safe Address of the EtherFi Safe
     */
    function _cancelOldWithdrawal(address safe) internal {
        CashModuleStorage storage $ = _getCashModuleStorage();

        ICashEventEmitter eventEmitter = $.cashEventEmitter;
        SafeCashConfig storage safeCashConfig = $.safeCashConfig[safe];
        
        address recipient = safeCashConfig.pendingWithdrawalRequest.recipient;

        if (safeCashConfig.pendingWithdrawalRequest.tokens.length > 0) {
            if ($.whitelistedModulesCanRequestWithdraw.contains(recipient)) {
                // Only call the function if the module is whitelisted on data provider
                if (etherFiDataProvider.isWhitelistedModule(recipient)) IBridgeModule(recipient).cancelBridgeByCashModule(safe);
            }

            eventEmitter.emitWithdrawalCancelled(safe, safeCashConfig.pendingWithdrawalRequest.tokens, safeCashConfig.pendingWithdrawalRequest.amounts, recipient);
            delete safeCashConfig.pendingWithdrawalRequest;
        }
    }

    /**
     * @dev Cancels withdrawal request if necessary based on available balance
     * @param safe Address of the EtherFi Safe
     * @param token Address of the token to update
     * @param amount Amount being processed
     * @custom:throws InsufficientBalance if there is not enough balance for the operation
     */
    function _cancelWithdrawalRequestIfNecessary(address safe, address token, uint256 amount) internal {
        SafeCashConfig storage safeCashConfig = _getCashModuleStorage().safeCashConfig[safe];
        uint256 balance = IERC20(token).balanceOf(safe);
        uint256 held = getDebitHoldReservation(safe, token);
        uint256 spendable = held > balance ? 0 : balance - held;

        if (amount > spendable) revert InsufficientBalance();

        uint256 len = safeCashConfig.pendingWithdrawalRequest.tokens.length;
        uint256 tokenIndex = len;
        for (uint256 i = 0; i < len;) {
            if (safeCashConfig.pendingWithdrawalRequest.tokens[i] == token) {
                tokenIndex = i;
                break;
            }
            unchecked {
                ++i;
            }
        }

        // If the token does not exist in withdrawal request, return
        if (tokenIndex == len) return;

        if (amount + safeCashConfig.pendingWithdrawalRequest.amounts[tokenIndex] > spendable) {
            _cancelOldWithdrawal(safe);
        }
    }

    /// @dev Pending withdrawal amount for (safe, token) by scanning the single request. Internal (base-accessible).
    function _pendingWithdrawalAmount(address safe, address token) internal view returns (uint256) {
        WithdrawalRequest storage wr = _getCashModuleStorage().safeCashConfig[safe].pendingWithdrawalRequest;
        uint256 len = wr.tokens.length;
        for (uint256 i = 0; i < len;) {
            if (wr.tokens[i] == token) return wr.amounts[i];
            unchecked { ++i; }
        }
        return 0;
    }

    /**
     * @dev Checks if a token is a valid borrow token
     * @param debtManager Reference to the debt manager contract
     * @param token Address of the token to check
     * @return Boolean indicating if the token is a borrow token
     */
    function _isBorrowToken(IDebtManager debtManager, address token) internal view returns (bool) {
        return debtManager.isBorrowToken(token);
    }

    /**
     * @notice Gets the pending cashback amount for an account in USD for a specific token
     * @dev Returns the amount of cashback waiting to be claimed
     * @param account Address of the account (safe or spender)
     * @param token Address of tokens for cashback
     * @return Pending cashback amount in USD for the token
     */
    function getPendingCashbackForToken(address account, address token) public view returns (uint256) {
        return _getCashModuleStorage().pendingCashbackForTokenInUsd[account][token];
    }

    /**
     * @notice Attempts to retrieve pending cashback for a user
     * @dev Calls the cashback dispatcher to clear pending cashback and updates storage if successful
     * @param user Address of the user who may have pending cashback
     * @param token Address of the cashback token
     */
    function _retrievePendingCashback(address user, address token) internal {
        CashModuleStorage storage $ = _getCashModuleStorage();

        uint256 amountInUsd = getPendingCashbackForToken(user, token);

        if (amountInUsd > 0) {
            try $.cashbackDispatcher.clearPendingCashback(user, token, amountInUsd) returns (uint256 cashbackAmountInToken, bool paid) {
                if (paid) {
                    $.cashEventEmitter.emitPendingCashbackClearedEvent(user, token, cashbackAmountInToken, amountInUsd);
                    delete $.pendingCashbackForTokenInUsd[user][token];
                }
            } catch {}
        }
    }

    /**
     * @notice Processes cashback for a spending transaction
     * @dev Calculates and distributes cashback
     * @param $ Storage reference to the CashModuleStorage
     * @param cashbacks Array of Cashback struct
     */
    function _cashback(CashModuleStorage storage $, address safe, uint256 spendAmount, Cashback[] calldata cashbacks) internal {
        uint256 len = cashbacks.length;

        for (uint256 i = 0; i < len; ) {
            address to = cashbacks[i].to;
            if (to == address(0)) continue;
            CashbackTokens[] memory cashbackTokens = cashbacks[i].cashbackTokens;

            for(uint256 j = 0; j < cashbackTokens.length; ) {
                address token = cashbackTokens[j].token;
                _retrievePendingCashback(to, token);

                uint256 amountInUsd = cashbackTokens[j].amountInUsd;
                $.safeCashConfig[to].totalCashbackEarnedInUsd += amountInUsd;

                if (amountInUsd != 0) {
                    try $.cashbackDispatcher.cashback(to, token, amountInUsd) returns (uint256 cashbackAmountInToken, bool paid) {
                        if (!paid) $.pendingCashbackForTokenInUsd[to][token] += amountInUsd;
                        $.cashEventEmitter.emitCashbackEvent(safe, spendAmount, to, token, cashbackAmountInToken, amountInUsd, cashbackTokens[j].cashbackType, paid);
                    } catch {
                        $.pendingCashbackForTokenInUsd[to][token] += amountInUsd;
                        $.cashEventEmitter.emitCashbackEvent(safe, spendAmount, to, token, 0, amountInUsd, cashbackTokens[j].cashbackType, false);
                    }
                }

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
     * @dev Executes ERC20 transfers of `amounts[i]` of `tokens[i]` from the safe to the settlement
     *      dispatcher for the given bin sponsor. Shared by debit spend and debit hold settlement.
     */
    function _executeDebitTransfers(address safe, BinSponsor binSponsor, address[] memory tokens, uint256[] memory amounts) internal {
        address[] memory to = new address[](tokens.length);
        bytes[] memory data = new bytes[](tokens.length);
        uint256[] memory values = new uint256[](tokens.length);

        address settlementDispatcher = _getSettlementDispatcher(binSponsor);

        for (uint256 i = 0; i < tokens.length; i++) {
            to[i] = tokens[i];
            data[i] = abi.encodeWithSelector(IERC20.transfer.selector, settlementDispatcher, amounts[i]);
            values[i] = 0;
        }
        IEtherFiSafe(safe).execTransactionFromModule(to, values, data);
    }

    /**
     * @dev Modifier to ensure caller has the EtherFi wallet role
     * @custom:throws OnlyEtherFiWallet if caller does not have the role
     */
    modifier onlyEtherFiWallet() {
        if (!roleRegistry().hasRole(ETHER_FI_WALLET_ROLE, msg.sender)) revert OnlyEtherFiWallet();
        _;
    }

    /**
     * @notice Updates the current mode of a safe if a pending mode change is ready
     * @dev Checks if a pending credit mode change has passed its delay and applies it
     * @param $ Storage reference to the SafeCashConfig for the safe
     */
    function _setCurrentMode(SafeCashConfig storage $) internal {
        if ($.incomingModeStartTime != 0 && block.timestamp > $.incomingModeStartTime) {
            $.mode = $.incomingMode;
            delete $.incomingModeStartTime;
            delete $.incomingMode;
        }
    }

    /**
     * @dev Checks if assets are whitelisted withdraw assets
     * @param $ Storage reference to the SafeCashConfig for the safe
     * @param tokens Array of token addresses to check 
     * @custom:throws InvalidWithdrawAsset if an asset is not whitelisted for withdrawals
     */
    function _areAssetsWithdrawable(CashModuleStorage storage $, address[] memory tokens) internal view {
        uint256 len = tokens.length;

        for (uint256 i = 0; i < len; ) {
            if (!$.whitelistedWithdrawAssets.contains(tokens[i])) revert InvalidWithdrawAsset(tokens[i]);
            unchecked {
                ++i;
            }
        }
    }

    /**
     * @notice Processes a pending withdrawal request for a Safe after delay period
     * @dev Transfers tokens to the designated recipient if the finalize time has passed
     * @param safe Address of the EtherFi Safe processing the withdrawal
     * @custom:throws CannotWithdrawYet if the withdrawal delay period has not elapsed
     */
    function _processWithdrawal(address safe) internal {
        CashModuleStorage storage $ = _getCashModuleStorage();
        SafeCashConfig storage $$ = _getCashModuleStorage().safeCashConfig[safe];
        
        // Ensure that the withdrawal request exists
        if ($$.pendingWithdrawalRequest.tokens.length == 0) revert WithdrawalDoesNotExist();

        if ($$.pendingWithdrawalRequest.finalizeTime > block.timestamp) revert CannotWithdrawYet();
        // Ensure that if the recipient of withdrawal is a whitelisted withdrawal module, only that module can process the withdrawal
        if ($.whitelistedModulesCanRequestWithdraw.contains($$.pendingWithdrawalRequest.recipient)) {
            if (msg.sender != $$.pendingWithdrawalRequest.recipient) revert OnlyModuleThatRequestedCanWithdraw();
        }
        _areAssetsWithdrawable($, $$.pendingWithdrawalRequest.tokens);

        // Re-validate the request against current debit-hold reservations
        {
            uint256 wlen = $$.pendingWithdrawalRequest.tokens.length;
            for (uint256 k = 0; k < wlen;) {
                address wt = $$.pendingWithdrawalRequest.tokens[k];
                uint256 wbal = IERC20(wt).balanceOf(safe);
                uint256 wheld = getDebitHoldReservation(safe, wt);
                uint256 wavail = wheld > wbal ? 0 : wbal - wheld;
                if ($$.pendingWithdrawalRequest.amounts[k] > wavail) revert InsufficientBalance();
                unchecked { ++k; }
            }
        }

        address recipient = $$.pendingWithdrawalRequest.recipient;
        uint256 len = $$.pendingWithdrawalRequest.tokens.length;

        address[] memory to = new address[](len);
        bytes[] memory data = new bytes[](len);

        for (uint256 i = 0; i < len;) {
            to[i] = $$.pendingWithdrawalRequest.tokens[i];
            data[i] = abi.encodeWithSelector(IERC20.transfer.selector, recipient, $$.pendingWithdrawalRequest.amounts[i]);

            unchecked {
                ++i;
            }
        }

        IEtherFiSafe(safe).execTransactionFromModule(to, new uint256[](len), data);
        _getCashModuleStorage().cashEventEmitter.emitWithdrawalProcessed(safe, $$.pendingWithdrawalRequest.tokens, $$.pendingWithdrawalRequest.amounts, recipient);

        delete $$.pendingWithdrawalRequest;

        $.debtManager.ensureHealth(safe);
    }
}
