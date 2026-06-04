// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { BinSponsor, Cashback, Mode } from "./ICashModule.sol";

/// @notice Lifecycle status of a hold. None==0 means "no such hold".
enum HoldStatus { None, Created, Updated, Completed, Released }

/// @notice A pending card-authorization hold.
struct Hold {
    address safe;
    Mode mode;              // captured at auth
    HoldStatus status;
    uint64 createdAt;
    uint64 expiry;          // absolute timestamp = createdAt + holdDuration
    address[] tokens;       // DEBIT: reserved tokens; CREDIT: [settleToken] (single)
    uint256[] amounts;      // DEBIT: token-unit reservations (parallel to tokens); CREDIT: unused
    uint128 usdAmount;      // 6-dec USD authorized: credit virtual-borrow; debit shadow + events
}

interface IPendingHolds {
    error HoldAlreadyExists();
    error HoldDoesNotExist();
    error HoldAlreadyResolved();
    error HoldExpired();
    error HoldNotExpired();
    error HoldInsufficientAvailable();
    error HoldInsufficientBorrowCapacity();
    error HoldExceedsSpendingLimit();
    error HoldModeMismatch();

    event HoldCreated(address indexed safe, bytes32 indexed authId, Mode mode, address[] tokens, uint256[] amounts, uint256 usdAmount, uint64 expiry);
    event HoldUpdated(address indexed safe, bytes32 indexed authId, uint256 newUsdAmount);
    event HoldCompleted(address indexed safe, bytes32 indexed authId, bytes32 txId, uint256 finalUsd);
    event HoldReleased(address indexed safe, bytes32 indexed authId);

    function createHold(address safe, bytes32 authId, Mode mode, address[] calldata tokens, uint256[] calldata amountsInUsd) external;
    function updateHold(address safe, bytes32 authId, address[] calldata tokens, uint256[] calldata amountsInUsd) external;
    function completeHold(address safe, bytes32 authId, bytes32 txId, BinSponsor binSponsor, address[] calldata tokens, uint256[] calldata amountsInUsd, Cashback[] calldata cashbacks) external;
    function releaseHold(address safe, bytes32 authId) external;

    function getHold(bytes32 authId) external view returns (Hold memory);
    function getDebitHoldReservation(address safe, address token) external view returns (uint256);
    function getCreditHeldUsd(address safe) external view returns (uint256);
    function getHoldDuration() external view returns (uint64);
}
