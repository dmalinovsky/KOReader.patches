# KOReader.patches
The patches I've created for [KOReader](https://koreader.rocks/).

## [2-auto-kerning-by-script.lua](2-auto-kerning-by-script.lua)

Sets Font Kerning on a reflowable book's first open (when no `copt_font_kerning` setting is saved yet) by sampling body text before rendering. Cyrillic-majority books get **Good** (`2`); English and all other scripts get **Best** (`3`). Manual per-book changes persist, and later opens skip detection.

## [2-auto-save-font-size.lua](2-auto-save-font-size.lua)

Keeps the CREngine font size global across all reflowable books (EPUB, FB2, MOBI, DOCX, HTML, TXT), similar to PBReader. Any font size change updates KOReader's `copt_font_size` setting, and opening any book (new or previously opened) applies that saved font size before rendering.

## [2-disable-sticky-keys.lua](2-disable-sticky-keys.lua)

This patch disables sticky keys — it's skipping duplicate keypresses of the same key within specified time interval. It's useful for the devices with hardware problems.

## [2-fb2-prettify.lua](2-fb2-prettify.lua)

Prettifies Russian typography and converts separator lines for UTF-8 `.fb2` and `.fb2.zip` books in place:

- **Tools > Prettify FB2** (with confirmation dialog): normalizes dialogue and inline em-dashes with NBSP, pairs guillemets and nested quotes across inline tags, converts triple dots to ellipses, replaces plain intra-word apostrophes (such as `O'Brian`) with typographic apostrophes (`O’Brian`), cleans up spacing across `<body>` text containers (`<p>`, `<v>`, `<subtitle>`, `<text-author>`, including `<title>` inside `<body>`), and converts `<p>` separator lines containing `***` (with or without spaces/NBSP inside) to `<subtitle>***</subtitle>` (skipping `<title>`). Skips `<description>`, `<binary>`, `<code>`, XML comments, CDATA, and XML tags/attributes.
- **Highlight > Convert to subtitle**: converts matching `<p>...</p>` separator lines (such as `***` or `+++`) inside `<body>` to `<subtitle>...</subtitle>`, trimming spaces/NBSP, unwrapping simple inline tags (`strong`, `emphasis`, `strikethrough`, `style`, `sub`, `sup`, `code`), preserving `<p>` attributes such as `id`, and skipping `<description>`, `<title>`, comments, and `<binary>`.

Both actions rewrite the file or archive atomically with `fsync` and reload the book at the current position.

## [2-fb2-to-epub.lua](2-fb2-to-epub.lua)

