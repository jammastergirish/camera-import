# Camera Import

**Just give me the files.**

Apple makes simply getting photos and videos off your phone a pain. This app bypasses
Apple's extras by simply pulling full files from your iOS (and Canon) devices via cable
or WiFi. No compression, metadata loss, or Apple "magic".

**It's made for iPhones, iPads and Canon cameras only.**

| Device | How it connects | Deleting |
|---|---|---|
| iPhone or iPad | Cable or Wi-Fi | By cable only |
| Canon camera with [Camera Control API](docs/canon-wifi.md) | Wi-Fi or network cable, after setting up once | Yes |
| Canon camera's card | Card reader | Yes |

Android phones don't work, and nor do other makes of camera over the network. Their cards
may work in a reader if the photos are in a `DCIM` folder, but that hasn't been tried.

**[Download for macOS](https://github.com/jammastergirish/camera-import/releases/latest)**
(macOS 26 or later, Apple Silicon)

![The window after importing five photos](www/img/window-light.png)

> **Deleting is permanent.** Deleted photos don't go to Recently Deleted. This is
> an early version, tested on one iPhone and one Canon EOS R3, so untick
> Delete for your first import and check the files.

## What happens when you import

1. **It finds what's new.** The app lists every photo and video on the phone or card, and
   skips those already on this Mac.
2. **It copies each file and checks the copy** by reading it back from the disk.
3. **If Delete is ticked, it checks everything again.** For each photo, it looks for an
   identical copy on this Mac.
4. **It deletes only the photos that passed,** then lists the phone or card again to count
   what has really gone.

Each step shows its progress, and the round button stops it. Import again to carry on. An
iPhone deletes everything in one request, so that last step can't be stopped.

The app can import from several devices at once, such as an iPhone and a camera. Click one in
the list to see its progress or start it.

## What it copies

On a phone, its own Photos database says what's in the library. Recently Deleted
and files that other apps keep out of the library are left alone.

Each phone gets one folder, named after it, such as
`~/Pictures/Imported/Sam's iPhone`. You can pick another place for them. Everything from the phone
goes straight in there, with no more subfolders: originals, both halves of Live Photos, edited versions as
`IMG_0001-edited.HEIC`, and the small `.AAE` files Apple keeps beside edited
photos. Files keep the phone's created and modified dates.

The app also keeps a list of what it has imported, in `~/Library/Application Support/Photo
Import/Import record.tsv`, and its own settings. A camera's password goes in your Mac's keychain.

## When a file counts as copied

1. The phone or camera sent exactly as many bytes as it says the file has, and the file
   didn't change meanwhile.
2. The copy was flushed to disk, read back, and has the same SHA-256 as the
   bytes that arrived.
3. It was moved into place without replacing anything. Another photo from
   that phone or camera with the same name becomes `IMG_0001 (2).HEIC`; a newer version of the same file
   becomes `IMG_0001 v2.HEIC`.
4. It was added to `Import record.tsv`, with its SHA-256.

A file isn't copied if the import folder already has one with the same name and
exact size, whoever put it there. Nor is one in the record that has since moved
out of the folder. **Copy them again** overrides that second rule.

If you edit a copy in the import folder while the photo is still on the phone, the
app copies the original again as `IMG_0001_original.HEIC` and leaves your edit alone.

## When a photo can be deleted

A photo is deleted only if every file it's made of passes all of these, right then. That
includes both halves of a Live Photo, or a voice memo beside a RAW file.

1. **It hasn't changed** on the phone or card: its size and modified date are the same as
   when the app listed it.
2. **This Mac has an identical copy,** in the import folder or where Lightroom keeps it.
   The app reads the whole copy and works out its SHA-256, a fingerprint of every byte. It
   must match the one recorded when the file arrived. If the app has no record of the file,
   it reads the original again and compares the two. A matching name and size is never enough.
3. **It's still the same photo.** Cameras reuse file names, so they get one more check:

| Where the photo is | The extra check |
|---|---|
| iPhone or iPad | None. Steps 1 and 2 are enough. |
| Card in a reader | The app reads the whole file on the card again, and its SHA-256 must match. |
| Canon over Wi-Fi | The date must match the copy's to the second. If it doesn't, the app reads the whole file again. |

Reading everything again over Wi-Fi would take about 40 seconds for each RAW photo from an
EOS R3, which is why the app goes by the date there. It would be fooled only by a different
photo with the same name, exact size and time.

Photos that don't pass stay where they are, and the app says how many and why. So do photos
you've protected in the camera.

## Copying new photos as you take them

Tick **Keep copying new photos over Wi-Fi** and the app looks for new photos once a
minute while it's open, the Mac is awake and the phone or Canon camera is on the same Wi-Fi. It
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
- **Delete starts unticked,** and only ever applies to ticked cards.

**Canon cameras over Wi-Fi** need [setting up once](docs/canon-wifi.md), and are much
slower than a card reader. A photo copied over Wi-Fi isn't copied again from the card.
"Keep copying new photos over Wi-Fi" starts for a camera after you've imported from it
once by hand.

- **Deleting happens only when you press the button,** never while copying new photos by
  itself, even with Delete ticked. Photos it has already copied stay on the card until you
  press **Import and delete**, which then deletes those too.
- **Files are deleted one at a time.** Just before each one, the app asks the camera again
  whether it's protected and whether its size and date are the same.

- **A network cable is much faster.** An EOS R3 plugged into a router sent 11.8 MB/s, about
  17 times its best over Wi-Fi.
- **Files over 1 GB are copied only if they should take under an hour,** going by how fast the
  camera last sent a file. It can't resume one that's interrupted. When you import by hand,
  the app lists any it left out, so you can use a network cable or a card reader.
- **If the camera stops answering,** turn it off and on, then choose **Connect** in its Camera
  Control API menu. This can happen when a big download is cut off. If you press stop during
  a file under 200 MB, the app finishes that file first to avoid it.

Copying and deleting over Wi-Fi have been tried with one EOS R3, though deleting only with
two photos so far. Card readers have only been tried with sample cards.

## More than one phone

Plug each phone in once by cable, unlock it and tap **Trust**. After that it can
also connect over Wi-Fi, if **Show this iPhone when on Wi-Fi** is ticked for it in
Finder. Every phone that's connected is in the list at the top of the window, and
automatic copying looks at all of them.

If you rename a phone, its new photos go to a folder with the new name.

Phones and cameras you've imported from stay in the list as "Not connected" while they're
away. Right-click one to forget it. Its photos, and the record of what's been imported, stay.

## Skipping what's in Lightroom

Tick the catalogs to check. A file is skipped if a catalog has one with the same
original name and exact size. Catalogs are only ever opened read-only.

## Deleting from the iPhone

**Delete from iPhone after import** starts ticked for the first phone you use, and
unticked for any other. The app remembers your choice for each phone. The big button says **Import and delete** when it will
delete, and **Import all** when it won't. Over Wi-Fi it's greyed out, and photos are only copied.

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

No accounts, analytics or servers. Photos go from the phone or camera to your Mac and
nowhere else. The connection to a Canon camera isn't encrypted, so use it on a network you
trust.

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
