# Changelog

## 0.5.4 - 2027-01-02

Friday now uses your words instead of the maintainer's, takes the "um"s out
before the text lands, and finally has a Settings window. Underneath, your
recordings no longer touch the disk, and pasting and long recordings both got
steadier.

- **Your vocabulary, not ours.** Until now Friday turned "cloud" into "Claude"
  and "codec" into "Codex" for everyone, with no way to stop it. Those
  rewrites are gone. In Settings > Vocabulary, add the names you actually say,
  plus the ways Friday tends to mishear them: Friday listens for each name and
  corrects the mishearings. A built-in list of AI and developer terms
  (DeepSeek, Cursor, Kimi, 通义千问 and more) is on by default and has an
  off switch. Everything lives in a plain `vocabulary.json` you can also edit
  by hand.
- **Fewer "um"s.** 嗯, 啊, 呃, 额 and English "uh", "um", "erm" are cleaned out
  at the start, middle or end of a sentence, while real words survive: 额度 and
  名额 stay put, and a reply that is just "嗯" or "对啊" is left as it is. On the
  maintainer's 103 test recordings it changed nothing it should have kept. One
  switch in Settings turns it off.
- **A real Settings window.** Press ⌘, to choose your push-to-talk key,
  microphone, dictation language, where the recording bubble appears and how
  much cleanup you want. Model downloads show their actual progress and can
  be cancelled.
- **Your voice stays in memory.** Each recording used to be written to a
  temporary file before transcription. Now it goes from the microphone to
  text without touching the disk. Pick a specific microphone in Settings;
  unplug it and Friday falls back to the system default.
- **Second thoughts are free.** Press Esc to cancel while recording or while
  Friday is transcribing. A tap shorter than a quarter second, or a recording
  with no sound at all (a muted microphone, say), is now simply ignored.
- **Your last five transcripts, one click away.** Copy or re-paste the last
  one from the menu bar, or pick from the five most recent. They are kept in
  memory only and are gone when Friday quits.
- **Pasting you can count on.** Dictating into Raycast or Spotlight no longer
  closes them, and quick back-to-back dictations no longer lose the clipboard
  you had before. If Accessibility permission is missing, Friday says so and
  leaves the text on the clipboard instead of claiming it pasted.
- **"Cursor" stays Cursor.** Cursor joins the built-in list of names Friday
  listens for, so it is less likely to come out as "Claude", the one name
  mix-up in the maintainer's earlier tests. Overall accuracy is unchanged:
  1.2% Chinese character errors and 1.3% English word errors on the
  maintainer's 41 test recordings.
- **Quicker on long takes, lighter on memory.** A 62-second Chinese recording
  transcribes in 5.4 s instead of 6.4 s, and peak memory while transcribing is
  about 0.4 GB lower. If macOS runs critically low on memory while Friday is
  idle, Friday lets go of the model and loads it again the next time you
  speak.
- **Endings kept.** A sentence that ends in "thank you" or "bye" no longer
  loses those words to an old filter from the Whisper days.
- **Out of your way.** The recording bubble now sits at the bottom center of
  the screen you are working on, clear of the line you are typing. "Near
  Mouse Cursor" is still there in Settings.

Upgrading from 0.5.3: your settings carry over, and you start with an empty
personal vocabulary. If you relied on "cloud" becoming "Claude", add it back
as a mishearing of Claude in Settings > Vocabulary.

## 0.5.3 - 2026-11-13

A small release about everyday comfort: Friday is ready when your Mac is, keeps
your words out of clipboard history, and looks better while you talk.

- **Start at Login.** Turn it on from the menu bar and Friday is waiting the
  moment you log in, no more "hold the key, nothing happens, oh right". The
  checkmark stays in step with System Settings > Login Items, and if macOS
  wants your approval first, Friday takes you straight there.
