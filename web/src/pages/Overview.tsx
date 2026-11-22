import { Link, useLocation } from 'react-router-dom'
import { useAccount } from 'wagmi'
import { writeContract } from 'wagmi/actions'
import { Cap, TxLink } from '../components/bits'
import { Rail } from '../components/Rail'
import { exitGuardAbi } from '../lib/abis'
import { destination, live } from '../lib/config'
import { amount, clock, duration, short, time } from '../lib/format'
import { describeLead, presets, presetsIn } from '../lib/rules'
import { useAppData, useNow, useViewedAddress } from '../lib/useAppData'
import { useTx } from '../lib/useTx'
import { wagmiConfig } from '../lib/wagmi'
import type { AppData, ExitRecord, QueueItem, ScheduledExit } from '../lib/types'

interface Focus {
  item?: QueueItem
  exit?: ExitRecord
  plan?: ScheduledExit
}

const sameOp = (x: string, y: string) => x.toLowerCase() === y.toLowerCase()

/**
 * The queued change the page is about: a live warning first, then a pending match, then the
 * latest exit, then anything pending.
 */
/** HH:MM in UTC, short enough for the large stat figures. */
function hhmm(seconds: number): string {
  return new Date(seconds * 1000).toISOString().slice(11, 16)
}

function pickFocus(data: AppData): Focus {
  const exitFor = (op: string) => data.exits.find(e => e.outcome === 'exited' && sameOp(e.operationId, op))
  const planFor = (op: string) => data.scheduled.find(s => sameOp(s.operationId, op))
  const itemFor = (op: string) => data.queue.find(q => sameOp(q.operationId, op))

  const active = data.scheduled.find(s => s.status === 'scheduled')
  if (active) return { item: itemFor(active.operationId), plan: active, exit: exitFor(active.operationId) }

  const pendingMatch = data.queue.find(q => q.status === 'pending' && q.matched && !q.beforeGuard)
  if (pendingMatch)
    return { item: pendingMatch, exit: exitFor(pendingMatch.operationId), plan: planFor(pendingMatch.operationId) }

  const lastExit = data.exits.find(e => e.outcome === 'exited')
  if (lastExit) return { item: itemFor(lastExit.operationId), exit: lastExit, plan: planFor(lastExit.operationId) }

  return { item: data.queue.find(q => q.status === 'pending') }
}

