# Orchard AI Driver – FS25

The base game helper cannot work in vineyards, olive groves or coffee rows. **Orchard AI Driver can.**
Press **H** in your grape, olive or coffee harvester and the machine works the plantation by itself.

![icon](icon_preview.png)

## How it works
1. Sit in the harvester, on a planted row (the row under the machine is where the route starts).
2. Press **H** (or **Alt + V**). The mod reads the rows from the game's vine data, tells planted rows from the lines between them, and plans a route.
3. The machine drives the route: lowered and turned on in the rows, lifted on the headland.

## Features
- **Right crop only**: a grape harvester works only vineyards, an olive harvester only olives, a coffee harvester only coffee
- **Finds the rows by itself**: row positions and lengths come from the vine data, clipped to the farmland and trimmed to where the fruit is. Lines between the rows and areas without fruit are ignored
- **Every second row**: because the turn radius is large, the route skips every other row (rows 1, 3, 5, 7 …) and drives in one direction away from the start row
- **Stops at harvested rows**: the route ends before the first row that has nothing left to harvest
- **Drives from the farm**: press H far away from your plantation and the helper drives there on its own, lines up with the first row and starts working
- **Clean headland turns**: U-turn or bulb turn depending on the row spacing, with a straight run to line up with the next row
- **Tank handling**: warns at 80 %, stops when the harvest tank is full and carries on after unloading
- **Obstacles**: waits for vehicles in the way; if a turn is blocked it backs up and tries another turn shape, and it stops if nothing works
- **Works without you**: leave the cab, a farmer takes your seat and the machine keeps working
- **Route shown on the ground**: green = work, orange = turn

## Messages
The mod only shows a few in-game messages, each with the farmland number: started, stopped manually, done, blocked and stopped, tank 80 % full and tank full. Problems before the start (no plantation found, no matching crop, helper could not drive to the plantation) are shown as warnings.

## Controls
| Key | What it does |
|---|---|
| `H` | Start / stop (only on vine, olive and coffee machines) |
| `Alt + V` | Same as H |

## Console
| Command | What it does |
|---|---|
| `vaSpeed 10 7` | Work speed and turn speed (km/h) |
| `vaRadius 4` | Turning radius (m) |
| `vaSteerSign` | Flip the steering direction |
| `vaSpacing 2.8` | Row spacing for rows taught by hand (m) |

## Install
Download **FS_OrchardAI.zip** from the [latest release](../../releases/latest) and put it in your `mods` folder. Do not unzip it.

## Build
Every push to `main` starts a GitHub Actions workflow (`.github/workflows/build.yml`). It packs all `.lua`, `.dds` and `.xml` files and the `l10n` folder into `FS_OrchardAI.zip` and publishes it as a release named after the commit (`build-<first 8 characters of the commit>`). Older releases are kept.

The version in `modDesc.xml` is replaced by the same 8 characters in the build only, so the file in the repository stays unchanged and the workflow never commits anything. Pull requests and manual runs only attach the zip to the workflow run.

## Info
- Game: Farming Simulator 25
- Multiplayer supported
- Languages: English, German, French
- Author: **FS Modding**

## License
Free to use. Do not reupload, sell or publish modified versions without permission. See [LICENSE](LICENSE).
