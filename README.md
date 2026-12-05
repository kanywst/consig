# consigliere

An advisor that listens to your calls, meetings and videos, and fact-checks what is said while it is being said.

consigliere captures your microphone (you) and the Mac's system audio (the other side) as two separate streams, transcribes both on device with Apple's SpeechAnalyzer, and feeds the transcript in small batches to a long-running headless [Claude Code](https://docs.claude.com/en/docs/claude-code) session. Claude picks out the claims worth checking, looks them up with web search, and answers with short verdicts next to the transcript. Every session is saved, so you also get a searchable call history.

```text
03:13:51 相手 関ヶ原の戦いは 1600年に起きて、織田信長が徳川家康に勝ちました。ちなみに東京タワーの高さは 333メートルです。
         ✗ 関ヶ原の戦いで織田信長が家康に勝った — 関ヶ原(1600年)は徳川家康(東軍)が石田三成ら(西軍)に勝った戦い。織田信長は1582年の本能寺の変で死亡済み。
         ✓ 東京タワーの高さ 333メートル — 正しい(333m)。
         → 「信長ではなく石田三成率いる西軍では?」と聞き返す。
```

## Requirements

- macOS 26 or later (SpeechAnalyzer, Core Audio process taps)
- Xcode 26 or the Command Line Tools for it (Swift 6.2)
- [Claude Code](https://docs.claude.com/en/docs/claude-code) installed and signed in (`claude` on `PATH`)

## Install

```sh
make install          # builds a release binary and copies it to ~/.local/bin/consig
```

## Usage

```sh
consig listen                          # mic = you, system audio = them
consig listen --context agenda.md      # give Claude background for this session
consig listen --no-mic --title movie   # just the video you are watching
consig file recording.m4a              # check a recorded call afterwards
consig sessions                        # list saved sessions
consig show last                       # replay a session's transcript and verdicts
```

Options:

| Option | Default | Meaning |
| --- | --- | --- |
| `--lang <locale>` | `ja_JP` | Speech locale. `consig` uses on-device models only. |
| `--reply <language>` | `Japanese` | Language Claude writes verdicts in |
| `--model <model>` | `sonnet` | Claude model for the session |
| `--context <file>` | none | Background notes: agenda, résumé, the film's title |
| `--batch <seconds>` | `6` | How long to collect lines before asking Claude |
| `--title <name>` | `session` | Name used in the session file |
| `--no-mic` / `--no-system` | off | Skip one of the two sources |
| `--aec` | off | Voice processing (echo cancellation) on the mic |
| `--no-advice` | off | Transcribe and record only |

Sessions are JSONL files in `~/.consigliere/sessions` (override with `CONSIGLIERE_HOME`). `CONSIG_DEBUG=1` prints input levels once a second.

## Permissions

macOS asks for two permissions the first time, and grants them to the app you run `consig` from (Terminal, Ghostty, iTerm, ...):

- Microphone
- System Audio Recording: System Settings > Privacy & Security > Screen & System Audio Recording > System Audio Recording Only

Without the second one, macOS does not fail; it delivers silence. `consig` warns after 10 seconds of perfect silence.

## Phone calls

Third-party apps cannot record calls on an iPhone. Take the call on the Mac instead ("Calls from iPhone" in FaceTime settings, or any VoIP app): the other side's voice then goes through the Mac's audio output, where `consig` hears it.

## Tips

- Use headphones. With speakers, the mic also hears the other side and their words show up twice, labeled as you. `--aec` helps but is not perfect.
- The transcript goes to Claude in batches, so verdicts lag the speech by the batch window plus Claude's research time (a few seconds without web search, 10 to 30 seconds with it).

## Recording laws

Recording a conversation you are part of is legal in many places but not everywhere: some jurisdictions require every party's consent. Check the rules where you and the other side are.

## License

[Apache-2.0](LICENSE)
