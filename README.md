# FramEZ

An iOS 26 video viewer with Quick Look style controls, pinch to zoom, speed control and frame-by-frame export.

## Get the IPA
Every push to `main` builds an unsigned IPA. Download it from **Releases**.

## Install from Windows
1. Install Sideloadly (or AltStore) and iTunes from Apple's website.
2. Plug in the iPhone and tap **Trust**.
3. Drag `FramEZ.ipa` into Sideloadly, enter your Apple ID and press **Start**.
4. On the iPhone: Settings > General > VPN & Device Management, trust your Apple ID.
5. If asked, turn on Settings > Privacy & Security > Developer Mode.

With a free Apple ID the app has to be re-installed (refreshed) every 7 days.

## Controls
- Pinch or double-tap to zoom, drag to move around. Zoom holds while the video plays.
- Swipe sideways to step through frames. When zoomed in, hold briefly, then slide. Turn this off in the **…** menu.
- Tap to hide or show controls. Swipe down (when not zoomed) to close.
- **Frames** opens frame-by-frame mode: step, bookmark frames, then save to Photos or Files.

## Browsing
- **Browse Files** starts in one folder that you choose the first time (change it from the **…** menu).
- Tap a photo to swipe through every photo in that folder. Tap a video to play it.
- **… > Select Multiple** picks several items to view, slideshow or share.
- **… > Slideshow** plays the folder's photos, 1 to 30 seconds each.
- Leaving the app returns you to the start screen. There is no recent list.

## AI Upscale
In the photo viewer, tap the wand and choose 2× or 4×. The result opens full screen, where you can pinch and drag, compare it with the original, and save it.
On a video, use the wand in **Frames** mode (or **…** > AI Upscale This Frame) to upscale a single frame.
It runs entirely on the phone using [Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN) x4plus, converted to Core ML during the build.
Choose **Max** for [Real-HAT-GAN](https://github.com/XPixelGroup/HAT) (sharper), a larger and much slower model (Apache 2.0, by Xiangyu Chen et al.).

Real-ESRGAN is Copyright (c) 2021, Xintao Wang, under the BSD 3-Clause License.

**Diffusion** uses [AdcSR](https://github.com/Guaishou74851/AdcSR), a one-step model cut down from Stable Diffusion 2.1. It invents new texture, so faces and small text can change.
Pictures over 1280 pixels on the long side are shrunk first. Code: Apache 2.0. Weights: CreativeML Open RAIL++-M, including its use restrictions.

**Ultra** (photos only) enlarges with Real-ESRGAN, then redraws with [Realistic Vision 5.1](https://huggingface.co/SG161222/Realistic_Vision_V5.1_noVAE) and [ControlNet tile](https://huggingface.co/lllyasviel/control_v11f1e_sd15_tile) (CreativeML Open RAIL-M, including its use restrictions).

The release IPA is split in two: download the parts and `Join-FramEZ.bat` into one folder and run the bat.

## Upscaling video
On a video, choose **…** > **AI Upscale Video**. Pick the whole video or a time range, **Fast** or **Best**, and 2× or 4× (up to 3840 pixels on the long side). The estimate comes from timing your phone, and updates while it works.
The result is an HEVC MP4. Sound is kept for MP4 and MOV sources only. Keep the app open: the job pauses if you leave.

## Settings
The gear on the start screen changes the font, size, bold and italic of file names.

## Formats
MKV, WebM, MP4, MOV, AVI, FLV, WMV, MPEG-TS and more, decoded by mpv and FFmpeg through [MPVKit](https://github.com/mpvkit/MPVKit) (LGPL v3). Thumbnails in the list only appear for formats iOS itself can read.
