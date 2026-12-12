# OPDS Shelf for KOReader

An OPDS cover shelf for KOReader on a Kindle: your Calibre-Web library as rows of
covers instead of a list.

KOReader's OPDS browser is a list. This replaces it with something that looks
like a bookshop: rows of covers, labelled shelves, a search bar, and a detail
sheet with a Download button. Everything is cached on the device, so it opens
instantly and still shows your books with the Wi-Fi off.

![The shelf screen](docs/shelf.png)

## Read this first

**This is entirely vibe coded.** Every line was written by an AI agent working
from a conversation, not by a person sitting down with the KOReader source. It
is not idiomatic KOReader plugin code, there is no test suite, and it takes
shortcuts a real plugin author would not take.

**It was built for one device, mine, and has only ever run on that device.** That
is a Kindle Basic 3 (600x800), firmware 5.18.1, KOReader 2026.07, against one
Calibre-Web instance with a particular shape of OPDS output. The layout uses
pixel offsets tuned by eye against that screen. On a Paperwhite, an Oasis, a
Scribe, a different DPI, or in landscape, it will very likely look wrong and
parts of it may not work at all. I have no idea how it behaves on your hardware
and cannot promise to fix it for a device I do not own.

**Treat it as a starting point, not a product.** It works, the person who wrote
it uses it daily, and that is the whole of the warranty.

## What it looks like

The shelf, with three labelled rows and an action on each header:

![Three shelves of covers](docs/shelf.png)

A shelf opened on its own page, twelve covers at a time with paging:

![One shelf, paged](docs/shelf-page.png)

Search results, rendered in place rather than kicking you out to the OPDS
browser:

![Search results](docs/search.png)

The book sheet, with the artwork, publisher, the start of the blurb, and the
Download and Close actions:

![Book detail sheet](docs/detail.png)

After a download, you get told where it went and offered the chance to open it:

![Saved confirmation](docs/saved.png)

## Contributions welcome

Pull requests are actively encouraged, especially from anyone who knows
KOReader plugins properly, because the author does not. Particularly wanted:

- Making the layout scale to other screen sizes instead of assuming 600x800
- Anything from the "Limitations" list below
- Translating the handful of UI strings (`_()` is already used throughout)
- Support for OPDS servers other than Calibre-Web
- Sorting out the interaction with SimpleUI's own repainting

If you open a PR, say which device you tested on and what it looked like before
and after. Issues with a photo of the screen are welcome too: a description of
a layout problem is much harder to act on than a picture.

## What it does

- **Three shelves** from your Calibre-Web catalogue: Newest, Top rated and
  Random, four covers each, each shelf with its own action button.
- **Shelf pages**: tap a shelf name to see all of it, twelve covers a page.
- **Search** happens on the page. The keyboard appears over the shelf, results
  replace the rows, Back returns you to browsing.
- **Detail sheet**: tap a cover for the artwork, title, author, publisher and
  the start of the description, with Download and Close.
- **Download** writes the EPUB into your KOReader library folder and offers to
  open it straight away.
- **LAN first**: it looks for your Calibre-Web on the local network and falls
  back to your public URL, for the catalogue and for every cover.
- **Offline aware**: with no connection you get a line explaining that saved
  covers are being shown and that search and refresh need Wi-Fi.
- **Disk cache**: feed entries for 24 hours, artwork for 30 days, so opening it
  is instant and it does not keep asking your server for the same images.

## Running it on a Kindle

This is a KOReader plugin, so KOReader has to exist first, and on a Kindle that
means the device must be jailbroken. None of this is Amazon-approved.

