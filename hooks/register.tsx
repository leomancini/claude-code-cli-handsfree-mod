import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import type { HandsfreeStatus, HandsfreeView } from '../types'

// Hands-free voice mode. A small Swift helper (helper/listen.swift, built on
// first use) listens on the microphone and transcribes on the device; each
// utterance, ended by a pause, is submitted as a prompt. When the turn ends
// its answer is read aloud with the system voice.

type Engine = EngineInterface

const OFF: HandsfreeView = { status: 'off', heard: '' }
const view = atom({ plugin: 'handsfree', key: 'view' } as const, OFF)

/** The most of one reply that is read aloud; the rest stays on screen. */
const SPOKEN_LIMIT = 2500
const CHUNK = 400

const NOTE_ON =
  'Hands-free voice mode is on. The person is speaking their prompts, which ' +
  'are transcribed by speech recognition, so expect misheard words and ' +
  'missing punctuation and read them charitably. Begin every final answer ' +
  'with exactly one sentence on a line of its own that says the outcome, or ' +
  'the question you need answered: that first line, and nothing else, is ' +
  'spoken aloud to them, so write it in plain words with no markdown, code ' +
  'or paths. After it, answer on screen as you normally would. They cannot ' +
  'type or click right now, so do not use AskUserQuestion: ask in plain ' +
  'text and they will answer by voice.'
const NOTE_OFF =
  'Hands-free voice mode is off again: the person is typing and reading as usual.'

