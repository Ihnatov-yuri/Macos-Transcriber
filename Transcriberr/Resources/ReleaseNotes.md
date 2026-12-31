# Transcriberr release notes
#
# Shown in Transcriberr → About for the running version, and printed by
# scripts/release-notes.sh for the "What changed" part of the GitHub release.
# Every release adds its section at the top before it ships; the test suite
# fails when MARKETING_VERSION has no entry here. One user-facing line per
# change. The how and the learning belong in the GitHub release.

## 5.14.1

Your voice stays in the recording when you take a call in a browser, and Super is fast on English again.

- Your voice no longer goes missing from a meeting. When a browser or another app uses the Mac's own microphone for a call, macOS hands every other app a much quieter version of it, and Transcriberr took your speech for background noise. It now brings the microphone back to its normal level, also when the call starts or ends halfway through a recording. Dictation and voice recordings get the same fix.
- Meetings already recorded this way can be repaired: open one and choose Re-run transcription. Your words come back in the transcript and your voice in playback. The microphone track stays as it was recorded, and the old transcript stays in the version history.
- Super is much faster on English recordings when the language is on Auto. It listens first and uses the fast English model, as it already did for Ukrainian. Meetings that mix Ukrainian and English use Whisper UK.

## 5.14.0

Your titles stay yours, and reading along during playback is calmer.

- A title you typed is never replaced. A new run, or Super finishing in the background, could rename a recording you had named yourself if the title was plain words, such as "CBQ weekly". Now only default titles and titles Transcriberr itself wrote are updated. Titles your recordings already have all stay as they are.
- The Library shows when a recording started. It used to show when it stopped. Imported files show when they were imported.
- During playback you can scroll away and read: the transcript stays where you are. Back to current line, Play, or a click in the waveform takes you back to what is playing.
- Unnamed speakers have the same label everywhere. Copy, Share and the exported text, Markdown and WebVTT files say Speaker 2, as the screen does, instead of SPEAKER_01, and Copy transcript in the Library no longer leaves them out.
- Space plays and pauses the open recording, ⌘F goes to Find in the Library, and VoiceOver reads the play button.

## 5.13.0

Change selected text by saying what to change, and paste your last dictation again.

- Voice edit: select text in any app, hold the edit key and say the change, such as "make it shorter", "translate to Dutch" or "can you make this more formal?". The local text model rewrites the selection and pastes it in its place, and ⌘Z in that app undoes it. Turn it on with Edit key on the Dictate screen; it is off until you pick a key.
- The selection never leaves this Mac: edits always use the local text model, even when a cloud engine is set for other work.
- The edit is pasted only when the same field still has the same text selected. If you moved on while it was being written, the result goes to the Dictate pad instead, and the status strip says so. Password fields and terminals are refused.
- A question about the selection, such as "what does this mean?", changes nothing.
- Paste Last Dictation and Copy Last Dictation, in the menu bar item, bring back what you last dictated when it landed in the wrong place. Paste Last Dictation is a Shortcuts action too, so it can have its own keyboard shortcut.
- Transcriberr no longer freezes for most of a second just after it opens. It was reading the whole library on the main thread to find names for the vocabulary.

## 5.12.0

Ask is one box: it answers questions, files meetings into a folder or under a tag, and changes settings.

- Ask can file meetings. "Put the missing meetings in Blits" looks at who is heard in the recordings already in that folder and whose invites they carry, then lists the unfiled recordings that match, each with its reasons: the voices heard and the companies invited.
- Nothing moves until you confirm. Recordings with two or more reasons are ticked, recordings with one are shown unticked, and Undo puts each one back. Recordings in other folders, the Archive and the dictation history are never touched.
- The same request can name a tag you already use instead of a folder: "tag the missing meetings as Clients".
- Changing a setting works in the same box. "Turn off the echo filter" shows the change and asks first, as it did in Settings. A request typed in Settings that is about your meetings opens Ask in the Library.
- Ask understands requests in English, Ukrainian and Dutch. Before you type, the pane lists examples of each kind, using one of your own folders. Clicking one puts it in the box to edit and send.
- transcriberrcli organize "<request>" prints what Ask would propose, without moving anything.

## 5.11.0

An Archive for recordings you no longer work with, such as a past job, and mute following that works in Teams.

- Following the mute in Teams works. Teams hid its call controls from the Accessibility API, so Transcriberr never saw the mute button and kept your microphone in the live captions while you were muted. It now asks Teams to expose them, and finds the button within seconds of a call starting. Teams keeps its controls exposed until you quit it, which costs it a little extra work.
- Move to Archive, in a recording's menu and on its page, takes it out of All, its folder, Find and Ask. It keeps its folder and tags, and Restore from Archive puts it back where it was.
- The Archive chip at the end of the folder row lists everything archived. It appears once something is in it.
- Move Folder to Archive, on a folder's menu, archives all its recordings in one go. The folder stays.
- Archive Recordings Before…, on the All chip, archives everything older than a day you pick, with the count shown first.
- Ask leaves the Archive out. Include the Archive, above the question, brings it back.
- transcriberrcli kb and the MCP server leave the Archive out too; --include-archive (include_archive in MCP) brings it back, and a recording asked for by its id is always found. Archived rows are marked.
- Backups carry the Archive, so a restore keeps what was archived.

## 5.10.3

Fixes for things that go wrong at awkward moments.

- Quitting while recording asks first. Stop and Quit saves the recording to the Library before the app closes, and a log out or restart carries on once it is saved.
- Closing the window during a recording no longer leaves it running with no Stop button: the window opens again with the recording in it.
- A recording that can no longer continue (the microphone gone, the disk full) says so and keeps what was recorded, instead of showing RECORDING over nothing.
- Recording warns when this Mac has little free space left.
- A meeting whose audio stops arriving says so once the restarts are used up. Short stalls across a long meeting no longer use them up.
- What you left out of a meeting with mute or Mic off stays out after a crash: it is saved every few seconds while the meeting records.
- Quitting in the seconds after Stop no longer leaves a broken audio file. The recording is finished at the next launch, with its Super refinement when it is a meeting.
- A merged or split recording gets its transcript before its audio is compressed, so a quit in between no longer leaves one without lines.
- Lines you edit while Super refines a meeting are kept as a version before Super replaces the draft.
- Cancelling a transcription while its model downloads no longer holds up the next one.
- A Whisper download that was cut short is downloaded again instead of counting as installed. Two downloads of Whisper UK at once no longer get in each other's way.
- Export with audio stops and says so when the audio file is missing.
- The player picks up a recording's new audio file and keeps playing from where you were.
- A microphone that is unplugged shows as "not connected" in Settings and the menu bar instead of a blank choice.
- Dictation keeps a passage it could not recognise in its history, says when the microphone was lost, and an earlier dictation finishing late no longer ends the one you are on.

