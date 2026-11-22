// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IERC4626 } from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

/// @dev The one TimelockController view ExitGuard reads.
interface ITimelockTimestamp {
    function getTimestamp(bytes32 id) external view returns (uint256);
}

/**
 * @title ExitGuard
 * @notice Destination-chain half of Timelock Exit.
 *
 *         A depositor arms a guard for an ERC-4626 vault, says which queued changes should
 *         pull them out, and chooses a lead time. When the paired reactive contract
 *         (TimelockSentinel) sees a matching operation queued on the vault's timelock:
 *
 *         - Warn mode (lead < the operation's delay): the sentinel calls `notify()` at once.
 *           The exit is recorded as scheduled, with its due time, and the depositor has until
 *           then to `cancel()` it if the change is harmless. At the due time the sentinel,
 *           driven by Reactive Network's cron, calls `exit()`.
 *         - Instant mode (lead >= the delay, or INSTANT): the sentinel calls `exit()` at once.
 *
 *         `exit()` redeems the depositor's approved shares straight back to them.
 *
 * @dev    Never holds user funds; it only spends a share allowance, always to the share owner.
 *         Its ETH balance pays for callback delivery.
 */
contract ExitGuard is AbstractCallback {
    /// @notice Maximum number of function selectors one guard may watch.
    uint256 public constant MAX_SELECTORS = 8;
    /// @notice Lead value meaning "exit the moment a match is queued".
    uint32 public constant INSTANT = type(uint32).max;

    enum SkipReason {
        NotArmed,
        NothingToRedeem,
        RedeemFailed,
        Cancelled
    }

    enum ExitStatus {
        None,
        Scheduled,
        Cancelled,
        Done
    }

    struct Guard {
        address timelock;
        bool anyCallToVault;
        bool armed;
        // Seconds before the change can execute at which to exit. INSTANT exits at once.
        uint32 lead;
        bytes4[] selectors;
    }

    struct PendingExit {
        ExitStatus status;
        uint64 dueAt;
        uint64 executesAt;
    }

    error ZeroAddress();
    error TooManySelectors(uint256 given, uint256 max);
    error EmptyRule();
    error NotArmedError();
    error NotScheduled();

    /// @dev TimelockSentinel mirrors its registry and cancellations from these events. Their
    ///      shapes are hard-coded there; change both together.
    event GuardArmed(
        address indexed user,
        address indexed vault,
        address indexed timelock,
        bool anyCallToVault,
        uint32 lead,
        bytes4[] selectors
    );
    event GuardDisarmed(address indexed user, address indexed vault, address indexed timelock);
    event ExitCancelled(address indexed user, address indexed vault, bytes32 indexed operationId);

    event ExitScheduled(
        address indexed user, address indexed vault, bytes32 indexed operationId, uint64 dueAt, uint64 executesAt
    );
    event Exited(
        address indexed user, address indexed vault, bytes32 indexed operationId, uint256 shares, uint256 assets
    );
    event ExitSkipped(
        address indexed user, address indexed vault, bytes32 indexed operationId, SkipReason reason
    );

    mapping(address user => mapping(address vault => Guard)) private _guards;
    mapping(address user => mapping(address vault => mapping(bytes32 operationId => PendingExit))) private _pending;

    /// @param callbackProxy_ Reactive callback proxy on this chain.
    /// @param sentinel_ TimelockSentinel address on Reactive Network. Immutable: a wrong value means redeploying.
    constructor(IPayable callbackProxy_, address sentinel_) payable AbstractCallback(callbackProxy_, sentinel_) { }

    // ---------------------------------------------------------------------
    // Depositor actions
    // ---------------------------------------------------------------------

    /// @notice Arm (or replace) the caller's guard for `vault_`.
    /// @dev The caller must also `approve` this contract for their vault shares.
    /// @param lead_ Seconds before the change can execute at which to exit, or INSTANT.
    function arm(address vault_, address timelock_, bool anyCallToVault_, uint32 lead_, bytes4[] calldata selectors_)
        external
    {
        if (vault_ == address(0) || timelock_ == address(0)) revert ZeroAddress();
        if (selectors_.length > MAX_SELECTORS) revert TooManySelectors(selectors_.length, MAX_SELECTORS);
        if (!anyCallToVault_ && selectors_.length == 0) revert EmptyRule();

        Guard storage guard = _guards[msg.sender][vault_];

        if (guard.armed && guard.timelock != timelock_) {
            emit GuardDisarmed(msg.sender, vault_, guard.timelock);
        }

        guard.timelock = timelock_;
        guard.anyCallToVault = anyCallToVault_;
        guard.armed = true;
        guard.lead = lead_;
        guard.selectors = selectors_;

        emit GuardArmed(msg.sender, vault_, timelock_, anyCallToVault_, lead_, selectors_);
    }

    /// @notice Remove the caller's guard for `vault_`.
    function disarm(address vault_) external {
        Guard storage guard = _guards[msg.sender][vault_];
        if (!guard.armed) revert NotArmedError();

        address timelock = guard.timelock;
        delete _guards[msg.sender][vault_];

        emit GuardDisarmed(msg.sender, vault_, timelock);
    }

    /// @notice Call off a scheduled exit: the queued change is fine and you want to stay.
    /// @dev Emits ExitCancelled, which the sentinel uses to drop the exit from its schedule.
    ///      Even if that is missed, `exit()` refuses a cancelled operation.
    function cancel(address vault_, bytes32 operationId_) external {
        PendingExit storage pending = _pending[msg.sender][vault_][operationId_];
        if (pending.status != ExitStatus.Scheduled) revert NotScheduled();
        pending.status = ExitStatus.Cancelled;
        emit ExitCancelled(msg.sender, vault_, operationId_);
    }

    // ---------------------------------------------------------------------
    // Reactive callbacks
    // ---------------------------------------------------------------------

    /// @notice Record a scheduled exit. Called by the Reactive callback proxy in warn mode.
    /// @param sentinel_ Overwritten by Reactive Network with the requesting reactive contract's address.
    /// @param dueAt_ When the sentinel intends to exit (unix seconds).
    function notify(address sentinel_, address user_, address vault_, bytes32 operationId_, uint64 dueAt_)
        external
        onlyServiceProvider
        onlyCallbackSender(sentinel_)
    {
        Guard storage guard = _guards[user_][vault_];
        PendingExit storage pending = _pending[user_][vault_][operationId_];
        if (!guard.armed || pending.status != ExitStatus.None) return;

        uint64 executesAt;
        try ITimelockTimestamp(guard.timelock).getTimestamp(operationId_) returns (uint256 ts) {
            executesAt = uint64(ts);
        } catch { }

        pending.status = ExitStatus.Scheduled;
        pending.dueAt = dueAt_;
        pending.executesAt = executesAt;

        emit ExitScheduled(user_, vault_, operationId_, dueAt_, executesAt);
    }

    /// @notice Redeem `user_`'s shares in `vault_` back to them. Called by the Reactive callback proxy.
    /// @dev Never reverts on a business condition: a failed callback is still billed, so every non-exit
    ///      outcome is reported through `ExitSkipped` instead.
    /// @param sentinel_ Overwritten by Reactive Network with the requesting reactive contract's address.
    function exit(address sentinel_, address user_, address vault_, bytes32 operationId_)
        external
        onlyServiceProvider
        onlyCallbackSender(sentinel_)
    {
        PendingExit storage pending = _pending[user_][vault_][operationId_];
        if (pending.status == ExitStatus.Cancelled) {
            emit ExitSkipped(user_, vault_, operationId_, SkipReason.Cancelled);
            return;
        }
        pending.status = ExitStatus.Done;

        if (!_guards[user_][vault_].armed) {
            emit ExitSkipped(user_, vault_, operationId_, SkipReason.NotArmed);
            return;
        }

        uint256 shares = redeemableShares(user_, vault_);
        if (shares == 0) {
            emit ExitSkipped(user_, vault_, operationId_, SkipReason.NothingToRedeem);
            return;
        }

        try IERC4626(vault_).redeem(shares, user_, user_) returns (uint256 assets) {
            emit Exited(user_, vault_, operationId_, shares, assets);
        } catch {
            emit ExitSkipped(user_, vault_, operationId_, SkipReason.RedeemFailed);
        }
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Shares this contract could redeem for `user_` right now: the smallest of their balance,
    ///         their allowance to this contract, and the vault's own redeem limit.
    function redeemableShares(address user_, address vault_) public view returns (uint256 shares) {
        IERC4626 vault = IERC4626(vault_);
        shares = vault.balanceOf(user_);

        uint256 allowance = vault.allowance(user_, address(this));
        if (allowance < shares) shares = allowance;

        uint256 limit = vault.maxRedeem(user_);
        if (limit < shares) shares = limit;
    }

    /// @notice The guard `user_` has registered for `vault_`.
    function guardOf(address user_, address vault_)
        external
        view
        returns (address timelock, bool anyCallToVault, bool armed, uint32 lead, bytes4[] memory selectors)
    {
        Guard storage guard = _guards[user_][vault_];
        return (guard.timelock, guard.anyCallToVault, guard.armed, guard.lead, guard.selectors);
    }

    /// @notice The exit state of one queued operation for one depositor.
    function pendingOf(address user_, address vault_, bytes32 operationId_)
        external
        view
        returns (ExitStatus status, uint64 dueAt, uint64 executesAt)
    {
        PendingExit storage pending = _pending[user_][vault_][operationId_];
        return (pending.status, pending.dueAt, pending.executesAt);
    }

    // ---------------------------------------------------------------------
    // Funding
    // ---------------------------------------------------------------------

    /// @notice Settle any outstanding callback debt from this contract's balance.
    function coverDebt() external {
        _coverDebt();
    }
}
