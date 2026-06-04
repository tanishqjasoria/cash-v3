// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { SpendingLimit, SpendingLimitLib } from "../../../../src/libraries/SpendingLimitLib.sol";

contract SpendingLimitHoldHarness {
    using SpendingLimitLib for SpendingLimit;

    SpendingLimit internal limit;

    function init(uint256 daily, uint256 monthly, int256 tz) external {
        limit.initialize(daily, monthly, tz);
    }

    function check(uint256 shadow, uint256 amount) external view {
        limit.checkAvailableForHold(shadow, amount);
    }
}

contract SpendingLimitHoldTest is Test {
    SpendingLimitHoldHarness h;

    function setUp() public {
        h = new SpendingLimitHoldHarness();
        h.init(150e6, 1_000_000e6, 0);
    }

    function test_checkAvailableForHold_passesWhenUnderDaily() public view {
        h.check(0, 100e6);
    }

    function test_checkAvailableForHold_passesAtExactDailyLimit() public view {
        h.check(50e6, 100e6);
    }

    function test_checkAvailableForHold_revertsWhenShadowPlusAmountExceedsDaily() public {
        vm.expectRevert(SpendingLimitLib.ExceededDailySpendingLimit.selector);
        h.check(100e6, 100e6);
    }

    function test_checkAvailableForHold_revertsWhenAmountAloneExceedsDaily() public {
        vm.expectRevert(SpendingLimitLib.ExceededDailySpendingLimit.selector);
        h.check(0, 151e6);
    }
}