## 5.10.2

- Splitting or merging a long recording no longer freezes the window while the audio is written.
- Export to a folder, with audio, copies and checks the files in the background.
- Asking your meetings a question no longer holds the window while it searches the transcripts.
- Opening a recording, and the end of every transcription, are quicker: the saved voices are read once, not again each time.
- When the window stops responding for half a second or more, Transcriberr now writes down for how long and what it was doing, in its log on this Mac. That is how the remaining freezes get found and fixed.

## 5.10.1

Fixes from a review of the whole app.

- Quitting the app twice during one long transcription no longer drops it. Before, the second quit was read as a second crash and the run did not come back.
- Cancelling a transcription no longer leaves a progress row that never ends.
- Update no longer warns that a transcription is running when the last one has finished, and a check that fails later no longer hides an update already found.
- "Save to library" on the Dictate screen while you are still dictating no longer leaves the microphone open behind a screen that says it has stopped.
- A dictated bullet list starts on its own line instead of sticking to the text before it.
- A letter is signed with your name even when your name also appears in its last paragraph. A "[Your Name]" placeholder is never pasted as it is.
- Splitting a recording at its very start or end now cuts where the picture shows, instead of refusing. A recording whose length could not be read can be split by typing a time.
- A split that fails no longer leaves its audio files on disk.
- Merge waits until a transcription of either recording has finished, so the merged recording gets the whole transcript.
- A meeting recording takes your headset back when it returns within a few seconds of dropping, picks up a microphone plugged in while only the call was recording, and rebuilds a capture that stays silent after a microphone move.
- "Mic off" for a meeting no longer carries over after you turn Meeting off.
- The You page describes your own voice as yours, and the cards on the People pages are the same width.

## 5.10.0

- Splitting a recording now shows the whole recording as a picture: you above the line and the call below, so the silence between two meetings is easy to see.
- The longest pauses are marked with numbers. Press a mark, or its chip, to put the cut there.
- Drag anywhere on the picture to move the cut. What becomes the second recording is tinted, and the sheet says which line the first recording ends with and which line the second starts with.
- "1 s earlier", "1 s later" and "Listen from here" let you settle the exact place before anything is split. Typing a time still works.
- When the cut falls inside a spoken line, the sheet says which recording gets the whole line.

## 5.9.2

- A meeting recording no longer stops when your microphone goes away. When a headset drops or a mic is unplugged, the recording carries on with the next microphone (or with the call audio alone until one is connected) in the same recording, and moves back to your own mic when it returns. A note pops up to say which microphone it now uses.
- A meeting recording now captures while nothing plays on the Mac. Before, recording the call audio needed something playing: in a silent stretch, such as before a call starts, both the call audio and your microphone could go unrecorded.
- If the meeting audio still stops arriving with the device present, the recording rebuilds its capture after two seconds instead of carrying on with nothing.

## 5.9.1

- Letters written by dictation are now signed with your name from Settings › My name, under the closing line. A letter where you said your own sign-off, such as "best regards, Pieter", keeps it. Your name is added on the Mac, so it is never sent to a text model.

## 5.9.0

- Dictation can now write for you. Set Write as on the Dictate screen, or in the menu bar menu, to Message, Letter or Bullets: talk as you normally would, and when you stop, the whole dictation is rewritten as a clear professional message, a letter with a greeting and a closing, or a short bullet list, then inserted where you were typing. It stays in the language you spoke.
- The scratch pad has Rewrite the pad as Message, Letter or Bullets, for text you already dictated or typed. Undo rewrite puts the original back.
- When the text model is not downloaded or cannot do it, your words go in as you said them, with a short note saying so. Passwords and apps set to Verbatim, such as Terminal, are never rewritten.

## 5.8.0

- Transcriberr's own screens are now in Ukrainian and Dutch as well as English. Pick the language at the top of Settings, or leave it on System to follow macOS; the change shows after a restart. Transcripts, summaries and dictation are not affected: they follow the speech and your presets.
- Fix a misheard word in one line of a transcript, and Transcriberr offers to fix it in every other line that has it. A name or product it does not know yet can go into your vocabulary in the same step.
- When Transcriberr closes while a meeting or recording is running, for example after a crash or a power cut, it asks at the next launch whether to carry on. Continue recording starts a new part, and Stop joins it to the part that was saved, as one recording.
- The microphone choice for a meeting is now an option beside Meeting, called My mic: Follows mute, Always in or Left out. It shows before you press Record, so the choice counts from the first second.

## 5.7.5

- Super no longer writes a phrase twice when one engine heard it once and the other looped on it, as in "ти ще й залишишся там. Угу. То може ти ще й залишишся там."
- A lone "Дякую." or "Thank you." that only Whisper wrote at the edge of a stretch of silence is left out. A thank-you both engines heard stays.
- Runs of underscores that Whisper sometimes wrote in place of unclear speech no longer reach the transcript.
- Numbers the two engines spell differently, such as "40" and "сорок", are no longer written twice or dropped by Super.
- While a meeting records, the Record screen has Auto, Mic on and Mic off. Auto follows your mute in the meeting app; the other two overrule it for this recording. The saved mic track always keeps everything.
- When the app cannot find the mute button of Teams, Zoom or Google Meet, it now writes a line to the log saying why.

## 5.7.4

- A transcription that is running when the Mac goes to sleep, for example when the lid is closed, no longer loses words. Before, Super could come back with large parts of the meeting missing after the Mac woke up.

## 5.7.3

- Nothing new to see. Choosing a microphone is now checked automatically against device set-ups such as USB mics, Bluetooth headsets and speakerphones, and every release is replayed against real meetings before it ships.
- The app's log now records which version was launched.

## 5.7.2

- Choosing a USB microphone or the MacBook's built-in mic by name now works. Before, dictation and recording could hear nothing with one of those selected, unless the choice was System default.

## 5.7.1

- Changing a meeting's Microphone choice now re-runs it with the engine that made its transcript, so a Super transcript stays Super.
- The "Muted in" line on the Record screen is larger and easier to read.
- In a browser, only Google Meet's own microphone button counts as your mute. A video player's Mute button on another page no longer does.

## 5.7.0

- When you are muted in Teams, Zoom or Google Meet, your mic stays out of the live captions and playback, so people talking around you stay out of the transcript. Turn it off in Settings with Follow mute in Teams, Zoom and Google Meet.
- If you talk for a couple of seconds while muted, the saved transcript puts your speech back from where it started. Your voice print decides that it is you.
- Any meeting with a separate mic track, old ones too, has More, Microphone: everything from your mic, leave out when you were muted, only your voice, or nothing. Your original mic audio is kept, so any choice can be changed back.
- Google Meet is followed only while its tab is the one showing in its window.

