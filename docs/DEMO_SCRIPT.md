# Demo video script

Hard limit: **under 3 minutes**. Target 2:40. Judges score execution first, so the on-chain loop gets the most screen time.

Before recording: the demo timelock has a 300 s minimum delay; queue changes with a 600 s delay and arm the guard with the "8 min before" lead, so each exit is due 2 minutes after queueing. Deposit, and have three browser tabs ready (the app, Lasna Reactscan on the sentinel, Base Sepolia Basescan on ExitGuard). Check the sentinel holds at least 0.3 lREACT.

| Time | On screen | Say |
|---|---|---|
| 0:00 to 0:20 | Title card, then a real timelock queue on a block explorer | "Protocols put admin changes behind a timelock so you have time to leave. But the queue is a public notice nobody reads. If you're not watching, the delay protects you from nothing." |
| 0:20 to 0:40 | The app: a deposit of 1,000 dUSD in the demo vault | "This is Timelock Exit. I have a thousand dollars in a vault. Its owner is a standard OpenZeppelin timelock." |
| 0:40 to 1:05 | Arm a guard: pick the fee-change rule and "8 min before", approve shares, confirm | "I give it one standing instruction: if a fee change is queued, warn me, and unless I cancel, get me out before it can execute. That's on the chain my money is already on." |
| 1:05 to 1:20 | Reactscan: the `GuardSynced` and `TimelockWatched` events | "A reactive contract on Reactive Network picked that up from the event log and subscribed itself to the timelock. No server, no bot." |
| 1:20 to 1:35 | Governance queues `setExitFee(100)`; the app shows "Exit scheduled"; click Cancel | "Governance queues a one percent fee. I get a warning with my exit time. That's fine by me, so I cancel and stay in." |
| 1:35 to 2:15 | Governance queues `setExitFee(9900)`; the app counts down; cut to Reactscan `ExitRequested`, then Basescan `Exited`; balance back in the wallet, change still minutes from executing | "Now a ninety-nine percent exit fee. I do nothing. At the deadline Reactive's own clock fires my exit: shares redeemed, the full thousand back, six minutes before the change could land." |
| 2:15 to 2:30 | Execute the change after the delay; a second, unguarded wallet redeems and receives 1% | "Here's the depositor who wasn't watching. Same vault, five minutes later: they keep one percent." |
| 2:30 to 2:40 | Receipt screen with the three transaction hashes, then repo URL | "Origin event, reactive transaction, callback: all on-chain, all in the repo. Timelock Exit. Leave before the upgrade lands." |

## Recording notes

- Show transaction hashes on screen long enough to read; they are part of the submission.
- Keep the countdown visible during the exit. It is the proof that the exit beat the change.
- If the loop takes longer than a few seconds on the day, cut the wait; do not speed up the footage of the explorers.
- No background music over the narration.
