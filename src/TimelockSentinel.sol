// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

/// @dev The two functions TimelockSentinel calls on the destination chain.
interface IExitGuardCallback {
    function notify(address sentinel_, address user_, address vault_, bytes32 operationId_, uint64 dueAt_) external;
    function exit(address sentinel_, address user_, address vault_, bytes32 operationId_) external;
}

/**
 * @title TimelockSentinel
 * @notice Reactive-Network half of Timelock Exit, driven entirely by events:
 *
 *         1. Registry sync. Mirrors ExitGuard's `GuardArmed` / `GuardDisarmed` events, so
 *            depositors never transact on Reactive Network. The first guard for a timelock
 *            subscribes to its `CallScheduled`; the last one leaving unsubscribes.
 *
 *         2. Queue watching. When a queued call matches a guard, either exit at once (instant
 *            mode) or schedule the exit for `lead` seconds before the change can execute, and
 *            tell ExitGuard so the depositor is warned and can cancel.
 *
 *         3. Deadline. While any exit is scheduled, subscribe to Reactive Network's cron and
 *            fire each exit when it falls due. Every tick is billed (about 0.0126 lREACT on
 *            Lasna in Nov 2026), so the clock is progressive: it listens to the slowest cron
 *            that still lands the exit within a quarter of its lead time, and steps down to
 *            faster crons as the deadline approaches. With nothing scheduled it unsubscribes.
 *
 *         4. Cancellation. Mirrors ExitGuard's `ExitCancelled` and drops that exit.
 *
 * @dev    Deployment order: deploy TimelockSentinel, deploy ExitGuard with this address,
 *         then call `setExitGuard`.
 */
