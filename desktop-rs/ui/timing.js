// Read-along: finds the sentence being spoken at a given time. Entries come from timing.json, sorted by start.

/** Index of the entry playing at `ms`, or -1 before the first one. */
export function entryAt(entries, ms) {
  let lo = 0, hi = entries.length - 1, found = -1
  while (lo <= hi) {
    const mid = (lo + hi) >> 1
    if (entries[mid].s <= ms) { found = mid; lo = mid + 1 } else hi = mid - 1
  }
  return found
}