const normalize = (text: string) =>
  text
    .toLowerCase()
    .replace(/[^a-z0-9' ]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()

/** A reply as words worth hearing: no code, markup, tables or addresses. */
export const speakable = (markdown: string): string => {
  const text = markdown
    .replace(/```[\s\S]*?(```|$)/g, ' (There is code on screen.) ')
    .replace(/^\s*\|.*\|\s*$/gm, ' ')
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/https?:\/\/\S+/g, 'a link')
    .replace(/`([^`]*)`/g, '$1')
    .replace(/^\s{0,3}#{1,6}\s+/gm, '')
    .replace(/^\s*[-*+]\s+/gm, '')
    .replace(/^\s*>\s?/gm, '')
    .replace(/(\*\*|__|\*|_|~~)/g, '')
    .replace(/\n{2,}/g, '. ')
    .replace(/\s+/g, ' ')
    .replace(/([.!?:])\s*\.\s/g, '$1 ')
    .trim()

  if (text.length <= SPOKEN_LIMIT) {
    return text
  }

  const head = text.slice(0, SPOKEN_LIMIT)
  const end = Math.max(head.lastIndexOf('. '), head.lastIndexOf('? '))

  return `${head.slice(0, end > 0 ? end + 1 : SPOKEN_LIMIT)} The rest is on screen.`
}

/** Sentences gathered into pieces short enough to cut off promptly. */
const chunks = (text: string): string[] => {
  const pieces: string[] = []
  let piece = ''

  for (const sentence of text.split(/(?<=[.!?])\s+/)) {
    if (piece !== '' && piece.length + sentence.length > CHUNK) {
      pieces.push(piece)
      piece = ''
    }
    piece = piece === '' ? sentence : `${piece} ${sentence}`
  }
  if (piece !== '') {
    pieces.push(piece)
  }

  return pieces
}

const hex = (bytes: ArrayBuffer) =>
  [...new Uint8Array(bytes)].map(b => b.toString(16).padStart(2, '0')).join('')

let isEnabled = false
let isPaused = false
let isQuiet = false
let isFull = false
/** The listener cancels the speakers' sound, so talking over the voice works. */
let hasEchoCancel = true
/** Use SFSpeechRecognizer even where the newer SpeechAnalyzer is there. */
let isClassic = false
/** The reading the person talked over: what they said then is theirs, kept. */
let talkedOver: AbortController | undefined
/** The words of what the voice is reading, or has just read. */
let spoken = new Set<string>()
/** The same words in the order read, to find a run of them in what is heard. */
let spokenList: string[] = []
/** Until when what is heard may still be the voice's own tail. */
let echoUntil = 0
/** An utterance is under way (a partial came, its final has not). */
let isMidUtterance = false
/** The utterance under way began while the voice read, or just after. */
let beganOverVoice = false

/**
 * What the person said of an utterance that began over the voice: the words
 * at its head that are a run of what was being read are the voice's own,
 * let through before echo cancellation caught up, and are taken off. One
 * word alone counts only among the reading's first three.
 */
const stripEcho = (text: string): string => {
  const tokens = text.split(/\s+/).filter(token => normalize(token) !== '')
  const words = tokens.map(normalize)
  let run = 0

  for (let start = 0; start < spokenList.length; start += 1) {
    let length = 0
    while (length < words.length && spokenList[start + length] === words[length]) {
      length += 1
    }
    if (length > run && (length >= 2 || start < 3)) {
      run = length
    }
  }

  return tokens.slice(run).join(' ')
}

/**
 * Whether what was heard is the voice itself coming back through the
 * microphone: echo cancellation lets the first words of a reading through,
 * and they must never be sent as the person's prompt. Heard while the voice
 * reads or just after, with most of its words among those being read.
 */
const isEcho = (words: string): boolean => {
  const isReading = speech !== undefined && !speech.signal.aborted

  if (!isReading && Date.now() >= echoUntil) {
    return false
  }

  const heard = words.split(' ').filter(word => word !== '')
  const known = heard.filter(word => spoken.has(word)).length

  return heard.length > 0 && known / heard.length >= 0.7
}
let voice: string | undefined
let silence = 1.2

let run = 0
let child: Awaited<ReturnType<Engine['process']['open']>>['token'] | undefined
let speech: AbortController | undefined
let speaking = 0
let turnId: string | undefined

const show = async ($: Engine, status: HandsfreeStatus, heard = '') => {
  await update($, view, () => ({ status, heard }))
}

const resting = (): HandsfreeStatus =>
  !isEnabled ? 'off' : isPaused ? 'paused' : 'listening'

const note = async ($: Engine, text: string) => {
  try {
    await $.session.append({
      message: { type: 'user', content: [{ type: 'text', text }] },
    })
  } catch {
    // No conversation to tell yet: the mode still works without the note.
  }
}

/** Reads `text` aloud, cutting off whatever was being read before. */
const say = async ($: Engine, text: string) => {
  if (text === '') {
    return
  }

  speech?.abort()
  const stop = new AbortController()
  if (speaking === 0) {
    spoken = new Set()
    spokenList = []
  }
  for (const word of normalize(text).split(' ')) {
    spoken.add(word)
    spokenList.push(word)
  }
  speech = stop
  speaking += 1
  await show($, 'speaking')

  try {
    for (const piece of chunks(text)) {
      if (stop.signal.aborted) {
        break
      }
      await $.audio.speak(
        piece,
        voice === undefined
          ? { signal: stop.signal }
          : { voice, signal: stop.signal },
      )
    }
  } catch (error) {
    if (!stop.signal.aborted) {
      $.ui.toast(`handsfree could not speak: ${String(error).slice(0, 120)}`)
    }
  } finally {
    speaking -= 1
    if (speech === stop) {
      speech = undefined
    }
    if (speaking === 0) {
      // The recognizer trails the sound: the reading's last words may still
      // arrive for a moment.
      echoUntil = Date.now() + 3000
      if (talkedOver !== stop && !hasEchoCancel) {
        // Without echo cancellation the microphone heard the voice itself:
        // let the room go quiet, then drop it. (With it nothing is dropped,
        // or a quick answer would lose its first words: what little of the
        // voice gets through is taken off the words instead.)
        await $.clock.sleep(300).catch(() => {})
        if (child !== undefined) {
          isMidUtterance = false
          await $.process.send({ token: child, text: 'reset\n' }).catch(() => {})
        }
      }
      if (speaking === 0) {
        await show($, resting())
      }
    }
  }
}

/** Builds the listener from its source once per version of that source. */
const build = async ($: Engine): Promise<string> => {
  const source = `${$.plugin.root}/helper/listen.swift`
  const plist = `${$.plugin.root}/helper/Info.plist`
  const text = await $.fs.read(source)
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(text),
  )
  const { CLAUDE_PLUGIN_DATA: data } = await $.process.hookEnv()
  const binary = `${data}/listen-${hex(digest).slice(0, 12)}`

  if (await $.fs.exists(binary)) {
    return binary
  }

  await show($, 'starting', 'building the listener (once)')
  const compile = (flags: readonly string[]) =>
    $.process.run(
      [
        '/usr/bin/swiftc',
        '-O',
        '-swift-version',
        '5',
        ...flags,
        source,
        '-o',
        binary,
        '-Xlinker',
        '-sectcreate',
        '-Xlinker',
        '__TEXT',
        '-Xlinker',
        '__info_plist',
        '-Xlinker',
        plist,
      ],
      { timeoutMs: 300_000 },
    )

  // With the system's newer recognizer where this Mac's SDK has it (macOS
  // 26), else with the classic one alone.
  let built = await compile(['-D', 'ANALYZER'])
  if (built.exitCode !== 0) {
    built = await compile([])
  }

  if (built.exitCode !== 0) {
    throw new Error(
      `the listener did not build (it needs Xcode's command line tools): ${built.stderr.slice(-300)}`,
    )
  }

  return binary
}

