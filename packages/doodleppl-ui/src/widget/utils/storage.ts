// Values that localStorage refused, because it is full or blocked. The editor keeps
// them for the life of the page.
const unsaved = new Map<string, string>()

/** localStorage for the editor: a failed read or write never throws. */
export const storage = {
  getItem(key: string): string | null {
    const value = unsaved.get(key)
    if (value !== undefined) return value
    try {
      return localStorage.getItem(key)
    } catch {
      return null
    }
  },

  setItem(key: string, value: string): void {
    try {
      localStorage.setItem(key, value)
      unsaved.delete(key)
    } catch (e) {
      if (unsaved.size === 0) {
        console.warn('[DoodlePPL] Changes are not saved: browser storage is full or blocked.', e)
      }
      unsaved.set(key, value)
    }
  },

  removeItem(key: string): void {
    unsaved.delete(key)
    try {
      localStorage.removeItem(key)
    } catch {
      // nothing is stored when storage is blocked
    }
  },
}

// 53-bit string hash (cyrb53): enough to tell documents apart, and synchronous.
const hash = (text: string): string => {
  let a = 0xdeadbeef
  let b = 0x41c6ce57
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    a = Math.imul(a ^ code, 2654435761)
    b = Math.imul(b ^ code, 1597334677)
  }
  a = Math.imul(a ^ (a >>> 16), 2246822507) ^ Math.imul(b ^ (b >>> 13), 3266489909)
  b = Math.imul(b ^ (b >>> 16), 2246822507) ^ Math.imul(a ^ (a >>> 13), 3266489909)
  return (4294967296 * (2097151 & b) + (a >>> 0)).toString(36)
}

/**
 * The storage prefix for a graph opened from `source`: an example name, a URL, or a
 * data: URL. A data: URL is the whole document, so its hash stands in for it, and
 * entries stored under the document itself move to the short prefix.
 */
export function sourcePrefix(kind: 'model' | 'local', source: string): string {
  const named = `db-${kind}-${source.replace(/[^a-zA-Z0-9-_]/g, '')}`
  if (!/^data:/i.test(source)) return named
  const prefix = `db-${kind}-data-${hash(source)}`
  moveEntries(named, prefix)
  return prefix
}

function moveEntries(from: string, to: string): void {
  try {
    if (localStorage.getItem(`${to}-projects`) !== null) return
    for (const key of Object.keys(localStorage)) {
      if (!key.startsWith(`${from}-`)) continue
      const value = localStorage.getItem(key)
      // Removed first: a full storage has no room for both, and the new key is shorter.
      localStorage.removeItem(key)
      if (value !== null) storage.setItem(to + key.slice(from.length), value)
    }
  } catch {
    // storage is blocked, so there is nothing to move
  }
}
