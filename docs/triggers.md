# Signed event triggers

`5dive trigger` turns an authenticated external event into an ordinary task. The receiver does not start an agent (unless a webhook asks for it, see [Start at once](#start-at-once)): it verifies the exact request bytes, records and deduplicates the delivery, evaluates the configured rule, and ends at the existing queue. Heartbeat routing, gates, verifier handoffs, and traces then work exactly as they do for any other task.

## Configure a GitHub trigger

Generate a high-entropy webhook secret and pass it on stdin so it never appears in the process list:

```sh
openssl rand -hex 32 | sudo 5dive trigger add github \
  --name=github-issues \
  --event=issues.labeled \
  --repo=acme/app \
  --where='label.name == "5dive"' \
  --role=engineering \
  --task-title='Review labeled GitHub issue' \
  --secret-from-stdin
```

Configure the GitHub webhook URL as `https://agents.example.com/hooks/github-issues`, choose `application/json`, paste the same secret, and subscribe only to Issues events. GitHub deliveries must include `X-Hub-Signature-256`, `X-GitHub-Delivery`, and `X-GitHub-Event`; an `issues` event is matched with its authenticated payload action as `issues.labeled`.

## Configure a generic signed webhook

```sh
printf '%s\n' "$WEBHOOK_SECRET" | sudo 5dive trigger add webhook \
  --name=payment-failure \
  --event=payment.failed \
  --role=support \
  --max-pending=25 \
  --secret-from-stdin
```

The sender POSTs JSON to `https://agents.example.com/hooks/payment-failure` with:

- `X-5dive-Signature-256: sha256=<hex HMAC-SHA256 over the exact body>`
- `X-5dive-Event: payment.failed`
- `X-5dive-Delivery: <globally unique sender delivery ID>` (or `Idempotency-Key`)

If neither delivery-ID header is present, 5dive falls back to a payload hash plus an hourly bucket. A sender-provided unique ID is strongly preferred because its idempotency does not depend on timing.

### Any event, plain text

A webhook trigger made with `--event='*'` takes any event (GitHub triggers still need an exact event). The `X-5dive-Event` header is then optional and is recorded as `webhook` when absent. The body may be JSON or plain text, so a signed `curl -d 'call the customer back'` works. The task carries the event's text under `Event text (untrusted):`, below the untrusted-content notice:

- a JSON object: the first non-empty string among `text`, `message`, `body`, `content`, `description`, `title`, `subject`, else the whole object as compact JSON;
- any other JSON value: its compact JSON;
- a form-encoded body (`name=Anna&message=Hello`, or nested keys like `message[add][0][text]=Hello`): the message text first, found by the same names, then every other field as `key: value`;
- anything else: the bytes as UTF-8 text.

Control characters other than newline and tab are removed and a very long text is cut short. Without `--task-title`, the task is titled by the first line of the text, shortened if long (no `Webhook:` prefix: the body still opens with the untrusted-content warning). The signature is still checked on the exact bytes before anything is read.

### A token instead of a signature (phone platforms)

Some senders can add a header to their request but cannot sign its body: a phone assistant's tool on Vapi, ElevenLabs or Retell. Make the trigger with `--auth=bearer`, then set the header `Authorization: Bearer <secret>` in the platform's tool or server settings:

```sh
openssl rand -hex 32 | tee /dev/stderr | sudo 5dive trigger add webhook --name=phone-calls \
  --event='*' --assignee=jane --auth=bearer --secret-from-stdin
```

- Only a trigger made with `--auth=bearer` takes a token. Any other trigger refuses one, even the right one.
- The signed form (`X-5dive-Signature-256`) still works on a bearer trigger.
- The mode is kept in a root-only file next to the secret. It is not in the task database, so editing that database cannot switch it on.
- The token is never stored. A delivery keeps the HMAC of its bytes instead, so `trigger replay` checks it the signed way.
- A wrong or missing token gets the same `404 not found` as an unknown name.
- The secret is sent as a header, so it must be 16 to 256 printable characters with no spaces. `rotate` keeps the mode and applies the same rule.

What a caller said is found inside each platform's wrapper, then filed under `Event text (untrusted):`. The caller's number, when the platform sends one, goes on a `Caller:` line:

- Vapi: a tool call's arguments, or the end-of-call report's summary;
- ElevenLabs: a server tool's parameters (the body itself), or the post-call summary;
- Retell: a custom function's `args`, or the call summary.

### A link that carries its own secret (amoCRM, simple forms)

Some services take only an address: they can neither sign a call nor add a header. Make the trigger with `--auth=link`, and the secret becomes the last part of the link:

```sh
SECRET=$(openssl rand -hex 32)
printf '%s\n' "$SECRET" | sudo 5dive trigger add webhook --name=amo-messages \
  --event='*' --assignee=jane --auth=link --secret-from-stdin
echo "https://agents.example.com/hooks/amo-messages/$SECRET"
```

Paste that one link into the other service. Anyone who has it can file tasks, so treat it like a password.

- Only a trigger made with `--auth=link` takes one. Every other trigger refuses it, even with the right secret, and a link trigger takes no bearer token. The signed form still works on it.
- The secret must be 32 to 128 letters, digits, `-` or `_`. `rotate` applies the same rule and ends the old link at once.
- A wrong link gets the same `404 not found` as an unknown name. The secret is never in the task, the delivery log or 5dive's own logs; it is kept in the same root-only file as any other trigger's.
- **A retry makes one task.** Such a sender gives no delivery ID, so a call is known by the message ID in its body (`message_id`, `message.id`, amoCRM's `message[add][0][id]`), else by its exact bytes, for 24 hours. The same words a day later are a new message. A send while the trigger is off, or one that failed, does not count.
- **The answer comes within 2 seconds.** If the server is still busy after 1.5 seconds, the sender hears `202` with `"outcome":"received"` and the task is made right after.
- On a 5dive server the web front must keep `/hooks/` addresses out of its logs first. `add --auth=link` refuses until a server update has set that up, and `trigger ls --json` lists `link` in `auth_modes` once it has. **Behind your own proxy, turn off its access log for `/hooks/`** (see below).

In amoCRM, subscribe the link to incoming messages only. An outgoing-message event would make a task for each reply.

### Only some of the calls

One service often sends every channel's messages to the same address. To give each agent its own channel, make one webhook per agent and say which values of a field it takes:

```sh
printf '%s\n' "$SECRET" | sudo 5dive trigger add webhook --name=jane-max \
  --event='*' --assignee=jane --auth=link --secret-from-stdin \
  --where='payload.origin in ["pro.wappi.3"]'
```

- `payload.origin` is the field named `origin` at any depth of a JSON or form-encoded body (amoCRM's is `message[add][0][origin]`). Give more of the path to be exact: `payload.message.add.0.origin`.
- `== "value"` takes one value, `in ["a","b"]` up to 20. They match whole and exactly, capitals included; a number or `true` is compared as it is written. There are no patterns.
- Several `--where` must all match. If a call has the field more than once, one match is enough.
- **A call that does not match** is answered `202`, so the sender does not try again. It makes no task and is `filtered` in `trigger deliveries`, with the value it had: a quick way to learn what a service calls its channels. A plain-text body has no fields, so it never matches.
- Repeats are still dropped per webhook: two webhooks that take the same message each make one task.

`trigger ls --json` lists each webhook's `filters`, and says `can_filter_payload` where the server knows the option. To change a filter, remove the webhook and make it again.

### Start at once

A new task normally waits for the agent's next queue check. For work someone is waiting on, make the webhook with `--start-now` (any kind of webhook, not GitHub):

- **An idle agent starts on the task at once.** The sender is answered first.
- **A busy agent is not interrupted.** The task is its next, ahead of its other work, urgent tasks included, and starts within seconds of the agent being free. An agent in the middle of a chat counts as busy.
- **Several calls in a row** start one after the other, in the order they came, whatever their priority.
- **An agent that picks its own next task** sees the same order: `task ls --assignee=<agent>` lists these tasks first, marked `todo (start now)` (`start_now` in `--json`), and `task start` on another task names the one that should go first.
- A task gets this once. Starting, closing or delivering it ends it, so a task put back in the queue waits its normal turn.
- An agent whose queue is paused, whose account has run out, or that is held by the pacing floor is not forced. The task waits, and is first when work resumes.

`trigger ls --json` says `start_now` for each webhook, and `can_start_now` where the server knows the option. How a webhook signs in (`auth`) and whether it starts at once are kept in a root-only folder: run `sudo 5dive trigger ls` or `show` to see them. Without sudo both read `unknown (needs sudo)`, `null` in `--json`, which does not mean off. To change it, remove the webhook and make it again.

## Serve behind HTTPS

The built-in receiver is HTTP and defaults to loopback:

```sh
sudo 5dive trigger serve --listen=127.0.0.1:8740
```

Run it under your process supervisor and terminate HTTPS at the existing reverse proxy. An nginx location can be as small as:

```nginx
location /hooks/ {
    access_log off;              # a link webhook's address holds its secret
    client_max_body_size 1m;
    proxy_connect_timeout 5s;
    proxy_read_timeout 30s;
    proxy_pass http://127.0.0.1:8740;
}
```

Expose only `/hooks/`; `/healthz` is intended for a local health probe. There is no unauthenticated task-creation route. The receiver requires `Content-Length`, caps the body at 1 MiB globally (and at the trigger's lower `--max-bytes` value), and times out incomplete requests.

## Operations and security

```sh
5dive trigger ls
5dive trigger show github-issues
5dive trigger deliveries github-issues
sudo 5dive trigger disable github-issues
sudo 5dive trigger enable github-issues
printf '%s\n' "$NEW_SECRET" | sudo 5dive trigger rotate github-issues --secret-from-stdin
sudo 5dive trigger replay 42
sudo 5dive trigger rm github-issues
```

`trigger rm` (also `remove`, `delete`) deletes the trigger, its signing secret (and a bearer or link webhook's auth-mode file), its delivery log and its saved payloads. A later call to `/hooks/<name>` gets the same 404 as a name that never existed. Tasks the trigger already made stay. Removing a trigger that is not there is a no-op, so a retry is safe.

Signing secrets and authenticated raw payloads are owner-only files below `/var/lib/5dive/triggers`; the group-readable task database stores references and bounded normalized metadata, not secret values. Invalid signatures are recorded without parsing or preserving the body. Replay uses the sender's original signature and the normal verification path, so it cannot bypass authentication; rotation may intentionally make an older delivery unreplayable.

A valid signature authenticates the sender, not the payload's instructions. Every task body marks event content as external and untrusted, and rules support only exact event/action matching plus small equality filters for `label.name`, `branch`, `actor` and, on a webhook, [a field of the body](#only-some-of-the-calls). No payload field is interpolated into a command.

`--max-pending=N` applies backpressure using the number of still-open tasks created by that trigger. `--on-overflow=park` (the default) records excess delivery work without spawning another task; `fail` instead returns a conflict. Both outcomes remain in `trigger deliveries` and the local UI's Triggers view.
