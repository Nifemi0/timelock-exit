// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

import { ExitGuard } from "../src/ExitGuard.sol";
import { TimelockSentinel } from "../src/TimelockSentinel.sol";
import { DemoVault } from "../src/demo/DemoVault.sol";
import { MockToken } from "../src/demo/MockToken.sol";
import { MockSystem } from "./mocks/MockSystem.sol";

/// @notice End-to-end tests for Timelock Exit. Both "chains" live in one EVM here; the test plays the
///         part of Reactive Network by delivering subscribed logs to the sentinel and then delivering the
///         callbacks it requests, exactly as the callback proxy would.
contract TimelockExitTest is Test {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;
    uint256 internal constant DEST_CHAIN = 84532;
    uint256 internal constant DELAY = 2 days;
    uint256 internal constant DEPOSIT = 1_000 ether;
    uint32 internal constant INSTANT = type(uint32).max;
    uint32 internal constant LEAD = 1 hours;
    address internal constant CRON_SOURCE = 0x0000000000000000000000000000000000fffFfF;
    uint256 internal constant CRON10 = 0x04463f7c1651e6b9774d7f85c85bb94654e3c46ca79b0c16fb16d4183307b687;
    uint256 internal constant CRON100 = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;
    uint256 internal constant CRON1000 = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;
    uint256 internal constant CRON10000 = 0xd214e1d84db704ed42d37f538ea9bf71e44ba28bc1cc088b2f5deca654677a56;

    address internal admin = makeAddr("admin");
    address internal treasury = makeAddr("treasury");
    address internal callbackProxy = makeAddr("callbackProxy");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    MockSystem internal system;
    MockToken internal token;
    TimelockController internal timelock;
    DemoVault internal vault;
    TimelockSentinel internal sentinel;
    ExitGuard internal exitGuard;

    uint256 internal deliveredCallbacks;

    function setUp() public {
        vm.etch(SYSTEM_ADDR, address(new MockSystem()).code);
        system = MockSystem(payable(SYSTEM_ADDR));

        address[] memory operators = new address[](1);
        operators[0] = admin;

        token = new MockToken();
        timelock = new TimelockController(DELAY, operators, operators, address(0));
        vault = new DemoVault(IERC20(address(token)), address(timelock), treasury);

        // Same order as a real deployment: sentinel, then guard, then link them.
        vm.prank(admin);
        sentinel = new TimelockSentinel(DEST_CHAIN);
        exitGuard = new ExitGuard(IPayable(payable(callbackProxy)), address(sentinel));
        vm.prank(admin);
        sentinel.setExitGuard(address(exitGuard));

        _deposit(alice, DEPOSIT);
        _deposit(bob, DEPOSIT);

        vm.recordLogs();
    }

    // ---------------------------------------------------------------------
    // The full loop
    // ---------------------------------------------------------------------

    function test_FullLoop_ExitsBeforeHostileChangeExecutes() public {
        _arm(alice, true, new bytes4[](0));
        _relayLogs();

        assertTrue(sentinel.watching(address(timelock)), "timelock should be watched");
        assertTrue(sentinel.isGuarded(address(timelock), alice, address(vault)), "guard should be mirrored");

        // Governance queues a 99% exit fee.
        bytes memory hostile = abi.encodeCall(DemoVault.setExitFee, (9_900));
        bytes32 id = _schedule(address(vault), hostile);
        _relayLogs();

        assertEq(system.callbackCount(), 1, "one exit should be requested");
        _deliverCallbacks();

        // Alice is out, in full, while the change is still pending.
        assertTrue(timelock.isOperationPending(id), "operation should still be pending");
        assertEq(vault.balanceOf(alice), 0, "alice should hold no shares");
        assertEq(token.balanceOf(alice), DEPOSIT, "alice should have her full deposit back");

        // The change lands. Bob had no guard and now pays 99% to leave.
        vm.warp(block.timestamp + DELAY);
        vm.prank(admin);
        timelock.execute(address(vault), 0, hostile, bytes32(0), bytes32(0));

        uint256 bobShares = vault.balanceOf(bob);
        vm.prank(bob);
        vault.redeem(bobShares, bob, bob);
        assertEq(token.balanceOf(bob), DEPOSIT / 100, "bob should keep 1% after the fee");
    }

    // ---------------------------------------------------------------------
    // Rule matching
    // ---------------------------------------------------------------------

    function test_SelectorRule_MatchesCallOnAnotherTarget() public {
        // Alice only cares about ownership transfers, wherever they are aimed.
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = bytes4(keccak256("transferOwnership(address)"));
        _arm(alice, false, selectors);
        _relayLogs();

        address elsewhere = makeAddr("proxyAdmin");
        _schedule(elsewhere, abi.encodeWithSelector(selectors[0], makeAddr("newOwner")));
        _relayLogs();

        assertEq(system.callbackCount(), 1, "selector rule should match on any target");
        _deliverCallbacks();
        assertEq(token.balanceOf(alice), DEPOSIT);
    }

    function test_SelectorRule_IgnoresOtherSelectorsOnVault() public {
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = DemoVault.setExitFee.selector;
        _arm(alice, false, selectors);
        _relayLogs();

        // A treasury change is not what Alice asked to be protected from.
        _schedule(address(vault), abi.encodeCall(DemoVault.setTreasury, (makeAddr("newTreasury"))));
        _relayLogs();

        assertEq(system.callbackCount(), 0, "non-matching selector must not trigger an exit");
        assertEq(vault.balanceOf(alice), DEPOSIT);
    }

    function test_AnyCallRule_IgnoresCallsToOtherTargets() public {
        _arm(alice, true, new bytes4[](0));
        _relayLogs();

        _schedule(makeAddr("unrelated"), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();

        assertEq(system.callbackCount(), 0, "calls to other contracts must not trigger an exit");
    }

    function test_Batch_RequestsOneExitPerOperation() public {
        _arm(alice, true, new bytes4[](0));
        _relayLogs();

        address[] memory targets = new address[](2);
        uint256[] memory values = new uint256[](2);
        bytes[] memory payloads = new bytes[](2);
        targets[0] = address(vault);
        targets[1] = address(vault);
        payloads[0] = abi.encodeCall(DemoVault.setExitFee, (9_900));
        payloads[1] = abi.encodeCall(DemoVault.setTreasury, (admin));

        vm.prank(admin);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), bytes32(0), DELAY);
        _relayLogs();

        assertEq(system.callbackCount(), 1, "two matching calls in one batch need only one exit");
    }

    function test_TwoGuards_BothExit() public {
        _arm(alice, true, new bytes4[](0));
        _arm(bob, true, new bytes4[](0));
        _relayLogs();
        assertEq(sentinel.guardCount(address(timelock)), 2);

        _schedule(address(vault), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();
        _deliverCallbacks();

        assertEq(token.balanceOf(alice), DEPOSIT);
        assertEq(token.balanceOf(bob), DEPOSIT);
    }

    // ---------------------------------------------------------------------
    // Registry sync
    // ---------------------------------------------------------------------

    function test_Disarm_RemovesGuardAndUnsubscribes() public {
        _arm(alice, true, new bytes4[](0));
        _relayLogs();

        vm.prank(alice);
        exitGuard.disarm(address(vault));
        _relayLogs();

        assertFalse(sentinel.isGuarded(address(timelock), alice, address(vault)));
        assertFalse(sentinel.watching(address(timelock)), "last guard leaving should unwatch the timelock");
        assertEq(sentinel.guardCount(address(timelock)), 0);

        _schedule(address(vault), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();
        assertEq(system.callbackCount(), 0, "a disarmed guard must not exit");
    }

    function test_Disarm_KeepsOtherGuardsIntact() public {
        _arm(alice, true, new bytes4[](0));
        _arm(bob, true, new bytes4[](0));
        _relayLogs();

        vm.prank(alice);
        exitGuard.disarm(address(vault));
        _relayLogs();

        assertTrue(sentinel.watching(address(timelock)));
        assertTrue(sentinel.isGuarded(address(timelock), bob, address(vault)));
        (address user,,,,) = sentinel.guardAt(address(timelock), 0);
        assertEq(user, bob, "bob should have been moved into the freed slot");
    }

    function test_Rearm_UpdatesRuleInPlace() public {
        _arm(alice, true, new bytes4[](0));
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = DemoVault.setTreasury.selector;
        _arm(alice, false, selectors);
        _relayLogs();

        assertEq(sentinel.guardCount(address(timelock)), 1, "re-arming must not duplicate the guard");
        (,, bool anyCall,, bytes4[] memory stored) = sentinel.guardAt(address(timelock), 0);
        assertFalse(anyCall);
        assertEq(stored.length, 1);
        assertEq(stored[0], DemoVault.setTreasury.selector);
    }

    // ---------------------------------------------------------------------
    // Exit edge cases
    // ---------------------------------------------------------------------

    function test_Exit_SkipsWhenSharesNotApproved() public {
        vm.prank(alice);
        vault.approve(address(exitGuard), 0);
        _arm(alice, true, new bytes4[](0));
        _relayLogs();

        _schedule(address(vault), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();
        _deliverCallbacks();

        assertEq(vault.balanceOf(alice), DEPOSIT, "nothing should move without an allowance");
    }

    function test_Exit_RedeemsOnlyUpToAllowance() public {
        vm.prank(alice);
        vault.approve(address(exitGuard), DEPOSIT / 4);
        _arm(alice, true, new bytes4[](0));
        _relayLogs();

        _schedule(address(vault), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();
        _deliverCallbacks();

        assertEq(token.balanceOf(alice), DEPOSIT / 4);
        assertEq(vault.balanceOf(alice), DEPOSIT - DEPOSIT / 4);
    }

    // ---------------------------------------------------------------------
    // Authorization
    // ---------------------------------------------------------------------

    function test_React_RejectsCallersOtherThanSystem() public {
        IReactive.LogRecord memory record;
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM_ADDR));
        sentinel.react(record);
    }

    function test_Exit_RejectsCallersOtherThanProxy() public {
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), callbackProxy));
        exitGuard.exit(address(sentinel), alice, address(vault), bytes32(0));
    }

    function test_Exit_RejectsOtherReactiveContracts() public {
        address impostor = makeAddr("impostor");
        vm.prank(callbackProxy);
        vm.expectRevert(
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, impostor, address(sentinel))
        );
        exitGuard.exit(impostor, alice, address(vault), bytes32(0));
    }

    function test_SetExitGuard_OnlyOwnerAndOnlyOnce() public {
        vm.expectRevert(TimelockSentinel.NotOwner.selector);
        sentinel.setExitGuard(address(1));

        vm.prank(admin);
        vm.expectRevert(TimelockSentinel.ExitGuardAlreadySet.selector);
        sentinel.setExitGuard(address(1));
    }

    function test_Arm_ValidatesInput() public {
        bytes4[] memory none = new bytes4[](0);

        vm.expectRevert(ExitGuard.EmptyRule.selector);
        exitGuard.arm(address(vault), address(timelock), false, INSTANT, none);

        vm.expectRevert(ExitGuard.ZeroAddress.selector);
        exitGuard.arm(address(0), address(timelock), true, INSTANT, none);

        bytes4[] memory tooMany = new bytes4[](9);
        vm.expectRevert(abi.encodeWithSelector(ExitGuard.TooManySelectors.selector, 9, 8));
        exitGuard.arm(address(vault), address(timelock), true, INSTANT, tooMany);
    }


    // ---------------------------------------------------------------------
    // Warn mode: schedule, then exit at the deadline unless cancelled
    // ---------------------------------------------------------------------

    function test_WarnMode_SchedulesThenExitsAtDeadline() public {
        _armWithLead(alice, true, LEAD, new bytes4[](0));
        _relayLogs();

        bytes memory hostile = abi.encodeCall(DemoVault.setExitFee, (9_900));
        uint256 queuedAt = block.timestamp;
        bytes32 id = _schedule(address(vault), hostile);
        _relayLogs();

        // The match is scheduled and recorded on the destination chain, but nothing moves yet.
        assertEq(sentinel.scheduledCount(), 1, "exit should be scheduled");
        assertTrue(sentinel.clockRunning(), "clock should start while an exit is pending");
        assertEq(_cronTopic(), CRON10000, "47 h away: slowest clock");
        _deliverCallbacks();

        (ExitGuard.ExitStatus status, uint64 dueAt, uint64 executesAt) = exitGuard.pendingOf(alice, address(vault), id);
        assertEq(uint8(status), uint8(ExitGuard.ExitStatus.Scheduled));
        assertEq(dueAt, queuedAt + DELAY - LEAD, "due one lead before execution");
        assertEq(executesAt, timelock.getTimestamp(id), "exact execution time read from the timelock");
        assertEq(vault.balanceOf(alice), DEPOSIT, "still invested while warned");

        // A tick before the deadline does nothing.
        vm.warp(dueAt - 1);
        _tick();
        assertEq(_pendingCallbacks(), 0, "no exit before the deadline");

        // At the deadline the clock fires the exit.
        vm.warp(dueAt);
        _tick();
        _deliverCallbacks();
        assertEq(vault.balanceOf(alice), 0);
        assertEq(token.balanceOf(alice), DEPOSIT);
        assertTrue(timelock.isOperationPending(id), "out before the change can execute");

        // With nothing left to watch, the clock stops so idle ticks are not billed.
        assertFalse(sentinel.clockRunning(), "clock should stop when idle");
        assertEq(_cronTopic(), 0, "cron unsubscribed");
    }

    function test_WarnMode_CancelKeepsDepositorIn() public {
        _armWithLead(alice, true, LEAD, new bytes4[](0));
        _relayLogs();

        bytes32 id = _schedule(address(vault), abi.encodeCall(DemoVault.setTreasury, (makeAddr("newTreasury"))));
        _relayLogs();
        _deliverCallbacks();

        vm.prank(alice);
        exitGuard.cancel(address(vault), id);
        _relayLogs();

        assertEq(sentinel.scheduledCount(), 0, "cancellation mirrored to the sentinel");
        assertFalse(sentinel.clockRunning(), "clock stops once nothing is scheduled");
        (ExitGuard.ExitStatus status,,) = exitGuard.pendingOf(alice, address(vault), id);
        assertEq(uint8(status), uint8(ExitGuard.ExitStatus.Cancelled));

        vm.warp(block.timestamp + DELAY);
        _tick();
        assertEq(_pendingCallbacks(), 0, "no exit after cancelling");
        assertEq(vault.balanceOf(alice), DEPOSIT, "depositor stays in");
    }

    function test_WarnMode_CancelAfterRequestIsStillHonoured() public {
        _armWithLead(alice, true, LEAD, new bytes4[](0));
        _relayLogs();

        bytes32 id = _schedule(address(vault), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();
        _deliverCallbacks();

        // The deadline passes and the exit is requested, but the depositor cancels before delivery.
        (, uint64 dueAt,) = exitGuard.pendingOf(alice, address(vault), id);
        vm.warp(dueAt);
        _tick();
        vm.prank(alice);
        exitGuard.cancel(address(vault), id);

        vm.recordLogs();
        _deliverCallbacks();
        assertEq(vault.balanceOf(alice), DEPOSIT, "a cancelled exit must not run");
        _assertSkipped(ExitGuard.SkipReason.Cancelled);
    }

    function test_WarnMode_LeadLongerThanDelayExitsAtOnce() public {
        _armWithLead(alice, true, uint32(DELAY + 1), new bytes4[](0));
        _relayLogs();

        _schedule(address(vault), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();

        assertEq(sentinel.scheduledCount(), 0, "nothing to wait for");
        _deliverCallbacks();
        assertEq(token.balanceOf(alice), DEPOSIT, "exits immediately");
    }

    function test_WarnMode_MixedGuardsOnOneChange() public {
        _armWithLead(alice, true, LEAD, new bytes4[](0));
        _arm(bob, true, new bytes4[](0));
        _relayLogs();

        _schedule(address(vault), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();
        _deliverCallbacks();

        assertEq(token.balanceOf(bob), DEPOSIT, "instant guard exits now");
        assertEq(vault.balanceOf(alice), DEPOSIT, "warned guard waits");
        assertEq(sentinel.scheduledCount(), 1);
    }

    function test_Clock_StepsDownAsDeadlineApproaches() public {
        _armWithLead(alice, true, LEAD, new bytes4[](0));
        _relayLogs();
        bytes32 id = _schedule(address(vault), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();
        _deliverCallbacks();
        (, uint64 dueAt,) = exitGuard.pendingOf(alice, address(vault), id);

        assertEq(sentinel.clockLevel(), 4, "far away: every ~3 h");

        vm.warp(dueAt - 20_000);
        _tick();
        assertEq(sentinel.clockLevel(), 3, "within ~6 h: every ~17 min");

        vm.warp(dueAt - 2_000);
        _tick();
        assertEq(sentinel.clockLevel(), 2, "within ~35 min: every ~2 min, as a 15 min tolerance allows");

        vm.warp(dueAt);
        _tick();
        _deliverCallbacks();
        assertEq(token.balanceOf(alice), DEPOSIT);
        assertEq(sentinel.clockLevel(), 0, "stopped");
    }

    function test_Clock_ShortLeadUsesFastClock() public {
        // A 120 s lead gives a 30 s tolerance, which only the ~10 s clock can meet near the end.
        _armWithLead(alice, true, 120, new bytes4[](0));
        _relayLogs();
        bytes32 id = _schedule(address(vault), abi.encodeCall(DemoVault.setExitFee, (9_900)));
        _relayLogs();
        _deliverCallbacks();
        (, uint64 dueAt,) = exitGuard.pendingOf(alice, address(vault), id);

        vm.warp(dueAt - 40);
        _tick();
        assertEq(sentinel.clockLevel(), 1, "40 s away with a 30 s tolerance: every ~10 s");
    }

    function test_Cancel_RevertsWhenNothingScheduled() public {
        vm.prank(alice);
        vm.expectRevert(ExitGuard.NotScheduled.selector);
        exitGuard.cancel(address(vault), bytes32(uint256(1)));
    }

    function test_Notify_RejectsCallersOtherThanProxy() public {
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), callbackProxy));
        exitGuard.notify(address(sentinel), alice, address(vault), bytes32(0), 0);
    }

    function test_Tick_IgnoresCronFromElsewhere() public {
        IReactive.LogRecord memory record;
        record.chainId = DEST_CHAIN;
        record.contractAddress = CRON_SOURCE;
        record.topic0 = CRON10;
        vm.prank(SYSTEM_ADDR);
        sentinel.react(record); // must not revert or act
        assertEq(_pendingCallbacks(), 0);
    }

    // ---------------------------------------------------------------------
    // Helpers: the test stands in for users and for Reactive Network
    // ---------------------------------------------------------------------

    /// @dev The cron topic the sentinel is subscribed to, or 0.
    function _cronTopic() internal view returns (uint256 topic) {
        uint256[4] memory topics = [CRON10, CRON100, CRON1000, CRON10000];
        for (uint256 i = 0; i < 4; ++i) {
            if (system.isSubscribed(address(sentinel), block.chainid, CRON_SOURCE, topics[i])) {
                assertEq(topic, 0, "at most one cron subscription");
                topic = topics[i];
            }
        }
    }

    /// @dev Deliver one cron tick from Reactive Network, if the sentinel is subscribed to one.
    function _tick() internal {
        uint256 topic = _cronTopic();
        if (topic == 0) return;
        IReactive.LogRecord memory record;
        record.chainId = block.chainid;
        record.contractAddress = CRON_SOURCE;
        record.topic0 = topic;
        record.opCode = 1;
        record.data = abi.encode(block.number);
        record.blockNumber = block.number;
        vm.prank(SYSTEM_ADDR);
        sentinel.react(record);
    }

    function _pendingCallbacks() internal view returns (uint256) {
        return system.callbackCount() - deliveredCallbacks;
    }

    function _assertSkipped(ExitGuard.SkipReason reason_) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("ExitSkipped(address,address,bytes32,uint8)");
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) {
                assertEq(abi.decode(logs[i].data, (uint8)), uint8(reason_), "skip reason");
                return;
            }
        }
        fail();
    }

    function _deposit(address user_, uint256 amount_) internal {
        token.mint(user_, amount_);
        vm.startPrank(user_);
        token.approve(address(vault), amount_);
        vault.deposit(amount_, user_);
        vault.approve(address(exitGuard), type(uint256).max);
        vm.stopPrank();
    }

    function _arm(address user_, bool anyCallToVault_, bytes4[] memory selectors_) internal {
        _armWithLead(user_, anyCallToVault_, INSTANT, selectors_);
    }

    function _armWithLead(address user_, bool anyCallToVault_, uint32 lead_, bytes4[] memory selectors_) internal {
        vm.prank(user_);
        exitGuard.arm(address(vault), address(timelock), anyCallToVault_, lead_, selectors_);
    }

    function _schedule(address target_, bytes memory data_) internal returns (bytes32 id) {
        id = timelock.hashOperation(target_, 0, data_, bytes32(0), bytes32(0));
        vm.prank(admin);
        timelock.schedule(target_, 0, data_, bytes32(0), bytes32(0), DELAY);
    }

    /// @dev Deliver every recorded log the sentinel is subscribed to, as the system contract would.
    function _relayLogs() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            Vm.Log memory entry = logs[i];
            if (entry.topics.length == 0) continue;
            if (!system.isSubscribed(address(sentinel), DEST_CHAIN, entry.emitter, uint256(entry.topics[0]))) continue;

            vm.prank(SYSTEM_ADDR);
            sentinel.react(_toRecord(entry));
        }
    }

    /// @dev Deliver every pending callback, as the callback proxy would: overwrite the first argument
    ///      with the requesting reactive contract's address, then call the recipient.
    function _deliverCallbacks() internal {
        uint256 total = system.callbackCount();
        for (; deliveredCallbacks < total; ++deliveredCallbacks) {
            MockSystem.CallbackRequest memory request = system.callbackAt(deliveredCallbacks);
            assertEq(request.chainId, DEST_CHAIN, "callback should target the destination chain");
            assertEq(request.recipient, address(exitGuard), "callback should target ExitGuard");

            bytes memory payload = request.payload;
            address requester = request.requester;
            assembly {
                // 32-byte length word, 4-byte selector, then the first argument.
                mstore(add(payload, 36), requester)
            }

            vm.prank(callbackProxy);
            (bool ok,) = request.recipient.call{ gas: request.gasLimit }(payload);
            assertTrue(ok, "callback should not revert");
        }
    }

    function _toRecord(Vm.Log memory entry_) internal view returns (IReactive.LogRecord memory record) {
        uint256 topicCount = entry_.topics.length;
        record.chainId = DEST_CHAIN;
        record.contractAddress = entry_.emitter;
        record.opCode = topicCount;
        if (topicCount > 0) record.topic0 = uint256(entry_.topics[0]);
        if (topicCount > 1) record.topic1 = uint256(entry_.topics[1]);
        if (topicCount > 2) record.topic2 = uint256(entry_.topics[2]);
        if (topicCount > 3) record.topic3 = uint256(entry_.topics[3]);
        record.data = entry_.data;
        record.blockNumber = block.number;
    }
}
