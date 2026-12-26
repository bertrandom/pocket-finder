# Pocket Finder

A small Mac app for moving files to and from an Analogue Pocket's SD card over USB.

The Pocket's USB link runs at about 1 MB/s. macOS reads a large card's whole allocation table
when mounting it and gives up after 20 seconds, so big cards never mount. This app doesn't
mount the card: it opens the raw partition (macOS asks for your password) and reads only the
parts of the FAT32 file system it needs.

    ./scripts/build-app.sh          # builds "build/Pocket Finder.app"

To publish a release, push a version tag. GitHub Actions builds the app and attaches it as a zip:

    git tag v1.0.0 && git push upstream v1.0.0

- The window shows a Mac folder on the left and the card on the right. Copy the selection across with the
  arrow buttons (Command-Option-Right / Left), or drag it. Pick the Mac folder from the menu above its list.
- The Mac side can't delete, rename or move files; use Finder for that.
- When files already exist, Replace Changed Only skips those whose size and date match. That's a guess: being
  certain means reading the whole file, which takes as long as copying it. The Pocket updates the
  date of a save when it changes, so this works for `Saves` and `Memories`. Files in any other folder chosen
  for backup always count as changed, because that hasn't been checked for them.
- Add files with Command-V after copying them in Finder, by dragging, or with File > Add Files.
- Command-C fetches the selected items from the card into a temporary folder, then Command-V pastes
  them in Finder. The status bar says when they're ready.
- Back Up Saves (Command-B) copies `Saves` and `Memories` into a new dated folder on the Mac. Choose the
  destination and the card folders in Settings. It always reads every file and
  doesn't rely on dates.
- While the app is running it stops macOS trying to mount the Pocket.
- Data is written before the directory entry that points to it, so a pulled cable costs at most
  the file being copied. If a rename is cut off, both names can remain and share the same data:
  copy the file off before deleting either one.
- FAT32 only, not exFAT.

## Layout

- `Sources/FatCore`: the FAT32 engine
- `Sources/CDisk`: opening the device through `authopen`
- `Sources/PocketFinder`: the app
- `Resources`: the icon. To change it: `swift scripts/make-icon.swift ARTWORK Resources/AppIcon.icns`
- `Sources/fattool`, `scripts/fuzz.py`: tests, run on throwaway disk images only

      swift build -c release --product fattool && python3 scripts/fuzz.py 1
