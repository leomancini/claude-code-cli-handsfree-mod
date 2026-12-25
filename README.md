# Claude Code CLI Hands-Free Mod

A mod for Claude Code that adds a fully hands-free voice mode: speak your prompts without touching the keyboard, and hear the replies read aloud.

- **Speak to send.** Talk, then pause. After about 1.2 seconds of silence, what you said is sent as your prompt. Transcription runs on your Mac with the system speech recognizer; nothing is sent to a server.
- **Hear the reply.** Claude is asked to open each answer with one plain sentence, and that first line is what gets spoken. The rest of the answer stays on screen.
- **Talk over it.** The listener cancels the sound of your speakers, so you can interrupt the voice by speaking; what you say becomes your next prompt.

## Requirements

- macOS on Apple silicon or Intel, with Xcode's command line tools (`xcode-select --install`). The listener is a small Swift program the mod builds the first time you turn it on.
- On macOS 26 and later the mod uses the system's newer on-device recognizer (SpeechAnalyzer). On older versions, or with `/handsfree recognizer classic`, it uses the classic one, which needs Dictation turned on: System Settings > Keyboard > Dictation.
- Microphone and Speech Recognition allowed for your terminal app. macOS asks the first time.

## Install

At the prompt of a terminal session:

```
/plugin install handsfree --marketplace leomancini/claude-code-cli-handsfree-mod
```

Answer `y` to add the marketplace, then choose a scope (user scope loads it in every session).

From a shell:

```
claude plugin install handsfree --marketplace leomancini/claude-code-cli-handsfree-mod
```

In the desktop app, where `/plugin` does not run: click + next to the prompt box, then Plugins, Add marketplace with `leomancini/claude-code-cli-handsfree-mod`, then Add plugin.

## Use

Type `/handsfree` to turn it on. It stays on across sessions until you turn it off.

| Typed | What it does |
| --- | --- |
| `/handsfree` | Toggle on and off |
| `/handsfree status` | Show the current settings |
| `/handsfree brief` / `full` | Speak only the first line (default), or the whole reply |
| `/handsfree quiet` / `speak` | Stop or resume reading replies aloud |
| `/handsfree voice <name>` | Use an installed system voice (`say -v ?` lists them) |
| `/handsfree pause <seconds>` | How long a silence ends an utterance |
| `/handsfree recognizer new` / `classic` | Which system speech recognizer transcribes |
| `/handsfree echo on` / `off` | Echo cancellation; off means only "stop" interrupts the voice |

| Spoken | What it does |
| --- | --- |
| "stop" | Cancels the running turn |
| "pause listening" / "resume listening" | Mutes and unmutes the microphone |
| "use voice <name>" | Switches the voice |
| "hands free off" | Leaves the mode |

## Things to know

- The default voice is Zoe (Premium) when it is installed, otherwise the system voice. Premium voices are downloaded in System Settings > Accessibility > Spoken Content.
- While the mode is on, Claude's multiple-choice question dialog is blocked and Claude is told to ask in plain text, so you can answer by voice.
- Permission prompts are not answered by voice. The mode is meant for sessions that do not stop to ask.
- If two sessions have the mode on at once, both hear the microphone.
