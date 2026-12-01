## Unreleased — test(trigger): the webhook test's time note now matches how long it really takes

The webhook test said it takes about 12 seconds. Since webhooks gained event text on 2026-11-29 it takes up to 22.5 seconds, so the nightly check flagged it on 14 runs. The note now says 22.5 seconds. Only the test's header comment changed.
