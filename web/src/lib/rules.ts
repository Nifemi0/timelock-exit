import { toFunctionSelector, type Hex } from 'viem'

export type RuleId = 'fee' | 'upgrade' | 'owner'

/** ExitGuard's lead value for "exit the moment a match is queued". */
export const INSTANT = 4_294_967_295

export interface LeadOption {
  seconds: number
  label: string
  hint: string
}

/**
 * When to exit. A lead at least as long as a change's delay exits at once. Leads under
 * about 7.5 minutes force Reactive's 10-second clock near the deadline, which is costly,
 * so the shortest warn option is 8 minutes (paired with the demo's 10-minute changes).
 */
export const leadOptions: LeadOption[] = [
  { seconds: 480, label: 'Warn me, exit 8 min before', hint: 'demo: changes queued with a 10 min delay' },
  { seconds: 3_600, label: 'Warn me, exit 1 hour before', hint: 'typical for 24-48 h timelocks' },
  { seconds: 21_600, label: 'Warn me, exit 6 hours before', hint: 'more margin, more ticks' },
  { seconds: INSTANT, label: 'Exit immediately', hint: 'no warning, no chance to cancel' },
]

export function describeLead(seconds: number): string {
  if (seconds >= INSTANT) return 'immediately'
  if (seconds < 3_600) return `${Math.round(seconds / 60)} min before`
  return `${Math.round(seconds / 3_600)} h before`
}

export interface RulePreset {
  id: RuleId
  label: string
  hint: string
  signatures: string[]
}

/** Named kinds of change. Each expands to function selectors watched on any target. */
export const presets: RulePreset[] = [
  {
    id: 'fee',
    label: 'Fee change',
    hint: 'setExitFee',
    signatures: ['setExitFee(uint256)'],
  },
  {
    id: 'upgrade',
    label: 'Contract upgrade',
    hint: 'upgradeTo, upgradeToAndCall, upgradeAndCall',
    signatures: ['upgradeTo(address)', 'upgradeToAndCall(address,bytes)', 'upgradeAndCall(address,address,bytes)'],
  },
  {
    id: 'owner',
    label: 'New owner',
    hint: 'transferOwnership, grantRole',
    signatures: ['transferOwnership(address)', 'grantRole(bytes32,address)'],
  },
]

/** ExitGuard accepts at most this many selectors per guard. */
export const MAX_SELECTORS = 8

const selectorsOf = (preset: RulePreset): Hex[] => preset.signatures.map(s => toFunctionSelector(`function ${s}`))

export function selectorsFor(ids: RuleId[]): Hex[] {
  return presets.filter(p => ids.includes(p.id)).flatMap(selectorsOf)
}

/** Which presets are fully covered by a guard's selector list. */
export function presetsIn(selectors: readonly Hex[]): RuleId[] {
  const have = new Set(selectors.map(s => s.toLowerCase()))
  return presets.filter(p => selectorsOf(p).every(s => have.has(s.toLowerCase()))).map(p => p.id)
}
