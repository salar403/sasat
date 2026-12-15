# start my day

This launcher opens the Codex thread named **start my day** for this project, or creates it if needed. Each run sends `tell me current timestamp` and prints Codex’s reply.

## Setup

Use a Linux host with Bash 4.3 or later, `jq`, `flock`, and a current Codex CLI. To schedule the job, the host also needs a running cron service and the `crontab` command.

Sign in to Codex as the user whose crontab will run the job. Copy the environment template from the project directory if you want to configure the launcher.

```sh
codex login
cp .env.example .env
```

| Environment variable | What to set |
| --- | --- |
| `START_MY_DAY_TIME` | Optional. Daily time in 24-hour `HH:MM` format. Defaults to `07:30` in the cron host's local timezone. |

Keep `.env` local. Use one `NAME=value` setting per line. Existing shell environment variables take precedence. If you already have a saved Codex login, you can run without creating `.env`.

## Schedule with cron

Set the daily time in `.env` using 24-hour local time.

```dotenv
START_MY_DAY_TIME=07:30
```

Apply the schedule to your user crontab.

```sh
bash start-my-day.sh
```

This installs or updates one marked entry in the current user's crontab. Run it again after changing the schedule or the Codex executable, home, or model. The scheduled job appends replies and errors to `.start-my-day.log` in the project directory. Use `crontab -l` to view the entry. If you use an API key for cron, put it in `.env` so the scheduled job can read it.

To send the prompt immediately, run `bash start-my-day.sh --run`. The launcher prefers the most recently updated active thread with the exact title in this project. If it only finds an archived match, it restores and reopens it.
