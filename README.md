# KOReader.patches
The patches I've created for [KOReader](https://koreader.rocks/).

## [2-auto-save-font-size.lua](2-auto-save-font-size.lua)

This patch saves font size as default after its change. If you're wearing glasses during the day, but not in bed, this is useful to have the chosen font size applied to the next opened books.

## [2-disable-sticky-keys.lua](2-disable-sticky-keys.lua)

This patch disables sticky keys — it's skipping duplicate keypresses of the same key within specified time interval. It's useful for the devices with hardware problems.

## [2-open-url.lua](2-open-url.lua)

This patch adds a new context menu item to open the selected text as an URL in the browser. Sometimes books don't have URLs formatted as hyperlinks, and this way one can open them regardless.

## [2-pb-color-ratio-refresh.lua](2-pb-color-ratio-refresh.lua)

This patch adds block-ratio HQ color threshold for PocketBook Color devices, so the HQ update is called only when there's enough color content on the screen (7.5% by default, copying KOReader image detection algorithm).

## [2-pb-frontlight-sync.lua](2-pb-frontlight-sync.lua)

This patch handles frontlight toggle event via Pocketbook hardware button, updating KOReader status bar. This version is using Pocketbook's inview library, unlike the next one.

## [2-pb-frontlight-sysfs.lua](2-pb-frontlight-sysfs.lua)

This patch handles frontlight toggle event via Pocketbook hardware button, updating KOReader status bar. This change is using hardcoded sysfs paths for Pocketbook Inkpad Color 3.

## [2-pb-keep-boot-page.lua](2-pb-keep-boot-page.lua)
Keep previous page snapshot while opening KOReader. This only happens during restart to play nicely with Boot Logo feature from https://github.com/ckilb/pocketbooksync.koplugin.

## [2-reader-header.lua](2-reader-header.lua)

Fast, LuaJIT-friendly top status bar for KOReader (Kaleido 3 tuned).

## [2-reload-book-on-hyphen-change.lua](2-reload-book-on-hyphen-change.lua)

This patch reloads current book after making user hyphenation change. It's useful for FB2 book format mostly, since ePubs handle user hyphenation changes gracefully. 

See https://github.com/koreader/koreader/issues/13462 for more details.
