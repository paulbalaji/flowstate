# Command line

Use `/Applications/flowstate.app/Contents/MacOS/flowstate` on Apple Silicon. The same command works locally with any file the app can develop. To build the command from a checkout for development, run `Scripts/zig.sh cli`.

```sh
cli=/Applications/flowstate.app/Contents/MacOS/flowstate
photo=/path/to/photo.DNG
folder=/path/to/photos
project=/path/to/closed.flowstate

"$cli" photos "$folder"
"$cli" photos "$project"
"$cli" preview "$photo" --jpeg preview.jpg
"$cli" preview "$photo" --numbers --region 120,80,100,100
"$cli" preview "$photo" --jpeg crop.jpg --numbers --region 120,80,100,100
"$cli" edits "$photo"
printf '%s\n' '{"exposure":0.5,"contrast":20,"shadows":-30}' > recipe.json
"$cli" render "$photo" --edits recipe.json --output delivery.jpg
"$cli" preset "$photo" --edits recipe.json --output treatment.fspreset
"$cli" render "$photo" --preset treatment.fspreset --output print.tif
```

`photos` lists original files in a folder recursively or lists stored records, including virtual copies, in a closed project. Each row carries the photo ID, name, capture time, camera, optional ISO, flag and star rating. If the project needs recovery or an update, open it in the app first and close it before retrying.

`preview` uses the app's export preview at a long edge of 640 pixels and JPEG quality 80 by default. Set `--edge` to 1–4096. Region coordinates are integer pixels in the resized, edited photo, with the origin in the upper left. Both outputs use the region when given. Numbers describe the sRGB pixels before JPEG compression. Each channel has 256 histogram bins, black and white clipped fractions and a median code. Sharpness is the mean square of the differences in encoded Rec. 709 luma between adjacent pixels. It is comparable at the same scale. White balance is the applied RAW temperature and tint, or the warmth slider number and tint for finished pictures.

`render` makes a full-size app export and keeps the photo’s capture time. The output extension chooses ProPhoto RGB at 16 bits per channel for TIFF, or sRGB at the app's default quality for JPEG. Preview and render accept the same edits and presets. The output directory must exist. A file at the requested name is left alone. If the drive runs out of space, the command exits with status 5 and leaves no partial file.

`edits FILE` shows the slider keys, current numbers, ranges and starting values for the photo. Use those same numbers in a JSON object with `--edits`. Include the controls you want to change. Use `temp` for RAW white balance and `temperature` for the finished-photo slider, where 6500 is the starting value. Choose a film by name with `profile`, for example `{"profile":"Soft","film.strength":80,"film.push":0.5,"film.grain":15}`. Choosing a different film starts at Strength 100, Push 0 and Film Grain 25. Fast has no Push slider. The guide lists the available profiles.

To copy a complete project record, use `--record FILE` in place of `--edits FILE`. The record has `renderingVersion` and `edits` keys. Use `edits FILE --record EDITS` to see the complete record’s numbers as they appear in Develop. Include the project's packed brush data as base64 in `brushes` for records that reference brush strokes or subjects.

`preset` saves the recipe to a new `.fspreset` at the chosen path. It uses the filename as the name unless you supply `--name`. To use it in the app, put it in `~/Library/Application Support/flowstate/Presets` and choose **Settings → Read Presets Again**. Heal belongs to its original and is reported in `unsupported` when present. Preview and render take a `.fspreset` with `--preset` and report any skipped settings in the same field.

An edit that has no visible effect on the current photo is listed in `noEffect`. The `used` field gives any slider numbers rounded to the step shown in Develop.

Each successful data command writes one JSON value on stdout. Diagnostics go to stderr. Exit codes are 0 for success, 1 for a crash, 2 for usage, 3 for input, 4 for a processing failure and 5 for output publication. For Lightroom comparison scripts, `render --pairs DIRECTORY` reads the private manifest on stdin and returns per-frame status as JSON. Project writing and camera-specific reference tools are in RenderPairs.

## Connect an AI client

AI access is off until you set it up. flowstate sends replies locally over stdio. Your AI client may send previews off your Mac. By default it gets pictures, photo numbers, dimensions and numeric camera settings. Add `--names` to share filenames, capture times, GPS coordinates and lens text when present. The client can see previews of photos directly inside the chosen folder. It has no access to subfolders or projects through flowstate. It previews and exports with the supplied slider numbers and leaves originals and existing exports alone.

The server starts only when a client configured to use it connects. Choose an existing local folder with up to 2,000 photos and a separate existing folder for exports. Replace both folder paths and run the command for your client.

**Codex**

```sh
codex mcp add flowstate -- \
  /Applications/flowstate.app/Contents/MacOS/flowstate \
  mcp \
  --photos "/path/to/photos" \
  --export "/path/to/exports"
```

**Claude Code**

```sh
claude mcp add \
  --scope user \
  --transport stdio \
  flowstate -- \
  /Applications/flowstate.app/Contents/MacOS/flowstate \
  mcp \
  --photos "/path/to/photos" \
  --export "/path/to/exports"
```

Add `--save-presets` at the end of either command if you want `save_preset` to write new `.fspreset` files into the export folder. You can use those presets on other photos.

Call `photos` for the numbered originals directly in the folder. Use `next` as `start` to read more pages and start again at 1 to refresh. Photo numbers stay with the same originals until the server closes. Added and replaced originals get new numbers, and removed originals leave gaps. Call `controls` for the Develop values or request the `Profile` group for films and their sliders. `look` gives 512-pixel previews. Send all the edits you want with each look or export.

Use `photo` for one number or `photos` for up to 16 numbers in a `look` or `export` call. To vary the edits, include entries such as `{"photo":2,"edits":{"exposure":-0.25}}`. Edits on an entry replace the shared edits for that entry. `look` can take a region with `x`, `y`, `width`, and `height` in preview pixels from the top left. Its reply stays within 1 MiB and names photos to request separately if it fills up. `export` writes JPEG or 16-bit TIFF, keeps the capture time and reports each photo's result. If the drive runs out of space, failed photos leave no partial files. Any completed exports stay in the folder.

The server accepts one tool call at a time and closes when the client disconnects. It supports MCP 2026-07-28 discovery and the earlier initialise handshake. See the [MCP discovery specification](https://modelcontextprotocol.io/specification/2026-07-28/server/discover) and [legacy lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle).
