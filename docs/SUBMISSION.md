# DoraHacks submission

Buildathon page: https://dorahacks.io/hackathon/reactive-omni-buildathon/detail

## Rules to stay inside

- Repository public and open-source at submission time
- Everything built during the event (5 Nov to 5 Dec 2026). Dependencies are fine; prior work as the submission is not
- On Base Sepolia, use timestamps and not block counts for timers (blocks are 200ms). This project has no block-count timers; the timelock delay is timestamp-based
- Prizes are denominated in USD and paid in REACT

## Required items

- [x] Public repository link
- [x] Deployed contract addresses
- [x] Transaction hashes showing the full loop, from origin event to callback
- [ ] Demo video under three minutes

## Track

**Set It and Forget It.** The brief asks for "a tool you'd actually keep running", "a clear personal purpose" and "a creative take on event-driven logic".

Do not enter "Every Second Counts": it requires latency measurements, and this project's value does not depend on speed.

## Fill in before submitting

| Field | Value |
|---|---|
| Repository | https://github.com/Nifemi0/timelock-exit |
| Demo video | |
| Live app | https://timelock-exit.vercel.app (proven exit: https://timelock-exit.vercel.app/app?account=0x5f5cE7c47f5382e4198870D1904650BF1b88232F) |
| TimelockSentinel v2 (Reactive Lasna) | 0xC36C9d6d737D31B6c6ABf4E1338Ba1bC3b05Dc7a |
| ExitGuard v2 (Base Sepolia) | 0x8b688A5485ab43769bb9C03f6A6235A74939d58A |
| Demo TimelockController (Base Sepolia) | 0x206f44eA3e211eaC401EAfF7c35C568413227c67 |
| DemoVault (Base Sepolia) | 0x1839423CFb5A7d2798F847CacAD650062aB7E143 |
| Tx 1: guard armed, 8 min lead (origin, Base Sepolia) | 0xd41a1ce902252b213df2f4dd2093dd78a762ddd72bd18fb2784d2c85c1582635 |
| Tx 2: guard mirrored (reactive, Lasna) | 0x6e97b3b1c5ce1a3c4dda955615365b37e87da3613e7e0bc5534037129dc1554c |
| Tx 3: 99% fee change queued (origin, Base Sepolia) | 0x44e1fd0212e960973c49062f800ac517b470fd48a6c87da24dd3208774bbe959 |
| Tx 4: matched and scheduled (reactive, Lasna) | 0x9f4a86f0fc83ea6a0edce62b1eeeeca61dc51aea78293750acc1692bb788bc00 |
| Tx 5: warning recorded (callback, Base Sepolia) | 0xb7c97bb601d73935409125624a534baec3da3ecd8c5017f309310b3ebd457b2e |
| Tx 6: cron tick fires the exit at the deadline (reactive, Lasna) | 0xa9ee0cf13a25d5b9133c21a4dedab002364c6be375d79b3ed6cd883b7d5ee446 |
| Tx 7: exit delivered (callback, Base Sepolia) | 0xf806af8f21b03bbd5c9d35bbea7a636b4b1f97a05832a02e85a5f36fd602b51f |
| Cancel path | A second change (1% fee) was queued, warned (0xf13704b74ae1366d5047b012155a0a39cc08afc1575586a1a00c3f5799c297da) and cancelled by the depositor (0xd46ffc3a0edb825c20f5526b53a04f64b459cf30efd2e59b355bc4d9a919580a); the sentinel dropped it (0x19bcb736b2e9dbfdde930e26fb0a534aada5d4212be939881c25a70cf9cfbdd8) |
| Timing | Exit landed 387 s before the change could execute (10 min delay, 8 min lead) |
| v1 (exit immediately, 15 Nov) | Sentinel 0xa00b864fFBC6992195fFB649F5BC36a50fBD6D59, ExitGuard 0x85703e534Fd619eE55484D59259F84fC0340Cd2a; exit about 1 s after queueing; hashes in the README |

## Draft submission text

**Name:** Timelock Exit

**One line:** Leave before the upgrade lands: a reactive contract reads a protocol's timelock queue for you, warns you when a change you care about is queued, and redeems your deposit before it can execute unless you cancel.

**Description:**

Protocols put admin changes behind a timelock so depositors have time to leave. That only protects people who are watching the queue, and almost nobody is.

Timelock Exit lets a depositor leave one standing instruction: "if a change like this is queued on this timelock, warn me, and unless I cancel, get me out an hour before it can execute." A reactive contract on Reactive Network subscribes to `CallScheduled` on the protocol's unmodified OpenZeppelin `TimelockController`, decodes the queued call and matches it against each depositor's rule. A match becomes a warning on the depositor's chain with the exact exit time. If they cancel, they stay in. If they do nothing, the reactive contract fires the exit at the deadline from Reactive's own cron and their ERC-4626 shares are redeemed to them.

Reactive does three jobs. It mirrors the guard registry from destination-chain events, so users only transact on the chain their funds are on and the contract subscribes to and unsubscribes from timelocks at runtime. It turns a governance event into an on-chain warning with no bot or server. And it keeps time: it listens to the slowest cron stream that still meets the nearest deadline and speeds up as the deadline approaches, so a 48-hour timelock costs about 50 ticks rather than 16,000.

The destination contract never holds funds: it can only redeem a user's approved shares to that same user.

**How it maps to the judging criteria:**

- *Execution:* full loop on Base Sepolia and Lasna, both the cancel path and the deadline exit; hashes above.
- *Integration:* the reactive contract maintains state, manages dynamic subscriptions to timelocks and to cron streams, decodes calldata, applies per-user rules and keeps a schedule. Remove it and nothing works.
- *Usefulness:* replaces monitoring that professional teams run by hand today.
- *Craft:* 26 tests including the end-to-end loop, warn mode, cancel races and clock step-down; documented trust model and limitations, including a live failure that shaped the design; step-by-step deployment guide.

## Before you click submit

- [ ] Every address and hash in the table opens on its explorer
- [ ] README "Deployed addresses" matches the table
- [ ] Video is under 3:00 and publicly viewable without login
- [ ] `.env` is not in the repository history
- [ ] Fresh clone builds and tests pass