- **Your dictation stays out of clipboard history.** To paste, Friday borrows
  the clipboard for a split second. That text, and your own clipboard restored
  right after, are now marked as transient, so clipboard managers that honor
  the nspasteboard.org convention (Maccy does by default) no longer keep a
  copy, and none ends up in a history that syncs to other devices.
- **A livelier waveform.** Your voice now pulses from the center outward, and
  each bar is measured against your own recent speech instead of a fixed
  meter, so the bars follow your syllables instead of maxing out after every
  pause.
- **A bigger app icon.** 10% larger with a cleaner top edge, so it no longer
  looks undersized next to its Dock neighbors.

## 0.5.2 - 2026-11-07

- **New app icon**: a two-tone sound wave (cream and blue on navy) replaces the
  thin microphone, and it now sits on Apple's icon grid so it is the same size
  as other Dock icons.
- **New recording bubble**: a compact green pill with a pulsing dot, a live
  waveform of the last second of mic level, and a timer, followed by
  "Transcribing..." and "Done". It follows light and dark mode (mint in light,
  deep green in dark).

## 0.5.1 - 2026-11-07

- **New push-to-talk choice: "Right Command or Right Control".** Either key
  starts dictation, so you can switch between a Mac keyboard and a PC-style
  external keyboard (which has Right Control but no Right Command) without
  changing the setting. While one key is held, the other is ignored; only
  releasing the key that started the recording ends it. The single-key choices
  are unchanged, and Right Command is still the default.
- The built-in hot words now also include Grok, Grokbot, xAI, X and quietsea,
  and "quiet sea" / "quiet c" are joined back into "quietsea". These have not
  yet been re-scored on the evaluation recordings.

## 0.5.0 - 2026-10-15

### Speech engine

- **Transcription moves from whisper.cpp to Qwen3-ASR 1.7B (8-bit), running
  inside the app on Apple's MLX.** On the maintainer's 41 evaluation recordings:
  Chinese character errors 1.2% (Whisper Medium 2.0%), English word errors 1.3%
  (2.2%), median latency about 0.6 s (1.6 s). The inference code was ported from
  soniqo/speech-swift (Apache 2.0, see `Sources/Qwen3ASR/NOTICE.md`), reviewed
  line by line, fixed where it diverged from Alibaba's official pipeline, and
  checked to match a Python reference implementation transcript for transcript.
- Short "one sentence Chinese, one sentence English" recordings no longer lose
  their second sentence: on 50 such recordings, every second sentence survived
  and none was translated.
- The language is always set (Chinese unless English is chosen); hot words are
  the same vocabulary the Whisper prompt used, without its example sentences.
- whisper-server and its process management are gone, and so is the
  voice-activity-detection (VAD) code, which was off by default.
- The model is a directory of six files, each pinned by a SHA-256 computed from
  our own conversion of Alibaba's official checkpoint.

### Cleanup

- More AI names get their canonical spelling in every cleanup mode: DeepSeek,
  Kimi, Qwen / 通义千问 / 千问, Gemini, Anthropic, Grok, Llama, Mistral, MiniMax,
  Midjourney, GLM and GPT-5, including common mis-hearings ("deep seek" ->
  DeepSeek, 通一千万 -> 通义千问, GPT五 -> GPT-5). Opus, Sonnet, Haiku, Cursor,
  Copilot and Perplexity, which are also ordinary English words, are capitalized
  in smart mode only.

### Compatibility

- Requires macOS 14 (mlx-swift). Builds with `--build-system native` plus a
  pinned prebuilt Metal shader library (`scripts/fetch-mlx-metallib.sh`); no Xcode
  needed. Also builds again with the Command Line Tools alone on the macOS 27
  SDK.
- Settings live in a new `settings-2.json`, seeded once from 0.4's
  `settings.json`, which 0.5 never rewrites; the Whisper Medium file is kept.
  Going back to 0.4 therefore needs no download or repair.
- Memory: about 2.3 GB resident (whisper-server used about 1 GB).
- Release binaries no longer carry the build machine's file paths.

