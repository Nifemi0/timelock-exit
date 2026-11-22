# Architecture

## Flow

### Arming a guard

1. The depositor calls `ExitGuard.arm(vault, timelock, anyCallToVault, lead, selectors)` on Base Sepolia and approves their vault shares to `ExitGuard`. `lead` is how many seconds before execution they want to be out; `type(uint32).max` means "exit immediately".
2. `ExitGuard` stores the guard and emits `GuardArmed(user, vault, timelock, anyCallToVault, lead, selectors)`.
3. `TimelockSentinel` is subscribed to that event. Reactive Network delivers it to `react()`, which mirrors the guard into its own storage.
4. If this is the first guard for that timelock, the sentinel subscribes to `CallScheduled` on it.

The depositor never touches Reactive Network and never needs REACT.

### Warning and exiting

1. Governance queues an operation: `TimelockController.schedule(...)` emits `CallScheduled(id, index, target, value, data, predecessor, delay)`.
2. Reactive Network delivers the log to `TimelockSentinel.react()`.
3. The sentinel decodes `target` and the first four bytes of `data` (the function selector) and checks every guard on that timelock.
4. For each match:
   - **Exit immediately** (`lead` is `INSTANT`, or `lead >= delay`): it requests a callback to `ExitGuard.exit(sentinel, user, vault, operationId)` straight away.
   - **Warn, then exit:** it stores a pending exit with `dueAt = now + delay - lead`, requests a callback to `ExitGuard.notify(sentinel, user, vault, operationId, dueAt)`, and re-picks its clock (below).
5. `notify` reads the operation's ready time from the timelock (`getTimestamp`), records the pending exit and emits `ExitScheduled(user, vault, operationId, dueAt, executesAt)`. This is the warning the app shows.
6. The depositor may call `ExitGuard.cancel(vault, operationId)`. It marks the exit cancelled and emits `ExitCancelled`; the sentinel is subscribed to that event and drops the pending entry.
7. On each cron tick the sentinel fires every entry whose `dueAt` has passed by requesting `exit`.
8. The callback proxy on Base Sepolia calls `ExitGuard.exit`. If the exit was cancelled in the meantime it emits `ExitSkipped(Cancelled)`; otherwise it redeems `min(balance, allowance, maxRedeem)` shares with the user as both owner and receiver and emits `Exited`.

### The progressive clock

Reactive's system contract emits cron events on four streams, roughly every 10 s, 100 s, 1,000 s and 10,000 s (`Cron10` to `Cron10000`). Every tick the sentinel receives is a billed reactive transaction, measured at about **0.0126 lREACT** on Lasna. Listening to the 10-second stream for a 48-hour timelock would cost about 200 lREACT per exit.

So the sentinel listens to at most one stream at a time and picks the slowest one that is still safe. For each pending entry the allowed period is `max(remaining / 2, lead / 4)`; the clock is the slowest stream whose period fits the smallest allowed value across entries. As a deadline approaches, the next tick re-picks a faster stream. With no pending entries it unsubscribes entirely. A 48-hour timelock with a 6-hour lead needs about 50 ticks in total.

This design came out of a failed live test: the first v2 sentinel used the 10-second stream throughout, spent 0.27 lREACT in under three minutes, went into debt about 40 seconds before its deadline and missed the exit.

## Design decisions

**The registry lives on Reactive, synced by events.** The alternative was to have users register directly on the reactive contract, which would force every depositor to bridge funds to another chain before they could protect a position. Mirroring from `GuardArmed` logs keeps the whole user journey on one chain, and it makes the reactive contract do real work: it maintains state and manages its own subscriptions at runtime.

**One shared deployment, not one contract pair per user.** `ExitGuard`'s authorized sender is immutable, so a single sentinel and a single guard serve everyone. A frontend only needs two addresses.

**`exit()` never reverts on a business condition.** A reverting callback is still billed. A disarmed guard, a missing allowance or a failing `redeem` each produce an `ExitSkipped` event and return.

**One exit per depositor per operation.** `scheduleBatch` emits one `CallScheduled` per call under a single operation id. The sentinel records `(operationId, guard)` so a batch with several matching calls requests one callback, not several.

**Dynamic subscriptions.** A timelock is subscribed when its first guard arrives and unsubscribed when its last guard leaves, and the cron stream is swapped as deadlines approach, so the sentinel never pays for events nobody is waiting on.

**Warn first, exit by default.** Most queued changes are harmless, and an exit costs the depositor yield, gas and a re-entry. Exiting on every match would make people disarm the tool. The warning moves the decision to a human when one is around, while the default (exit) still protects someone who is away. The exit time is read from the timelock itself, so the warning cannot be spoofed by a forged `delay` in the event.

