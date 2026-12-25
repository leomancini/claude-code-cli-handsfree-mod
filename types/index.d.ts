/**
 * What the mod is doing: `off`, `starting` (building or launching its
 * listener), `listening`, `speaking` a reply, `paused` by voice, or `error`.
 */
export type HandsfreeStatus =
  | 'off'
  | 'starting'
  | 'listening'
  | 'speaking'
  | 'paused'
  | 'error'

export type HandsfreeView = {
  status: HandsfreeStatus
  /** The words heard so far of the utterance in progress, or a note. */
  heard: string
}

declare module 'claude-code' {
  interface PluginState {
    handsfree: { view: HandsfreeView }
  }
}