## 0.4.0 - 2026-08-29

### Transcription

- Major accuracy overhaul, validated by a four-round controlled evaluation on
  21 recorded samples (see docs/language-detection-findings-2026-08.md).
  Removed two whisper-server launch flags that were silently sabotaging
  output: `-mc 0` disabled the initial biasing prompt entirely, and
  `--no-timestamps` caused Chinese sentences embedded in English speech to be
  dropped and whole English passages to be mistranslated into Chinese.
  Measured against the previous configuration: Chinese character error rate
  3.8% -> 2.2%, English word error rate 28.6% -> 3.8%, both English-primary
  failure modes eliminated, and punctuation on long Chinese narration restored
  from essentially absent to reference density.
- Replaced the biasing prompt with an evaluation-tuned variant; each component
  is load-bearing (documented in the findings file) and guarded by tests.
- New CJK-aware segment joining for the multi-segment responses produced now
  that timestamps are enabled.
- Terminal punctuation at the end of an utterance is now stripped in smart
  cleanup, whether the model or post-processing produced it: a final period or
  question mark is a guess about intent, and the maintainer prefers none over a
  wrong guess. A dictated 句号 / 逗号 / 冒号 that the model transcribes as such
  is an explicit instruction rather than a guess, so it survives, without
  doubling a mark the model had already placed in front of it — but whisper does
  not reliably hear the command word itself, so this is not a dependable escape
  hatch. Interior punctuation, quoted punctuation, and ellipses are preserved.
- Vocabulary and cleanup fixes: Chinese video-outro hallucination tails
  (variants of "thanks for watching") are stripped; Whisper / macOS / ChatGPT /
  OpenAI normalization now runs in every cleanup mode; "pool request" ->
  "pull request"; a narrow, guarded Chinese homophone fix for booking phrases;
  Korean/Japanese hallucination removal no longer swallows adjacent legitimate
  punctuation; a quadratic-cost regex no longer runs on spaceless Chinese text.
- Removed the dead `.light` cleanup mode (production always used smart);
  legacy settings containing "light" still migrate safely.
- Expanded the maintainer's personal vocabulary with Fable, relay, and Sol;
  every cleanup mode now deliberately normalizes fable and soul/sole variants
  to Fable and Sol, while relay is left unchanged after transcription.

### Interface

- Added a small push-to-talk key selector to the menu bar and setup assistant.
  Right Command remains the default; Left Command, Right/Left Option, and Right
  Control are available for keyboards or workflows where the default is not a
  good fit.

### Diagnostics

- Local app builds now record the bundled whisper.cpp version and show it in
  Diagnostics, so issue reports can identify the runtime that produced them.

## 0.3.6 - 2026-06-27

### Fixes

- Hardened recording-session handling so an unexpected state can no longer
  create a mismatched transcription session.

### Project

- Removed the retired Turbo option from the bug report template.

### Internal

- Internal code cleanup (shared script-counting, reused timestamp formatter) and
  new automated tests for clipboard restore and language detection.

## 0.3.5 - 2026-06-17

Maintainer field note for 2026-06-20 moved to [docs/field-notes.md](docs/field-notes.md).

### Fixes

- **The app version is now actually visible.** The 0.3.4 version label was added
  to a view that the status-bar icon does not present, so it never appeared. The
  version now shows as a header item at the top of the status-bar menu and next
  to the "Friday Setup" window title.

### Continuous integration

- Bumped `actions/checkout` from v4 to v5 to clear the Node.js 20 deprecation
  warning on CI runs.

## 0.3.4 - 2026-06-17

### Models

- **Retired the Turbo model; Friday now ships Medium only.** In real use Turbo
  (`large-v3-turbo`) could intermittently drop short mid-sentence segments,
  while Medium proved consistently reliable. Turbo is removed from the menu and
  setup screens. On launch, any saved default still pointing at Turbo (or the
  older Large v3) is migrated to Medium, and the obsolete weight files are
  deleted to reclaim disk space.

