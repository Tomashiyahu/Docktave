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

1. Download the latest release zip from [Releases](../../releases) and unzip it.
2. Double-click `Install_Docktave.command`. The first time, right-click it and choose Open instead.
   If macOS says you don't have the privileges to run it, open Terminal and run `bash ` followed by the file (drag the file into the Terminal window), then press Return.
3. The installer builds Docktave on your Mac with Apple's command line tools. If they're missing, it offers to install them.
4. When it asks, allow **Accessibility** and **System Audio Recording**.

To update, use **Update Now** in Docktave's menu. A dot on the menu-bar icon means a new version is waiting.

To remove Docktave, run `Uninstall_Docktave.command`.

## Requirements

macOS 26 or later, and a trackpad or Magic Mouse for the swipe.
