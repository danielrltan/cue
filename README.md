# Cue

Floating panel for meetings and interviews. It listens to the call, catches questions, and answers from your own markdown notes with DeepSeek Flash. Transcription runs on your Mac (Apple SpeechAnalyzer); only the question, recent transcript and matched note text go to DeepSeek. One Swift file, no dependencies.

## You need
- macOS 26 or later (for on-device transcription)
- Xcode or the Command Line Tools (`xcode-select --install`) for `swiftc`
- A DeepSeek API key from platform.deepseek.com
- A folder of `.md` notes. An Obsidian vault at `~/Obsidian Vault` works as is; any other folder works too (see Settings).

## Setup
1. Save your key: `echo 'sk-...' > ~/.deepseek-key && chmod 600 ~/.deepseek-key`
2. Write `About Me.md` at the top of your notes folder: school, jobs, projects, numbers, how you'd answer "tell me about yourself". Cue puts it into every answer, so anything about you that isn't in your notes, it won't claim.
3. `./build.sh` builds it, installs it to /Applications and opens it. After that, open Cue from Spotlight like any app.
4. Allow the Microphone prompt, and turn Cue on under System Settings › Privacy & Security › Screen & System Audio Recording, then quit and reopen Cue.

build.sh signs with your Apple Development certificate if you have one, so the screen-recording permission survives rebuilds. Without one it signs ad hoc, and you have to turn the permission off and on again after each rebuild.

Debugging: `open --env CUE_DEBUG=1 --stderr /tmp/cue.log /Applications/Cue.app` logs capture status, transcripts and answers to that file.

## Use
- It answers on its own when someone else asks a question ("Them"). What you say ("Me") is used as context.
- Two-part questions are kept together, even if the second part comes a few seconds later ("...and how did you test it?").
- Behavioural questions ("tell me about a time...") come back as Situation, Task, Action, Result.
- Each meeting is a session: it starts when Cue opens or when you pick Clear Conversation in the menu bar (a check mark confirms it), and a new one starts by itself after 20 minutes of silence. Cue keeps a running summary of the meeting, so follow-ups like "that number you mentioned" work.
- `⌘[` answers whatever was just said, for questions it missed.
- `⌘]` (Answer my words): press, say your question (or a statement like "to clarify, you want me to... correct?"), then press `⌘]` again to send it. Only words you say between the two presses count, timed word by word.
- `⌘\` show/hide (or hover the notch until it swells, then click), type a question and `⏎`, `esc` hide. The panel wraps around the notch: the wave sits in the space left of it (green bars are the meeting, amber bars are you, yellow dots when it's quiet; click to pause, which turns the mic and meeting audio off) and the source notes sit right of it.
- Hover over the panel and hold `↓` / `↑` to scroll the answer smoothly; a tap moves a short step. Cue only takes the arrow keys while the pointer is over it.
- The answer box is editable: click into it to type or paste your own notes. The next answer replaces whatever is there.
- `⌘=` / `⌘-` in the panel, or Text Size in the menu bar, changes the text size.
- Window Size in the menu bar sets the width: Small, Default, Large or Extra Large. You can also drag either side to any width (it stays centred under the notch); double-click a side to reset. The height stays fixed so answers stay near the top of the screen.
- The waveform icon in the menu bar has Show, both answer shortcuts, Listening, Show Transcript (off by default), Text Size, Open at Login and Quit.
- Orange text means "not backed by your notes": a second check marks lines about you that your notes don't support, and numbers that appear nowhere in the notes or conversation. Don't say orange lines as fact.
- Without headphones your mic hears the meeting too; Cue drops mic lines that repeat what the meeting audio just said.

## Settings (`defaults write com.local.cue <key> <value>`)
- `vault`: notes folder (default `~/Obsidian Vault`). Only `.md` files are read.
- `profile`: your About Me note, relative to the vault (default `About Me.md`). Notes in the same folder rank higher in search.
- `skip`: top-level names to ignore (default `Claude Repos CHANGES.md INDEX.md`), e.g. `defaults write com.local.cue skip -array Archive`
- `hideFromShare`: hides the panel from screen sharing and recordings (on by default; `false` shows it, e.g. to screen-record Cue itself).
- `model` (default `deepseek-flash`), `baseURL` (default `https://api.deepseek.com`). Any OpenAI-compatible endpoint works.
- To keep one note out of answers (a mock script, a draft), add `cue: skip` to its frontmatter.

## Terminal
- `Cue.app/Contents/MacOS/Cue --toggle`: opens or closes the running Cue; `--clear` clears the conversation; `--capture` does what `⌘]` does
- `Cue.app/Contents/MacOS/Cue --search "question"`: matched note chunks
- `Cue.app/Contents/MacOS/Cue --ask "question"`: streams an answer, prints time to first token
- `Cue.app/Contents/MacOS/Cue --transcribe file.aiff`: transcribes a recording and marks the questions
- `Cue.app/Contents/MacOS/Cue --eval tests.json`: answers a list of questions silently and checks each answer. Format: `[{"q": "Where do you go to school?", "must": [["Western"]], "not": ["Toronto"]}]`. Each inner `must` list needs one match; `not` patterns must not appear. Patterns are case-insensitive regexes.
