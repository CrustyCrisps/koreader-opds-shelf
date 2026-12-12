# Calibre Shelf for KOReader

A cover shelf for your Calibre-Web library, inside KOReader, on a Kindle.

KOReader's OPDS browser is a list. This replaces it with something that looks
like a bookshop: rows of covers, labelled shelves, a search bar, and a detail
sheet with a Download button. Everything is cached on the device, so it opens
instantly and still shows your books with the Wi-Fi off.

![The shelf screen](docs/shelf.png)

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

## Requirements

- A jailbroken Kindle running [KOReader](https://koreader.rocks/) (tested on
  firmware 5.18.1, Kindle Basic 3, 600x800).
- [Calibre-Web](https://github.com/janeczku/calibre-web) with OPDS enabled.
- Optional: [SimpleUI](https://github.com/doctor-hetfield/simpleui) for the
  Quick Action entries. The plugin works without it.

## Install

1. Copy `calibre-shelf.koplugin` into `koreader/plugins/` on the Kindle.
2. Restart KOReader.

That is the whole install. There is nothing to configure inside the plugin.

## Point it at your catalogue

The plugin reads the OPDS catalogues you have already added to KOReader, so add
one there first (KOReader: *Search* > *OPDS catalog* > *Add new catalog*), with
**"calibre" in its title**. Two entries work best:

| Title | URL | Used for |
|---|---|---|
| `calibre web (LAN)` | `http://192.168.1.10:8083/opds/` | preferred when it answers |
| `calibre web` | `https://books.example.com/opds/` | fallback |

The LAN one is probed with a two second timeout at open; if it does not answer,
the HTTPS entry is used instead. Credentials come from those entries, so use
the same account for both.

## Open it

- **Dispatcher**: *Tools* > *Dispatcher* > *Calibre Shelf* and bind the
  "Get books" action to a gesture or the menu.
- **SimpleUI**: the plugin registers a Quick Action called "Get books", so it
  can sit on a home screen or a Custom Screen.

## Notes on caching

Two directories are created under `koreader/cache/getbooks`:

- `feeds/` one Lua table per feed, timestamped, refreshed after 24 hours
- `covers/` one JPEG per cover, named by the hash of its URL, kept 30 days

Covers are resized to 320 pixels wide before they are stored. Calibre-Web
serves full size artwork, often 1500 pixels tall, and eight of those decode to
tens of megabytes on a device with very little RAM.

If you want the first open to be instant without waiting for the device to fill
the cache, `tools/warm-cache.py` does the same work on a computer and writes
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
- **Files land in `koreader/books` (or your configured `BOOKS` path),** which
  Amazon's own library never scans. They appear in KOReader, not in the Kindle
  home screen.
- Tested against Calibre-Web's OPDS output only. Other OPDS servers will
  probably work, since the parsing is generic Atom, but they are untested.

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