## 5.6.0

- The player has a playback speed, from 0.75x to 2x, kept across launches, and skips 15 seconds back or forward.
- Import several files at once, and video files. Only a video's sound is kept, saved as .m4a.
- Share writes WebVTT subtitles with each speaker marked, and the transcript as Markdown.
- Cancel now stops a run during the speaker pass and the language check, and in Super it takes effect at once.
- Text before the first speaker label in a part is kept. It used to be lost when a model carried on the previous sentence.
- A real word in the last fifth of a second of a part is no longer read as silence.
- Dictation no longer opens the microphone a second time while a recording is still starting. It asks you to stop the recording first.
- Changing the microphone or headset during dictation no longer shifts the speed and pitch of what was captured.
- A hang in a speech engine no longer reloads an idle text model, and several parts timing out together share one reload.
- The command line tool gives correct exit codes for --help and unknown commands, and the assistant connection restarts cleanly after an update.

## 5.5.3

- Claude and Gemini answer again as text engines. Claude no longer gets a setting it refuses, and Gemini titles are no longer spent thinking before a word is written.
- Qwen3.5 9B downloads and installs: files in its subfolder used to fail every time.
- A part that hangs or runs out of time in Super is retried, then skipped with a note, and the rest of the run finishes.
- Dictation: "scratch that" from the Dictate pad never deletes text in another app, a password is never pasted as visible text after you leave its field, and prose is never typed into a password field.
- Dictation keeps 50% and players' as said, and "Actually," at the start of a sentence no longer deletes the sentence before it.
- Restoring an older output keeps it after a backup restore, merging two recordings keeps their tagged speakers apart, and renaming or deleting a folder no longer comes back after a restore.
- A meeting that fails to start no longer deletes the previous meeting's audio.
- Update waits while a call uses the Transcriberr Microphone, a cancelled quit no longer leaves the Update button stuck, and a second update check says one is already running.
- A greeting such as "Delhi Office" no longer names a speaker "Office".

## 5.5.2

- Live captions keep quiet speakers. Someone far from the mic used to lose whole sentences, and now their words come through while clicks and room noise stay out. This needs Keep sounds out of live captions, which is on by default.

## 5.5.1

- Live captions no longer turn a click or a breath into a stray word such as "Yeah." A speech check on this Mac looks at each phrase before the live engine reads it. It is on by default: Settings, Advanced, Engines, Keep sounds out of live captions.

## 5.5.0

- Ask your meetings: a new Ask button in the Library answers a question from all your transcripts, in English or Ukrainian, on this Mac. Every claim links to the moment it was said, and when the recordings don't answer it, it says so. Find stays as it was.
- Ask also answers "what did Anna say last week?": it reads only that person's lines from those dates.
- A long press and a right-click on a transcript line offer the same actions: play from here, edit, copy with speaker and time, mark their lines, split here, and who said it. Speaker chips and Library rows gained Rename and Copy.
- How they compare in Settings is now a dropdown; searching opens it.
- Split parts keep the date of the meeting they came from, and merging them back keeps them in order. After a split, Return keeps the original.
- Settings… and ⌘, open the new Settings in the window, and the Help menu leads somewhere.
- Words that named the old model are gone, the hotkey hints follow Tap or Hold, and Stop says "save" when nothing will be transcribed.
- Settings has a search field: type a word and only the matching settings show, with folded sections opened.
- Settings has a Normal and an Advanced view. Normal shows what most people change; Advanced shows everything. Search always looks through everything.
- You can ask Settings for a change in your own words, such as "turn off the echo filter". The on-device model proposes the changes, nothing changes until you press Apply, and Undo is offered afterwards. API keys, cloud engines, AI-assistant access and anything you type by hand stay hand-only.
- People pages show more honest talk time: a short reply no longer counts as the half minute its transcript line spans.
- A stray unnamed voice (a few "mm-hm" split off by the speaker separation) no longer counts as one more participant, which made a quiet side of a one-to-one look like it dominated.
- Parakeet UK and Whisper UK look for new versions once a week instead of every day.

## 5.4.1
- Transcription works without an internet connection again. Whisper went online to Hugging Face every time it loaded, even with the model already downloaded, and when Hugging Face did not answer the whole Super run failed. A downloaded model now loads straight from disk.

## 5.4.0
- New text models, chosen by a blind test on real Ukrainian and English meetings: Gemma 4 26B (the best, for Macs with 32 GB or more), Qwen3.5 9B (the fastest at cleanup and dictation) and Gemma 4 E4B (the small one). They write summaries, titles, briefs and dictation polish, and settle Super's disputed words.
- Settings → Models has two picks: one for Super and one for everything else. A chart compares the three on quality in Ukrainian and English, speed and memory, and the ⓘ explains how to pick.
- With either Gemma model, summaries and minutes of hour-long Ukrainian meetings come out in Ukrainian and in full. Before, the old engine often wrote them in English or returned nothing. Qwen can still answer a Ukrainian summary in English.
- After the update, download a model in Settings → Models; the app asks once. The old Gemma files (about 6 GB) are removed.
- The Gemma 4 audio engine is gone. It was never the default and made words up; recordings set to it use Parakeet.
- Arrows and symbols in summaries show as →, ≥ and × instead of "$\rightarrow$".
- Needs macOS 26.4 or later. On an older macOS the in-app update says so and keeps the current version.

## 5.3.1
- Echo removal keeps working on calls where you do most of the talking. Before, the cleaned microphone track could be thrown away and the other side's words transcribed as yours.

