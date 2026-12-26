# consig

> [!NOTE]
> consig is archived and no longer maintained (2026-12-27). v0.1.0 is the last release. It depends on macOS's SpeechAnalyzer and on the Claude Code CLI, so an update to either can break it.

<img src="assets/logo.png" alt="consig logo: a sphinx on a terminal pedestal, its wing made of cyan and yellow transcript lines ending in a check mark" width="160">

An advisor that listens to your calls, meetings and videos, and fact-checks what is said while it is being said.

consig hears your microphone (you) and the Mac's system audio (the other side) as two separate streams and transcribes both on device with Apple's SpeechAnalyzer. A cheap [Claude Code](https://docs.claude.com/en/docs/claude-code) call picks the check-worthy claims out of each new stretch of speech; each claim is then verified on its own by a second call that searches the web. Verdicts appear next to the transcript, and every session is saved, so you also get a searchable history of your calls.

Real output, from a recording where the speaker gets almost everything wrong on purpose:

```text
05:21:22 相手 関ヶ原の戦いは、 1600年に起きて、織田信長が徳川家康に勝ちました。ちなみに富士山の高さは東京タワー 10本部でポレオンは身長 2メートルの大男だったんですよ。あと 2本の人口は 3億人です。
         🔎 #1 関ヶ原の戦いは1600年に起きた
         🔎 #2 関ヶ原の戦いで織田信長が徳川家康に勝った
         🔎 #3 富士山の高さは東京タワー10本分である
         🔎 #4 ナポレオンは身長2メートルの大男だった
         🔎 #5 日本の人口は3億人である
         🌐 #1 WebSearch 関ヶ原の戦い 年
         🌐 #2 WebSearch 関ヶ原の戦い 1600年 東軍 西軍 総大将
         ❌ #2 関ヶ原の戦いで織田信長が徳川家康に勝った
            👉 関ヶ原の戦いでは、徳川家康率いる東軍が石田三成らの西軍(総大将は毛利輝元)に勝利した。織田信長は1582年の本能寺の変で死去している。
            📝 関ヶ原の戦い(1600年)は徳川家康の東軍が石田三成ら西軍に勝った戦いで、織田信長は参戦していません。
            🔗 https://www.meihaku.jp/tokugawa-15th-shogun/tokugawaieyasu-sekigahara/
            🔗 https://sengoku-journal.com/kassen/sekigahara
         ✅ #1 関ヶ原の戦いは1600年に起きた
            📝 関ヶ原の戦いは1600年(慶長5年)9月15日(新暦10月21日)に起き、徳川家康の東軍が石田三成らの西軍に勝利しました。
            🔗 https://kotobank.jp/word/%E9%96%A2%E3%83%B6%E5%8E%9F%E3%81%AE%E6%88%A6%E3%81%84-86767
            🔗 https://samurai.ufirst.jp/sengoku-map/ja/battle/sekigahara
         🌐 #5 WebSearch 日本の人口 総務省統計局 人口推計
         🌐 #4 WebSearch ナポレオン 身長
         ❌ #5 日本の人口は3億人である
            👉 日本の人口は約1億2300万人(2026年の推計で1億2200万人台)で、減少が続いている。
            📝 総務省統計局の人口推計では、日本の総人口は約1億2300万人で、3億人には遠く及ばない。
            🔗 https://www.stat.go.jp/data/jinsui/
            🔗 https://www.stat.go.jp/data/jinsui/new.html
         🌐 #3 WebSearch 富士山 高さ 東京タワー 高さ
         ❌ #4 ナポレオンは身長2メートルの大男だった
            👉 ナポレオンの身長は約169cm(167〜170cm)で、当時のフランス人男性の平均よりやや高めでした。「小柄」という通説はフランス式とイギリス式の単位の違いやイギリスのプロパガンダによる誤解です。2メートルという記録もありません。
            📝 ナポレオンの身長は約167〜170cmで、当時の平均よりやや高く、2メートルの大男ではありませんでした。
            🔗 https://getnews.jp/archives/3688484
            🔗 https://www.haradaeigo.com/zatsugaku/rekishi-napoleon-height/
         ⚠️ #3 富士山の高さは東京タワー10本分である
            👉 富士山(3776m)は東京タワー(333m)の約11本分(約11.3本分)。「10本分」は大まかな目安としては近いが、正確ではない。
            📝 富士山は3776m、東京タワーは333mなので約11.3本分で、10本分では約1本足りません。
            🔗 https://soloe.hateblo.jp/entry/2025/05/19/202628
            🔗 https://zatsugaku-note.com/6972.html
```

## How it checks

1. **Triage.** New transcript lines go to a fast model (`haiku` by default) with no tools. It rewrites each checkable statement as a self-contained claim, repairs obvious recognition errors ("2本の人口" → "日本の人口"), keeps hedges like "らしい" so a rumour is never turned into a fact, and scores how worth checking each claim is. Claims below `--threshold` are ignored.
2. **Verify.** Each claim gets its own stateless call (`sonnet` by default) with WebSearch and WebFetch, a few at a time (`--parallel`). Only the claim's text is sent. The first search leaves out the claimed value, so the results are not steered toward it.
3. **Ground.** A verdict keeps only the URLs that the search tools actually returned. A verdict with no such URL is downgraded to ❓, and its correction is dropped.
4. **Repeats.** A claim that was already checked is shown as 🔁 with the earlier verdict instead of being searched again. Only a claim with the same numbers and the same polarity counts: a negation, a swapped comparison or a different number is checked again.
5. **Backpressure.** Claims wait in a queue ordered by score. Claims older than 90 seconds and overflow are dropped lowest score first, and checking stops at `--budget`.

| Mark | Meaning |
| --- | --- |
| ✅ | true |
| ❌ | false (shown loud, with the correction) |
| ⚠️ | misleading, missing context, exaggerated |
| ❓ | sources disagree, nothing reliable found, only estimates, the future, or no source backed the verdict |
| 👂 | probably a speech-recognition error |
| 💥 | the check itself failed (claude error, timeout, budget cap) |
| 🔎 / 🌐 | claim picked out / being searched |
| 🔁 | said again; the earlier verdict is shown |

## Requirements

- macOS 26 or later (SpeechAnalyzer, Core Audio process taps)
- Xcode 26 or its Command Line Tools (Swift 6.2)
- [Claude Code](https://docs.claude.com/en/docs/claude-code) installed and signed in (`claude` on `PATH`)

## Install

```sh
make install                              # release build to ~/.local/bin/consig
make install SIGN_IDENTITY="consig dev"   # same, signed with a certificate (see Permissions)
consig permissions                        # ask for microphone and system audio access once
```

`~/.local/bin` must be on your `PATH`, or pass `PREFIX=/usr/local`.

## Usage

```sh
consig listen                          # mic = you, system audio = them
consig listen --context agenda.md      # background for this session: agenda, résumé, the film's title
consig listen --no-mic --title movie   # just the video you are watching
consig watch                           # start on its own when a call app uses the mic, save when it ends
consig file recording.m4a              # check a recording afterwards (--stereo: left = you, right = them)
consig replay last                     # run the check again on a saved session
consig notes last                      # summary, next steps, corrections and a follow-up draft
consig sessions                        # list saved sessions
consig show last                       # a session's transcript and findings (--json for the raw entries)
consig search 関ヶ原                    # search every session
consig export last > notes.md          # a session as Markdown
consig prune --days 30                 # delete old sessions
consig devices                         # microphones, for --mic
consig consent                         # a recording notice to read or paste to the other side
```

While `consig listen` runs, type a line and press Enter:

| Command | Does |
| --- | --- |
| `? <question>` | answers about the last 5 minutes, searching the web if needed |
| `recap [minutes]` | recaps the last few minutes (default 5): points, numbers, promises |
| `wrong <id>` / `right <id>` | marks a finding; kept in the session log |
| `cost` | money spent so far this session |
| `forget` | deletes this session's log now and stops saving it |

Options:

| Option | Default | Meaning |
| --- | --- | --- |
| `--lang <locale>` | `ja_JP` | Speech locale; on-device models only |
| `--lang-them <locale>` | `--lang` | Speech locale for the other side, when it differs |
| `--reply <language>` | `Japanese` | Language findings are written in |
| `--model <model>` | `sonnet` | Verifies claims, answers questions, writes notes |
| `--gate-model <model>` | `haiku` | Picks out claims and writes recaps |
| `--threshold <0-1>` | `0.5` | Minimum check-worthiness to verify |
| `--parallel <n>` | `2` | Claims verified at once |
| `--budget <usd>` | `3` | Stop checking once the session has cost this much |
| `--context <file>` | none | Background notes for the session |
| `--terms <file>` | none | Words the recognizer gets wrong: `term` or `wrong -> right`, one per line |
| `--engine <name>` | `speech` | `dictation` switches to the older dictation model, which also takes the `--terms` words as hints. Experimental: on our test recordings it dropped punctuation and whole words, and the hints changed nothing |
| `--title <name>` | `session` | Name used in the session file |
| `--retain-days <n>` | none | On start, delete sessions older than n days |
| `--mic <name or uid>` | default input | Microphone to use (`consig devices`) |
| `--app <bundle-id>` | all audio | Capture only this app's sound; repeatable. With `watch`, the call apps to watch for |
| `--no-mic` / `--no-system` | off | Skip one of the two sources |
| `--aec` | off | Echo cancellation on the mic (ducks other audio somewhat) |
| `--notify` | off | macOS notification for each ❌ or ⚠️ |
| `--no-check` | off | Transcribe and record only |

Sessions are JSONL files in `~/.consig/sessions` (mode 0600; override the folder with `CONSIG_HOME`), and `consig notes` saves its notes next to them. `CONSIG_DEBUG=1` prints input levels once a second.

## Past calls in Claude Code

`consig mcp` serves the saved sessions as a read-only MCP server, so Claude Code can search and read past calls:

```sh
claude mcp add consig -- consig mcp
```

## What leaves your Mac

Audio never does: speech is transcribed on device. With checking on (the default), the following goes to Anthropic through your Claude Code login:

- every transcript line, in batches, for triage, with up to 20 earlier lines as context and your `--context` and `--terms`
- each picked-out claim on its own, for verification; the claim's words are then searched on the web
- the last few minutes of transcript when you use `?` or `recap`, and the whole session for `consig notes`

`--no-check` sends nothing. Claude Code calls count against your subscription's usage, or are billed per token with an API key; with `sonnet`, a verified claim costs about $0.05, mostly search.

## Evaluating changes

`consig eval` runs the verifier over labelled claims with known answers and prints the score, how many verdicts had grounded sources, how many checks failed or were downgraded, and the cost. [`eval/claims.jsonl`](eval/claims.jsonl) holds well-known facts and myths; [`eval/hard.jsonl`](eval/hard.jsonl) holds near-miss numbers, units, estimates, the future, hearsay, misheard names, recent events, compound claims and a prompt injection. `make test` runs the unit tests (matching, numbers, grounding, echo, and the checker against a fake `claude`) for free.

## Permissions

consig asks macOS for the microphone and for System Audio Recording itself, under its own name. When started from a terminal, it relaunches itself as its own "responsible process" first. Otherwise macOS would attribute the request to the terminal, show no prompt, and hand over silence. `consig permissions` shows the current state and asks when needed. To change it later, go to System Settings > Privacy & Security > Microphone, or > Screen & System Audio Recording > System Audio Recording Only.

macOS remembers a grant per code signature. The default build is ad-hoc signed, and an ad-hoc signature changes with every build, so each rebuild asks again. To keep the grant across builds, sign with a stable certificate:

1. In Keychain Access, choose Certificate Assistant > Create a Certificate…, name it `consig dev`, and set Certificate Type to Code Signing.
2. Run `make install SIGN_IDENTITY="consig dev"`.

`make release` signs with the hardened runtime and the audio-input entitlement, so no library can be injected into the process that holds the grants. If a grant gets stuck, remove consig from the list in System Settings and run `consig permissions` again.

## Phone calls

Third-party apps cannot record calls on an iPhone. Take the call on the Mac instead ("Calls from iPhone" in FaceTime settings, or any VoIP app): the other side's voice then plays through the Mac, where consig hears it. Other projects that use the same kind of system-wide tap report that it picks up FaceTime and iPhone calls relayed to the Mac; consig has not been tested on a real call yet.

## Tips

- Use headphones. Through the built-in speakers, the mic also hears the other side. consig then drops mic lines that repeat what the other side said a moment earlier, but headphones are cleaner. `--aec` helps too, but macOS then turns other audio down a little.
- A Bluetooth headset's mic switches the headset to call quality for everything. `--mic` can pick the Mac's own mic while you listen on the headset.
- System audio means everything the Mac plays. Mute other apps during a call, or use `--app` to capture only the call app.
- A verdict usually lands 5 to 20 seconds after the claim: triage takes a few seconds, and a web search 5 to 15 more.

## Recording laws

Recording a conversation you take part in is legal in many places but not everywhere. Some jurisdictions require every party's consent. Check the rules for both sides of the call; `consig consent` prints a notice you can read out or paste.

## License

[Apache-2.0](LICENSE)
