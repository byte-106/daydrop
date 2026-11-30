# daydrop

**One small drop of data per day.**

**Repo:** https://github.com/byte-106/daydrop

A silent, boot-time downloader that grabs a **small fixed number of files per login**, sequentially, with resumable downloads, a live log, and a desktop notification when each file finishes.

It was built for slow/capped connections: instead of hammering your line for hours (or seeding a torrent), it downloads e.g. 2 × 500 MiB per restart and then gets out of the way.

## Features

- Runs **outside the boot transaction** via a systemd user timer, so it can never block or break boot.
- Downloads `PARTS_PER_BOOT` files per boot/login (default: 2), one after another.
- **Always exits 0** — crashes, signals, DNS failures and bad files are logged, not propagated.
- Uses `curl -C -` for resume; keeps the `.part` file if a download is interrupted.
- Retries transient network errors up to 3 times, refreshing cookies between attempts.
- Live log (`IGTA5.txt`) refreshed every 2 seconds with size and speed-friendly progress.
- Desktop notification per completed file.
- Automatically disables its own timer/service after the last file.
- Optional headless-Firefox cookie refresh for sites with a JavaScript challenge.
- No terminal window, no visible app.

## Quick start

```bash
git clone https://github.com/byte-106/daydrop.git daydrop
cd daydrop

cp urls.example.txt urls.txt
# edit urls.txt with your own direct download URLs

cp config.env.example config.env
# adjust PARTS_PER_BOOT, MODE, etc. if needed

./install.sh
```

That's it. On each login the timer waits ~90 seconds, then the downloader runs quietly in the background.

To watch progress:

```bash
cat IGTA5.txt
# or live:
watch -n 2 cat IGTA5.txt
```

## URL format

One URL per line. Blank lines and lines starting with `#` are ignored. Add `#filename` to choose the saved name and the resume marker:

```text
https://example.com/files/bigfile.part001.bin#bigfile.part001.bin
https://example.com/files/bigfile.part002.bin#bigfile.part002.bin
```

## Configuration

Copy `config.env.example` to `config.env`. All values are optional.

| Variable | Default | Meaning |
|---|---|---|
| `WORK_DIR` | script directory | Where files, logs and cookies live |
| `URLS_FILE` | `$WORK_DIR/urls.txt` | URL list |
| `LOG_FILE` | `$WORK_DIR/IGTA5.txt` | Live log / summary |
| `MODE` | `direct` | `direct` or `challenge` |
| `PARTS_PER_BOOT` | `2` | Files downloaded per login |
| `BASE_URL` | auto | Site base for `challenge` mode |
| `COOKIE_NAME` | `cf_clearance` | Cookie to wait for in `challenge` mode |
| `DNS_HOST` | from first URL | Host used for network-readiness wait |
| `EXPECTED_MAGIC` | empty | Required file prefix, e.g. `Rar!` |
| `SYSTEMD_UNIT` | `daydrop` | systemd unit name / notification title |
| `TEST_BYTES` | empty | Testing only: fetch only N bytes per file |

### Modes

- **`direct`** — URLs point straight at the files. No browser is launched; `curl` alone is used. This is the simplest and recommended mode.
- **`challenge`** — URLs are pages protected by a JavaScript challenge. `browser-cookie-helper.js` opens the first URL in headless Firefox, waits for the configured cookie, exports a curl cookie jar, then the script resolves each page to its final file (HTMX-style `Hx-Redirect`). Requires Node.js, Firefox and `sqlite3`.

## systemd units

`install.sh` generates and enables these user units:

- `daydrop.timer` — `OnBootSec=90s`, triggers the service
- `daydrop.service` — `Type=oneshot`, idle I/O, no timeout, errors suppressed

Because the service is `static` (no `default.target.wants` symlink), it is not part of the boot transaction. Even a total failure cannot delay your desktop.

To remove it:

```bash
./uninstall.sh
```

## Safety / privacy

`urls.txt`, `config.env`, `cookies.txt`, `.firefox-profile/`, logs and downloaded files are all in `.gitignore`. Do not commit real URLs, session cookies, or personal progress files.

## Testing safely

Set `TEST_BYTES` in `config.env` to e.g. `1048576` and run the service manually; it will fetch only 1 MiB per file and advance the log. Remove the setting and the test files before real use.

## License

MIT — see `LICENSE`.
