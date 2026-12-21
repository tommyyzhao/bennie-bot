# Simulated Discord

Tests never touch Discord. `ns_discord` ships a simulator built on
`baml.http.Server`; the real client is pointed at it through `discord.api_base`
and the gateway URL it returns.

## Surface the simulator implements

| Real route | Behavior |
|---|---|
| `GET /gateway/bot` | Returns the simulator's own WebSocket URL |
| Gateway socket | Sends Hello (op 10); answers Heartbeat (op 1) with Ack (op 11); accepts Identify (op 2) and Resume (op 6); emits `READY`, then `GUILD_CREATE` for each guild on Identify; emits `MESSAGE_CREATE`, `MESSAGE_DELETE` and `MESSAGE_DELETE_BULK` |
| `POST /channels/{id}/messages` | Records the post, returns a message object with a fresh id |
| `POST /channels/{id}/attachments` and the upload `PUT` | Records the upload |
| `PUT /channels/{id}/messages/{id}/reactions/{emoji}/@me` | Records the reaction |
| `GET /channels/{id}/messages` | Pages seeded history, newest first, honoring `before` and `limit` |
| `POST /channels/{id}/typing` | Accepted and ignored |
| `GET /files/{id}/{name}` | Serves the bytes behind an attachment URL the simulator handed out |

## Controls for tests

- `sim.say(channel, author, text, is_bot, extra = {...})` emits a `MESSAGE_CREATE`; `extra` overrides wire fields such as `type`, `mentions` and `member`, and `sim.extras` does the same by message id for history pages.
- `sim.posts(channel)` lists what the bot posted, in order.
- `sim.drop_socket()` closes the gateway to exercise resume.
- `sim.fail_next(route, status, retry_after)` makes one request fail, to exercise rate limits and errors.
- `sim.seed(channel, messages)` loads history for import tests.
- `sim.join(guild, channels)` lists `channels` in `guild` and emits its `GUILD_CREATE` now. `SIM_GUILD` starts out listing the test and debug channels; a channel no guild lists still sends messages as part of `SIM_GUILD`.
- `sim.delete(channel, ids)` emits `MESSAGE_DELETE` for one id and `MESSAGE_DELETE_BULK` for several.

## The test every change must keep green

Inject each failure kind (model error, tool error, media error, upload error,
heartbeat error, gateway drop) and assert that `sim.posts` for the normal
channel contains only persona text.