## Trust model

| Party | What it can do | What it cannot do |
|---|---|---|
| `ExitGuard` | Redeem a user's approved shares to that same user | Send shares or assets anywhere else; it has no transfer path and never holds user funds |
| `TimelockSentinel` | Request `exit` for a registered guard | Choose a receiver; `ExitGuard` always pays the share owner |
| Sentinel owner | Call `setExitGuard` once | Change it afterwards, trigger exits, or edit guards |
| Reactive Network | Deliver or withhold logs and callbacks | Redirect funds. The worst case is a missed exit, which leaves the user where they would be without the tool |
| Timelock proposers | Queue an operation that triggers exits | Anything beyond that; an unwanted exit returns the user's own assets to them |

`ExitGuard.exit` is guarded twice: `onlyServiceProvider` (the caller is the callback proxy) and `onlyCallbackSender` (the request came from the authorized sentinel). `TimelockSentinel.react` is guarded by `onlySystem`.

The share allowance is the user's exposure. If `ExitGuard` had a bug that let an attacker reach `exit`, the outcome would still be a redemption to the user, not a theft, because owner and receiver are both hard-wired to `user_`.

## Limitations

- **Timelock type.** Only OpenZeppelin `TimelockController` (`CallScheduled`). Compound-style `QueueTransaction` needs a second topic and decoder.
- **Vault type.** ERC-4626 only. Vaults with withdrawal queues, cooldowns or per-block redeem limits will exit only the liquid portion.
- **Capacity.** 50 guards per timelock, so a single `CallScheduled` cannot exhaust `react()` gas. Scaling past that needs batched callbacks or paging.
- **Funding.** `TimelockSentinel` pays for reactive transactions in REACT, including every cron tick while an exit is pending; `ExitGuard` pays for callbacks in the destination chain's native token. Both are operator-funded today. If either runs dry, delivery stops until `coverDebt()` is called with funds in place, and **pending exits are missed silently**. A balance monitor in the app is planned.
- **Deadline precision.** An exit fires on the first tick after `dueAt`, so it can be late by up to one period of the stream in use. The stream is chosen so that this is at most a quarter of the lead time; leads of a few minutes or less are not reliable.
- **Pending capacity.** 50 pending exits per sentinel, so one tick cannot exhaust `react()` gas.
- **Exit is a taxable, irreversible action.** The tool does not judge whether a change is harmful. The warning lets the depositor cancel; narrow selector rules reduce false matches.
- **Selector matching is exact.** A hostile change wrapped inside a multicall or a generic `execute(bytes)` is only caught by the "any call to the vault" rule or by listing the wrapper's selector.

## Not yet verified on a live network

Checked on 15 Nov 2026 without sending any transaction:

- **Lasna accepts `cancun` bytecode.** A dry-run deployment of `TimelockSentinel` (which uses `PUSH0` and `MCOPY`) estimated at about 1.55M gas on Lasna.
- **The Base Sepolia callback proxy** at the address in `.env.example` has code, as do the Lasna system contract and the Base Sepolia lREACT faucet.
- **Callback gas.** `ExitGuard.exit` used at most about 96,000 gas in the test suite, well inside the 600,000 limit. The proxy's own overhead is not measured yet.

Confirmed on the live network the same day (transactions in the README):

- **Subscribing from inside `react()` works.** The sentinel mirrored a guard and subscribed to the timelock about 3 seconds after `arm()`.
- **End-to-end latency** from `CallScheduled` to `Exited` was about 1 second (8 Base Sepolia blocks).

Also confirmed live on 16 Nov: two depositors on one timelock, and `ExitSkipped` when a guard fires with nothing left to redeem.

Confirmed live for v2 on 20 Nov (transactions in the README): warnings recorded with the correct due and execution times, `cancel` dropping a pending exit on the sentinel, the clock subscribing to the 2-minute stream and unsubscribing when nothing is pending, and a deadline exit 387 s before execution. The run cost the sentinel about 0.15 lREACT.

Not yet exercised live: `disarm()`, the slow-to-fast clock step-down on a long delay (covered by `test_Clock_StepsDownAsDeadlineApproaches`), and `ExitSkipped(Cancelled)` when a cancel lands after the exit was already requested (covered by a local test).

**RPC note.** The official Base Sepolia endpoint (`sepolia.base.org`) limits `eth_getLogs` to 200 blocks. The web app defaults to PublicNode, which allowed 50,000-block ranges when tested.