## 5.3.0
- Built in Swift 6 language mode: data races and audio-thread crashes found by the stricter compiler are fixed.
- Dictate links (transcriberr://dictate) only write to the Dictate screen, and a Settings switch turns them off.
- Passwords never go to a cloud engine and never stay on the clipboard; links in model output open only web and mail addresses.
- People: honest talk time, where each name came from, a "Confirmed only" filter, names you set are never overwritten, Undo for Done, faster pages.
- Calendar picks the invite that matches the recording, not the one with the longest overlap.
- Voice enrollment accepts speech without pauses.
- A sample-rate change in the middle of a meeting no longer breaks the recording.
- About a hundred smaller fixes across speech, audio, export, merge and split, fonts and the command line.

## 5.2.2
- Super no longer pads a short line with earlier parts of the conversation. When the combined reading comes out much longer than either engine's reading, Super keeps the better engine's text instead.

## 5.2.1
- Recordings with no language picked use Whisper UK when the speech is Ukrainian. Before the run, Whisper reads the language of the five loudest 30-second stretches; when at least half are Ukrainian, the run switches to Whisper UK.
- Recordings set to Ukrainian and English use Whisper UK too. It reads English better than Whisper large-v3 on the meeting test set, and mixed Ukrainian-English speech as well.
- The menu bar's dictation menu has a Language choice (Auto-detect or one language), the same as Settings → Dictation.
- Settings → Models shows "Whisper UK (large-v3 turbo)" instead of "Whisper Whisper UK", and a recording's saved versions name the Whisper model the run actually used.

## 5.2.0
- Ukrainian recordings use Whisper UK, a Whisper large-v3 turbo trained further on 617 hours of Ukrainian speech, both in the Whisper engine and in Super. On eight real Ukrainian meeting slices Super makes 14.8% word errors instead of 17.4%, and finishes in 11 minutes instead of 55.
- The model (1.6 GB) is downloaded from Hugging Face the first time a Ukrainian recording needs it, each file checked against its published hash, and updated the same way as Parakeet UK.
- Settings → Whisper models has a third choice, Ukrainian, next to English and Other languages. Whisper UK only serves Ukrainian; other languages keep Whisper large-v3.

## 5.1.4
- The echo filter in meetings (Settings → Audio Input) is turned off once, also for those who had it on. Measured over 30 meetings, the transcript has as little echo without it, while every meeting with it lost short pieces of audio and on the MacBook microphone it could silence you, in Teams and in the recording. You can turn it back on, and it stays on.

## 5.1.3
- Open a recording the Library search found and the words you searched for are marked in its transcript. It scrolls to the first match, and a bar steps through the matching lines (Previous, Next, Hide).
- You → How you speak covers all your meetings, not the latest 30, so every language you speak in two meetings or more is in the menu (Ukrainian was missing). Recordings of under 80 words, such as microphone tests, no longer count as meetings.
- Goal charts show a dot per meeting since the goal was set, filled green when that meeting met it, with the goal line labelled and the first and last dates.
- The tiles say what each number measures, and "About these numbers" explains which meetings and lines count and how the language is decided.

## 5.1.2
- "Merge with…" opens a picker instead of a menu of every title: the recordings closest in time come first, each with its date, its distance from this one and its length, and you can search. Return only merges a recording you picked.
- With the Transcriberr Microphone on, recording a meeting no longer turns on Apple's echo filter by itself; it only shares the filter a call on the Transcriberr Microphone already uses. A call app still set to your Mac's microphone keeps working.
- If a call starts using the Transcriberr Microphone while a meeting records with its own echo filter, the call gets your plain microphone until the recording ends, instead of a second filter on the same mic.
- Sound you play from Transcriberr during a call stays in the recording again when the Transcriberr Microphone is off.
- Stopping a transcription while it removes echo stops it straight away.

## 5.1.1
- When no microphone is chosen in Transcriberr, the Transcriberr Microphone now opens the system default the usual way. It used to ask for that microphone by name, which some USB microphones (a webcam's, for one) refused, and it then fell back to the default anyway.

## 5.1.0
- Echo from the MacBook speakers is handled with your voice print. After a meeting, where the voice print says it is you, your words are never muted, including the start of a sentence; where it is clearly someone else's voice coming back through the speakers, the echo stays out. On the test calls about half the echo bursts are gone and fewer of your sentence starts are cut off. The voice print has to be enrolled, and it only applies to meetings transcribed from now on.
- New, off by default: the Transcriberr Microphone for calls (Settings → Audio Input). Transcriberr runs Apple's echo filter on your microphone and gives the cleaned sound to Teams, Meet or Zoom through its own microphone device, so the call and the recording both get echo-free audio without the two apps fighting over the mic. It needs a small audio driver, installed once from Settings with your admin password, and the call app's microphone set to "Transcriberr Microphone". If Transcriberr quits, the device goes away and the call app falls back to another microphone; quitting during a call asks first.
- The Settings window opened from the menu is readable again when macOS is in dark mode.

## 5.0.7
- The echo filter in meetings is off by default. With the call on the MacBook speakers it could silence your microphone in Teams, so the other people could not hear you, and the recording lost your voice as well. It can still be turned on in Settings, which now says what it can do to the call.
- When the echo filter is on and you connect AirPods or other headphones during a meeting, it now turns off for the rest of the recording instead of starting again.
- Transcriberr now builds with Swift's complete concurrency checking and no warnings. Recording, decoding, voice matching and downloads are marked to run off the main thread, so they keep the window responsive.

## 5.0.6
- The knowledge base tools (MCP and transcriberrcli kb) now say which calendar meeting a recording was matched to: its title, start and end time, and who else was invited.
- transcriberrcli keeps its Documents folder permission across updates, so macOS asks once instead of after every new build.

## 5.0.5
- When the GPU is busy and the text engine moves to the CPU, it now uses about 9 GB instead of growing past 100 GB, which could make the whole Mac swap. A request too long for the CPU engine fails with a message and is tried on the GPU again next time.
- ⌘⌫ in a text field deletes to the start of the line again. Choosing Delete Recording… from the menu still deletes the selected recording.

## 5.0.4
- Switching the voice model back after a stopped rebuild no longer leaves people with an empty voice. They are rebuilt from their recordings.
- Your own voice only learns from readings made with the built-in voice model, and the High accuracy model works through one batch at a time.
- Add person: closing the sheet or pressing Cancel while the microphone starts now stops it, and a double click starts it once.
- Improve from my recordings keeps the samples it learned while it ran and skips recordings that were transcribed again during the run.
- Forget on a voice sample asks first. A deleted person's page falls back to the overview.
- Person pages and the overview reload only when something they show changes, and briefs no longer show the same commitment or question twice. Talk share counts everyone who spoke.
- Naming missed recordings at launch skips dictation, checks each recording again just before naming it, and tries each one only once.
- The speaker sheet no longer repeats a Sounds like row, Open their page ends a step-through, and Same person as... updates the exported transcript file.
- Merging speakers with the same name waits for a running transcription to finish.
- When the text engine runs on the CPU, a slow answer gets four minutes before it is treated as stuck, and a stuck check never loads a second copy of the model next to it.
- A Parakeet UK update that was withdrawn on Hugging Face is never installed.

## 5.0.3
- Transcriberr gives back the memory its text engine used three minutes after the last use, whatever used it: people briefs, the speech coach, presets, titles or dictation polish. Before, it stayed loaded until the next transcription, often several gigabytes for hours.
- When the GPU is busy and the text engine falls back to the CPU, it now stays on the CPU for ten minutes instead of reloading the model for every request. Reading a person's meetings while the GPU was taken could load it a dozen times and use tens of gigabytes.
- Memory the engine freed is returned to macOS straight away, and the engine is released when macOS reports that memory is running low.

## 5.0.2
- The meeting's calendar invite now helps name people. A saved person who is on the invite is recognised a little more readily than someone who is not.
- In a call with up to three other people, when voices account for everyone but one speaker and one person on the invite, that speaker gets that person's name.
- Who is this? lists the people on the invite who are not named yet, so naming a speaker is one click.
- Name them says what it does: Name all 5, one by one. It opens Who is this? for each unnamed speaker in turn.

## 5.0.1
- Naming missed recordings at launch now only touches recordings that still have the name Transcriberr gave them ("Meeting" or "Recording" and a date). In 5.0.0 it also renamed last week's recordings that already had a name, and would have done so at every launch.

## 5.0.0
- People has its own place in the sidebar. Each saved person gets a page with every recording they speak in, how long they talked, and the last thing they said there. Click a recording to open it at their first line.
- Each page shows how sure Transcriberr is of finding that person, as a percentage and Learning, Good or Strong. It explains why: how much of their speech was learned and from how many recordings, how alike the samples are, how close they sound to anyone else saved (you included), and how clearly they matched lately.
- Improve from my recordings, on the page, picks the best of the meetings the person is already named in, takes their longest clean stretches, and keeps the result only if it makes them easier to tell apart. Recording them reading is still there, under Why this percentage. A voice keeps up to 120 samples taken from every recording in proportion, so one long meeting no longer pushes out the voice heard elsewhere. Every sample of their voice is listed with where it came from, and one that has someone else in it can be forgotten without starting over. The sample that sounds least like the rest is marked.
- When a speaker sounds like someone saved but not clearly enough to name, their page asks "Was this them?". Listen, then answer Yes to name the speaker and add the voice, or No so that speaker is not asked about again.
- Find people, on the new overview, listens to every recording you already have, names the people it is sure of and asks about the rest. Run it once after updating, and after training someone.
- Renaming a person renames them in every recording too, saved versions included. Two entries for the same person can be merged into one, with their voices and history.
- What they said, on each page, covers their last meeting, the last week or the last month. It opens with what they mainly said in each meeting, then what they committed to, the questions they left open, and their latest word on each topic. Something they promised again in a later meeting shows once, from the newest. Read their meetings reads the last month and always their latest meeting; Refresh reads only what is new. Each item opens the recording where it was said, can be marked done, and the chosen period can be copied as text. It uses your text engine; with a cloud engine the page says that their lines are sent to it.
- How they speak: talk share, pace, longest turn, questions and cutting in, measured from the transcripts over their last 10 meetings, and how the words split between them, you and others in meetings you share.
- The overview shows who you met most in the last 30 days, open commitments across everyone, and the voices waiting for you to confirm.
- People you meet often, on the overview, suggests who to add: voices that come back in at least 3 of your meetings in the last 90 days that sound like no one saved, and names you typed in several recordings that have no saved voice. Listen, type who it is and Save, and they are named in every one of those recordings with their voice learned from them. Find people collects these voices as it goes.
- You, at the top of People, measures how you speak in meetings: talk share (against a fair share, so a 1:1 and a group of six count alike), pace, longest turn, cutting in, questions, fillers and hedges, per language for English and Ukrainian. Your microphone's lines count as yours whatever name they carried. Speech engines leave many fillers out, so those read low.
- Set goals picks up to two things to work on from your last ten meetings, worded by your text engine with tips from your own lines. The numbers alone decide progress: a goal is reached when met in 3 of your last 4 meetings, rethought when it has not moved in 6 meetings or 3 weeks, and replaced after two rethinks. A reached or replaced goal rests three weeks before it can come back. The page says when a goal is due for an update; the text engine only runs when you click.
- Your own voice has the same confidence score, and Add a reading adds to it instead of starting over.
- Deleting a person also deletes what was read from their meetings, including a read still running.
- A voice is only ever added to a person when it clearly sounds like them: at least 0.45 like their saved voice and 0.10 more than like anyone else saved, you included. This holds for every way of training, Merge too, and a new person from several recordings uses only the recordings that agree.
- Add person finds the person for you: type a name and Transcriberr lists the recordings they are named in, then learns from the five with the most of their speech, using their longest clean stretches.
- Voices in meetings recorded with the call on its own track are learned and matched from that track. Before, your microphone's lines overlapped almost everyone else's, so their voices often could not be learned at all.
- Two speakers of one recording with the same name are one person: hand-tagged lines and a diarized speaker called the same are joined, so a meeting no longer shows two of the same name.
- People in a meeting are a row above the transcript: each speaker's name, or "Speaker 2 · who?", a tick when their voice is saved, and how much of the meeting they talked. When some speakers have no name, a line above says so and Name them goes through them one by one, with Skip for anyone you don't know.
- Clicking a speaker opens one Who is this? sheet: listen to them, see which saved people they sound like and how much, type a name or pick a saved person, and choose whether to remember their voice. Same person as… joins two speakers that are really one, and Open their page goes to the person.
- Opening a recording from someone's page marks their lines, with Previous, Next and Show all to step through them.
- Only one line is highlighted as playing. On meetings recorded with the call on your Mac, two or three lines could light up at once.
- Deleting a recording or a saved version now asks first. Restore is off while a transcription runs, so a restore can no longer be mixed into a run.
- Fixed a crash when a person page reloaded while their voice was being learned, and made Merge and Split safe if a recording is deleted while they work.
- Clearing the Library search shows everything again at once. "Dictation" can no longer be used as a folder name, and recordings can no longer be filed into dictation history by mistake.
- Refresh all, on the overview, reads everyone's meetings from the last month one person at a time. Open commitments there now covers the last month too.
- A percentage that is high but held at a lower level now says why, for example while someone sounds close to another saved person.
- Learning the same speaker of a recording again replaces what was learned from it, so one meeting can no longer count twice towards a voice.
- Who is this? reads the speaker's own voice before naming them, warns when the name you picked is someone this speaker doesn't sound like, and moves on to the next speaker after a voice is refused instead of trying again.
- Add person starts from their recordings; recording a reading is the second choice.
- Record shows Starting… while the microphone gets ready, so a second press no longer stops the recording it just started.
- Disabled buttons look disabled.
- File > Delete Recording… (⌘⌫) deletes the recording open in Library, after the same confirmation.
- People are matched on 3 s of their speech instead of 1.5 s: the length their voices are learned from, and about twice as reliable. Every threshold was measured again on 381 clips of 23 people from real meetings.
- Fixed voice measurements that came out wrong whenever the voice model was given one or two pieces of audio instead of three: most matches had one or two such misreadings mixed in.
- People you meet often keep getting easier to find: a clear match adds that meeting to their voice, through the same sameness check. Turn it off in Settings › People with Keep learning from meetings.
- Settings › People › Voice model: High accuracy uses SimAM-ResNet100, trained on VoxBlink2, a 100 MB download. On the same clips it told people apart about twice as well. Switching rebuilds every voice from the meetings it was learned from, and switching back is instant. The model is licensed CC BY-NC-SA 4.0, for personal, non-commercial use.
- Recording titles describe what a meeting was about. They used to come from the first few lines, usually the greetings ("Happy Friday Work Updates"); now the text engine reads slices from across the whole recording and is told to name the subject. This applies to recordings transcribed from now on.
- Settings › AI assistants: switch off Let AI assistants read my library, and Claude and other assistants connected to Transcriberr see no tools and cannot read anything. One already connected is refused at its next request. The section also shows when an assistant last read the library.
- Settings sections fold away: click a section's title, and the app remembers which ones you keep open. Style & vocabulary starts folded. Learned names and your word choices are now small chips instead of one row each, with Show all for the rest.
- Buttons across the app are now real buttons to VoiceOver and other accessibility tools; before, many could be read but not pressed. Pause and Stop on the Record screen included.
- A recording whose transcription finished without getting a name, for example because the text engine could not run at that moment, is named the next time Transcriberr starts, for anything from the last week. When naming fails, the log now says why.
- Parakeet UK keeps itself up to date. Once a day, when update checks are on, Transcriberr asks Hugging Face whether a newer release of the model is out, downloads it in the background next to the one in use, checks every file against the fingerprint Hugging Face publishes for it, and switches to it the next time Transcriberr starts.
- This brings version 2 of Parakeet UK: better in meetings and in English than version 1, and it keeps English sentences inside Ukrainian speech more often.
- Super now pairs Whisper with Parakeet UK when you have not chosen its engines. Parakeet v2, the English-only model, is no longer downloaded unless you pick it.


## 4.7.0
- Ihnatov Parakeet UK is now an engine of its own, next to stock Parakeet v3. It is Parakeet v3 fine-tuned for Ukrainian, and it downloads on first use (about 630 MB) from huggingface.co/ihnatov-yuri/parakeet-tdt-0.6b-v3-uk, so a new Mac gets it like the other speech models. Every file is checked against its fingerprint before it is used.
- Pick it in Settings → Engines for transcription, live captions, dictation or as one side of Super. In Super it now counts the same as Whisper in Ukrainian; stock Parakeet v3 still counts half there.
- If Parakeet UK was copied over Parakeet v3 by hand, Transcriberr moves it into its own place, puts stock Parakeet v3 back from the saved copy, and switches every setting that used it to Parakeet UK, so your transcripts come out the same as before.

## 4.6.0
- Meetings recorded with the call on your Mac's speakers no longer play the other people back twice. Transcriberr now runs Apple's echo filter, the one calls in FaceTime and Teams use, on your microphone while a meeting records. Before, short bursts of echo got through every 15 to 20 seconds and sounded like doubled syllables.
- Your own words stay whole when you talk over someone. In the test, every word said over the call came through and none of the call's words did.
- The filter is off with headphones, where there is no echo. While it runs, other apps play about 4 dB quieter; that ends when you stop recording.
- Settings → Audio input → Echo filter in meetings turns it off. Dictation is unchanged.

## 4.5.3
- Clicking anywhere on a line of the transcript now jumps the audio to that line. Before, a click on the words themselves was taken as the start of a text selection, so only clicks beside the text worked.
- The jump lands exactly on the line and the highlight moves straight away, also while playback is paused.
- Right-click a line and choose Copy line to copy its text. The prose view is still fully selectable.

## 4.5.2
- Settings → Audio input → People has Add person. Record the person reading a short passage at your Mac, or pick them as a speaker in one of your recordings, and Transcriberr learns their voice. Recordings made after that name them on their own.
- The speakers above a transcript now say that clicking one also lets you remember their voice.
- Tag who said each line in the transcript itself. Click the name above a line (or "Who said this?" on a line without one), or right-click the line, and pick a speaker of the recording, one of your saved people, or a new name. Only that line changes, and lines you tag are never renamed by a later voice match.
- When Whisper runs out of time on a part of a recording (the Mac was busy), that part is tried once more. If it still has no text, the run says how many parts are empty instead of leaving silent gaps. In Super, Parakeet's reading of such a part stands, and Whisper is no longer asked to read it a second time.
- An audio file that cannot be decoded now says why, with the reason from each of the two decoders that tried it. A file that AVFoundation refuses to open now always gets the second decoder.

## 4.5.1
- When a fine-tuned Parakeet v3 is installed in place of the stock model, Transcriberr shows its name instead of "Parakeet v3" (for example Ihnatov Parakeet UK).

## 4.5.0
- Transcriberr can learn the people you talk to. In a recording, click a speaker's name, type who it is and press Remember this voice. Later recordings name that person on their own. Saving the same name from another recording adds it to their voice, so they are found on calls and in the room alike.
- Settings → Audio input → People lists everyone saved, to rename or delete. The voices stay on this Mac, outside Time Machine, and deleting one removes it. A recording made before someone was saved can be named with Find people next to its speakers.
- Generating a summary or any other output again no longer throws the old one away. History in the output tab lists every earlier one, with the engine and prompt that made it. Restore any of them; the one it replaces stays in the list.
- Each preset keeps its earlier prompts: the ones each run used, the ones you keep with Save version, and the state before a reset or restore. Restore any of them from History in the preset. A deleted preset you added can be brought back.
- Share → Export to a folder writes everything about a recording into one folder: the transcript, every saved version, each output with its earlier ones and their prompts, the presets' prompts, and with audio if you choose. A manifest lists every file with its checksum.
- You can add your own post-processing presets. Settings → Post-processing presets → Add preset gives a new one with its own tab in every recording, next to Summary and Minutes. Write what you want from the transcript, for example a read of how each speaker argues, and press Generate in that tab.
- Every preset can be renamed, duplicated, moved up or down (its tab moves with it) and deleted. Duplicate a built-in to start from its prompt without changing the original.
- A preset runs either as an analysis, which reads the transcript once and writes about it, or as a rewrite, which gives back the whole transcript changed, as Clean does.
- A prompt without {transcript_with_speakers} still gets the transcript, added at the end, instead of running on nothing.
- Deleting a preset keeps the outputs it made; their tab stays in the recording. Restore built-in presets brings back the shipped ones and no longer deletes the presets you added.
- Restoring an older version in Versions now keeps the transcript you are leaving as a version of its own ("Before restore"). Corrections you typed since the last run were lost before.
- A correction that cannot be saved now says so and leaves your text in the editor. Before, the editor closed as if it had saved.
- Gemini and OpenAI answers that stop early, cut off at their length limit or by a filter, now show as a failure you can retry, and the previous output stays. Before, half a summary could be saved as the whole one.

## 4.4.1
- Short replies from the other side of a call ("Yes", "Добре", "Yeah") are kept again. Since 4.3.3 a reply of one or two words between two stretches of you talking was taken for noise and deleted. Now only words read into silence, or a quick "uh-huh" misheard as a number like "100%", are left out.
- In a recording made on one track, with your voice print set up, you are found even when you said only a few seconds, such as one question in a long talk. Since 4.3.3 those few seconds could be given to someone else, and another person's few words could be given to you.
- Detail → Versions names the Whisper model a run used again ("Whisper large-v3 turbo compressed"), not just "Whisper".

## 4.4.0
- Whisper now has two models: one for recordings in English and one for every other language. English uses large-v3 turbo compressed by default, which makes Super about four times faster in English (under a minute for five minutes of meeting) with the same accuracy. Other languages keep large-v3, the only model that stays accurate in Ukrainian.
- If you had picked a smaller Whisper model, it now serves English and other languages go back to large-v3. Both choices are in Settings → Engines.
- The engine menus list Whisper once; the model follows the recording's language.

## 4.3.4
- The Transcriberr connection for AI assistants (MCP) keeps working after an update: it notices the new version and restarts itself, instead of failing with "Could not open the database" until it was reconnected by hand.

## 4.3.3
- Meetings no longer list extra speakers who said three words. The speaker detection splits off a few seconds of someone's voice in most meetings; those scraps now go back to the person they belong to. A two-person call shows two people again.
- "GUEST" is gone from meetings with several people: a line the speaker detection did not place gets the voice nearest to it, and one-word noise in silence ("100%", "0%") is removed.

## 4.3.2
- If your voice print does not match the microphone of a meeting (enrolled on the laptop, the meeting on AirPods, or a cold), the meeting no longer loses your words: it falls back to how meetings worked before the voice print. A reading that sounded mixed is no longer saved as your print.
- Short answers ("yes, Tuesday works") are no longer dropped from your side of a meeting transcribed without word timings.
- Picking a Whisper model while a transcription runs no longer switches models halfway through it. An English-only Whisper model is not used for other languages, the model a run is using cannot be deleted, and without internet a missing model is replaced by one on this Mac.
- Calendar invites from colleagues' shared calendars, subscribed calendars and meetings you declined are no longer used.
- Deleting or switching off the benchmark stops the clips still being written. Clicking the second underlined copy of a word changes that copy.

## 4.3.1
- Names from a calendar invite no longer make ordinary words win Super's vote: an attendee called "Kees van der Berg" or "Will Smith" used to tip every "van" or "will" the engines disagreed on.
- Clicking a disputed word back now always leaves no rule behind, and takes back only the vocabulary entry the first click added.
- Settings → Your benchmark has an off switch and a Delete button, and says plainly that a corrected line keeps a copy of its audio.
- Two quick edits of the same line no longer record your first edit as the engine's text.

## 4.3.0
- Your corrections become a benchmark. Every line you fix is kept as a checked reference: its audio (all tracks of a meeting), the text you approved and what the engine first wrote. More ⋯ → Mark transcript as checked adds a whole transcript. It lives in Documents → Transcriberr Backups → benchmark, next to your transcript backups.
- Settings → Style & vocabulary → Your benchmark shows how much checked speech you have per language and how far the engine's text was from yours.

## 4.2.0
- Meetings start with what your calendar knows. Before a recording is transcribed, the invite it was made in (its title, the people invited and the names in its notes) becomes vocabulary for that run, together with the names that keep coming up in your earlier meetings with the same people. The recording's header shows which invite was used.
- Transcriberr asks for Calendar access when you start your first meeting recording. Only recordings made in the app use it (not imported, merged or split files). Turn it off in Settings → Engines → Use the meeting's calendar invite. Nothing leaves this Mac.

## 4.1.0
- Super shows where its two engines disagreed. Words they heard differently have a dotted underline; hover to see the other reading, click to use it instead, click again to switch back.
- Your choice teaches the app: when the engines split the same way again, Super picks what you picked. Names and terms you choose ("Kaiko", "KimKim") also join your vocabulary. Settings → Style & vocabulary → Your word choices lists every choice, and one click takes a wrong one back.

## 4.0.0
- Your voice print. Read a short passage aloud once (Settings → Audio input → Your voice) and meetings find you on the microphone by your voice instead of by how loud the mic is.
- On calls with headphones, nothing you said is removed for being quieter than the other person.
- On calls without headphones, the other person's voice leaking into your microphone is no longer written under your name, however clearly the mic heard it, and what you say while talking over someone stays.
- When the call sends your own voice back, those lines are recognised as yours: a repeat of what your mic already has is removed, anything else moves to your name.
- Recordings with one track (a recording made in the room, an imported file) name you too: the speaker who sounds like you gets your name instead of a number. When nobody clearly does, the speakers keep their numbers.
- Without a voice print, meetings work as before.
- More Whisper models: large-v3 turbo, compressed large-v3 and turbo, distil-large-v3 (English), medium and small. Pick one in Settings → Engines; download or delete them in Settings → Models. large-v3 stays the default.

## 3.17.4
- On calls with headphones, Super no longer deletes what you said. 3.17.1's filter for invented text could remove a quarter of your own words when the other person was louder than you; it now applies only when your microphone mostly picked up the speakers, and never to words the microphone heard clearly.

## 3.17.3
- While Super runs on a call without headphones, the live transcript no longer shows your side full of repeated words ("So. So. So.", "I'm going." over and over) and the other person's echo. It gets the same cleanup the finished transcript gets.

## 3.17.2
- Your answer no longer prints before the question it answers when Whisper adds a few words the other engine did not hear.
- Single echoed words of the other person ("architecture") no longer appear as lines of their own under your name, while a word you repeat after them stays.
- On calls without headphones, short garbled lines of echo under your name are removed.

## 3.17.1
- On calls without headphones, your side of the transcript keeps only what you actually said. Whisper no longer fills the quiet stretches of your microphone with invented sentences ("Hello, I'm Joe", "Welcome to the music hall") or repeated words ("Silence. Silence.").
- Short echoes of the other person ("We are", "have 17") no longer appear under your name and no longer stretch your line across their answer.
- Your own first words stay when the other person happens to say the same word at the same moment.

## 3.17.0
- Meeting transcripts read in the order things were said. Your replies sit after the question they answer, and the other side's sentences are no longer cut in half by your lines. Before, both sides came in 26-second blocks that overlapped.
- Several people on the other side of a call get separate turns. Before, everyone who spoke within the same 26 seconds was given one name.
- On calls without headphones, fewer of the other side's words show up under your name, and runs like "So. So. So." or "Silence. Silence." are removed from your side.
- Older meetings keep their transcript until you run Super on them again.

## 3.16.1
- Switching Live off and on again during a recording works: captions carry on below the earlier text. Before, they stopped for the rest of the recording.
- Live captions no longer stay empty when one reading of the audio gets stuck: a reading that takes longer than 10 seconds is dropped and the audio is read again.
- The live panel says "waiting for audio" until the first sound arrives, and live reconnects to the recording by itself if nothing arrives within 5 seconds.

## 3.16.0
- Live captions show the whole conversation while you record, not just the last few words. Text appears as it is spoken, in a lighter shade until the sentence is finished, and the panel keeps the newest line in view.
- Live captions work in meetings again, and switching Live on during a recording starts it straight away. Before, the switch only took effect from the next recording.
- Captions follow pauses in speech instead of cutting every five seconds, so words are no longer split in half.
- Super waits while you record. When meetings follow each other, the previous meeting's Super run no longer keeps three to four processor cores busy during the next call; it carries on as soon as you press Stop.
- The record screen uses less processor time while recording: the level meter no longer redraws the whole screen 30 times a second.

## 3.15.10
- Meeting playback no longer plays the other person twice when you use speakers instead of headphones. When the echo is too unsteady to cancel (a Bluetooth speaker, for example), your microphone is now muted while only the other side talks and opens again as soon as you speak. On two real calls the echo dropped from 8-10 dB to 20-24 dB below their voice.
- The old fallback let the full echo through whenever the speaker was loud.

## 3.15.9
- Super no longer freezes the Mac on long meetings. Whisper goes back to the Neural Engine, as before 3.13.0 (the GPU setting made two long runs freeze the screen).
- A chunk that Whisper keeps failing is given up after 100 seconds and Parakeet's reading is used, instead of the engine being rebuilt over and over and the chunk being lost. Whisper also retries a doubtful chunk twice instead of five times.
- A slow Whisper chunk is logged with how long it took and how many retries it needed.

## 3.15.8
- Closing the lid during a recording pauses it, and opening the lid carries on in the same recording. The record screen then says "Paused while your Mac slept" with the times.
- After a Super run, a short message on the recording says when Whisper first heard a different language than the one it transcribed in, for example "Whisper first heard Norwegian Nynorsk in 4 parts, and transcribed them as English."

## 3.15.7
- With two or more languages selected (for example English and Arabic), Super no longer reads English speech as Arabic. When Whisper's first guess was a language you had not selected, the choice between yours was effectively alphabetical. It now uses Whisper's real confidence for each of your languages.
- Arabic on Auto is now rescued from Whisper's Maltese and Persian guesses as 3.15.1 intended. The rescue never fired before.
- A cancelled transcription is now recorded in the log.

## 3.15.6
- Under-the-hood stability work: code that could be reached from two threads at once is now locked or kept on the main thread. The project builds with no compiler warnings, the first step towards Swift 6's data-race checking.

## 3.15.5
- Dictation held for another app expires after ten minutes, so old text no longer appears in a chat or document you have since moved on to. It is never pasted into a password field, and "scratch that" can take it back.
- Running the test suite next to the app no longer starts a second dictation hotkey, touches your library or writes into your log.

## 3.15.4
- Dictation you speak while you are in another app is no longer lost. Passages recognized while another app is in front wait for the app you started in and paste, in order, when you switch back to it.

## 3.15.3
- An idle Transcriberr no longer uses 15-30% of a CPU core: the pulsing dots on the Record, Dictate and Run transcription buttons stopped animating while nothing is running.

## 3.15.2
- Long recordings in a chosen pair of languages are again read window by window, so a recording that switches language keeps both.

## 3.15.1
- Arabic is no longer lost when the language is on Auto: Whisper's habit of calling it Maltese and spelling it in Latin letters is corrected, and Parakeet's Latin guesses no longer outvote a real Arabic reading. With two or more languages selected, Whisper now chooses only among those, never another language.

## 3.15.0
- A recording cut short by a crash is repaired on the next launch and comes back in the library as "Recovered recording" or "Recovered meeting".
- Unplugging the mic during a meeting now stops the meeting and saves everything recorded so far, instead of showing RECORDING over a dead device.
- The first words of a meeting are no longer muted by echo cancellation.
- When speaker detection fails, a transcript keeps its chunks instead of collapsing into one block.
- Password-field dictation types exactly what you said, with no added space or capital, and never lands in the Dictate pad or stays on the clipboard.
- OpenAI dictation works in German, French, Spanish, Italian, Portuguese and Polish.
- Update now waits if you start recording while it downloads, and a double click no longer starts two installs.
- Audio stops when you close or delete the recording that is playing.
- Merging a just-stopped recording waits for its compression, so the merge never reads a file being deleted.
- A merge lands in the folder of the recording you started it from.
- Cancel is honoured at once during Super arbitration, model downloads and transcription waits.
- Subtitle (SRT) times are rounded to the millisecond, and empty cues are left out.
- Downloaded models are left out of Time Machine backups; they download again on demand.
- API keys pasted with a trailing newline or space now work.
- The CLI: `kb help` works without a database, `kb search` takes several words, `--since` accepts a plain date, and the MCP server follows JSON-RPC more strictly.

## 3.14.3
- The same app as 3.14.2 under a new number, and the first release that installs itself: 3.14.2 updates to it with one button.

## 3.14.2
- Update installs a new version with one button, in the sidebar, in Settings, Updates, and in Check for Updates.
- The download is checked against a signature made with the author's own key before anything is installed, then the app reopens as the new version. Library, settings and permissions stay as they are.
- Update waits while you record or dictate. A running transcription starts again after the update.

## 3.14.1
- The same app as 3.14.0 under a new number, published so that 3.14.0 has a newer release to find and the update notice can be seen working.

## 3.14.0
- Transcriberr can tell you when a new version is out. It asks once, on first launch, and does nothing until you say yes.
- The check asks GitHub for the newest version number once a day and compares it on this Mac. The request is the same from every Mac and carries nothing about you.
- A notice in the sidebar links to the release page. Check for Updates in the app menu and Settings, Updates check by hand.
- About now shows what changed in this version, with links to the story of how the app was built and to ihnatov.nl.

## 3.13.1
- A stuck Whisper, Parakeet or Gemma engine now recovers on its own, without reloading the others.
- Transcript text appears in order while the first pass is still running, and chunks finished before a failure are kept.
- Background Super refinement carries on after the app restarts.
- Dictation into a password field is pasted and nothing else: no history, backups, preview or HUD text.
- The sidebar and the MCP server report the real app version.
- Smaller fixes to the meeting mix, mic downmix, waveform loading, Super text and folder splits.
