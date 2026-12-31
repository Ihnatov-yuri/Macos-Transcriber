# <img src="docs/icon.png" width="42" align="center" alt=""> Transcriberr

Transcriberr is a transcription studio for the Mac that never sends your audio anywhere. It records meetings with the call and your microphone on separate tracks, transcribes them with speech models running on the Neural Engine and the GPU, works out who said what, learns the voices of the people you talk to, writes the minutes with a local language model, and lets you dictate into any app by holding a key. You can ask the library a question and get an answer that links to the moment it was said, and AI assistants can read it through a read-only MCP server, so an hour-long meeting from last Tuesday is one question away.

I built it because I wanted the quality of the cloud services without handing them every conversation I have at work. It runs on Apple Silicon, needs macOS 26.4, and is free for personal and other noncommercial use.

**[Download the latest release](https://github.com/Ihnatov-yuri/Macos-Transcriber/releases/latest)** · [Build notes: what I learned making it](https://ihnatov.nl/transcriber/macos/) · [Android companion](https://github.com/Ihnatov-yuri)

![A recorded meeting in Transcriberr, with minutes written on the Mac by Gemma](docs/images/minutes.jpg)

<sub>A one-minute test meeting, recorded on the Mac and summarised by Gemma, with nothing sent over the network. Titles of the other recordings in my library are blurred.</sub>

## How it works

A recording passes through four stages, and every one of them runs on the Mac. Audio comes in from the microphone, from the call (tapped digitally from the system's audio, so Zoom, Teams and Meet all work without a plug-in), from a file you import, or from the dictation key. Speech engines turn it into words with timings and confidence. A diarizer separates the voices, and voice prints you have saved turn "Speaker 2" into a name. Then a local text model (Google's Gemma 4 or Alibaba's Qwen3.5) reads the transcript to give it a title, write a summary or minutes, run your own prompts, answer questions about your meetings, and keep a short brief on each person you meet.

![How Transcriberr turns a recording into a transcript, minutes and a searchable library](docs/images/overview.svg)

Cloud engines (OpenAI, Anthropic, Gemini) are in the code for anyone who wants them. They stay off until you add a key, and a person's page says so when a brief would send their lines to one.

## Recording and meetings

The Record screen shows the clock, the level and a rough live caption while you talk, so you can see that it is hearing you. A speech check on the Mac keeps clicks and breaths out of the caption while quiet speakers still come through. When you stop, the default engine writes a draft you can read straight away. With background refinement on, Super then runs on the meeting and replaces the draft when it finishes, and the draft stays among the versions.

![The Record screen during a meeting, with live captions](docs/images/record.jpg)

Meeting mode records the microphone and the system audio on one drift-compensated clock and keeps both tracks. With the call on its own track, every line from your microphone is yours, and the diarizer only has to untangle the other people. When the call plays through the speakers, the microphone hears it too. Transcriberr takes that echo out after the meeting, from the two tracks: an offline canceller finds the delay and subtracts the call, your voice print mutes what is left whenever you are not talking, and a sentence-level scrub catches any line that still repeats someone else. The file you play back is rebuilt from the cleaned microphone, and the raw one is kept beside it untouched. If the meeting is in your calendar, the invite's attendees become vocabulary for that run and help name the people in it.

### Echo, measured

Apple's echo filter (the one FaceTime uses) is still in Settings, and since 5.1.4 it is off. I measured it on 30 of my own meetings before deciding. To count echo in a transcript I take the share of words under my name that repeat three or more words someone else said in the previous 20 seconds. On AirPods, where echo cannot happen, that share is 2.4%, which is the chance level for people answering each other.

| Setup | Calls | Words under my name copied from others |
|---|---|---|
| Speakers, Apple filter off | 14 | 1.2% |
| AirPods (no echo possible) | 3 | 2.4% |
| Speakers, Apple filter on | 6 | 1.4% to 2.5% |

The filter did nothing for the transcript, and it cost a great deal elsewhere. Every call with it on lost pieces of the recording. With the built-in microphone, Teams renegotiated its own voice processing around it and my voice reached the others at -48 dB, so they could not hear me; one call produced 9 words in 15 minutes.

A 20-minute Teams call with six people on 29 October 2026 shows the setup that replaced it: built-in microphone, laptop speakers, Apple filter off.

| What was measured | Result |
|---|---|
| My voice as Teams sent it | within 1 to 2 dB of the microphone, every 10 seconds of the call |
| My voice on the recording | -20 dB, about 32 dB above the room noise |
| Call echo on the raw microphone | 2 dB louder than the call itself |
| Echo left in the file you play back | 38 dB below the other people's voices (19 dB in the worst tenth) |
| My voice in the file you play back | -20.4 dB, the same as the raw microphone |
| Words under my name copied from others | 2.1%, the chance level |

### Transcriberr Microphone

For calls on MacBook speakers there is an opt-in virtual microphone, off by default (Settings › Audio input). Transcriberr opens the real microphone, runs Apple's echo cancelling on it, and plays the result into a virtual device named Transcriberr Microphone, which you pick as the microphone in Teams, Zoom or Meet. Only Transcriberr then opens the built-in microphone, so the call and the recording both get the echo cancelling without Teams' own voice processing breaking down next to it. It is a small Core Audio plug-in, installed from Settings with an administrator password. How it works and what it costs: **[docs/virtual-microphone.md](docs/virtual-microphone.md)**.

## Speech engines

| Engine | Model | Runs on | Good at |
|---|---|---|---|
| Parakeet v3 | NVIDIA parakeet-tdt-0.6b-v3, CoreML | Neural Engine, about 100× real time | English and the major European languages, long files |
| Parakeet UK | Parakeet v3 fine-tuned for Ukrainian ([on Hugging Face](https://huggingface.co/ihnatov-yuri/parakeet-tdt-0.6b-v3-uk)) | Neural Engine | Ukrainian, and English sentences inside Ukrainian speech |
| Whisper | OpenAI whisper-large-v3 through WhisperKit, large-v3 turbo compressed for English | GPU and Neural Engine | Rarer languages, and English at speed |
| Whisper UK | Whisper large-v3 turbo fine-tuned for Ukrainian ([on Hugging Face](https://huggingface.co/ihnatov-yuri/whisper-large-v3-turbo-uk)) | GPU and Neural Engine | Ukrainian, and Ukrainian mixed with English; picked by itself when the speech is Ukrainian |
| Super | Two of the above (by default Whisper and Parakeet UK), merged word by word, with the text model as referee | Mixed | The most accurate transcript, at the cost of time |

Models download on first use into `~/Library/Application Support/Transcriberr/models`, which macOS does not purge and Time Machine skips. Parakeet UK and Whisper UK update themselves from Hugging Face (checked once a week), and every file is checked against its published fingerprint before it is used.

Super is the mode I use for anything that matters. Both engines transcribe every chunk at once, and a ROVER vote merges their words using each engine's confidence and a per-language prior. With Max quality on, the chunks where they still disagree go to the text model, which sees both readings, the text on either side and your vocabulary, and is told to choose between them and never to invent. Its rulings helped in English and not in Ukrainian when measured against checked transcripts, so by default they run for English only. On a 42-minute meeting the arbitration takes about a minute. The full walk-through, stage by stage, is in **[docs/super-mode.md](docs/super-mode.md)**.

[![How Super works, stage by stage](docs/img/super.svg)](docs/super-mode.md)

## Transcripts, versions and presets

Each speaker line has its timestamp, its speaker and a colour, and clicking a line plays the audio from there, at any speed from 0.75× to 2×, with 15-second skips. A row above the transcript shows everyone in the recording with how much of it they talked; unnamed speakers can be named one by one, and a name you give carries into every saved version. The header switches between clean reading text, with the ums and stutters taken out, and exactly what was said.

![A transcript with speakers, the people row and the playback bar; the text of the meeting is blurred](docs/images/transcript.jpg)

Every engine run is kept as a version, so two engines can be compared side by side and any version restored. Summary, Minutes, Clean, Translate & polish and Context-aware rewrite are presets: prompts you can edit, duplicate, reorder or add to, each with a history of earlier prompts and outputs. A deterministic pass removes stutters, phrase echoes and hesitation fillers before the text model sees the text. In an early test it took 371 fillers out of one meeting before the model saw a word of it. Your vocabulary (names, products, the spellings you care about, global or per language) is fed into the speech engines and every preset, and Transcriberr harvests recurring names from your library and offers them as additions.

Recordings live in folders and tags, audio is stored as AAC, and sidecar files (`.txt`, `.srt`, `.json`, `.speakers.json`) round-trip with the Android app. Share also writes WebVTT subtitles, with each speaker as a voice label, and the transcript as Markdown. Import takes several files at once, and from a video file it keeps the sound. Share › Export to a folder writes everything about one recording, every version and output included, with a checksummed manifest.

## Dictation

Hold Right ⌥ in any app, talk, and let go: the text lands at the cursor. Parakeet decodes the whole passage at once on the Neural Engine, so there is no streaming lag and the model sees the full sentence, and a 20-second passage comes back in well under half a second. Tap mode keeps the microphone open and writes a paragraph at every pause.

![The Dictate screen with a passage in the scratch pad and two new names offered for the vocabulary](docs/images/dictate.jpg)

Before anything is pasted the text goes through the same cleanup as the transcripts: your spellings first, then stutters and fillers, then spoken commands such as "new paragraph", "comma" or "scratch that" (also in Dutch, German and Ukrainian). The app in front decides how far to go. Terminals and code editors get the words verbatim, most apps get the clean text, and chat and mail can get a smart pass in which the text model rewrites the passage for that app and its tone, guarded so that the result is used only when it is clearly the same passage. Password fields are never read.

![How a dictated passage goes from key press to pasted text](docs/images/dictation-flow.svg)

Selected text can be changed by voice. Pick an edit key on the Dictate screen, select text in any app, hold the key and say the change: "make it shorter", "translate to Dutch", "turn this into bullets". The local text model rewrites the selection, never a cloud one, and the result is pasted only when the same field still has the same text selected; otherwise it goes to the Dictate pad. Paste Last Dictation, in the menu bar item and in Shortcuts, puts what you last dictated at the cursor again.

Dictation needs the Microphone, Accessibility and Input Monitoring permissions once; the Dictate screen walks through them and shows the last key event it saw, so a hotkey that does nothing is easy to diagnose. There are Shortcuts actions, a menu bar item, a floating status strip, optional history saved as ordinary recordings, and a URL scheme (`transcriberr://dictate/start`, `/stop`, `/toggle`, `/cancel`) for Raycast or a Stream Deck. Text from a session a link starts always goes to the Dictate screen, never into another app, since any app or web page can open the link; Settings › Dictation can turn the links off.

## People

Transcriberr can learn the voices of the people you talk to. Name a speaker in one recording and choose to remember their voice; later recordings name them on their own, on calls and in the room. Each person gets a page with every recording they speak in, how sure the app is of recognising them and why, every voice sample with where it came from, and a brief written by the text model: what they said in their last meeting, what they committed to and the questions they left open, each item linked to the moment it was said.

A voice is only added to someone when it clearly sounds like them, measured against everyone else saved, you included. Find people goes through the whole library once and names the people it is sure of, then asks about the rest.

![The You page: goals and speech measurements from my own meetings; the names of saved people are blurred](docs/images/people-you.jpg)

The You page measures how you speak in meetings, per language: talk share against a fair share, pace, longest turn, how often you cut in, questions, fillers and hedges. Set goals picks up to two things to work on and words them with tips from your own lines, while the numbers alone decide whether a goal is reached. The voices stay on the Mac, outside Time Machine, and deleting a person removes their voice.

## Ask your meetings

The Ask button in the Library answers a question from all your transcripts, in English or Ukrainian, on the Mac. The text model turns the question into search words in both languages, the best passages are ranked, and the model answers from them. Every claim links to the moment it was said, and when the recordings don't answer the question, it says so. A question about a person ("what did Anna say last week?") reads only that person's lines from those dates. The ordinary Find field stays as it was.

The same box also files meetings and changes settings. "Put the missing meetings in Blits" learns from the recordings already in that folder, whose voices are heard in them and whose companies are on their invites, and lists the unfiled recordings that match, each with its reasons. "Turn off the echo filter" lists the setting it would change. Nothing changes until you confirm, and both can be undone. `transcriberrcli organize "<request>"` prints the list without moving anything.

## Your library as a knowledge base

`transcriberrcli` ships next to the app. Its `kb` commands (`list`, `search`, `get`, `outputs`, `folders`, `tags`, `stats`) print the library as versioned JSON, and `transcriberrcli mcp` runs an MCP server with the same six tools (`kb_list`, `kb_search`, `kb_get_transcript`, `kb_get_outputs`, `kb_folders_tags`, `kb_stats`). Both open the store with saving disabled, so they can read while the app is running and can never change or migrate anything. Transcripts come back clean or verbatim, as you ask.

An MCP client starts it as a stdio server. `scripts/install-cli.sh` puts the Release build in a folder that cleaning the build does not touch; that binary is the command and `mcp` its argument:

```json
{
  "mcpServers": {
    "transcriberr": {
      "command": "/Users/you/Library/Application Support/TranscriberrCLI/transcriberrcli",
      "args": ["mcp"]
    }
  }
}
```

Settings › AI assistants has a switch for this. With it off, a connected assistant sees no tools and is refused at its next request. The same section shows when an assistant last read the library.

## Privacy

Everything above runs locally: recording, the speech engines, diarization, voice prints, the text models, Ask, search and the MCP server. Audio, transcripts, voices and briefs stay in `~/Library/Application Support/Transcriberr` and your Recordings folder, with transcript backups in `~/Documents/Transcriberr Backups`. The app talks to the network for four things only: downloading a model the first time you need it, checking GitHub for a new version once a day (it asks once, on first launch, and the request is the same from every Mac), asking Hugging Face once a week whether Parakeet UK or Whisper UK has a newer release while those checks are on, and a cloud engine if you add a key for one.

## Settings

<p align="center"><img src="docs/images/engines.jpg" width="620" alt="Engine and Super settings"></p>

Settings hold the global defaults: the default and live-caption engines, which Whisper model to use for English, for Ukrainian and for other languages, the two engines Super merges, whether meetings are refined with Super in the background, the text models (one for Super, one for everything else), the calendar invite, your name for the microphone track, the Transcriberr Microphone, the dictation rules per app, the presets and the vocabulary. Each recording can override the engine, languages, diarization, expected speakers and translation in its own Run sheet.

The app's own screens are in English, Ukrainian or Dutch, picked at the top of Settings (System follows macOS); transcripts and summaries follow the speech and the presets, whatever the interface language. How the translations are kept up to date: **[docs/localization.md](docs/localization.md)**.

The Normal view shows what most people change and Advanced shows everything. The search field narrows the screen to the matching settings, always looking through all of them. You can also ask for a change in your own words, such as "turn off the echo filter": the text model proposes the changes, nothing changes until you press Apply, and Undo is offered afterwards. API keys, cloud engines and AI-assistant access can only be changed by hand.

## Install

Each [release](https://github.com/Ihnatov-yuri/Macos-Transcriber/releases/latest) is a zip with the signed app inside, which goes into Applications. From 3.14.2 on, the app installs its own updates after checking their signature. It needs an Apple Silicon Mac and macOS 26.4. The speech models download themselves on first use (Parakeet about 0.6 GB, Whisper 0.5 to 3 GB); the text models (Gemma 4 E4B and 26B on MLX, Qwen3.5 9B on uzu, 5 to 16 GB) are downloaded from Settings › Models, where each one shows its measured speed, quality and memory. The app suggests Gemma 4 26B on Macs with 32 GB of memory or more and E4B on the others.

## Build from source

You need Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen). `./setup.sh` installs XcodeGen if it is missing, generates the project, resolves the packages and patches them, and opens Xcode.

From the command line the build always uses the `Transcriberr` scheme and the repo's own derived-data folder. The scripts expect the products under `.build/xcode`. Building MLX needs Xcode's Metal Toolchain once: `xcodebuild -downloadComponent MetalToolchain`.

```bash
xcodegen generate
xcodebuild -project Transcriberr.xcodeproj -scheme Transcriberr \
    -configuration Release -destination "platform=macOS" \
    -derivedDataPath .build/xcode build
scripts/package.sh
open .build/xcode/Build/Products/Release/Transcriberr.app
```

`scripts/package.sh` has to run after every Release build. It re-signs the embedded UzuRuntime framework with the app's identity, which dyld requires. It also signs with an identifier-based requirement and hardened runtime, so the microphone and Accessibility grants survive updates.

FluidAudio's `NemoTextProcessing` and uzu both ship an xcframework with its own top-level `include/module.modulemap`, and Xcode refuses to build with two of them. The patch has to be applied again after every package resolve (a fresh clone, a version bump, Reset Package Caches):

```bash
scripts/patch-artifacts.sh .build/xcode/SourcePackages
```

Shipping a version, with notes, signing and the GitHub release, is described in [docs/RELEASING.md](docs/RELEASING.md).

## Tests

```bash
xcodebuild test -project Transcriberr.xcodeproj -scheme Transcriberr -destination "platform=macOS" \
    -derivedDataPath ~/Library/Caches/transcriberr-test-dd -clonedSourcePackagesDirPath .build/xcode/SourcePackages
```

The unit tests cover the logic at the core: destutter, echo scrub and trim, the ROVER merge, chunk windowing, the NLMS canceller against synthetic ground truth, the dictation text stages, the voice gate, the repository, the compressor, the KB layer and the player. Every release passes the suite first. The test derived data lives outside `~/Documents` on purpose: launchd starts the test host, which would block on the "access your Documents folder" prompt with nobody there to answer it.

Every push runs two GitHub Actions workflows on a macOS 26 runner. `ci.yml` builds the app and the CLI and runs the unit tests, and on Linux runs `scripts/check-doc-refs.py`, which fails when the docs quote a test, test class or source file that no longer exists. `e2e.yml` runs `scripts/ci-e2e.sh`, which drives the CLI headlessly on speech generated with `say`: transcription in English and Ukrainian, diarization, echo cancellation, the split-track pipeline, voice prints, the knowledge base and the MCP server. Whisper and Gemma checks run when the workflow is started by hand. [docs/feature-coverage.md](docs/feature-coverage.md) lists every feature with the test that covers it, and a manual checklist for what needs a microphone, Accessibility or a real calendar.

The app and the CLI build in Swift 6 language mode, main-actor by default. The test target stays in Swift 5 mode with complete concurrency checking, because XCTest's nonisolated initializers clash with a main-actor default in Swift 6 mode.

Unit tests say the logic holds. Every serious defect in this project was found on real recordings, so two scripts check the whole pipeline against them. `scripts/realworld-test.sh <recording.m4a> <start-sec> <duration-sec> <Language>` cuts a slice from a real recording with its mic and system tracks, runs it headlessly through the full pipeline and counts the defects this project has been bitten by (subtitle sign-offs, seam repeats, word loops, script drift) next to the stored transcript. `scripts/eval-set.sh <label>` scores a build against a reference set of five-minute meeting slices, two English and two Ukrainian, kept outside the repo in `~/Documents/Transcriberr-eval`; two runs of the same build agree to about 0.2 WER points. Recordings are private and never belong in the repo.

## Built on

[FluidAudio](https://github.com/FluidInference/FluidAudio) for Parakeet and the diarizer in CoreML, [WhisperKit](https://github.com/argmaxinc/WhisperKit) for Whisper, [MLX Swift LM](https://github.com/ml-explore/mlx-swift-lm) for Gemma and Mirai's [uzu](https://github.com/trymirai/uzu) for Qwen. The longer story of building it, including the model that turned a business meeting into a conversation about music production, is in the [build notes](https://ihnatov.nl/transcriber/macos/).

Made by **Yuri Ihnatov**, [ihnatov.nl](https://ihnatov.nl) · [github.com/Ihnatov-yuri](https://github.com/Ihnatov-yuri)

## License

**PolyForm Noncommercial 1.0.0**: free for personal, hobby, research and other noncommercial use. Commercial use needs a separate license; write to [yuri@ihnatov.nl](mailto:yuri@ihnatov.nl). The [Android app](https://github.com/Ihnatov-yuri) remains Apache-2.0. The optional High accuracy voice model is CC BY-NC-SA 4.0.
