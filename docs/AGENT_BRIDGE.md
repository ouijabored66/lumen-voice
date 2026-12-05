# Lumen agent bridge

Lumen posts what you said and, if you set an inbox, reads the answer back. Grok Bot and a custom agent use the same JSON.

## Send

`POST` the webhook URL. Body:

```json
{"message":"What is the weather?","reply_id":"<uuid>","source":"lumen-voice","sent_at":"2026-12-05T10:00:00Z"}
```

`reply_id` is created once on the phone and stored in the Keychain. Grok Bot also sends `Authorization: Bearer <key>` and `X-Automation-Key: <key>`. A custom agent can set one header name and value instead. A probe uses `"source":"probe"` and can be ignored.

Reply in the same response when you can:

```json
{"reply":"It is sunny."}
```

or `{"replies":[{"id":1,"text":"It is sunny.","created_at":"2026-12-05T10:00:01Z"}]}`. Lumen speaks that at once. The inbox can stay empty.

## Inbox

Optional. `GET {inbox}/replies/{reply_id}?after={id}&wait=25`

```json
{"replies":[{"id":1,"text":"It is sunny.","created_at":"2026-12-05T10:00:01Z"}]}
```

Hold the request until a new row exists or 25 seconds pass. If you ignore `wait`, return immediately. Lumen then asks once a second for a minute.

`GET {inbox}/health` should return any HTTP 2xx. A 404 on the bare inbox URL is fine when `/replies/...` returns 2xx.

## Reference bridge

`docs/agent_bridge.py` is one Python file. It needs only the standard library.

```bash
export OPENAI_API_KEY=...          # or ANTHROPIC_API_KEY
export LUMEN_MODEL=gpt-4o-mini     # or claude-sonnet-4-5
python3 docs/agent_bridge.py
```

It listens on `http://127.0.0.1:8788/`. In Lumen choose Custom, set the webhook to `http://127.0.0.1:8788/webhook`, and leave the inbox empty. The POST response is the spoken reply.
