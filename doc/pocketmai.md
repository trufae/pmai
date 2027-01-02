[Documentation](README.md) · [Project home](../README.md)

# PocketMai on iOS

See the [feature overview](features.md) for device tools, documents, the browser,
and WebXDC apps, or [remote hosts](remote-hosts.md) to connect to a workstation.

## Hardware keyboards

With a Bluetooth or wired keyboard, the message field keeps focus after sending
or queuing a message. Return sends; Shift-Return inserts a newline. The on-screen
keyboard keeps its existing behavior.

Hold Command to see the available shortcuts for the current screen.

| Shortcut | Action |
| --- | --- |
| Command-N | New chat |
| Command-Option-N | New incognito chat |
| Command-L | Return to the message field |
| Command-comma | App settings |
| Command-Shift-comma | Chat settings |
| Command-K | Open the (+) message actions |
| Command-F | Find text in the current chat |
| Command-G / Command-Shift-G | Next / previous search match |
| Control-Command-S | Open/focus the sidebar; press again to close it |
| Command-[ / Command-] | Move toward folders/hosts or back toward the chat |
| Up / Down, then Return | Highlight and open an item in the focused sidebar |
| Escape | Close search, message actions, settings, or the sidebar |

Sidebar navigation shows an outline around the highlighted row and scrolls it
into view. It follows the displayed order, including pinned items, filters and
bookmarks. Arrow keys in text fields still edit text normally. Command-L returns
to typing from any sidebar.

For keyboard navigation of all buttons and forms, including settings and the
message actions popover, enable iOS **Settings → Accessibility → Keyboards → Full
Keyboard Access**. Use the system's Tab/Shift-Tab and activation commands there.

## Share a conversation between devices

Tap the chat title, or long-press a chat in the left sidebar, then choose
**Share...** and **AirDrop** or **Mail**. This sends a `.pocketmai`
conversation file. Open the received file
with PocketMai, choose its destination folder, and import it to continue chatting.
On a computer, import the very same file in pmai:

```text
/import ~/Downloads/My Chat.pocketmai
```

The file keeps the conversation and its embedded attachments, including tool
messages and nested subagent chats. It does not add the diagnostic report or
export your provider credentials. The receiving device uses its own configured
providers. Older `.pocketmai.json` conversation files remain importable; to send
to an older PocketMai version, rename the file to end in `.pocketmai.json`.

**Export...** offers readable copies such as Plain Text (.txt), Markdown, HTML and
Word. **Debug Report** is for troubleshooting; it is not needed to transfer a chat.

## Location

For a walking or driving guide on iOS, enable **Location** in the chat's tool
picker and allow location access when prompted. GPS is the default; each message
gets a fresh position, its accuracy, and measurement time in the AI's context.
Enable **Web Search** or **Browser** as well for nearby maps and information.
Location is sampled when sending messages while using the app, rather than
continuously tracked in the background. For a fixed place, turn off **Use GPS
location** in Settings → Tools → Contextual → Location and enter a manual location.
If access was denied, use **Open iOS Settings** there to restore it.

## Voice setup and privacy

Use device voices or configure a speech provider independently of your chat
model. Audio transcription stays on device by default; the resulting chat text
goes to your selected model provider.

See [OpenAI-compatible chat and audio server](audio-server.md) for CLI serving, native audio HTTP endpoints, and Groq transcription/voices.

### OpenAI text-to-speech

ChatGPT subscription sign-in provides the Responses API connection; it does not
provide Speech API access. Keep ChatGPT selected for chat and configure a separate
speech provider below. OpenAI speech requires an API key and separate API billing.
See the [ChatGPT plan endpoint contract](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference).

1. Open **Settings > Voices > Assistant** (or **User**). **Browse Built-in Voices**
   lists OpenAI voices even before you configure a provider. Tap **Add OpenAI Speech
   Provider**, or use **Settings > Providers > Add Provider**, choose **OpenAI API**,
   set the base URL to `https://api.openai.com/v1`, and save your API key using
   the provider's existing credentials form. Enable the provider. Adding it from
   Voices selects it for that role without changing your chat provider.
2. Open **Settings > Voices > Assistant** (or **User**) and select that provider.
   Its built-in voices are available immediately, without voice discovery.
3. Leave **Speech Model** at its `gpt-4o-mini-tts` default, or choose a supported
   TTS model, then select a **Voice**. The speech model is shared by roles using
   that provider and is independent of its chat model.
4. Tap **Test Voice** for a paid preview. **Speak Message**, **Speak From Here**,
   live conversation replies, and the `speak` tool use these same settings.

Long messages are divided into bounded requests and played through the existing
speech queue. Pausing while synthesis is pending keeps the returned audio paused.