export function Overview() {
  const data = useAppData()
  const { search } = useLocation()
  const now = useNow()
  const { item, exit, plan } = pickFocus(data)
  const { guard, position } = data
  const linked = data.mode === 'live'
  const { address } = useAccount()
  const viewed = useViewedAddress()
  const { state: tx, run } = useTx()

  const warned = plan?.status === 'scheduled' && !exit
  const waiting = warned && now < plan!.dueAt
  const firing = warned && now >= plan!.dueAt
  const stayed = plan?.status === 'cancelled' && !exit
  const canCancel = waiting && live !== undefined && !!address && !viewed.readOnly

  async function cancelExit() {
    if (!live || !plan) return
    const a = live
    await run('Exit cancelled', () =>
      writeContract(wagmiConfig, {
        chainId: destination.id,
        address: a.exitGuard,
        abi: exitGuardAbi,
        functionName: 'cancel',
        args: [a.vault, plan.operationId],
      }),
    )
  }

  const unexited = !!item && item.matched && item.status === 'pending' && !exit && !plan
  // Guards react to new CallScheduled events only. A matching change queued before the
  // guard was armed will never fire; one that has waited over 90 s without an exit is
  // treated the same way when the arm time is unknown.
  const inFlight = unexited && !item!.beforeGuard && now - item!.queuedAt < 90
  const missed = unexited && !inFlight
  const latency = exit && item ? duration(exit.at - item.queuedAt) : undefined
  // In warn mode the exit is deliberately late; what matters is the margin it left.
  const margin = exit && plan && plan.executesAt > exit.at ? duration(plan.executesAt - exit.at) : undefined
  const executesAt = plan?.executesAt || item?.executesAt
  const ticked = presetsIn(guard.selectors)

  let headline = (
    <>
      No guard
      <br />
      <em>armed.</em>
    </>
  )
  let lede = <>Arm a guard to have your vault shares redeemed the moment a change you care about is queued.</>

  if (data.loading) {
    headline = (
      <>
        Reading
        <br />
        <em>the chain.</em>
      </>
    )
    lede = <>Loading the timelock queue and your guard.</>
  } else if (exit) {
    headline = (
      <>
        Out before
        <br />
        it <em>landed.</em>
      </>
    )
    lede = (
      <>
        <b>
          {amount(exit.assets, position.decimals)} {position.symbol}
        </b>{' '}
        returned to your wallet.{' '}
        {item ? `"${item.title}" was queued on ${position.vaultName}; your guard redeemed your shares before it could take effect.` : 'Your guard redeemed your shares.'}
      </>
    )
  } else if (waiting) {
    headline = (
      <>
        Exit
        <br />
        <em>scheduled.</em>
      </>
    )
    lede = (
      <>
        {item ? `"${item.title}"` : 'A change matching your rules'} was queued on {position.vaultName}. Unless you cancel,
        your guard redeems your shares at <b>{time(plan!.dueAt)} UTC</b>, {describeLead(guard.lead)} it can execute.
        If the change is fine, cancel and stay in.
      </>
    )
  } else if (firing) {
    headline = (
      <>
        Exit
        <br />
        <em>in flight.</em>
      </>
    )
    lede = <>The deadline has passed. Reactive Network's clock fires the exit on its next tick, then it confirms here.</>
  } else if (stayed) {
    headline = (
      <>
        You chose
        <br />
        <em>to stay.</em>
      </>
    )
    lede = (
      <>
        You cancelled the exit for {item ? `"${item.title}"` : 'this change'}. Your shares stay in {position.vaultName}
        {executesAt ? `; the change can execute at ${time(executesAt)} UTC` : ''}. Your guard keeps watching for new changes.
      </>
    )
  } else if (missed) {
    headline = (
      <>
        Queued before
        <br />
        <em>your guard.</em>
      </>
    )
    lede = (
      <>
        "{item!.title}" matches your rules but was queued before your guard was armed, so it cannot trigger an
        exit. Guards react to new changes only. <b>Withdraw from {position.vaultName} yourself</b> if you want out.
      </>
    )
  } else if (inFlight) {
    headline = (
      <>
        Exit
        <br />
        <em>in flight.</em>
      </>
    )
    lede = <>A queued change matches your rules. The exit has been requested and should confirm within seconds.</>
  } else if (guard.armed) {
    headline = (
      <>
        Watching
        <br />
        <em>the queue.</em>
      </>
    )
    lede = (
      <>
        Nothing queued matches your rules.{' '}
        <b>
          {amount(position.assets, position.decimals)} {position.symbol}
        </b>{' '}
        is in {position.vaultName} and guarded.
      </>
    )
  }

  const pending = data.queue.filter(q => q.status === 'pending')

  return (
    <>
      <section className="hero">
        <div className="lead">
          <span className="tag">// Status</span>
          <h1 className="display">{headline}</h1>
          <p className="lede">{lede}</p>
          {data.error && <p className="tag a" style={{ marginTop: 18 }}>[ Read error ] {data.error}</p>}
          {waiting && (
            <>
              <div className="cta">
                <button className="btn fill" onClick={cancelExit} disabled={!canCancel || tx.pending !== undefined}>
                  {tx.pending ? 'Confirm in wallet' : 'Cancel exit, stay in'}
                </button>
                <Link className="btn" to={{ pathname: '/app/activity', search }}>
                  Review
                </Link>
              </div>
              {!canCancel && (
                <p className="tag" style={{ marginTop: 12 }}>
                  {viewed.readOnly ? 'Read-only view: only the depositor can cancel.' : 'Connect the depositor wallet to cancel.'}
                </p>
              )}
            </>
          )}
          {tx.error && <p className="tag a" style={{ marginTop: 12 }}>[ Error ] {tx.error}</p>}
          {tx.done && <p className="tag b" style={{ marginTop: 12 }}>[ Done ] {tx.done}</p>}
          {!guard.armed && !data.loading && (
            <div className="cta">
              <Link className="btn fill" to={{ pathname: '/app/guards', search }}>
                Arm a guard
              </Link>
            </div>
          )}
        </div>
        <div className="stats">
          <div className="stat">
            <span className="tag">[ Change executes in ]</span>
            <span className="num">
              {executesAt && (!item || item.status === 'pending')
                ? now >= executesAt
                  ? 'Ready'
                  : clock(executesAt - now)
                : '--:--'}
            </span>
          </div>
          <div className="stat">
            {warned ? (
              <>
                <span className="tag">[ Your exit in ]</span>
                <span className="num">{waiting ? clock(plan!.dueAt - now) : 'Now'}</span>
              </>
            ) : stayed ? (
              <>
                <span className="tag">[ Exit was due ]</span>
                <span className="num">{plan ? hhmm(plan.dueAt) : '--:--'}</span>
              </>
            ) : margin ? (
              <>
                <span className="tag">[ Out with time to spare ]</span>
                <span className="num">
                  {margin.value}
                  <small>{margin.unit}</small>
                </span>
              </>
            ) : (
              <>
                <span className="tag">[ Exit latency ]</span>
                <span className="num">
                  {latency ? (
                    <>
                      {latency.value}
                      <small>{latency.unit}</small>
                    </>
                  ) : (
                    '--'
                  )}
                </span>
              </>
            )}
          </div>
        </div>
      </section>

      <section className="rail">
        <div className="rail-head">
          <span className="tag">// Timelock window</span>
          <span className="tag">{item ? `Delay ${clock(item.executesAt - item.queuedAt)}` : 'Idle'}</span>
        </div>
        <Rail
          queuedAt={item?.queuedAt}
          executesAt={executesAt}
          exitAt={exit?.at}
          scheduledAt={plan && !exit ? plan.dueAt : undefined}
          cancelled={stayed}
          now={now}
          effect={item?.title}
          inFlight={inFlight}
        />
      </section>

      <div className="cols">
        <section>
          <Cap name="Queue">
            <span className="tag">{guard.timelock ? `Timelock ${short(guard.timelock)}` : `${pending.length} pending`}</span>
          </Cap>
          {pending.length === 0 && <div className="empty">Nothing is queued on this timelock.</div>}
          {pending.map(q => {
            const fired = data.exits.some(e => e.outcome === 'exited' && sameOp(e.operationId, q.operationId))
            const qPlan = data.scheduled.find(s => sameOp(s.operationId, q.operationId))
            return (
              <div className={q.matched && !q.beforeGuard ? 'q' : 'q off'} key={q.key}>
                <strong>{q.title}</strong>
                <span className="num">{now >= q.executesAt ? 'Ready' : clock(q.executesAt - now)}</span>
                <code>{q.call}</code>
                <span className={q.matched && !q.beforeGuard ? 'tag b' : 'tag'}>
                  {fired
                    ? 'Guard fired'
                    : qPlan?.status === 'scheduled'
                      ? `Exit at ${time(qPlan.dueAt)}`
                      : qPlan?.status === 'cancelled'
                        ? 'Exit cancelled'
                        : q.beforeGuard
                          ? 'Before your guard'
                          : q.matched
                            ? 'Matches rules'
                          : 'Not in rules'}
                </span>
              </div>
            )
          })}
        </section>

        <section>
          <Cap name="Proof">
            <span className="tag">{exit ? '3 transactions' : 'No exit yet'}</span>
          </Cap>
          {!exit && <div className="empty">When your guard fires, the three transactions that prove it appear here.</div>}
          {exit && (
            <>
              <div className="tx">
                <span className="n">01</span>
                <span className="what">Change queued</span>
                <TxLink hash={item?.txHash} chain="base" linked={linked} />
                <span className="tag where">Base Sepolia</span>
              </div>
              <div className="tx">
                <span className="n">02</span>
                <span className="what">Rule matched</span>
                <TxLink hash={exit.reactiveTx} chain="lasna" linked={linked} />
                <span className="tag where">Reactive Network</span>
              </div>
              <div className="tx">
                <span className="n">03</span>
                <span className="what">Shares redeemed</span>
                <TxLink hash={exit.txHash} chain="base" linked={linked} />
                <span className="tag where">Base Sepolia</span>
              </div>
            </>
          )}
        </section>

        <section>
          <Cap name="Guard">
            <span className={guard.armed ? 'tag b' : 'tag'}>
              <span className={guard.armed ? 'sq' : 'sq off'} style={{ marginRight: 8 }} />
              {guard.armed ? (guard.synced === false ? 'Syncing' : 'Armed') : 'Not armed'}
            </span>
          </Cap>
          {presets.map(p => {
            const on = guard.armed && ticked.includes(p.id)
            return (
              <div className={on ? 'rule' : 'rule no'} key={p.id}>
                <span className="box">{on ? '[x]' : '[ ]'}</span>
                {p.label}
              </div>
            )
          })}
          <div className={guard.armed && guard.anyCallToVault ? 'rule' : 'rule no'}>
            <span className="box">{guard.armed && guard.anyCallToVault ? '[x]' : '[ ]'}</span>
            Any change to the vault
          </div>
          <div className="kv">
            <span className="tag">Exit timing</span>
            <span>{guard.armed ? describeLead(guard.lead) : '--'}</span>
          </div>
          <div className="kv">
            <span className="tag">Vault</span>
            <span>{position.vaultName}</span>
          </div>
          <div className="kv">
            <span className="tag">Shares approved</span>
            <span>
              {position.shareAllowance === 0n ? 'None' : position.shareAllowance >= position.shares ? 'All' : 'Partial'}
            </span>
          </div>
          <div className="act">
            <Link className="btn fill" to={{ pathname: '/app/guards', search }}>
              {guard.armed ? 'Edit rules' : 'Arm guard'}
            </Link>
            <Link className="btn" to={{ pathname: '/app/activity', search }}>
              Activity
            </Link>
          </div>
        </section>
      </div>
    </>
  )
}