### Interface

- The menu bar panel now shows the app version next to the Friday title.

## 0.3.3 - 2026-06-13

### Performance

- **Dictation is ~0.8s faster.** The full model checksum (1.4–1.6 GB SHA256)
  was being re-verified on every transcription. Checksums are still verified
  on download, install, and once per launch; within a running session the
  verified result is now cached, and removing a model invalidates its cache
  entry.

### Continuous integration

- Added a GitHub Actions workflow that builds the app and runs the full test
  suite on every push and pull request, with a status badge in the README.

### Documentation

- Known Limitations now discloses Friday's opinionated cleanup behaviors:
  brand-name normalization (e.g. "cloud" → "Claude", "codec" → "Codex") runs in
  all cleanup modes, and Korean/Japanese character runs are stripped as
  hallucination artifacts. A user-configurable vocabulary list is planned.

## 0.3.2 - 2026-06-11

### Reliability

- Unified model fallback routing so the app and `whisper-server` always agree
  on the installed transcription model to use. If the saved default is missing
  and only Turbo is installed, Friday now routes both paths to Turbo instead of
  letting one path drift back to Medium.
- Centralized CJK script detection across language detection, diagnostics,
  cleanup, and hallucination trimming so mixed Chinese/English behavior uses
  one shared definition of Chinese text.

### Project maintenance

- Added community-facing GitHub templates and support docs, plus the demo media
  used by the README.
- Added durable project closeout rules so useful Friday changes from earlier
  sessions are verified and committed instead of being left dangling.

## 0.3.1 - 2026-06-05

Maintainer field note for 2026-06-10 moved to [docs/field-notes.md](docs/field-notes.md).

### Reliability

- **whisper-server now recovers if it dies mid-session.** `isReady` was set once at
  startup and never re-checked, so if the transcription engine crashed after boot,
  every later dictation failed until Friday was relaunched. The pipeline now detects
  a dropped connection, restarts the server once, and retries the transcription a
  single time. Timeouts and HTTP errors deliberately do **not** trigger a restart
  (the server is alive, just slow), so a working transcription is never killed.

### Internal cleanup

- Removed dead transcription routing/failure scaffolding left over from the
  rolled-back chunked-transcription experiment (the unused per-request
  `recordingDuration`, the no-op routing wrapper, and the unreachable
  `TranscriptionFailureKind` cases).
- Removed the unused `hotkey` setting (the hotkey is fixed to Right Command) and
  renamed a mis-named test file.

## 0.3.0 - 2026-06-04

### Transcription models

- **Replaced Large v3 with Turbo (`large-v3-turbo`).** Turbo offers accuracy close
  to Large v3 on mixed Chinese/English dictation at much higher speed and lower
  memory, which makes it a better default for push-to-talk. The model picker now
  offers **Medium** and **Turbo**.
- **Automatic migration.** On first launch after upgrading, a saved default of
  `large-v3` is migrated to Turbo (or Medium if Turbo isn't installed yet), and the
  obsolete ~3 GB `ggml-large-v3.bin` weight file is deleted to reclaim disk space.

### Fixes

- **Switching the default model now restarts whisper-server immediately.**
  Previously, choosing a different model in the menu only updated settings; the
  long-lived server kept the previously loaded model until the app was relaunched,
  so the change silently had no effect.

### Internal cleanup

- Removed the never-invoked background Large-v3 auto-install machinery (and its
  disk-space/backoff bookkeeping).
- Removed the large↔medium "quality fallback" routing. It could not work against
  the single-model whisper-server — every `/inference` request targets the one
  model the server was started with, regardless of the per-request model field — so
  the fallback re-ran the same model against itself.
- Removed dead CLI-era code (`buildWhisperArguments` / `AutoDecodingMode`) and the
  orphaned ffmpeg-based silence-segmentation code that was never wired into the
  request path.
