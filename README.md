<img align="right" src="assets/fastrack.svg" width="168" alt="A speeding 19-inch audio rack with a stereo meter and graphic equalizer">

# FastTrack Pro driver for macOS

There’s more to the **M-Audio FastTrack Pro**\
Than Apple’s driver lets the hardware show.\
This user-space driver unlocks it all,\
With SIP still on through the last curtain call.\
No kernel extension to load on your Mac,\
No DriverKit entitlements to get your sound back.

USB ID `0763:2012`

## Goal

Apple’s built-in USB audio driver keeps the lid on tight,\
With 16 bits at 44.1 kHz for playback, day or night.\
No S/PDIF input. Linux gets the lot.\
The aim on macOS is every trick the box has got.

## Results

| | Apple driver | This driver |
|---|---|---|
| Bit depth | 16-bit | **24-bit** |
| Sample rates | 44.1 kHz (playback) | **44.1 / 48 / 88.2 / 96 kHz** |
| Outputs | 4 | **4** (2 at 88.2/96 kHz) |
| Inputs | analog | **analog or S/PDIF** (selectable; 44.1/48 kHz) |
| Volume / mute | none (no hardware controls) | **yes** (software, works with volume keys) |
| MIDI | yes | yes |

On an Apple Silicon Mac running macOS 15,\
We played at 48 kHz and the sound came through clean.

**Zero underruns**, clock jitter **under 1 ms** throughout,\
About **17 ms** of latency on the way out.\
How much of the CPU did it take to keep the score?\
About **5.6% of a single core**.

At **88.2 or 96 kHz**, there’s room for just one stream.\
At 24 bits on full-speed USB, a second’s just a dream.\
It’s **playback only, on outputs 1/2**.\
To record, **44.1 or 48 kHz** will do.

## Install

You’ll need **macOS 15** and the **Xcode Command Line Tools** to play.\
If the tools are missing, run this in Terminal today.

```sh
xcode-select --install
```

Click **Install** and wait for setup to finish. Then you’re on your way.\
Build and install with the first two lines. Save the third for moving day.

```sh
make            # build
make install    # install and start (asks for your password)
make uninstall  # remove; the device goes back to Apple's driver
```

Look in Sound settings for **FastTrack Pro** by name.\
In Audio MIDI Setup you’ll find it just the same.\
For MIDI, **FastTrack Pro MIDI** is the name to seek.\
For a look behind the scenes, give `/var/log/fasttrackd.log` a peek.

Both output pairs share one ordered USB queue.\
If a transfer fails, an endpoint stalls, or the clock slips past its cue,\
The service tries to restart every stream on the same beat.\
You may hear a brief pause before recovery’s complete.

The log counts completions for each endpoint in the chain,\
Lists packet errors, and explains why streams began again.

## How it works

```
 Core Audio apps
      │
 FastTrackPro.driver   Core Audio plug-in: the device, rates, volume/mute
      │  shared memory
 fasttrackd            background service (root): owns the USB device
      │  IOUSBHost
 FastTrack Pro ── MIDI ──► fasttrack-midi ──► CoreMIDI
```

`fasttrackd` takes the reins from Apple’s driver on the Mac,\
Selects the full USB configuration, then streams a 24-bit track.\
It handles quirks the Linux kernel’s way.\
See `sound/usb/quirks.c` for the rules of play.

## Status

A tick means it’s ready to join the show.\
An empty box means there’s work to go.

- [x] Playback, 24-bit, volume/mute
- [ ] Recording through Core Audio
- [x] 88.2/96 kHz playback
- [x] Clean stream start (no lost packets)
- [ ] MIDI

## Development

To test the USB protocol, use `build/ftp-probe` at the shell.\
**Stop the service first** so it won’t claim the box as well.

Run `brew install libusb`, then use `--dump` to see\
The device descriptors reported over USB.\
To play a test tone while recording what comes in,\
Run the line below and let the take begin.

```sh
sudo ftp-probe --tone 48000 --record in.wav
```

`make test` checks formats and clocks, then tests the USB engine too,\
With simulated interfaces and late completions in the queue.\
It checks recovery from failures and schedules packets at each rate\
For eight full virtual hours, without the eight-hour wait.

The tests never open the device or play a single song.\
You still need a playback test on hardware, good and long.
