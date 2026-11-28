# PocketMai for Pebble Time 2

A C watch app for the Pebble Time 2 (`emery`). It shows the PocketMai logo,
uses the watch microphone for dictation and displays the agent's text reply
on a scrollable screen. PebbleKit JS runs inside the Pebble phone app and
relays AppMessage requests to PocketMai over phone loopback.

## Build and install

Install Node.js and the [current Pebble SDK](https://developer.repebble.com/sdk/).
From the repository root, run:

```sh
make pebble
```

The package is `PebbleApp/build/PebbleApp.pbw`. From `PebbleApp`, install it
using the Pebble mobile app's developer connection (`pebble install --cloudpebble`),
or try the watch UI with `pebble install --emulator emery`.

## Pair and use

The watch sends AppMessage over Bluetooth to the Pebble mobile app. PebbleKit
JS then sends HTTP requests to PocketMai at `127.0.0.1:21739` on the same phone.

1. In PocketMai, enable the bridge. On iOS, open **Settings**, expand **Prompts**
   under **Agent**, and tap **Pebble**. On Kotlin Android, open **Settings →
   Pebble**. In the Pebble phone app, open the PocketMai watch app's page and
   allow **Local Network**.
2. In PocketMai's Pebble settings, tap **Pair a Watch**, then choose **Pair
   Phone** on the watch. Confirm that the six digits on both screens match
   before approving on the phone. To change watches, use **Forget Watch**.
3. Mark up to eight user prompts as favorites on iOS, or add up to eight
   named messages in Android's Pebble settings. Select **Refresh Prompts** on
   the watch after editing them.
4. Select **Talk to the Agent**, speak and confirm the system transcription,
   or select a preset to send it directly. Scroll the reply with Up and Down.
   **New Watch Chat** starts a fresh chat on the next turn. **Refresh Prompts**
   also checks for a pending reply after a disconnect.

Keep PocketMai open on the phone during use. Its **Keep Awake** setting can
prevent the screen from locking. The Pebble phone app must remain connected to
the watch. System dictation depends on the Pebble phone app's transcription
support and connectivity. Model and tool approval behavior is handled by
PocketMai. Full replies and conversation history are saved in the phone app.
