# Timelock Exit

**Leave before the upgrade lands.** Timelock Exit watches a protocol's governance timelock for you. When a change you care about is queued, it warns you and schedules your exit for a time you chose, before the change can execute. Cancel and you stay in; do nothing and your deposit is redeemed back to your wallet on time.

**Live app: https://timelock-exit.vercel.app** · see the proven exit at [/app?account=0x5f5c…232F](https://timelock-exit.vercel.app/app?account=0x5f5cE7c47f5382e4198870D1904650BF1b88232F)

Built for the [Reactive Omni Buildathon](https://dorahacks.io/hackathon/reactive-omni-buildathon/detail), "Set It and Forget It" track.

> **Status: v2 (warn, then exit) deployed to testnet and proven end to end on 20 Nov 2026.** Two fee changes were queued on a 10-minute timelock. The depositor was warned about both, cancelled one and stayed in for it, and did nothing about the other: Reactive Network's cron clock fired that exit at the deadline and 1,000 dUSD came back **6 min 27 s before the change could execute**. 26 of 26 local tests pass (Foundry 1.9.0, solc 0.8.30). v1 (exit immediately) was proven on 15 Nov and is still available as the "exit immediately" option. See [docs/ROADMAP.md](docs/ROADMAP.md).

## The problem

Most DeFi protocols put admin changes behind a timelock: a fee change, an upgrade or an ownership transfer is queued on-chain and can only execute after a delay. That delay exists so depositors can leave if they disagree.

It only protects people who are watching. The queue is a public notice that almost nobody reads. Teams that take this seriously run their own monitoring infrastructure and scan `CallScheduled` logs by hand. Everyone else finds out after the change has executed.

## What Timelock Exit does

1. You deposit into an ERC-4626 vault as usual.
2. You arm a guard: which timelock to watch, which queued changes matter, and how long before execution you want to be out (for example 1 hour, or "immediately").
3. You approve your vault shares to `ExitGuard`.
4. You close the tab.

When a matching operation is queued, a reactive contract sees the `CallScheduled` event and records a warning on `ExitGuard` with the exact time your exit will fire. The app shows it in plain English. A harmless change? Cancel with one transaction and stay in. Otherwise do nothing: at the deadline the reactive contract, woken by Reactive Network's own cron, calls back to redeem your shares straight to your wallet. No bot, no server, no keeper.

Why not always exit immediately? Most queued changes are harmless, and leaving means losing yield, paying gas and re-entering. Warn-then-exit gives you most of the timelock delay to decide, and the exit still happens automatically if you are away.

## How it works

```
        Base Sepolia                         Reactive Lasna                    Base Sepolia
 ┌───────────────────────┐            ┌──────────────────────┐          ┌────────────────────┐
 │ TimelockController    │ CallSched- │  TimelockSentinel    │ callback │  ExitGuard         │
 │ (the protocol's own)  │ ─uled────▶ │  matches the queued  │ ───────▶ │  redeems your      │
 └───────────────────────┘            │  call against rules  │          │  shares to you     │
 ┌───────────────────────┐ GuardArmed │                      │          └────────────────────┘
 │ ExitGuard             │ ─────────▶ │  mirrors the guard   │
 │ (you arm a guard)     │            │  registry from logs  │
 └───────────────────────┘            └──────────────────────┘
```

| Contract | Chain | Role |
|---|---|---|
| [`ExitGuard`](src/ExitGuard.sol) | Base Sepolia | Holds guards, receives the callback, redeems shares to their owner. Never holds user funds. |
| [`TimelockSentinel`](src/TimelockSentinel.sol) | Reactive Lasna | Mirrors guards from `ExitGuard` events, subscribes to each watched timelock, schedules warnings, and fires exits on Reactive's cron at the deadline. |
| [`DemoVault`](src/demo/DemoVault.sol), [`MockToken`](src/demo/MockToken.sol) | Base Sepolia | Demo scaffolding: a vault whose timelock can raise the exit fee to 99%. |

The timelock itself is an unmodified OpenZeppelin `TimelockController`. Timelock Exit needs no cooperation from the protocol it watches.

Reactive Network does two jobs here, and both are essential:

- **Registry sync.** Users only ever transact on the chain their money is on. The sentinel learns about guards by reacting to `GuardArmed` / `GuardDisarmed` events, and subscribes to or unsubscribes from timelocks at runtime as guards come and go.
- **Queue watching.** `CallScheduled` is decoded on-chain, matched against each guard's rule, and turned into a warning callback (or an immediate exit).
- **Deadline clock.** Pending exits are fired from Reactive's cron events. The sentinel subscribes to the slowest of the four cron streams (about every 3 h, 17 min, 2 min or 10 s) that still meets its nearest deadline, and steps down as the deadline approaches. Each tick costs about 0.0126 lREACT, so a 48-hour timelock needs about 50 ticks instead of about 16,000 on the fastest clock. The first v2 deployment used the 10-second clock throughout, ran out of lREACT before its deadline and missed the exit; that failure is why the clock is progressive.

More detail in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Exit rules

A guard exits when either condition holds:

- **Any call to the vault.** The queued operation targets the vault contract itself.
- **Selector watch list.** The queued operation calls one of up to 8 function selectors, on any target. This catches changes routed through another contract, such as an upgrade via a `ProxyAdmin` or an ownership transfer.

## Quick start

Requires [Foundry](https://book.getfoundry.sh/getting-started/installation).

```bash
git clone --recurse-submodules https://github.com/Nifemi0/timelock-exit
```

```bash
forge build
```

```bash
forge test -vv
```

To deploy and run the full loop on testnet, follow [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md).

## Repository layout

```
src/
  ExitGuard.sol           destination-chain callback contract
  TimelockSentinel.sol    reactive contract
  demo/                   demo vault and faucet token
test/
  TimelockExit.t.sol      end-to-end tests; the test plays Reactive Network
  mocks/MockSystem.sol    test double for the Reactive system contract
script/
  DeployDemoStack.s.sol   deploys token + timelock + vault for the demo
web/                      frontend: five pages, see web/README.md
docs/
  ARCHITECTURE.md         design, trust model, limitations
  DEPLOYMENT.md           step-by-step testnet deployment
  DEMO_SCRIPT.md          shot list for the 3-minute video
  DESIGN.md               frontend design direction
  ROADMAP.md              plan to the 5 Dec deadline
  SUBMISSION.md           DoraHacks checklist and submission text
```

## Deployed addresses

### v2: warn, then exit (current, used by the live app)

| Contract | Chain | Address |
|---|---|---|
| TimelockSentinel | Reactive Lasna (5318007) | [`0xC36C9d6d737D31B6c6ABf4E1338Ba1bC3b05Dc7a`](https://lasna.reactscan.net/address/0xC36C9d6d737D31B6c6ABf4E1338Ba1bC3b05Dc7a) |
| ExitGuard | Base Sepolia (84532) | [`0x8b688A5485ab43769bb9C03f6A6235A74939d58A`](https://sepolia.basescan.org/address/0x8b688A5485ab43769bb9C03f6A6235A74939d58A) |
| Demo TimelockController (300 s minimum delay) | Base Sepolia | [`0x206f44eA3e211eaC401EAfF7c35C568413227c67`](https://sepolia.basescan.org/address/0x206f44eA3e211eaC401EAfF7c35C568413227c67) |
| DemoVault | Base Sepolia | [`0x1839423CFb5A7d2798F847CacAD650062aB7E143`](https://sepolia.basescan.org/address/0x1839423CFb5A7d2798F847CacAD650062aB7E143) |
| MockToken (dUSD) | Base Sepolia | [`0x12EbefD0022adB324B22eB0469A9Da00Be91Bb8A`](https://sepolia.basescan.org/address/0x12EbefD0022adB324B22eB0469A9Da00Be91Bb8A) |

#### The v2 run, on-chain (20 Nov 2026, UTC)

The guard: selector `setExitFee`, exit 480 s (8 min) before execution. Both changes were queued with a 600 s delay, so each exit was due 120 s after queueing.

| # | Step | Chain | Transaction |
|---|---|---|---|
| 1 | Guard armed, lead 480 s (`GuardArmed`) | Base Sepolia | [`0xd41a…2635`](https://sepolia.basescan.org/tx/0xd41a1ce902252b213df2f4dd2093dd78a762ddd72bd18fb2784d2c85c1582635) |
| 2 | Guard mirrored, timelock subscribed | Reactive Lasna | [`0x6e97…554c`](https://lasna.reactscan.net/tx/0x6e97b3b1c5ce1a3c4dda955615365b37e87da3613e7e0bc5534037129dc1554c) |
| 3 | `setExitFee(100)` queued | Base Sepolia | [`0xfbfd…7968`](https://sepolia.basescan.org/tx/0xfbfd0f2e121b7fb560d7dd9eacba78a5fd1d339d3f15c41e9a47f70169077968) |
| 4 | `setExitFee(9900)` queued | Base Sepolia | [`0x44e1…e959`](https://sepolia.basescan.org/tx/0x44e1fd0212e960973c49062f800ac517b470fd48a6c87da24dd3208774bbe959) |
| 5 | Both matched and scheduled, clock set to the 2-minute stream (`ExitScheduled`, `ClockSet`) | Reactive Lasna | [`0x7083…324a`](https://lasna.reactscan.net/tx/0x70830e128c9caea7401eb995ef91cb2095dda5b36fed87b23570b0600300324a), [`0x9f4a…bc00`](https://lasna.reactscan.net/tx/0x9f4a86f0fc83ea6a0edce62b1eeeeca61dc51aea78293750acc1692bb788bc00) |
| 6 | Warnings recorded with exit times (`ExitScheduled`) | Base Sepolia | [`0xf137…97da`](https://sepolia.basescan.org/tx/0xf13704b74ae1366d5047b012155a0a39cc08afc1575586a1a00c3f5799c297da), [`0xb7c9…7b2e`](https://sepolia.basescan.org/tx/0xb7c97bb601d73935409125624a534baec3da3ecd8c5017f309310b3ebd457b2e) |
| 7 | Depositor cancels the exit for the 1% change (`ExitCancelled`) | Base Sepolia | [`0xd46f…580a`](https://sepolia.basescan.org/tx/0xd46ffc3a0edb825c20f5526b53a04f64b459cf30efd2e59b355bc4d9a919580a) |
| 8 | Sentinel drops it | Reactive Lasna | [`0x19bc…dbd8`](https://lasna.reactscan.net/tx/0x19bcb736b2e9dbfdde930e26fb0a534aada5d4212be939881c25a70cf9cfbdd8) |
| 9 | Cron tick past the deadline fires the 99% exit, clock stops (`ExitRequested`, `ClockSet(0)`) | Reactive Lasna | [`0xa9ee…e446`](https://lasna.reactscan.net/tx/0xa9ee0cf13a25d5b9133c21a4dedab002364c6be375d79b3ed6cd883b7d5ee446) |
| 10 | 1,000 dUSD redeemed to the depositor (`Exited`) | Base Sepolia | [`0xf806…b51f`](https://sepolia.basescan.org/tx/0xf806af8f21b03bbd5c9d35bbea7a636b4b1f97a05832a02e85a5f36fd602b51f) |

Timing by block timestamp: queued at 23:43:55, exit due 23:45:54, fired on Lasna at 23:47:26 (92 s after the due time, within the 2-minute clock's granularity, which the lead time absorbs), redeemed at 23:47:28. The change could not execute until 23:53:55: **387 s to spare**. The whole run cost the sentinel about 0.15 lREACT.

**Cancel from the hosted app with MetaMask (22 Nov 2026).** A separate wallet minted, deposited, approved and armed an 8-minute-lead guard using only the app's buttons ([arm `0x323c…fa1b`](https://sepolia.basescan.org/tx/0x323c9d66651e1544684c2443cfa96b8e42a051b664928bd92d0f7c98c9cafa1b)). Governance queued `setExitFee(500)` ([`0x8d41…a935`](https://sepolia.basescan.org/tx/0x8d41b69f9bb900d831b9f2f5bcda14afa5427a816be8d51992f09b599ad5a935)). The app showed "Exit scheduled" with a countdown ([warning `0xa448…9321`](https://sepolia.basescan.org/tx/0xa448d1534064520994d878445017131289eaf07ed5d9e31c1f5a58df9c0a9321)); the depositor clicked "Cancel exit, stay in" ([`0xf52e…1797`](https://sepolia.basescan.org/tx/0xf52e05218ba0208dee0d540eaef3024e7307cb9a971915b7834c5bd6d9771797)), the sentinel dropped the exit and stopped its clock ([`0x2795…39ad4`](https://lasna.reactscan.net/tx/0x2795a656d15c408b5577b08df4f8f27ea8566a91699cbe24947f6f7af3039ad4)), and the shares were still in the vault after the exit time had passed.

### v1: exit immediately (15 Nov 2026)

| Contract | Chain | Address |
|---|---|---|
| TimelockSentinel | Reactive Lasna (5318007) | [`0xa00b864fFBC6992195fFB649F5BC36a50fBD6D59`](https://lasna.reactscan.net/address/0xa00b864fFBC6992195fFB649F5BC36a50fBD6D59) |
| ExitGuard | Base Sepolia (84532) | [`0x85703e534Fd619eE55484D59259F84fC0340Cd2a`](https://sepolia.basescan.org/address/0x85703e534Fd619eE55484D59259F84fC0340Cd2a) |
| Demo TimelockController (300 s delay) | Base Sepolia | [`0x65503cE4DeC92399b0d1dc08e2b53fc47c03901e`](https://sepolia.basescan.org/address/0x65503cE4DeC92399b0d1dc08e2b53fc47c03901e) |
| DemoVault | Base Sepolia | [`0x8687F31ebF4e4CCf7d0c1D6082eE7F34D91BB5D2`](https://sepolia.basescan.org/address/0x8687F31ebF4e4CCf7d0c1D6082eE7F34D91BB5D2) |
| MockToken (dUSD) | Base Sepolia | [`0x035570BDDb0FAc4cB065e6900eA800AAE5174a7A`](https://sepolia.basescan.org/address/0x035570BDDb0FAc4cB065e6900eA800AAE5174a7A) |

#### The v1 run, on-chain

| # | Step | Chain | Transaction |
|---|---|---|---|
| 1 | Guard armed (`GuardArmed`) | Base Sepolia | [`0x88c0…04dd`](https://sepolia.basescan.org/tx/0x88c0686c360505948693de77c32cbffb5351023a4a198b9334feb6aeae3d04dd) |
| 2 | Guard mirrored, timelock subscribed (`GuardSynced`, `TimelockWatched`) | Reactive Lasna | [`0xabb7…3e46`](https://lasna.reactscan.net/tx/0xabb7559927a43e48872701fa0ea16403785480819523b5b5b69b31bebe973e46) |
| 3 | `setExitFee(9900)` queued (`CallScheduled`) | Base Sepolia | [`0xc834…1a32`](https://sepolia.basescan.org/tx/0xc8346cfae930df95651e1e51538b19c79c8ab25325c69547fec2eef079b11a32) |
| 4 | Rule matched, exit requested (`ExitRequested`) | Reactive Lasna | [`0xe887…7a79`](https://lasna.reactscan.net/tx/0xe88744158aa14cdc8d08737cc25b18425a029d4ff08b907ea80b21a331607a79) |
| 5 | Shares redeemed to the depositor (`Exited`) | Base Sepolia | [`0x1680…9869`](https://sepolia.basescan.org/tx/0x1680900f6cec81d1493cbc4f9f62eea7fddbc1871b896c016f5dfa82b8359869) |

**Second run, through the hosted app (16 Nov 2026).** A separate MetaMask wallet minted, deposited, approved and armed a guard using only the app's buttons. A queued `setExitFee(9800)` ([`0x9943…6dde`](https://sepolia.basescan.org/tx/0x99431590f4254ad977a4729729715dcc75880191348b41bb15c8dea062dc6dde)) was matched on Lasna ([`0x26ac…e3ca`](https://lasna.reactscan.net/tx/0x26acefc4124270cc0bf78e66c49f1630fc83d28f671171f6e0ec0504e191e3ca)) and the 1,000 dUSD were redeemed about 2 seconds later. The first wallet's guard fired on the same change and emitted `ExitSkipped` (nothing left to redeem), as designed.

Step 3 is in block 59289096 and step 5 in block 59289104: 8 blocks, about 1 second by block timestamp. The change could not execute until 300 seconds after step 3.

The live app now reads the v2 contracts and shows the v2 run read-only at [timelock-exit.vercel.app/app?account=0x5f5c…232F](https://timelock-exit.vercel.app/app?account=0x5f5cE7c47f5382e4198870D1904650BF1b88232F).

## Known limitations

- OpenZeppelin `TimelockController` only. Compound-style timelocks (`QueueTransaction`) are not watched yet.
- ERC-4626 vaults only, and only for the liquid part of a position: if the vault has a withdrawal queue or a redeem limit, the exit redeems what the vault allows.
- At most 50 guards per timelock, 8 selectors per guard and 50 pending exits per sentinel.
- **Exits depend on the sentinel holding lREACT.** If it runs dry or goes into debt, Reactive stops delivering and pending exits are silently missed. The depositor is no worse off than without the tool, but believes they are covered. The progressive clock keeps the cost low; a sentinel balance monitor in the app is on the roadmap.
- The deadline is met to within the granularity of the cron stream in use. The sentinel picks a stream whose period fits within a quarter of the lead time, so lead times under a few minutes are not reliable.
- Callback delivery is paid from `ExitGuard`'s own balance, funded by the operator. Per-user gas accounting is on the roadmap.
- Unaudited hackathon code. Testnet only.

## License

[MIT](LICENSE). Dependencies keep their own licenses.
