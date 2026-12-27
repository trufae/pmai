# ailogic report — 2026-12-28

## Summary

Reviewed CLI /voice from startup through subsequent turns, context reset and process cleanup. ✅ All seven findings below are resolved.

## aireview

✅ Approved after fixes. The final two entries cover issues identified during verification of the reset changes.

## Findings

@@@task
# 🔴 ✅ Text history entered voice requests

The startup fork and subsequent requests copied the text transcript and active goal. This could fill the voice context before the first utterance.

## Trigger
Start voice in a long chat, then speak after changing tabs.

## Suggested Commit Message
Keep /voice context separate from text exchanges and goals

## Suggested Fix
Build both requests from active instructions and owner settings, removing the text goal.

```ws-block:reference
filePath: MaiCore/Sources/MaiCLI/REPL/REPLLoop.swift
lineRange: 3797...3809
context: voiceRequest
```
@@@

@@@task
# 🟠 ✅ Reset left voice memory active

A successful reset changed the text session while voice retained its exchanges and recognition vocabulary. A late reply could restore old context.

## Trigger
Reset the owning chat between voice turns or during a reply.

## Suggested Commit Message
Reset voice context with the owning chat

## Suggested Fix
Clear owner voice memory and apply the same exclusions to any pending reply when it finishes.

```ws-block:reference
filePath: MaiCore/Sources/MaiCLI/REPL/REPLLoop.swift
lineRange: 6035...6044
context: handleChatEdit
```
@@@

@@@task
# 🟠 ✅ Queue length shifted the transcript boundary

Counting queued messages as instructions dropped the same number of entries from the start of voice history.

## Trigger
Deliver a queued message before the next utterance and inspect the following request.

## Suggested Commit Message
Preserve voice history when draining queued messages

## Suggested Fix
Record the instruction count before appending history and queued messages.

```ws-block:reference
filePath: MaiCore/Sources/MaiCLI/REPL/REPLLoop.swift
lineRange: 3850...3857
context: startVoiceTurn
```
@@@

@@@task
# 🟠 ✅ Job cleanup detached the voice agent

Between turns the supervisor marks voice complete. Clearing finished jobs could remove the process and cause the next turn to start at the root.

## Trigger
Run /jobs clear during capture and then submit speech.

## Suggested Commit Message
Keep active voice agents through job cleanup

## Suggested Fix
Keep the enabled voice process and its ancestors until voice stops.

```ws-block:reference
filePath: MaiCore/Sources/MaiCore/AgentSupervisor.swift
lineRange: 1058...1070
context: removableFinished
```
@@@

@@@task
# 🟠 ✅ Pending language settings reached active voice turns

The model received the saved language while audio input and output continued using the running session’s language.

## Trigger
Change voice.language and speak before restarting voice.

## Suggested Commit Message
Use the active voice language until restart

## Suggested Fix
Read the language from the active VoiceSession.

```ws-block:reference
filePath: MaiCore/Sources/MaiCLI/REPL/REPLLoop.swift
lineRange: 3839...3851
context: startVoiceTurn
```
@@@

@@@task
# 🟠 ✅ Reset discarded saved voice exchanges

Emptying the local history removed past exchanges from the supervisor transcript when the process ran again.

## Trigger
Reset voice context and inspect its stored transcript after a new utterance.

## Suggested Commit Message
Preserve stored voice exchanges across context resets

## Suggested Fix
Keep excluded messages in storage and supply only active messages to recognition.

```ws-block:reference
filePath: MaiCore/Sources/MaiCLI/REPL/REPLLoop.swift
lineRange: 4387...4412
context: handleTurnFinished
```
@@@

@@@task
# 🟠 ✅ Reopening a stopped agent restored earlier context

The supervisor still held an active copy of the pre-reset messages until the next voice request.

## Trigger
Reset the owning chat, stop voice, then reopen its agent through /subagents and send a message.

## Suggested Commit Message
Apply voice context resets to the saved agent transcript immediately

## Suggested Fix
Reset the supervisor transcript immediately and repeat on completion of an outstanding turn.

```ws-block:reference
filePath: MaiCore/Sources/MaiCLI/REPL/REPLLoop.swift
lineRange: 3774...3786
context: resetVoiceTranscript
```
@@@
