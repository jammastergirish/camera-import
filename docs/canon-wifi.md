# Setting up a Canon camera for Wi-Fi

Canon cameras can share their cards over Wi-Fi through something Canon calls the
Camera Control API (CCAPI). On most models it's switched off until you activate it
with a tool from Canon. You do this once for each camera.

These steps were tried on an EOS R3 with firmware 2.1.0 and a Mac with macOS 27.3.1,
in January 2027, except for turning on the password. Canon's site lists
[which cameras support it](https://developercommunity.usa.canon.com/s/article/CCAPI-Supported-Cameras).
A few newer ones, such as the R1 and R5 Mark II, are said to come with it switched on.

## 1. Get Canon's activation tool

1. Create a free account at
   [developercommunity.usa.canon.com](https://developercommunity.usa.canon.com/), or
   outside the Americas at
   [developers.canon-europe.com](https://developers.canon-europe.com/).
2. Open **SDK | API | Downloads**, then the camera downloads.
3. In the row of tabs (EOS SDK, EDSDK, CCAPI), click **More**. The activation tool has
   its own tab, and it's hidden in there. EDSDK is for USB and isn't what you need.
4. Download the newest **CCAPI Activation Tool** for Mac. It's built for Intel, so an
   Apple Silicon Mac needs Rosetta, which macOS offers to install.

## 2. Activate the camera

1. Unzip the download, unzip `Macintosh.dmg.zip` inside it, and open `Macintosh.dmg`.
2. Quit EOS Utility. Connect only this camera by USB, straight to the Mac, and turn it
   on. The Mac must be online.
3. Open **CCAPI Activation Tool**, click **Execute Activation** and accept the terms.
4. Wait for **Activation completed**. Don't unplug anything before then.

**"Please check the number of cameras connected"** also appears when the Mac can't see
any camera. Half-press the shutter to wake it, and try another cable or port. To check
whether the Mac can see it:

```bash
ioreg -p IOUSB -w0 | grep -i canon
```

If there's still nothing, turn off the camera's network setting while you use USB.

## 3. Put the camera on your Wi-Fi

1. Unplug the USB cable. In the camera's **Network settings**, turn the network on.
2. Choose **Connect to app → Advanced connection → Camera Control API**. The names vary
   by model, and it only appears after activation.
3. Choose **Add connection**, then **Add with wizard**. Pick the same Wi-Fi as your Mac,
   not *Camera access point mode*.
4. Set the IP address to **Auto**, and leave IPv6 off.
5. In the Camera Control API settings, turn on the user name and password. Without them,
   anyone on your Wi-Fi can see and delete what's on the cards. The connection isn't
   encrypted, so only use it on a network you trust.

## 4. Open Camera Import

Leave the camera on its connected screen. It should appear in the list within about 15
seconds. If macOS asks whether Camera Import may find devices on your local network,
click **Allow**. If you set a user name and password, type them in under the camera; the
app keeps them in your Mac's keychain.

After you turn the camera off and on, choose **Connect** in the same menu. The R3 we
tried didn't reconnect by itself.

## What to expect

It's slow. The R3 sent a 34 MB RAW file in about 50 seconds (0.7 MB/s) at best, and a
29 MB one in about 6 minutes on a poor signal. Keep the camera near the router, or use a
card reader, which is far faster. Files over 1 GB, such as long videos, are copied only if they
should take under an hour.

**A network cable is much faster,** if your camera has a socket for one. The same R3 sent
11.8 MB/s when plugged into a router, so a 13 GB video should take about 20 minutes. Plug the
cable in, add another connection in the same menu, and choose **Wired** instead of a Wi-Fi
network. Set the IP address to **Auto**. The app finds the camera in the same way.

Delete starts unticked for cameras. If you tick it, photos are deleted only when you press
**Import and delete**, and only if an identical copy is on your Mac.

If the camera stops answering, turn it off and on, then choose **Connect** again.

For developers: the R3 sends the wrong bytes when asked for part of a file with a
`Range` header, although it replies `206` with the right `Content-Range`. Ask for whole
files. It also stopped answering after a download was cut short, until it was turned
off and on.
