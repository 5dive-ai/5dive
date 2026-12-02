## Unreleased — feat(usage): limit alerts, one quiet heads-up per AI subscription

An owner can now hear when the team's AI subscription starts holding work, runs out, and is back, instead of finding out by hand. `5dive usage alerts` lists each subscription with its three choices; `5dive usage alerts set <account> --waiting=on|off --out=on|off --back=on|off` changes them. The default is «when it runs out» only.

It is one alert per subscription, never per agent: 28 agents on one subscription get one message. The Telegram message is edited as the state moves (waiting → paused until 14:00 UTC → back), a second crossing in the same window sends nothing, and the words carry no percentages. The heartbeat checks every tick; `5dive usage alerts check --dry-run` shows what would be sent.
