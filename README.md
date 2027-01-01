# iOS Photo Import

A Mac app that copies every photo and video in an iPhone's or iPad's library to one
folder, exactly as the phone stores them, checks each copy, and can then delete
them from the phone. It doesn't use Photos or iCloud.

Works by cable or Wi-Fi. Deleting needs a cable.

**[Download for macOS](https://github.com/jammastergirish/ios-photo-import/releases/latest)**
(macOS 26 or later, Apple Silicon)

![The window after importing five photos](www/img/window-light.png)

> **Deleting is permanent.** Deleted photos don't go to Recently Deleted. This is
> an early version, tested on one iPhone, so do your first import with Delete
> unticked and check the files.

## What it copies

The phone's own Photos database says what's in the library. Recently Deleted
and files that other apps keep out of the library are left alone.

Everything goes to one folder (default `~/Pictures/Imported from iOS`), with no
subfolders: originals, both halves of Live Photos, edited versions as
`IMG_0001-edited.HEIC`, and the small `.AAE` files Apple keeps beside edited
photos. Files keep the phone's created and modified dates.

The only other thing the app writes is `~/Library/Application Support/Photo
Import/Import record.tsv`, its list of what it has imported.

## When a file counts as copied

1. The phone sent exactly as many bytes as it says the file has, and the file
   didn't change meanwhile.
2. The copy was flushed to disk, read back, and has the same SHA-256 as the
   bytes that arrived.
3. It was moved into place without replacing anything. Another photo with the
   same name becomes `IMG_0001 (2).HEIC`; a newer version of the same file
   becomes `IMG_0001 v2.HEIC`.
4. It was added to `Import record.tsv`, with its SHA-256.

A file isn't copied if the import folder already has one with the same name and
exact size, whoever put it there. Nor is one in the record that has since moved
out of the folder. **Copy them again** overrides that second rule.

## Skipping what's in Lightroom

Tick the catalogs to check. A file is skipped if a catalog has one with the same
original name and exact size. Catalogs are only ever opened read-only.

## Deleting from the iPhone

The tick-box is off each time the app opens. A photo is deleted only if every
file it's made of is unchanged on the phone and has an identical copy (same
SHA-256) on this Mac right then, in the import folder or where Lightroom keeps
it. Afterwards the app reads the phone's library again to count what has gone.

Deleting is permanent: the photos do not go to Recently Deleted. It goes through
Image Capture, so the phone updates its own library. That
only works by cable, and not while iCloud Photos is on. If the box is ticked and
the import ran over Wi-Fi, the app waits, and deletes once the phone is plugged in.

## Which devices

Tried on an iPhone (model iPhone18,1) with iOS 27.3.1. iPads use the same code but haven't been tried.
Before iOS 14 the Photos database was laid out differently, so the app stops with
a message and copies nothing. Versions in between should work, but haven't been tried.

## What it can't get

With **Optimise iPhone Storage** on, some full-size files are only in iCloud.
The app counts them.

## How it reads the phone

It uses AFC, the file service Finder uses, through macOS's own MobileDevice
framework. Apple doesn't document that framework or the Photos database, so an
update to macOS or iOS could break the app, and it couldn't go on the Mac App
Store.

## Privacy

No accounts, analytics or servers. Photos go from the phone to your Mac and
nowhere else.

## Build

```bash
./build_app.sh release run       # or: release install
swift test
```

To try it without a phone, use a folder laid out like one, with `DCIM` and
`PhotoData/Photos.sqlite`:

```bash
open -n build/iOSPhotoImport.app --args -demoPhone <folder> -demoDestination <folder>
```

The look and the build scripts come from
[GraphiteEmber](https://github.com/jammastergirish/GraphiteEmber).

## Publishing (for maintainers)

```bash
SIGN_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE="OneTapNotary" ./release.sh
```

This signs the app, has Apple notarize it, and makes
`build/iOSPhotoImport-<version>.dmg` and a copy without the version in its name.
Upload both to GitHub Releases. The website is the single page in `www/`.

## License

MIT, see [LICENSE](LICENSE). Not affiliated with Apple or Adobe.
