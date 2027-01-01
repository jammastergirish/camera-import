# Camera Import

A Mac app that copies every photo and video from an iPhone, an iPad or a camera's card
to one folder, exactly as they're stored, checks each copy, and can then delete them
from the phone or card. It doesn't use Photos or iCloud.

Phones work by cable or Wi-Fi, but deleting needs a cable. Cameras work through a card
reader, and Canon cameras over Wi-Fi too.

**[Download for macOS](https://github.com/jammastergirish/camera-import/releases/latest)**
(macOS 26 or later, Apple Silicon)

![The window after importing five photos](www/img/window-light.png)

> **Deleting is permanent.** Deleted photos don't go to Recently Deleted. This is
> an early version, tested on one iPhone, so untick
> Delete for your first import and check the files.

## What it copies

The phone's own Photos database says what's in the library. Recently Deleted
and files that other apps keep out of the library are left alone.

Each phone gets one folder, named after it, such as
`~/Pictures/Imported/Sam's iPhone`. You can pick another place for them. Everything from the phone
goes straight in there, with no more subfolders: originals, both halves of Live Photos, edited versions as
`IMG_0001-edited.HEIC`, and the small `.AAE` files Apple keeps beside edited
photos. Files keep the phone's created and modified dates.

The only other thing the app writes is `~/Library/Application Support/Photo
Import/Import record.tsv`, its list of what it has imported.

## When a file counts as copied

1. The phone sent exactly as many bytes as it says the file has, and the file
   didn't change meanwhile.
2. The copy was flushed to disk, read back, and has the same SHA-256 as the
   bytes that arrived.
3. It was moved into place without replacing anything. Another photo from
   that phone with the same name becomes `IMG_0001 (2).HEIC`; a newer version of the same file
   becomes `IMG_0001 v2.HEIC`.
4. It was added to `Import record.tsv`, with its SHA-256.

A file isn't copied if the import folder already has one with the same name and
exact size, whoever put it there. Nor is one in the record that has since moved
out of the folder. **Copy them again** overrides that second rule.

If you edit a copy in the import folder while the photo is still on the phone, the
app copies the original again as `IMG_0001_original.HEIC` and leaves your edit alone.

## Copying new photos as you take them

Tick **Keep copying new photos over Wi-Fi** and the app looks for new photos once a
minute while it's open, the Mac is awake and the phone is on the same Wi-Fi. It
only copies, and never deletes. It pauses while the phone is on a cable.

A sleeping phone may not answer. The app then tries again every minute, so photos
can arrive late. **Check now**, the round button, looks straight away. Closing the
window leaves it running; choose Quit to stop it.

## Cameras

Put a card in a reader, and its camera appears in the list with its cards underneath.
The app takes the camera's name from the photos.

- **Tick the cards to import from.** An unticked card is never copied from or deleted
  from. In a camera that takes both CFexpress and SD, the SD card starts unticked,
  because it's usually the backup.
- **If the reader doesn't say what sort of card it is,** the app asks once and remembers
  until the card is formatted.
- **Everything in the card's `DCIM` folder is copied:** RAW files, JPEGs, videos and
  voice memos. They go in a folder named after the camera, such as `EOS R3`. Makers who
  keep videos outside `DCIM`, such as Sony, need those copied by hand.
- **Delete starts unticked.** With a card in a reader, a photo is deleted only if the file, read again
  right then, has the same SHA-256 as the copy on this Mac. Photos protected in the
  camera stay on the card.

**Canon cameras over Wi-Fi** need [setting up once](docs/canon-wifi.md), and are much
slower than a card reader. A photo copied over Wi-Fi isn't copied again from the card.
"Keep copying new photos over Wi-Fi" starts for a camera after you've imported from it
once by hand.

- **Deleting over Wi-Fi happens only when you press the button,** never while copying
  new photos by itself. With Delete ticked, the button says **Import and delete**.
- Reading a RAW photo from an EOS R3 again takes about 40 seconds over Wi-Fi, so the app
  doesn't. It checks that the photo's name, size and date on the camera still match the
  copy, and that the copy on this Mac still has the SHA-256 recorded when it arrived. If
  the dates don't match, it does read the photo again.
- Files are deleted one at a time, and only if the camera says that the file isn't
  protected and that its size and date haven't changed.

Copying has been tried with an EOS R3 over Wi-Fi. Deleting over Wi-Fi has only been tried
with a pretend camera. Card readers have only been tried with sample cards.

## More than one phone

Plug each phone in once by cable, unlock it and tap **Trust**. After that it can
also connect over Wi-Fi, if **Show this iPhone when on Wi-Fi** is ticked for it in
Finder. Every phone that's connected is in the menu at the top of the window, and
automatic copying looks at all of them.

If you rename a phone, its new photos go to a folder with the new name.

## Skipping what's in Lightroom

Tick the catalogs to check. A file is skipped if a catalog has one with the same
original name and exact size. Catalogs are only ever opened read-only.

## Deleting from the iPhone

**Delete from iPhone after import** starts ticked for the first phone you use, and
unticked for any other. The app remembers your choice for each phone. The big button says **Import and delete** when it will
delete, and **Import all** when it won't. Over Wi-Fi it's greyed out, and photos are only copied.

A photo is deleted only if every file it's made of is unchanged on the phone and
has an identical copy (same SHA-256) on this Mac right then, in the import folder
or where Lightroom keeps it. Afterwards the app reads the phone's library again to
count what has gone.

Deleting is permanent: the photos don't go to Recently Deleted. It goes through
Image Capture, so the phone updates its own library. That only works by cable, and
not while iCloud Photos is on.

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
open -n build/CameraImport.app --args -demoPhone <folder> -demoDestination <folder>
```

Add `-demoCard <folder>` and `-demoCard2 <folder>` for a camera with a CFexpress and an SD
card, each folder with a `DCIM` inside. Add `-demoCanon <address>` for a
pretend Canon camera on Wi-Fi. Add `-demoWiFi YES` to pretend it's on Wi-Fi, and `-checkEvery 5` to look for new
photos every 5 seconds. `-demoPhone2`, `-demoName2` and `-demo2WiFi` add another phone.

The look and the build scripts come from
[GraphiteEmber](https://github.com/jammastergirish/GraphiteEmber).

## Publishing (for maintainers)

```bash
SIGN_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE="OneTapNotary" ./release.sh
```

This signs the app, has Apple notarize it, and makes
`build/CameraImport-<version>.dmg` and a copy without the version in its name.
Upload both to GitHub Releases. The website is the single page in `www/`.

## License

MIT, see [LICENSE](LICENSE). Not affiliated with Apple or Adobe.