Adds a **Convert to EPUB** button to the File Browser long-press menu for `.fb2` and `.fb2.zip` files, converting the book to `<name>.epub` (EPUB3) in the same folder using [fb2cng](https://github.com/rupor-github/fb2cng) while keeping the original FB2. Prompts before overwriting an existing `.epub` and refreshes the File Browser after completion.

Install `bin/fbc`, `bin/fbc.yaml`, and `bin/default.css` from the binary archive into KOReader's data directory (for example `/mnt/ext1/applications/koreader/bin/` on PocketBook), or rebuild the slim ARMv7 binary (KFX and PDF engines omitted to stay small) via:

```bash
./tools/build-fbc-armv7.sh
```

## [2-fm-unopened-filesize.lua](2-fm-unopened-filesize.lua)

Shows the file size on the second line of CoverBrowser's detailed list view for unopened books whose progress line is blank (such as reflowable EPUB/FB2 books when sorted by date). Leaves opened books, unopened PDFs/DjVus with page counts, folders, and rows that already display the size on line 1 unchanged.

## [2-open-url.lua](2-open-url.lua)

This patch adds a new context menu item to open the selected text as an URL in the browser. Sometimes books don't have URLs formatted as hyperlinks, and this way one can open them regardless.

## [2-pb-color-ratio-refresh.lua](2-pb-color-ratio-refresh.lua)

This patch adds block-ratio HQ color threshold for PocketBook Color devices, so the HQ update is called only when there's enough color content on the screen (7.5% by default, copying KOReader image detection algorithm).

## [2-pb-frontlight-sync.lua](2-pb-frontlight-sync.lua)

This patch handles frontlight toggle events via PocketBook hardware button, updating KOReader's status bar using PocketBook's InkView library. It checks hardware frontlight state on `Input:waitEvent` returns with a 2.0 s deadline cap (no idle `scheduleIn` loop, so hardware auto-standby stays enabled under PR #16604), plus a short post-wake burst.

## [2-pb-open-drm-native.lua](2-pb-open-drm-native.lua)

Opens `.acsm`, `.lcpl`, `.lcpdf`, and DRM-protected EPUB (`rights.xml` or `license.lcpl`) and PDF (`/EBX_HANDLER`, `/Adobe.PubSec`, or `/Adobe.APS`) books in PocketBook's native reader (`/ebrmain/bin/eink-reader.app`) via InkView `OpenBook`. Leaves KOReader running in the background so closing PBReader returns you to KOReader, and refreshes the File Browser after `.acsm` or `.lcpl` fulfillment. Enable KOReader's "Show unsupported files" File Browser setting to list `.acsm`, `.lcpl`, and `.lcpdf` files.

## [2-pb-patch-sync.lua](2-pb-patch-sync.lua)

Adds a **Sync user patches** action under *Tools* (and as a bindable Dispatcher action) on PocketBook devices. When triggered, it connects to Wi-Fi, checks this repository on GitHub for new, updated, or removed patches (comparing file size and Git blob SHA-1, verifying downloaded SHA-1 and Lua syntax, and updating `.disabled`/`.old` patches in place while keeping them disabled), powers Wi-Fi back off, asks for confirmation before deleting removed patches, and prompts to restart KOReader when anything changed.

## [2-pb-send-to-pocketbook.lua](2-pb-send-to-pocketbook.lua)

Adds a **Send-to-PocketBook sync** action under *Tools* (and as a bindable Dispatcher action) on PocketBook devices. When triggered, it connects to Wi-Fi, runs PocketBook's `send_to_pb.app`, powers the Wi-Fi radio back off afterward, refreshes the File Browser if open, and shows a success or failure toast.

## [2-pb-syslogger.lua](2-pb-syslogger.lua)

Zero-UI PocketBook logger that persists incremental `dmesg` output and compact memory, RSS, battery, and uptime summaries to `syslogs/current.log` (with `fsync` and a 512 KiB rolling cap). Rotates logs on kernel `boot_id` change to `boot-YYYYMMDD-HHMMSS.log` or `boot-YYYYMMDD-HHMMSS-unclean.log` (keeping the last 5 boots) so logs from before an unexpected restart survive reboot. Uses `Device.input:waitEvent` with `CLOCK_BOOTTIME` throttling and `tickAfterNext` flushes instead of long-running `scheduleIn` timers, avoiding drift and sleep wakeups.

## [2-reader-header.lua](2-reader-header.lua)

Fast, LuaJIT-friendly top status bar for KOReader (Kaleido 3 tuned). Automatically reserves top page margin space for reflowable books (EPUB, FB2, TXT, MOBI) and shifts the bookmark dogear below the header.

## [2-reload-book-on-hyphen-change.lua](2-reload-book-on-hyphen-change.lua)

This patch reloads current book after making user hyphenation change. It's useful for FB2 book format mostly, since ePubs handle user hyphenation changes gracefully. 

See https://github.com/koreader/koreader/issues/13462 for more details.

## Testing

Run the LuaJIT lint, unit/integration, and memory-leak soak test suite:

```bash
luajit tests/run_all.lua
```

Run a deeper standalone memory-leak soak test (e.g., 1,000 simulated books):

```bash
luajit tests/test_soak.lua 1000
```

Run the LuaJIT trace (`-jv`) and performance micro-benchmarks:

```bash
luajit -jv tests/bench_jit.lua
```