contract TimelockSentinel is AbstractReactive {
    uint256 private constant CALL_SCHEDULED_TOPIC0 =
        uint256(keccak256("CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)"));
    uint256 private constant GUARD_ARMED_TOPIC0 =
        uint256(keccak256("GuardArmed(address,address,address,bool,uint32,bytes4[])"));
    uint256 private constant GUARD_DISARMED_TOPIC0 = uint256(keccak256("GuardDisarmed(address,address,address)"));
    uint256 private constant EXIT_CANCELLED_TOPIC0 = uint256(keccak256("ExitCancelled(address,address,bytes32)"));

    /// @notice Reactive Network's legacy system contract, which emits the cron events.
    address public constant CRON_SOURCE = 0x0000000000000000000000000000000000fffFfF;
    /// @dev Cron events emitted every 10, 100, 1,000 and 10,000 Reactive Network blocks.
    uint256 internal constant CRON10 = 0x04463f7c1651e6b9774d7f85c85bb94654e3c46ca79b0c16fb16d4183307b687;
    uint256 internal constant CRON100 = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;
    uint256 internal constant CRON1000 = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;
    uint256 internal constant CRON10000 = 0xd214e1d84db704ed42d37f538ea9bf71e44ba28bc1cc088b2f5deca654677a56;
    /// @notice Worst-case seconds between ticks at each clock level (blocks were ~1.06 s; 10% headroom).
    uint256 public constant INTERVAL_1 = 11;
    uint256 public constant INTERVAL_2 = 110;
    uint256 public constant INTERVAL_3 = 1_100;
    uint256 public constant INTERVAL_4 = 11_000;

    /// @notice Lead value meaning "exit the moment a match is queued". Mirrors ExitGuard.INSTANT.
    uint32 public constant INSTANT = type(uint32).max;

    /// @notice Gas forwarded to ExitGuard on the destination chain.
    uint64 public constant CALLBACK_GAS_LIMIT = 600_000;
    /// @notice Upper bound on guards per timelock, so one `CallScheduled` cannot run out of gas.
    uint256 public constant MAX_GUARDS_PER_TIMELOCK = 50;
    /// @notice Upper bound on scheduled exits, so one cron tick cannot run out of gas.
    uint256 public constant MAX_SCHEDULED = 50;

    struct Guard {
        address user;
        address vault;
        bool anyCallToVault;
        uint32 lead;
        bytes4[] selectors;
    }

    struct Scheduled {
        address timelock;
        address user;
        address vault;
        bytes32 operationId;
        uint64 dueAt;
        // Acceptable lateness: a quarter of the lead, so the exit still lands well before execution.
        uint64 tolerance;
    }

    error NotOwner();
    error ExitGuardAlreadySet();
    error ZeroAddress();

    event ExitGuardSet(address indexed exitGuard);
    event GuardSynced(address indexed timelock, address indexed user, address indexed vault);
    event GuardRemoved(address indexed timelock, address indexed user, address indexed vault);
    event GuardRejected(address indexed timelock, address indexed user, address indexed vault);
    event TimelockWatched(address indexed timelock);
    event TimelockUnwatched(address indexed timelock);
    event ExitScheduled(address indexed user, address indexed vault, bytes32 indexed operationId, uint64 dueAt);
    event ScheduleFull(address indexed user, address indexed vault, bytes32 indexed operationId);
    event ExitDropped(address indexed user, address indexed vault, bytes32 indexed operationId);
    /// @notice The clock moved to `level` (1 = every ~10 s ... 4 = every ~3 h; 0 = stopped).
    event ClockSet(uint8 level);
    /// @dev Shape kept from v1 so tools that search for it keep working.
    event ExitRequested(
        address indexed timelock,
        bytes32 indexed operationId,
        address indexed user,
        address vault,
        address target,
        bytes4 selector,
        uint256 delay
    );

    address public immutable OWNER;
    uint256 public immutable DESTINATION_CHAIN_ID;

    address public exitGuard;
    mapping(address timelock => bool) public watching;
    /// @notice Current cron subscription: 0 = none, 1..4 = every 10, 100, 1,000 or 10,000 blocks.
    uint8 public clockLevel;

    mapping(address timelock => Guard[]) private _guards;
    mapping(bytes32 key => uint256) private _slot;
    mapping(bytes32 operationId => mapping(bytes32 key => bool)) private _handled;
    Scheduled[] private _scheduled;

    constructor(uint256 destinationChainId_) payable {
        OWNER = msg.sender;
        DESTINATION_CHAIN_ID = destinationChainId_;
    }

    // ---------------------------------------------------------------------
    // Setup
    // ---------------------------------------------------------------------

    function setExitGuard(address exitGuard_) external {
        if (msg.sender != OWNER) revert NotOwner();
        if (exitGuard != address(0)) revert ExitGuardAlreadySet();
        if (exitGuard_ == address(0)) revert ZeroAddress();

        exitGuard = exitGuard_;

        SYSTEM.subscribe(DESTINATION_CHAIN_ID, exitGuard_, GUARD_ARMED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(DESTINATION_CHAIN_ID, exitGuard_, GUARD_DISARMED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(DESTINATION_CHAIN_ID, exitGuard_, EXIT_CANCELLED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);

        emit ExitGuardSet(exitGuard_);
    }

    function coverDebt() external {
        _coverDebt();
    }

    // ---------------------------------------------------------------------
    // Event entry point
    // ---------------------------------------------------------------------

    /// @inheritdoc IReactive
    /// @dev Non-matching logs fall through silently. Reverting as a filter would still be billed.
    function react(LogRecord calldata log_) external onlySystem {
        // Cron ticks come from Reactive Network itself. Any level's tick does the same work.
        if (log_.chainId == block.chainid) {
            if (log_.contractAddress == CRON_SOURCE && _isCron(log_.topic0)) _onTick();
            return;
        }
        if (log_.chainId != DESTINATION_CHAIN_ID) return;

        address emitter = log_.contractAddress;

        if (emitter == exitGuard) {
            // All three ExitGuard events carry three indexed fields: four topics.
            if (log_.opCode != 4) return;
            if (log_.topic0 == GUARD_ARMED_TOPIC0) _onGuardArmed(log_);
            else if (log_.topic0 == GUARD_DISARMED_TOPIC0) _onGuardDisarmed(log_);
            else if (log_.topic0 == EXIT_CANCELLED_TOPIC0) _onExitCancelled(log_);
            return;
        }

        if (log_.topic0 == CALL_SCHEDULED_TOPIC0 && log_.opCode == 3 && watching[emitter]) {
            _onCallScheduled(log_);
        }
    }

    // ---------------------------------------------------------------------
    // Registry sync
    // ---------------------------------------------------------------------

    function _onGuardArmed(LogRecord calldata log_) internal {
        address user = address(uint160(log_.topic1));
        address vault = address(uint160(log_.topic2));
        address timelock = address(uint160(log_.topic3));
        (bool anyCallToVault, uint32 lead, bytes4[] memory selectors) = abi.decode(log_.data, (bool, uint32, bytes4[]));

        Guard[] storage list = _guards[timelock];
        bytes32 key = _key(timelock, user, vault);
        uint256 slot = _slot[key];

        Guard storage guard;
        if (slot != 0) {
            guard = list[slot - 1];
        } else {
            if (list.length >= MAX_GUARDS_PER_TIMELOCK) {
                emit GuardRejected(timelock, user, vault);
                return;
            }
            guard = list.push();
            guard.user = user;
            guard.vault = vault;
            _slot[key] = list.length;
        }

        guard.anyCallToVault = anyCallToVault;
        guard.lead = lead;
        guard.selectors = selectors;

        if (!watching[timelock]) {
            watching[timelock] = true;
            SYSTEM.subscribe(DESTINATION_CHAIN_ID, timelock, CALL_SCHEDULED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            emit TimelockWatched(timelock);
        }

        emit GuardSynced(timelock, user, vault);
    }

    function _onGuardDisarmed(LogRecord calldata log_) internal {
        address user = address(uint160(log_.topic1));
        address vault = address(uint160(log_.topic2));
        address timelock = address(uint160(log_.topic3));

        bytes32 key = _key(timelock, user, vault);
        uint256 slot = _slot[key];
        if (slot == 0) return;

        Guard[] storage list = _guards[timelock];
        uint256 index = slot - 1;
        uint256 last = list.length - 1;

        if (index != last) {
            Guard storage moved = list[last];
            _slot[_key(timelock, moved.user, moved.vault)] = slot;
            list[index] = moved;
        }
        list.pop();
        delete _slot[key];

        emit GuardRemoved(timelock, user, vault);

        if (list.length == 0 && watching[timelock]) {
            watching[timelock] = false;
            SYSTEM.unsubscribe(DESTINATION_CHAIN_ID, timelock, CALL_SCHEDULED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            emit TimelockUnwatched(timelock);
        }
    }

    function _onExitCancelled(LogRecord calldata log_) internal {
        address user = address(uint160(log_.topic1));
        address vault = address(uint160(log_.topic2));
        bytes32 operationId = bytes32(log_.topic3);

        uint256 count = _scheduled.length;
        for (uint256 i = 0; i < count; ++i) {
            Scheduled storage s = _scheduled[i];
            if (s.user == user && s.vault == vault && s.operationId == operationId) {
                _removeScheduled(i);
                emit ExitDropped(user, vault, operationId);
                break;
            }
        }
        _reclock();
    }

    // ---------------------------------------------------------------------
    // Queue watching
    // ---------------------------------------------------------------------

    function _onCallScheduled(LogRecord calldata log_) internal {
        address timelock = log_.contractAddress;
        bytes32 operationId = bytes32(log_.topic1);

        (address target,, bytes memory callData,, uint256 delay) =
            abi.decode(log_.data, (address, uint256, bytes, bytes32, uint256));

        bool hasSelector = callData.length >= 4;
        bytes4 selector = hasSelector ? bytes4(callData) : bytes4(0);

        Guard[] storage list = _guards[timelock];
        uint256 count = list.length;

        for (uint256 i = 0; i < count; ++i) {
            Guard storage guard = list[i];
            if (!_matches(guard, target, selector, hasSelector)) continue;

            bytes32 key = _key(timelock, guard.user, guard.vault);
            if (_handled[operationId][key]) continue;
            _handled[operationId][key] = true;

            if (guard.lead == INSTANT || guard.lead >= delay) {
                _requestExit(timelock, guard.user, guard.vault, operationId, target, selector, delay);
            } else {
                _schedule(
                    timelock, guard.user, guard.vault, operationId, uint64(block.timestamp + delay - guard.lead), guard.lead / 4
                );
            }
        }
    }

    function _schedule(
        address timelock_,
        address user_,
        address vault_,
        bytes32 operationId_,
        uint64 dueAt_,
        uint64 tolerance_
    ) internal {
        if (_scheduled.length >= MAX_SCHEDULED) {
            emit ScheduleFull(user_, vault_, operationId_);
            return;
        }
        _scheduled.push(
            Scheduled({
                timelock: timelock_,
                user: user_,
                vault: vault_,
                operationId: operationId_,
                dueAt: dueAt_,
                tolerance: tolerance_
            })
        );

        _callback(abi.encodeCall(IExitGuardCallback.notify, (address(0), user_, vault_, operationId_, dueAt_)));
        emit ExitScheduled(user_, vault_, operationId_, dueAt_);
        _reclock();
    }

    // ---------------------------------------------------------------------
    // Deadline
    // ---------------------------------------------------------------------

    function _onTick() internal {
        uint256 i = 0;
        while (i < _scheduled.length) {
            Scheduled memory s = _scheduled[i];
            if (s.dueAt <= block.timestamp) {
                _removeScheduled(i);
                _callback(abi.encodeCall(IExitGuardCallback.exit, (address(0), s.user, s.vault, s.operationId)));
                // Target, selector and delay were reported in ExitScheduled; zero here.
                emit ExitRequested(s.timelock, s.operationId, s.user, s.vault, address(0), bytes4(0), 0);
            } else {
                ++i;
            }
        }
        _reclock();
    }

    /// @dev Pick the slowest cron that still meets every scheduled exit, and switch to it.
    ///      For each exit the allowed tick spacing is half its remaining time, but never less
    ///      than its tolerance; the clock uses the tightest of those.
    function _reclock() internal {
        uint8 level;
        uint256 count = _scheduled.length;
        if (count > 0) {
            uint256 allowed = type(uint256).max;
            for (uint256 i = 0; i < count; ++i) {
                Scheduled storage s = _scheduled[i];
                uint256 remaining = s.dueAt > block.timestamp ? s.dueAt - block.timestamp : 0;
                uint256 spacing = remaining / 2 > s.tolerance ? remaining / 2 : s.tolerance;
                if (spacing < allowed) allowed = spacing;
            }
            if (allowed >= INTERVAL_4) level = 4;
            else if (allowed >= INTERVAL_3) level = 3;
            else if (allowed >= INTERVAL_2) level = 2;
            else level = 1;
        }

        uint8 current = clockLevel;
        if (level == current) return;
        // unsubscribe() must match subscribe() argument for argument, or it silently does nothing.
        if (current != 0) {
            SYSTEM.unsubscribe(block.chainid, CRON_SOURCE, _cronTopic(current), REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        if (level != 0) {
            SYSTEM.subscribe(block.chainid, CRON_SOURCE, _cronTopic(level), REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        clockLevel = level;
        emit ClockSet(level);
    }

    function _cronTopic(uint8 level_) internal pure returns (uint256) {
        if (level_ == 1) return CRON10;
        if (level_ == 2) return CRON100;
        if (level_ == 3) return CRON1000;
        return CRON10000;
    }

    function _isCron(uint256 topic_) internal pure returns (bool) {
        return topic_ == CRON10 || topic_ == CRON100 || topic_ == CRON1000 || topic_ == CRON10000;
    }

    function _removeScheduled(uint256 index_) internal {
        uint256 last = _scheduled.length - 1;
        if (index_ != last) _scheduled[index_] = _scheduled[last];
        _scheduled.pop();
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _requestExit(
        address timelock_,
        address user_,
        address vault_,
        bytes32 operationId_,
        address target_,
        bytes4 selector_,
        uint256 delay_
    ) internal {
        _callback(abi.encodeCall(IExitGuardCallback.exit, (address(0), user_, vault_, operationId_)));
        emit ExitRequested(timelock_, operationId_, user_, vault_, target_, selector_, delay_);
    }

    /// @dev The payload's first argument is a placeholder that Reactive Network overwrites with
    ///      this contract's address so ExitGuard can authenticate the sender.
    function _callback(bytes memory payload_) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: DESTINATION_CHAIN_ID,
                recipient: exitGuard,
                gasLimit: CALLBACK_GAS_LIMIT,
                payload: payload_
            })
        );
    }

    function _matches(Guard storage guard_, address target_, bytes4 selector_, bool hasSelector_)
        internal
        view
        returns (bool)
    {
        if (guard_.anyCallToVault && target_ == guard_.vault) return true;
        if (!hasSelector_) return false;

        uint256 count = guard_.selectors.length;
        for (uint256 i = 0; i < count; ++i) {
            if (guard_.selectors[i] == selector_) return true;
        }
        return false;
    }

    function _key(address timelock_, address user_, address vault_) internal pure returns (bytes32) {
        return keccak256(abi.encode(timelock_, user_, vault_));
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function guardCount(address timelock_) external view returns (uint256) {
        return _guards[timelock_].length;
    }

    function guardAt(address timelock_, uint256 index_)
        external
        view
        returns (address user, address vault, bool anyCallToVault, uint32 lead, bytes4[] memory selectors)
    {
        Guard storage guard = _guards[timelock_][index_];
        return (guard.user, guard.vault, guard.anyCallToVault, guard.lead, guard.selectors);
    }

    function isGuarded(address timelock_, address user_, address vault_) external view returns (bool) {
        return _slot[_key(timelock_, user_, vault_)] != 0;
    }

    /// @notice Whether any cron subscription is active.
    function clockRunning() external view returns (bool) {
        return clockLevel != 0;
    }

    /// @notice Number of exits waiting for their due time.
    function scheduledCount() external view returns (uint256) {
        return _scheduled.length;
    }

    function scheduledAt(uint256 index_)
        external
        view
        returns (address user, address vault, bytes32 operationId, uint64 dueAt)
    {
        Scheduled storage s = _scheduled[index_];
        return (s.user, s.vault, s.operationId, s.dueAt);
    }
}
