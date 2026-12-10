# Docktave

**A visualizer by Tomash.** Docktave swaps the macOS Dock for a replica that dances to whatever your Mac is playing. The icons jump with the beat, and a liquid inside the glass moves with the sound.

<img src="icon_1024.png" width="160" alt="Docktave icon">

## What it does

- **Swipe two fingers up** on the Dock, or on Docktave's icon in the menu bar, to start. Swipe down to stop.
- The icons respond to the drums. The bass pulls toward the middle of the Dock, the hats toward the ends, the snare toward the ring in between, and the kick reaches every icon.
- **Piano mode:** with the pointer on the Dock, keys 1–0 play notes in the song's key.
  - `[` `]` switch the sound.
  - `+` `−` set the piano volume.
  - `R` records a loop, which lasts for this session only.
  - `delete` pauses listening to the Mac, so only your playing moves the Dock.
- The menu-bar icon fills with the same liquid when Docktave is on.

## Install

Open **Terminal** and paste this line, then press Return:

```
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Tomashiyahu/Docktave/main/install.sh)"
```

It downloads the newest Docktave and builds it on your Mac with Apple's command line tools. If they're missing, it offers to install them. Nothing needs unzipping, and no Gatekeeper warnings appear. When it asks, allow **Accessibility** and **System Audio Recording**.

Or download the latest zip from [Releases](../../releases), unzip it, right-click `Install_Docktave.command` and choose Open.

To update, use **Update Now** in Docktave's menu. A dot on the menu-bar icon means a new version is waiting.

To remove Docktave, run `Uninstall_Docktave.command`.

## Requirements

macOS 26 or later, and a trackpad or Magic Mouse for the swipe.
