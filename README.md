# consigliere

An advisor that listens to your calls, meetings and videos, and fact-checks what is said while it is being said.

consigliere hears your microphone (you) and the Mac's system audio (the other side) as two separate streams and transcribes both on device with Apple's SpeechAnalyzer. A cheap [Claude Code](https://docs.claude.com/en/docs/claude-code) call picks the check-worthy claims out of each new stretch of speech; each claim is then verified on its own by a second call that searches the web. Verdicts appear next to the transcript, and every session is saved, so you also get a searchable history of your calls.

```text
03:30:36 相手 関ヶ原の戦いは 1600年に起きて、織田信長が徳川家康に勝ちました。あと 2本の人口は約。 3億人なんですよ。
         #1 ⋯ 関ヶ原の戦いは1600年に起きた。
         #2 ⋯ 関ヶ原の戦いで織田信長が徳川家康に勝った。
         #3 ⋯ 日本の人口は約3億人である。
         #1 ✓ 関ヶ原の戦いは1600年に起きた。
            https://ja.wikipedia.org/wiki/関ヶ原の戦い
         #2 ✗ 関ヶ原の戦いで織田信長が徳川家康に勝った。
            → 勝ったのは徳川家康(東軍)で、相手は石田三成らの西軍。織田信長は1582年に死去している。
            https://www.archives.go.jp/exhibition/digital/ieyasu/contents3_01/
         #3 ✗ 日本の人口は約3億人である。
            → 日本の人口は約1億2300万人。
            https://www.stat.go.jp/data/jinsui/pdf/202605.pdf
```

## How it checks

1. **Triage.** New transcript lines go to a fast model (`haiku` by default) with no tools. It rewrites each checkable statement as a self-contained claim, repairs obvious recognition errors ("2本の人口" → "日本の人口"), and scores how worth checking it is. Claims below `--threshold` are ignored.
2. **Verify.** Each claim gets its own stateless call (`sonnet` by default) with WebSearch and WebFetch, a few at a time (`--parallel`). Nothing but the claim's text is sent, and no session grows over a long call.
3. **Ground.** A verdict only keeps the URLs that the search tools actually returned. A ✓, ✗ or △ with no such URL is downgraded to ?.
4. **Repeat detection.** A claim that was already checked is shown as `↺ #n` with the earlier verdict instead of being searched again.
5. **Backpressure.** Claims wait in a queue ordered by score. Claims older than 90 seconds and overflow are dropped lowest score first, and checking stops at `--budget`.

| Mark | Meaning |
| --- | --- |
| ✓ | true |
| ✗ | false (shown loud, with the correction) |
| △ | misleading, missing context, exaggerated |
| ? | sources disagree, nothing reliable found, or no source backed the verdict |
| 👂 | probably a speech-recognition error |

## Requirements

- macOS 26 or later (SpeechAnalyzer, Core Audio process taps)
- Xcode 26 or its Command Line Tools (Swift 6.2)
- [Claude Code](https://docs.claude.com/en/docs/claude-code) installed and signed in (`claude` on `PATH`)

## Install

```sh
make install                                  # release build to ~/.local/bin/consig
make install SIGN_IDENTITY="consigliere dev"  # same, signed with a certificate (see Permissions)
consig permissions                            # ask for microphone and system audio access once
```

## Usage

```sh
consig listen                          # mic = you, system audio = them
consig listen --context agenda.md      # background for this session: agenda, résumé, the film's title
consig listen --no-mic --title movie   # just the video you are watching
consig file recording.m4a              # check a recording afterwards
consig replay last                     # run the check again on a saved session
consig sessions                        # list saved sessions
consig show last                       # replay a session's transcript and findings
consig search 関ヶ原                    # search every session
consig export last > notes.md          # a session as Markdown
consig prune --days 30                 # delete old sessions
consig consent                         # a recording notice to read or paste to the other side
```

While `consig listen` runs, type a line and press Enter:

| Command | Does |
| --- | --- |
| `? <question>` | answers about the last 5 minutes, searching the web if needed |
| `recap [minutes]` | recaps the last few minutes (default 5): points, numbers, promises |
| `wrong <id>` / `right <id>` | marks a finding; kept in the session log |
| `cost` | money spent so far this session |

Options:

| Option | Default | Meaning |
| --- | --- | --- |
| `--lang <locale>` | `ja_JP` | Speech locale; on-device models only |
| `--reply <language>` | `Japanese` | Language findings are written in |
| `--model <model>` | `sonnet` | Verifies claims and answers questions |
| `--gate-model <model>` | `haiku` | Picks out claims |
| `--threshold <0-1>` | `0.5` | Minimum check-worthiness to verify |
| `--parallel <n>` | `2` | Claims verified at once |
| `--budget <usd>` | `3` | Stop checking once the session has cost this much |
| `--context <file>` | none | Background notes for the session |
| `--title <name>` | `session` | Name used in the session file |
| `--retain-days <n>` | none | On start, delete sessions older than n days |
| `--no-mic` / `--no-system` | off | Skip one of the two sources |
| `--aec` | off | Echo cancellation on the mic (ducks other audio somewhat) |
| `--no-check` | off | Transcribe and record only |

Sessions are JSONL files in `~/.consigliere/sessions` (mode 0600; override the folder with `CONSIGLIERE_HOME`). `CONSIG_DEBUG=1` prints input levels once a second.

## Evaluating changes

`consig eval` runs the verifier over [`eval/claims.jsonl`](eval/claims.jsonl), labelled claims with known answers, and prints the score, how many verdicts had grounded sources, and the cost. Run it after changing a model or a prompt.

## Permissions

consig asks macOS for the microphone and for System Audio Recording itself, under its own name. When started from a terminal, it relaunches itself as its own "responsible process" first. Otherwise macOS would attribute the request to the terminal, show no prompt, and hand over silence. `consig permissions` shows the current state and asks when needed. To change it later, go to System Settings > Privacy & Security > Microphone, or > Screen & System Audio Recording > System Audio Recording Only.

macOS remembers a grant per code signature. The default build is ad-hoc signed, and an ad-hoc signature changes with every build, so each rebuild asks again. To keep the grant across builds, sign with a stable certificate:

1. In Keychain Access, choose Certificate Assistant > Create a Certificate…, name it `consigliere dev`, and set Certificate Type to Code Signing.
2. Run `make install SIGN_IDENTITY="consigliere dev"`.

Do not add the hardened runtime (`codesign --options runtime`): without matching entitlements, macOS then denies audio silently. If a grant gets stuck, remove consig from the list in System Settings and run `consig permissions` again.

## Phone calls

Third-party apps cannot record calls on an iPhone. Take the call on the Mac instead ("Calls from iPhone" in FaceTime settings, or any VoIP app): the other side's voice then plays through the Mac, where consig hears it.

## Tips

- Use headphones. Through speakers, the mic also hears the other side, and their words show up a second time, labelled as you. consig warns when the output is the built-in speakers. `--aec` helps, but macOS then turns other audio down a little.
- System audio means everything the Mac plays. Mute other apps during a call, or their sound ends up in the transcript.
- A verdict usually lands 5 to 20 seconds after the claim: triage takes a few seconds, and a web search 5 to 15 more.
- Expect about $0.05 per verified claim with `sonnet`, mostly search. `--budget` caps a session.

## Recording laws

Recording a conversation you take part in is legal in many places but not everywhere. Some jurisdictions require every party's consent. Check the rules for both sides of the call; `consig consent` prints a notice you can read out or paste.

## License

[Apache-2.0](LICENSE)