These are AI-generated voices. OpenAI documents 13 voices for `gpt-4o-mini-tts`;
`tts-1` and `tts-1-hd` support a smaller set. Unsupported selections show an
error without switching voices. Compatible servers are selectable before discovery
and load `/voices` when selected. **Refresh Voices** reports discovery failures;
you can also enter a **Voice ID** manually for servers without a voice catalog.
Switching providers chooses an available voice instead of carrying an unsupported
voice from the previous provider. Returning from System preserves the saved voice.
Compatible servers retain custom speech model names; a blank speech model uses
their server default.
Existing compatible-provider configurations keep their previous synthesis model
when migrated. Airplane Mode retains the existing system-voice behavior.
See the [official TTS guide](https://developers.openai.com/api/docs/guides/text-to-speech).

As of October 17, 2026, OpenAI has announced retirement of `tts-1`, `tts-1-hd`
and the dated `gpt-4o-mini-tts` models on January 6, 2027. See
[OpenAI's deprecation notice](https://developers.openai.com/api/docs/deprecations#2026-10-01-text-to-speech-models).
Realtime speech is outside this integration.

### Voice input

Open **Voice Input** in the composer tools menu or tap the voice status while
recording. You can save and retry while the language list loads. **Live** shows
partial results as you speak with an installed Apple speech model on iOS 26+.
**File** transcribes the finished recording. If Live cannot start, PocketMai
tries File for that turn without changing your preference. On iOS 26+
use **Download a Speech Language** to add an offline model, then save. For
example, Catalan can use Apple Dictation while Spanish can use SpeechTranscriber.
The models available depend on the device.

With system speech, each reply follows the input language for that turn. Choose
a voice under **Voice Input > Spoken replies** to remember it for that language
and region across chats. A successful translation uses the target language.
With automatic input detection, PocketMai estimates the language on device
from the transcript. A selected online speech provider keeps its own voice.

To switch languages while listening, change **Language** in Voice Input and
tap **Save and Restart**. During playback, the language menu in the speaking
bar changes the current reply, including upcoming sentences. The next turn
follows its own input language again.

For multilingual recordings, choose a transcription provider such as Groq or
OpenAI and enable **Detect language automatically**. This leaves the language
unspecified for each recording. Detection and handling of mixed speech depend
on the provider. Turn it off to specify one language. The hints field accepts
preferred languages, names and technical terms. Speech providers are listed
using built-in catalogs, discovered voices and cached model metadata. A chat
model accepting audio alone does not establish a transcription endpoint.

### Voice privacy

Apple Speech stays on device by default. On iOS 26+ PocketMai tries installed
SpeechTranscriber and DictationTranscriber models. The older recognizer requires
Speech Recognition permission and checks offline support before use. Settings >
Voices > **Allow Apple Server Transcription** permits Apple to receive recordings
and imported audio if local recognition fails. Airplane Mode cancels Apple server
and provider transcription requests. Choosing a transcription provider sends
recorded and imported audio and optional hints to that provider.

For local chats, **Translate to** and **Correct words using chat context** are
off by default. Enabling either sends transcript text (including live partial
results) and hints to the Voice conversation agent or current chat model.
Correction also uses excerpts from up to four recent messages. Choose a fast
model for the Voice conversation task in Agents. Extra requests can incur
usage charges. The result replaces the dictated text before submission or
insertion into a draft. If processing fails, PocketMai keeps the original text.
Imported files and remote agent chats bypass this text processing.

Apple documents the guarantees in
[Asking Permission to Use Speech Recognition](https://developer.apple.com/documentation/speech/asking-permission-to-use-speech-recognition),
[`requiresOnDeviceRecognition`](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition)
and [`supportsOnDeviceRecognition`](https://developer.apple.com/documentation/speech/sfspeechrecognizer/supportsondevicerecognition).
This setting controls audio transcription; sending the resulting text to a chat
still uses that chat's selected model provider.

## CarPlay

See [CarPlay setup and usage](carplay.md) for the full checklist, build/signing details, and troubleshooting.

On iOS 26.4 or later, PocketMai can start or resume a spoken chat from the car
and run favorite user prompts with one tap. Mark favorites and grant microphone
access under Settings > CarPlay on the iPhone. If the selected transcription
backend needs Speech Recognition permission, grant it there as well.

Device builds require the
[CarPlay voice-based conversation entitlement](https://developer.apple.com/documentation/carplay/requesting-carplay-entitlements)
from Apple for `io.github.trufae.mai`. Once it is enabled, regenerate the app's
provisioning profile so it includes that capability. The PocketMai app target now
signs with `PocketMai/PocketMaiCarPlay.entitlements` by default, which includes
`com.apple.developer.carplay-voice-based-conversation`.

To build without CarPlay (for example, before the entitlement is approved for the
App ID/profile you are using), override the Xcode setting:

```text
POCKETMAI_ENTITLEMENTS = PocketMai/PocketMai.entitlements
```

For example, append `POCKETMAI_ENTITLEMENTS=PocketMai/PocketMai.entitlements` to an
`xcodebuild -project PocketMai.xcodeproj -scheme PocketMai` build. If you archive
with the CarPlay entitlements but your provisioning profile does not include the
CarPlay entitlement, signing/export will fail until the profile is regenerated.

Test with CarPlay Simulator and a supported iPhone, then in a parked vehicle.
With the iPhone locked, open PocketMai on CarPlay, ask two questions, end the
session, reopen it with Resume Conversation, and run a favorite. Check that
replies play through the car, the favorite returns to the menu without opening
the microphone, and disconnecting or switching away stops capture and playback.
