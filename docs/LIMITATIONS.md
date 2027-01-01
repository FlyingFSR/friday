# Known Limitations — full detail

Friday is early software. The README carries a short version of this list; this
page is the unabridged one, with the reasoning and the measurements behind each
entry. Nothing here is a bug report waiting to be filed — these are current,
deliberate states of the project.

## Mixed-language edge cases

0.5.0 replaced whisper.cpp with Qwen3-ASR. Whisper detected one language for the
whole recording, which is what made it drop the second sentence of a short
Chinese-then-English recording; Qwen3-ASR is always told the main language
(Chinese, unless you choose English) and still writes English sentences in
English. On 50 short "one sentence Chinese, one sentence English" recordings,
every second sentence survived and none was translated. Left to detect the
language itself, Qwen3-ASR translated Chinese inside mixed dictation into
English, which is why the language is never left on automatic.

All of this was measured on recordings by the maintainer, in one quiet room, with
a single speaker (103 recordings across the evaluations). It measures real changes
to real failure modes; it is not a general benchmark, and your voice, accent,
room, and mix of languages may not behave the way that set did.

Friday gives the model a short list of names as hot words: the built-in AI and
developer terms (Claude, Codex, Qwen, Cursor…) plus any terms you add to your
own vocabulary. Rarely, a name is still misheard: in the 41 evaluation
recordings, 71 of 72 product names came out right.

## No terminal punctuation

In smart cleanup (the default), Friday deliberately strips a sentence-ending
period or question mark from the end of an utterance: a mark the model produced
is a guess about your intent, and a wrong guess is worse than none. Punctuation
inside the utterance is preserved.

If you dictate an explicit 句号 command and the model transcribes it as such, it
is treated as an instruction and survives, without doubling a mark the model had
already placed in front of it. But the model does not reliably hear the command
word itself, so this is not a dependable escape hatch — do not lean on it.

## Unsigned builds

Release zips are not yet signed or notarized, so the first launch needs the
**Privacy & Security** -> **Security** -> **Open Anyway** flow to get past
Gatekeeper. Signed and notarized builds are planned; the tooling for them is
already in the repo (`scripts/release-signed-notarized-dmg.sh`), it is the
developer account side that is not done.

## Apple Silicon only

macOS 14 or later on Apple Silicon (MLX requires it). There is no Intel build.

## Single model, and memory

Friday ships one model: Qwen3-ASR 1.7B, 8-bit, about 2.2 GB to download. It stays
loaded while Friday runs, at about 2.3 GB of resident memory and more while a
long recording is being transcribed; 0.4's whisper-server used about 1 GB.
Friday releases the model only when macOS reports critical memory pressure while
Friday is idle, and loads it again the next time you dictate.
Earlier Whisper-based builds offered Medium, Large v3 and Turbo; none of them is
used by 0.5. A Whisper Medium file left over from 0.4 is not deleted, so going
back to 0.4 needs no download.

## Product names that are also words

Up to 0.5.3, Friday rewrote the maintainer's own vocabulary for everyone, in
every cleanup mode and with no off switch: "cloud" became "Claude", "codec"
became "Codex", and "soul", "sole" and "fable" became "Sol" and "Fable". Since
0.5.4 those rewrites are gone. Names you want corrected go in your own
vocabulary (Settings > Vocabulary, stored in
`~/Library/Application Support/Friday/vocabulary.json`). Only your own terms and
the mishearings you list are rewritten, in any capitalization: add "Figma" and
a lowercase "figma" becomes "Figma" too. Tick Case sensitive on an entry to
leave other spellings alone.

What remains is the built-in list of AI and developer terms, on by default. It
fixes clear mishearings such as "claud" -> "Claude" and "deep seek" ->
"DeepSeek", and it gives the canonical spelling to words that double as
product names: in every mode "whisper"/"whispers" become "Whisper" (while
`whisper.cpp` and `whisper-cli` are left alone), "lama" becomes "Llama", and
"grok", "gemini" and "mistral" are capitalized; smart cleanup also capitalizes
"swift", "cursor", "copilot", "opus", "sonnet", "haiku" and "perplexity". If you
use those words in their ordinary sense, switch the list off in Settings >
Vocabulary; your own entries keep working. A few spellings are fixed even with
the list off: OpenAI, ChatGPT, macOS, GPT version names, "pool request" ->
"pull request", and 定 -> 订 before booking words such as 机票.

Friday also strips runs of Korean (Hangul) and Japanese kana from results, a
filter kept from the Whisper era when they were hallucination artifacts, so it
is currently unsuitable for dictating Japanese or Korean.