/** What is spoken of a reply: its first line, which the model writes for the ear. */
export const brief = (answer: string): string => {
  const line = answer.split('\n').find(one => speakable(one) !== '') ?? ''
  const plain = speakable(line)

  if (plain.length <= 300) {
    return plain
  }

  return (plain.split(/(?<=[.!?])\s+/)[0] ?? plain).slice(0, 300)
}

const speakAnswer = async ($: Engine, answer: string, forTurn: string) => {
  const text = isFull ? speakable(answer) : brief(answer)

  // A turn that began while the summary was made has the floor.
  if (isEnabled && !isQuiet && (turnId === undefined || turnId === forTurn)) {
    await say($, text)
  }
}

/**
 * The installed system voice a spoken or typed name means: every word of the
 * name in the voice's own, the premium one first where several fit.
 */
const findVoice = async ($: Engine, wanted: string): Promise<string | undefined> => {
  const listed = await $.process.run(['/usr/bin/say', '-v', '?'])
  const want = normalize(wanted).split(' ')
  const rank = (name: string) =>
    /premium/i.test(name) ? 0 : /enhanced/i.test(name) ? 1 : 2
  const names = listed.stdout
    .split('\n')
    .map(line => /^(.*?)\s+[a-z]{2}_[A-Za-z0-9]+\s+#/.exec(line)?.[1]?.trim() ?? '')
    .filter(name => {
      const words = normalize(name).split(' ')
      return name !== '' && want.every(word => words.includes(word))
    })
    .sort((a, b) => rank(a) - rank(b))

  return names[0]
}

/** The voice used until another is chosen; the system's own where it is not installed. */
const PREFERRED_VOICE = 'Zoe (Premium)'

const defaultVoice = ($: Engine) =>
  findVoice($, PREFERRED_VOICE).catch(() => undefined)

const useVoice = async ($: Engine, wanted: string): Promise<string> => {
  if (wanted === '' || normalize(wanted) === 'default') {
    voice = await defaultVoice($)
    await $.store.set('voice', '')
    void say($, 'This is the default voice.')
    return `Voice: ${voice ?? 'the system default'}.`
  }

  const found = await findVoice($, wanted)
  if (found === undefined) {
    void say($, `I found no voice called ${wanted}.`)
    return `No installed voice matches "${wanted}". "say -v ?" lists them.`
  }

  voice = found
  await $.store.set('voice', found)
  void say($, 'This is the voice you will hear.')
  return `Voice: ${found}.`
}

const abortTurn = async ($: Engine) => {
  if (turnId === undefined) {
    return
  }
  await $.turn.abort({ turnId }).catch(() => {})
}

const disable = async ($: Engine, isSpoken: boolean) => {
  isEnabled = false
  isPaused = false
  await $.store.set('enabled', false)
  run += 1
  speech?.abort()
  if (child !== undefined) {
    await $.process.close({ token: child }).catch(() => {})
    child = undefined
  }
  await show($, 'off')
  await note($, NOTE_OFF)
  if (isSpoken) {
    void say($, 'Hands-free off.')
  }
}

/** One utterance, ended by a pause. */
const hear = async ($: Engine, raw: string) => {
  const text = beganOverVoice ? stripEcho(raw) : raw
  const words = normalize(text)

  isMidUtterance = false
  beganOverVoice = false

  if (words === '') {
    return
  }

  if (speech !== undefined && !speech.signal.aborted) {
    const isStop = /\b(stop|quiet|be quiet|shut up|enough|skip)$/.test(words)

    if (!isStop && isEcho(words)) {
      return
    }

    if (!hasEchoCancel) {
      // Without echo cancellation what is heard while the voice reads is
      // mostly the voice itself: only a word to stop it counts.
      if (isStop) {
        speech.abort()
      }
      return
    }

    // With it, anything heard is the person talking over the voice.
    talkedOver = speech
    speech.abort()
    if (isStop) {
      return
    }
  }

  if (isEcho(words)) {
    return
  }

  if (isPaused) {
    if (/^((resume|start) listening|wake up)$/.test(words)) {
      isPaused = false
      void say($, 'Listening.')
    }
    return
  }

  if (/^((pause|stop) listening|go to sleep)$/.test(words)) {
    isPaused = true
    void say($, 'Paused. Say resume listening when you want me back.')
    return
  }

  if (
    /^(turn off )?(the )?(hands ?free|voice mode)( mode)? off$/.test(words) ||
    /^(turn off|quit|exit|end|leave|disable|close) (the )?(hands ?free|voice mode)( mode)?$/.test(words)
  ) {
    await disable($, true)
    return
  }

  const named = /^(?:use|change|switch|set)(?: the)? voice(?: to)? (.+)$/.exec(words)
  if (named?.[1] !== undefined) {
    await useVoice($, named[1])
    return
  }

  if (/^(stop|cancel|cancel that|never mind|nevermind|abort)$/.test(words)) {
    if (turnId !== undefined) {
      await abortTurn($)
      void say($, 'Stopped.')
    }
    return
  }

  await show($, 'listening', text)
  try {
    await $.prompt.submit({ text, asUser: true })
  } catch (error) {
    $.ui.toast(`handsfree could not send that: ${String(error).slice(0, 120)}`)
  }
}

const onLine = async ($: Engine, line: string) => {
  let event: { t?: string; text?: string; message?: string }
  try {
    event = JSON.parse(line)
  } catch {
    return
  }

  if (event.t === 'ready') {
    await show($, resting())
  } else if (event.t === 'partial' && typeof event.text === 'string') {
    if (!isMidUtterance) {
      isMidUtterance = true
      beganOverVoice =
        (speech !== undefined && !speech.signal.aborted) || Date.now() < echoUntil
    }
    if (speech !== undefined && !speech.signal.aborted) {
      const words = normalize(stripEcho(event.text))
      const isStop = /\b(stop|be quiet|shut up)$/.test(words)

      if (isStop) {
        speech.abort()
      } else if (
        hasEchoCancel &&
        !isPaused &&
        words.split(' ').length >= 2 &&
        !isEcho(normalize(event.text))
      ) {
        // Two words over the voice: the person has the floor. Their
        // utterance goes on and is sent when they pause.
        talkedOver = speech
        speech.abort()
        await show($, 'listening', event.text)
      }
    } else if (!isPaused) {
      await show($, 'listening', event.text)
    }
  } else if (event.t === 'final' && typeof event.text === 'string') {
    await hear($, event.text)
  } else if (event.t === 'note') {
    $.ui.toast(`handsfree: ${event.message ?? ''}`)
  } else if (event.t === 'error') {
    await show($, 'error', event.message ?? 'the listener failed')
    $.ui.toast(`handsfree: ${event.message ?? 'the listener failed'}`)
  }
}

/** Starts the listener and reads it until it ends or the mode is left. */
const listen = async ($: Engine) => {
  if (child !== undefined) {
    return
  }

  run += 1
  const mine = run
  await show($, 'starting')

  try {
    const binary = await build($)
    if (mine !== run) {
      return
    }
    const { token } = await $.process.open({
      argv: [
        binary,
        '--silence',
        String(silence),
        ...(hasEchoCancel ? ['--echo-cancel'] : []),
        ...(isClassic ? ['--classic'] : []),
      ],
    })
    if (mine !== run) {
      await $.process.close({ token }).catch(() => {})
      return
    }
    child = token

    let pending = ''
    let hasFailed = false
    for (;;) {
      const piece = await $.process.read({ token })
      if ('exit' in piece) {
        break
      }
      if (piece.stream !== 'stdout' || !('text' in piece)) {
        continue
      }
      pending += piece.text
      const lines = pending.split('\n')
      pending = lines.pop() ?? ''
      for (const line of lines) {
        hasFailed ||= line.includes('"error"')
        await onLine($, line)
      }
    }

    if (child === token) {
      child = undefined
    }
    if (mine === run && isEnabled && !hasFailed) {
      await show($, 'error', 'the listener stopped; /handsfree on starts it again')
    }
  } catch (error) {
    if (mine === run && isEnabled) {
      child = undefined
      await show($, 'error', String(error).slice(0, 200))
      $.ui.toast(`handsfree: ${String(error).slice(0, 200)}`)
    }
  }
}

const enable = async ($: Engine, isSpoken: boolean) => {
  isEnabled = true
  isPaused = false
  await $.store.set('enabled', true)
  void listen($)
  await note($, NOTE_ON)
  if (isSpoken) {
    void say($, 'Hands-free on. I am listening.')
  }
}

const restart = async ($: Engine) => {
  if (!isEnabled) {
    return
  }
  run += 1
  if (child !== undefined) {
    await $.process.close({ token: child }).catch(() => {})
    child = undefined
  }
  void listen($)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    await $.command.register({
      name: 'handsfree',
      description:
        'Hands-free voice mode: speak prompts, hear replies. on | off | status | brief | full | echo on/off | recognizer new/classic | quiet | speak | voice <name> | pause <seconds>',
      argumentHint: '[on|off|status|brief|full|echo on/off|recognizer new/classic|quiet|speak|voice <name>|pause <seconds>]',
    })

    isQuiet = (await $.store.get('quiet')) === true
    isFull = (await $.store.get('full')) === true
    hasEchoCancel = (await $.store.get('echo')) !== false
    isClassic = (await $.store.get('classic')) === true
    const storedVoice = await $.store.get('voice')
    voice =
      typeof storedVoice === 'string' && storedVoice !== ''
        ? storedVoice
        : await defaultVoice($)
    const storedSilence = Number(await $.store.get('silence'))
    silence = storedSilence >= 0.3 && storedSilence <= 10 ? storedSilence : 1.2

    if ((await $.store.get('enabled')) === true) {
      isEnabled = true
      void listen($)
      void note($, NOTE_ON)
    } else {
      await show($, 'off')
    }

    return next(e)
  })

  on('command.run', { command: 'handsfree' }, async ($, e) => {
    const [word = '', ...rest] = e.args.trim().split(/\s+/)
    const value = rest.join(' ')

    switch (word.toLowerCase()) {
      case '':
        if (isEnabled) {
          await disable($, false)
          return { text: 'Hands-free voice mode is off.' }
        }
        await enable($, true)
        return { text: 'Hands-free voice mode is on: speak, and pause to send.' }
      case 'on':
        await enable($, true)
        return { text: 'Hands-free voice mode is on: speak, and pause to send.' }
      case 'off':
        await disable($, false)
        return { text: 'Hands-free voice mode is off.' }
      case 'quiet':
        isQuiet = true
        await $.store.set('quiet', true)
        speech?.abort()
        return { text: 'Replies are no longer read aloud. /handsfree speak brings the voice back.' }
      case 'speak':
        isQuiet = false
        await $.store.set('quiet', false)
        return { text: 'Replies are read aloud.' }
      case 'echo': {
        hasEchoCancel = !/^(off|no|false|0)\b/i.test(value)
        await $.store.set('echo', hasEchoCancel)
        await restart($)
        return {
          text: hasEchoCancel
            ? 'Echo cancellation is on: talk over the voice to interrupt it.'
            : 'Echo cancellation is off: only "stop" interrupts the voice.',
        }
      }
      case 'recognizer': {
        isClassic = /^classic\b/i.test(value)
        await $.store.set('classic', isClassic)
        await restart($)
        return {
          text: isClassic
            ? "Using the classic recognizer (it needs Dictation turned on)."
            : "Using the system's newer recognizer where this Mac has it (macOS 26 and later).",
        }
      }
      case 'full':
        isFull = true
        await $.store.set('full', true)
        return { text: 'Whole replies are read aloud. /handsfree brief goes back to a few words.' }
      case 'brief':
        isFull = false
        await $.store.set('full', false)
        return { text: 'Only the first line of each reply is spoken.' }
      case 'voice':
        return { text: await useVoice($, value) }
      case 'pause': {
        const seconds = Number(value)
        if (!(seconds >= 0.3 && seconds <= 10)) {
          return { text: 'Give the pause that ends an utterance in seconds, 0.3 to 10: /handsfree pause 1.5' }
        }
        silence = seconds
        await $.store.set('silence', seconds)
        await restart($)
        return { text: `An utterance now ends after ${seconds}s of silence.` }
      }
      case 'status': {
        const now = await read($, view)
        return {
          text:
            `Hands-free is ${now.status}${now.status === 'error' ? ` (${now.heard})` : ''}. ` +
            `Replies are ${isQuiet ? 'not read aloud' : isFull ? 'read aloud whole' : 'spoken as their first line only'}, voice ${voice ?? 'default'}, ` +
            `utterances end after ${silence}s of silence.\n` +
            'By voice: talk over the voice to interrupt it, "stop" cancels the running turn, "pause listening" and ' +
            '"resume listening" mute and unmute it, "use voice <name>" changes the voice, "hands free off" leaves the mode.',
        }
      }
      default:
        return {
          text: 'Usage: /handsfree [on|off|status|brief|full|echo on/off|recognizer new/classic|quiet|speak|voice <name>|pause <seconds>]',
        }
    }
  })

  on('turn.start', ($, e, next) => {
    if (e.agentId === undefined) {
      turnId = e.turnId
      // A new turn has the floor: stop reading the last one.
      speech?.abort()
    }

    return next(e)
  })

  on('turn.complete', ($, e, next) => {
    if (e.agentId === undefined) {
      if (turnId === e.turnId) {
        turnId = undefined
      }
      if (isEnabled && !isQuiet) {
        if (e.reason === 'answer') {
          void speakAnswer($, e.answer, e.turnId)
        } else if (e.reason === 'error') {
          void say($, 'That turn ended with an error. The details are on screen.')
        } else if (e.reason === 'refusal') {
          void say($, 'I could not help with that one.')
        }
      }
    }

    return next(e)
  })

  // Nobody is at the keyboard to pick an option: have the model ask in words.
  on('tool.call', { tool: 'AskUserQuestion' }, ($, e, next) =>
    isEnabled
      ? {
          deny:
            'The person is in hands-free voice mode and cannot pick from a dialog. ' +
            'Ask the question in plain text as your final answer (it is read aloud to them) ' +
            'and they will reply by voice.',
        }
      : next(e),
  )

  on('session.state', ($, e, next) => {
    if (isEnabled && !isQuiet && e.status === 'waiting' && speaking === 0) {
      void say($, `Claude is waiting for you on screen: ${e.waitingFor ?? 'input needed'}.`)
    }

    return next(e)
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    const now = await read($, view)

    if (now.status === 'off' || e.props.hasSurvey) {
      return next(e)
    }

    const { Box, Text } = $.ui.resolve(e)
    const room = Math.max(10, e.props.bodyColumns - 28)
    const heard = now.heard.length > room ? `…${now.heard.slice(-(room - 1))}` : now.heard
    const label: Record<HandsfreeStatus, string> = {
      off: '',
      starting: 'starting…',
      listening: 'listening',
      speaking: 'speaking (talk to interrupt)',
      paused: 'paused (say "resume listening")',
      error: 'not listening',
    }

    return (
      <Box gap="sm">
        <Text bold>● hands-free</Text>
        <Text dimColor>{label[now.status]}</Text>
        {heard !== '' && now.status !== 'speaking' && <Text>{heard}</Text>}
      </Box>
    )
  })
}