1. **Jailbreak the Kindle.** Follow the current guide for your model and
   firmware at [kindlemodding.org](https://kindlemodding.org/) or the
   [MobileRead forum](https://www.mobileread.com/forums/forumdisplay.php?f=150).
   On recent firmware the usual route is a jailbreak plus a hotfix, then
   blocking over-the-air updates. Read the current instructions rather than a
   blog post, because the steps change with firmware.
2. **Install KUAL** (Kindle Unified Application Launcher) as part of that
   process. It is how you start KOReader.
3. **Install KOReader** by copying its `koreader/` folder to the Kindle's USB
   storage so that `/mnt/us/koreader/` exists on the device. The
   [KOReader Kindle guide](https://github.com/koreader/koreader/wiki/Installation-on-Kindle-devices)
   covers the details.
4. **Copy the plugin** in at `koreader/plugins/opds-shelf.koplugin/`, with
   `main.lua` and `shelf.lua` directly inside it. Over USB that is the
   `koreader` folder you see when you plug the Kindle in; over SSH it is
   `/mnt/us/koreader/plugins/`.
5. **Restart KOReader.** Not just close the book: exit and start it again from
   KUAL. Plugins are only scanned at startup.
6. **Bind an action.** Either *Tools > Dispatcher* and bind the **Get books**
   action to a gesture or the menu, or, if SimpleUI is installed, put the
   "Get books" Quick Action on a home screen or Custom Screen.

If nothing appears in the Dispatcher, the plugin folder layout is wrong. It is
almost always an extra directory level, or a folder that does not end in
`.koplugin`.

## Point it at your catalogue

The plugin reads the OPDS catalogues you have already added to KOReader, so add
one there first (KOReader: *Search* > *OPDS catalog* > *Add new catalog*), with
**"calibre" in its title**. Two entries work best:

| Title | URL | Used for |
|---|---|---|
| `calibre web (LAN)` | `http://192.168.1.10:8083/opds/` | preferred when it answers |
| `calibre web` | `https://books.example.com/opds/` | fallback |

The LAN entry is probed with a two second timeout when the shelf opens; if it
does not answer, the HTTPS entry is used instead. Credentials come from those
entries, so use the same account for both.

## Notes on caching

Two directories are created under `koreader/cache/getbooks`:

- `feeds/` one Lua table per feed, timestamped, refreshed after 24 hours
- `covers/` one JPEG per cover, named by the hash of its URL, kept 30 days

Covers are resized to 320 pixels wide before they are stored. Calibre-Web
serves full size artwork, often 1500 pixels tall, and eight of those decode to
tens of megabytes on a device with very little RAM.

If you want the first open to be instant without waiting for the device to fill
its own cache, `tools/warm-cache.py` does the same work on a computer and writes
straight into the cache directory:

```bash
python3 tools/warm-cache.py \
    --base http://192.168.1.10:8083 --user reader --password secret \
    --out /path/to/kindle/koreader/cache/getbooks
```

## Limitations worth knowing

- **AZW3 is not readable in KOReader.** Books that only exist as AZW3 in your
  library will download and open in the stock Kindle reader, not in KOReader.
  EPUB is preferred whenever a book has both.
- **Small source art stays small.** KOReader's image widget shrinks a large
  cover but never enlarges a small thumbnail, so a book whose Calibre cover is
  200 pixels wide looks small in its cell. Books with no cover get an outlined
  placeholder so the grid stays even.
- **Files land in `koreader/books`,** which Amazon's own library never scans.
  They appear in KOReader, not on the Kindle home screen.
- **The layout assumes 600x800.** Cover sizes, gaps and the search bar are
  computed from the screen height, so it should degrade rather than explode,
  but other resolutions are untested.
- **SimpleUI can paint over it.** If you use SimpleUI, its home screen modules
  sometimes repaint after this screen opens; the plugin re-asserts its own
  paint shortly afterwards to win that race, and on a slower device you may
  still see a flicker.
- **Only Calibre-Web's OPDS output is tested.** The parsing is generic Atom, so
  other OPDS servers will probably work, but they have not been tried.

## How it is built

One KOReader plugin, two files:

- `main.lua` registers the Dispatcher actions and the SimpleUI Quick Actions,
  and opens the ordinary OPDS browser for the plain feed actions.
- `shelf.lua` is the screen: it fetches and parses the Atom feeds itself (so
  each entry carries its own download link), handles the cache, draws the
  shelves with KOReader widgets, and downloads books.

There is no build step and no dependency beyond KOReader.

## Licence

MIT. See `LICENSE`.
