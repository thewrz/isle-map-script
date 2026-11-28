# Isle Map Bridge

Shows where you are in **The Isle** on a shared [islemaps.com](https://www.islemaps.com) map, so
your group can find each other. Every time the game copies your location, your marker on the map
updates on its own. No more alt-tabbing to paste coordinates.

It only reads the clipboard. It does not read, change or touch the game.

## Get started

### Windows

1. Download **[isle-map.bat](https://github.com/thewrz/isle-map-script/releases/latest/download/isle-map.bat)**.
2. Double-click it. If Windows shows "Windows protected your PC", click **More info**, then
   **Run anyway**. That appears for any downloaded script.
3. Type the name you want on the map, then paste the room code or link you were given.

**Using Microsoft Edge?** Edge holds back the download and says "isle-map.bat isn't commonly
downloaded". In the downloads list, point at the file, click **...**, then **Keep**. In the box
that opens, click **Show more**, then **Keep anyway**. After that, carry on from step 2.

Nothing to install: it uses the PowerShell that comes with Windows.

### Linux

Paste this into a terminal:

```sh
curl -fsSLO https://github.com/thewrz/isle-map-script/releases/latest/download/isle-map.sh && sh isle-map.sh
```

It needs Python 3 and a clipboard tool (`wl-clipboard` on Wayland, `xclip` on X11). Most desktops
already have both, and the script says so if one is missing.

## Using it

1. Start the script and leave its window open.
2. Open the map link it prints, to see everyone in the room.
3. In the game, copy your location, the same way you would before pasting it into islemaps.com.
   Your marker moves each time you do.

Keys while it is running:

| Key | What it does |
| --- | --- |
| `N` | Change your name |
| `R` | Change room, or type `NEW` to make one |
| `O` | Open the map in your default browser (Edge, Chrome, Firefox, any of them) |
| `P` | Pause or resume sharing your position |
| `Q` | Quit |

Your name and room are remembered, so next time it just starts. No room yet? Press Enter at the
room question and it makes one; send the map link to your friends.

## For whoever hands this out

Open the script in a text editor and set the default room near the top (`$DefaultRoom` in
`isle-map.bat`, `DEFAULT_ROOM` in `isle-map.sh`). New players then only have to type a name and
press Enter.

## How it works

The game puts your coordinates on the clipboard as text like `-12,345.6, 78,901.2, 3,456.7`. The
script checks the clipboard once a second, and when it sees new coordinates it sends them to your
room over the same connection the islemaps.com page uses, at most once every 2.5 seconds. Other
clipboard contents are ignored and never leave your computer.

Settings are stored in `%APPDATA%\IsleMapBridge\config.json` on Windows and
`~/.config/isle-map-bridge/config.json` on Linux. Delete that file to start over.

This is an unofficial helper. It is not affiliated with islemaps.com or with the makers of
The Isle, and it may stop working if the site changes.

## Development

```sh
python3 -m unittest discover -s tests          # Python half of isle-map.sh
pwsh -NoProfile -File tests/test_isle_map.ps1  # PowerShell half of isle-map.bat
```

Each script is one file on purpose, so it can be handed to someone as a single download.

## License

[MIT](LICENSE)
