# Pictures and website

Where the public pictures come from, how to make them again and how to publish the site. Recipes for pictures of older versions are in the [long version](https://github.com/paulbalaji/flowstate/blob/8a7493f32a8a9f81c59e7716b7824fdcfc8728b8/docs/screenshots.md).

## Photo credits

The [National Park Service](https://www.nps.gov/glac/learn/photosmultimedia/photogallery.htm) publishes these Glacier National Park photographs in the public domain. The screenshots show a sample project with invented filenames, collections, ratings and edits. Develop shows Golden Valley.

| Sample | Credit | Source |
|---|---|---|
| [Golden Valley](https://www.flickr.com/photos/glaciernps/51420895269/) | National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASunrise_in_Many_Glacier_%2851420895269%29.jpg) |
| [Oldman Lake](https://www.flickr.com/photos/glaciernps/29401926236/) | Jacob W. Frank, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASunrise_Reflections_at_Oldman_Lake_%2829401926236%29.jpg) |
| [Fifty Mountain](https://www.flickr.com/photos/glaciernps/51421329695/) | National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASunset_at_a_Mountain_Meadow_%2851421329695%29.jpg) |
| [Grinnell](https://www.flickr.com/photos/glaciernps/43931388101/) | National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3AGrinnell_Glacier_%2843931388101%29.jpg) |
| [Mount Wilbur](https://www.flickr.com/photos/glaciernps/18996531294/) | Jacob W. Frank, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3AMount_Wilbur_Sunrise_from_Swiftcurrent_Lake_%2818996531294%29.jpg) |
| [Apgar](https://www.flickr.com/photos/glaciernps/50248930332/) | National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASunrise_at_Lake_McDonald_%2850248930332%29.jpg) |
| [Clements](https://www.flickr.com/photos/glaciernps/20360541280/) | Jacob W. Frank, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3AWildflowers_Below_Clements_Mountain_%2820360541280%29.jpg) |
| [Sun Road](https://www.flickr.com/photos/glaciernps/43211200684/) | National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASunset_from_Going-to-the-Sun_Road_%2843211200684%29.jpg) |
| [Saint Mary](https://www.flickr.com/photos/glaciernps/28999726906/) | Jacob W. Frank, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASaint_Mary_Lake_Long_Exposure_Portrait_%2828999726906%29.jpg) |
| [Milky Way](https://www.flickr.com/photos/glaciernps/19928301093/) | Jacob W. Frank, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3AFlowers_and_Milky_Way_%2819928301093%29.jpg) |
| [Howe Ridge](https://www.flickr.com/photos/glaciernps/25711252203/) | Jacob W. Frank, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3APastel_Sunrise_over_Howe_Ridge_%2825711252203%29.jpg) |
| [Many Glacier](https://www.flickr.com/photos/glaciernps/19431136310/) | Jacob W. Frank, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3AMany_Glacier_Valley_Sunrise_%2819431136310%29.jpg) |

These appear only on the website. The sample download leaves them out.

| Sample | Credit | Source |
|---|---|---|
| [Chief Mountain](https://www.flickr.com/photos/glaciernps/48490364537/) | National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASpring_Sunset_over_Glacier_National_Park_%2848490364537%29.jpg) |
| [Sun Point](https://www.flickr.com/photos/glaciernps/54005563175/) | Sophia Britto, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASun_Point_and_St_Mary_Lake_%2854005563175%29.jpg) |
| [Alpenglow](https://www.flickr.com/photos/glaciernps/50299037863/) | National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3AMountain_Landscape_at_Sunset_-_Flickr_-_GlacierNPS.jpg) |
| Lodge | Jacob W. Frank, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ALake_McDonald_Lodge_%2819345505936%29.jpg) |
| Road, River, Hall and Stall: `ddddavid_95A4475.CR3`, `ddddavid_95A1895.CR3`, `ddddavid_95A3034.CR3` and `ddddavid_95A4903.CR3` from an EOS R6 Mark III | `ddddavid-he`, CC0 | [lightcraft-r6iii-cc0-samples](https://github.com/ddddavid-he/lightcraft-r6iii-cc0-samples) |

The About window uses the same public domain Howe Ridge photograph, credited to Jacob W. Frank, National Park Service.

## 0.18.0 examples

- **Films:** Use the [three credited RAWs in the release post](https://flowstate.rocks/blog/0-18-0/#film) and export sRGB at each film’s starting settings. On the dusk RAW, put Blue hour on Soft and Vivid. Set the composite curve to (0, 0.065), (0.29, 0.27), (0.68, 0.75), (1, 0.96). Grade shadows at hue 210 and saturation 25, and highlights at hue 42 and saturation 37. Compare Silver and Monochrome on the portrait.
- **Double Exposure:** Use the [couple and swans in the release post](https://flowstate.rocks/blog/0-18-0/#double). The couple contributes 71%. Set the second photo’s horizontal offset to −0.21, vertical offset to +0.10 and scale to 1.55. **Sandwich:** Apgar gives the frame and Flowers and Milky Way 32%. Keep the second photo centred and filling the frame. Merge to DNG, then export without edits.
- **Shadows:** [Lizard by micharambou](https://discuss.pixls.us/t/49668), CC BY-SA. Export the whole RAW at Shadows +100.
- **Close-up:** Use the real Develop window at Fit for Golden Valley. Press N to open the 100% close-up on the cliff. Use the full capture at 2640 × 1660. The ordinary Develop capture shows the film tiles and leaves the Navigator open.

## Refresh the two workspace screenshots

Run `Scripts/screenshots.sh` on a Mac with the [build tools](../README.md#build) and a Retina display. It downloads the twelve samples once, checks their hashes, and draws Library and Develop, with the top bar and the window’s buttons, from a disposable project with [the capture tool](../Sources/Screenshots/Screenshots.swift). It takes no picture of the desktop.

Look at both files in `website/screenshots/` before you commit. Check for missing thumbnails or controls and for unexpected metadata. Keep the file names, because the README and the site use them. Show the version that people can download. Then make the smaller copies:

```sh
(cd website/screenshots
for scene in import library develop export; do
    sips -s format avif -s formatOptions 55 "$scene.jpg" --out "$scene.avif" >/dev/null
    sips -s format avif -s formatOptions 55 --resampleWidth 1320 "$scene.jpg" --out "$scene-1320.avif" >/dev/null
    sips -s format jpeg -s formatOptions 75 --resampleWidth 1320 "$scene.jpg" --out "$scene-1320.jpg" >/dev/null
done)
```

The home page and the post for 0.9.0 also show `import.jpg` and `export.jpg`. For `import`, open the folder with the twelve samples in Import on Add at 1320 × 830 points and use the whole window at 2640 × 1660. For `export`, use the same workspace at 1512 × 945 points, take 3024 × 1888 at (0, 0) and resize it to 2640 × 1648.

## Website photographs

The photographs in `website/photos/` are public domain samples from the table above. Grinnell uses flowstate 0.3.0 exports at 1800 × 1200 (AVIF) and 1000 × 666 (JPEG). Keep the slider positions beside Grinnell in step with these settings.

| File | Sample | Settings |
|---|---|---|
| `grinnell-original` | Grinnell | Colour, as imported |
| `grinnell-edited` | Grinnell | Colour, Temp 6,900, Exposure +0.10, Highlights −30, Shadows +20, Clarity +10, Dehaze +8, Vibrance +25 |
| `grinnell-mono` | Grinnell | Monochrome, Highlights −25, Shadows +15, Clarity +10, Dehaze +8, B&W mix Aqua −35 and Blue −45 |

The photograph at the top is the unedited Golden Valley sample, the one the Develop screenshot has open. Its smooth sky shows blocks at low quality, so the AVIF files are 10-bit. From the repository root:

```sh
sample=".build/sample-landscapes/Golden Valley.jpg"
for size in "2880 34" "1600 32"; do
    read -r width quality <<< "$size"
    ffmpeg -y -i "$sample" -frames:v 1 \
        -vf "scale=$width:-2:flags=lanczos,format=yuv420p10le,setparams=color_primaries=bt709:color_trc=iec61966-2-1" \
        -c:v libsvtav1 -crf "$quality" -preset 2 -svtav1-params tune=0 "website/photos/golden-valley-$width.avif"
done
sips -s format jpeg -s formatOptions 55 --resampleWidth 1600 "$sample" --out website/photos/golden-valley-1600.jpg
```

## Features pictures

The Features page uses `website/photos/` too. Before and After are exports from the same photo with flowstate 0.5.0, at 1800 × 1200 (Heal 1500 × 1000).

| File | Sample | How to remake it |
|---|---|---|
| `masks-before`, `masks-after` | Chief Mountain | One linear gradient from 10% to 62% of the height with Exposure −1.20 and Contrast +20. Another from 90% up to 55% with Exposure +1.60, Shadows +50 and Temp +14. |
| `heal-before`, `heal-after` | Grinnell | Click eleven stones on the ice at the right with Heal and keep the source it chooses. Export at full size and take 1500 × 1000 at (3862, 1882). |
| `glow-before`, `glow-after` | Sun Point | Halation, Amount 100, Range 60, Spread 80 |

The other pictures show the workspace at 1080 × 720 points, captured offscreen at 2160 × 1440. The capture tool only draws the two README views, so these need scenes of their own. Keep local folder names out of them.

| File | Workspace | Phone crop |
|---|---|---|
| `compare` | Compare with Golden Valley, Fifty Mountain, Many Glacier and Mount Wilbur | 1640 × 1214 at (0, 66) of a window at 820 × 640 points |
| `grain` | Golden Valley at 100% in Develop. Grain is Speckled, Amount 45, Size 25, Roughness 50. The left panel and filmstrip are hidden. | 1040 × 1300 at (1120, 72) |
| `presets` | Many Glacier in Develop with four saved presets and Black and White applied. The presets and folders, including Landscape and Glacier, are examples created for the screenshot. The right panel and filmstrip are hidden. | 1040 × 1300 at (0, 72) |
| `lightroom` | Library after importing a made-up Lightroom catalogue with eleven samples and one virtual copy. The right panel and filmstrip are hidden. | 822 × 1142 at (0, 74) |
| `heal-tool` | Grinnell at 100% in Develop with Heal open, centred on (84%, 65.5%), after the eleven clicks above. The first repair is selected. The left panel and filmstrip are hidden. | 944 × 1180 at (380, 104) |

Save the phone crops as `-tall.avif`, with an even width and height. Use `sips` as above at quality 55 for AVIF, and 70 at 1000 pixels wide for JPEG.

## Feature page pictures

Each page under `website/features/` has at least one picture of its own. Exports are from 0.5.0 unless noted, with only the settings below changed. Crops are in pixels from the top left of the export.

| File | Sample | How to remake it |
|---|---|---|
| `lodge-before`, `lodge-after` | Lodge | Export at 3608 on the long edge. Take 2405 × 1804 at (0, 0) of both and resize to 1800 × 1350. The guides run from (6%, 52%) to (7.5%, 44%) and from (74.5%, 12%) to (76.5%, 54%). |
| `road-before`, `road-after` | Road | Exposure +0.70, Highlights −60, Shadows +60. 1800 × 1200 |
| `flowers-colour`, `flowers-mono` | Clements | Colour and Monochrome, nothing else. 1024 × 682 |
| `grain-standard`, `grain-speckled`, `grain-coarse`, `grain-night` | Saint Mary | Amount 60, Size 35, Roughness 50. Export at 2400 on the long edge, take 220 × 166 at (930, 1272) and enlarge it four times without smoothing |
| `glow-diffusion`, `glow-bloom`, `glow-halation`, `glow-motion`, `glow-streak` | Sun Point | Amount 70, Range 50, Spread 60. 800 wide |

These show the workspace, captured offscreen like the pictures above.

| File | Workspace | Crop |
|---|---|---|
| `compare-100` | Compare at 100% with Golden Valley and Fifty Mountain | None |
| `masks-subject` | In 0.12.0, open `lodge-before.jpg` in Dark with Subject and the overlay on | Resize 2200 × 1468 to 2160 × 1440. Phone 1118 × 830 at (1042, 74) after resizing |
| `crop-tool` | Fifty Mountain in Crop, turned 3.5° | Phone 1160 × 920 at (430, 120) |
| `guides` | The Guides sheet with the two guides above, in a window at 1600 × 1300 points | 1026 × 900 at (1086, 584) |
| `save-preset` | Save Preset with Clements open | 1352 × 1018 at (404, 211) |
| `recall` | Find Exported Edit with Oldman Lake. The renamed export is in Colour and the photo is now in Monochrome | 2000 × 932 at (80, 253) |
| `capture-time` | Adjust capture time on three photos in Library | 992 × 416 at (584, 512) |
| `lightroom-review` | The review for the made-up Lightroom catalogue, before Import | 1520 × 668 at (320, 386). Phone 1190 × 560 at the same place |

These come from full window captures at 2640 × 1660, with a narrower one at 1640 × 1000.

| File | Workspace | Crop |
|---|---|---|
| `stacks` | Library with four copies of Golden Valley, named Valley 01 to 04, in a closed stack beside eleven samples | 2160 × 890 at (0, 0) after resizing to 2160 wide. Phone 650 × 546 at (366, 64) of that |
| `stacks-open` | The same with the stack open | 1580 × 664 at (450, 76) |
| `try-preset` | Try with fifteen samples, the made-up preset Evening Warmth and Fifty Mountain left out | 2640 × 1420 at (0, 0), resized to 2160 wide. Phone 1070 × 966 at (372, 0) of that |
| `import-photographers` | Import on Copy with ten samples, four made-up photographers and Ann Lee ticked. The samples on the card and her photo in the project have the same made-up camera serial number | 1380 × 552 at (1256, 94). Phone 836 × 552 at (1800, 94). Leave out the source path and the free space, which are those of the Mac |

These come from full window captures of 0.9.0 with the window’s own buttons, at 3024 × 1890, 2560 × 1600, 2640 × 1660 and 1640 × 1000. All of them use the twelve samples.

| File | Workspace | Crop |
|---|---|---|
| `export` | Export with six photos and the default settings | None. 2160 wide. Phone 1080 × 734 at (560, 0) of the narrow capture |
| `export-size` | Export in Dark with four sample JPEGs and simulated free space on Field | Full 1640 × 1000 workspace capture. |
| `import` | In 0.15.0, Import on Copy at 1100 × 700 points, with fifteen samples on a made-up card, a destination and a second copy | 1846 × 968 at (354, 0). Phone 1058 × 904 at (1142, 64) |
| `wall` | In 0.15.0, eight projects named after places in the park, with a pick in each | None. Phone 1090 × 1244 at (0, 66) of a window at 820 × 900 points |
| `wall-two` | Two projects | 1700 × 926 at (0, 64) of the 2560 capture |
| `top-081`, `top-090` | Library in 0.8.1 and 0.9.0, both 1320 points wide. For 0.8.1, give the capture tool a titled window called flowstate and draw the view around its content | 2640 × 330 at (0, 0) |

The files ending in `-sketch.svg`, `drag-map.svg`, `drive-wait.svg`, `copy-map.svg`, `strip-map.svg` and `format-map.svg` are drawings, 696 wide with labels at 15 units. Each has a `-tall.svg` for phones, 354 wide with labels at 14, except `blur-sketch.svg`. Say so under any picture of something that isn’t in the app yet.

### The two comparisons in 0.10.0

Both use Golden Valley, National Park Service. The iPhone example illustrates the change with a test DNG made from the public JPEG, a sample tone curve and a brightness map. It is not a camera test.
Capture Colour at Fit without edits for `start-090` and `start-0100`. For `drag-090`, add a linear gradient in 0.9.0 at −1 EV from 20% to 60% down the picture. For `drag-0100`, open a copy of that edited project in 0.10.0. Zoom to 100% for both. Capture the canvas while dragging Exposure at +0.65 EV. Enlarge 480 × 320 at (170, 240) from the 1524 × 1240 view to 1500 × 1000.

### 0.11.0

The four appearances come from full window captures at 2640 × 1660, with the twelve samples and one capture of each view per appearance.

| File | Workspace | Crop |
|---|---|---|
| `dark-zoom`, `islands-zoom`, `shell-zoom`, `glow-zoom` | Golden Valley at 100% in Develop | None. A copy at 1320 wide. Phone 1100 × 1100 at (0, 0) |
| `dark-library`, `islands-library`, `shell-library`, `glow-library` | Library with four photos selected and Grinnell current | The same |
| `looks-row` | The four `zoom` captures | 642 × 1100 at (0, 70) of each in sRGB, side by side on #0e0e0e with 24 between them. The JPEG is 1320 wide. Phone two by two |
| `glow-panel` | `glow-zoom` | 1320 × 550 at (0, 64) |
| `export-results` | Export in Dark after a batch with one photo skipped | 1900 × 180 at (0, 1486). Phone the first 720 |
| `import-ticks` | Import in Dark with six samples already in the project | 1600 × 510 at (420, 206). Phone the first 800 |

[limit_demo.zig](../Scripts/limit_demo.zig) draws the live **Limit to** demo. It uses [mask_range.zig](../Zig/mask_range.zig) from the app and its own copy of how [rgb_develop.zig](../Zig/rgb_develop.zig) lowers Exposure on a finished photo. If either changes, change the copy too and build the demo again:

```sh
.build/toolchain/bin/python-zig build-exe -target wasm32-freestanding -mcpu=generic -O ReleaseFast -fstrip \
    -fno-entry -rdynamic --stack 4194304 --dep mask_range -Mroot=Scripts/limit_demo.zig \
    -Mmask_range=Zig/mask_range.zig -femit-bin=website/demo/limit-to.wasm
```

`limit-demo-original` is Golden Valley at 1200 × 800 in sRGB and `limit-demo` shows the demo as it opens. `limit-original`, `limit-gradient` and `limit-brightness` are Many Glacier at 1500 × 1000, drawn by the same code at that size: a linear gradient from 10% to 80% down the picture, Exposure −1.6, then Brightness from 72 to 100.

### 0.11.2

For the new title bar, capture `islands-library` and `shell-library` as above. Use All photos in import order, with the first four selected. Use lines 1, 6, 7, 4, 2, 3, 11, 10, 8, 9, 5 and 12 of `Scripts/samples.tsv` in that order. Keep the window buttons in the 1100 × 1100 phone crop at (0, 0).

For `islands-0111` and `islands-0112` in `blog/0-11-2/`, take 400 × 224 at (0, 0) from the full Islands Library picture in 0.11.1 and from the new capture.

### 0.12.0

For both versions and the Subject and Limit to pictures, capture the window frame with its own buttons, as in [Screenshots.swift](../Sources/Screenshots/Screenshots.swift). Check the top left of each full window before making the crops.

For `blog/0-12-0/before` and `after`, open Golden Valley at Fit in Dark, 1100 × 700 pt, in 0.11.2 and 0.12.0. Keep the filmstrip open. Draw four linear gradients from the top, bottom, left and lower left, with a radial gradient on the right before the fourth and another in the middle last. Keep the sixth mask selected. Use the full 2200 × 1400 capture and a 1300 × 1124 phone crop at (900, 66). For `masks-row`, take 1320 × 550 at (880, 240) from `after`.

For `limit-panel`, use Golden Valley in Dark at 2640 × 1660. Draw a linear gradient down from the sky, set Exposure to −0.62 and turn on Show Overlay. Set Limit to Brightness, From 63, To 100. Take 1240 × 840 at (1400, 188).

### 0.13.0

The [Nikon D5600](https://rawdb.dnglab.org/sets/Nikon/D5600) at ISO 12800 and [Fujifilm X-S20](https://rawdb.dnglab.org/sets/Fujifilm/X-S20) at ISO 160 are from RawDB (CC0). Both use Colour, As Shot and Colour Noise 25. Resize the imports to 1200 × 800. For the release lists, centre a 1320 × 550 crop on the garden after reducing its width to 1320.

For the branches, use [MaySeikatsu’s Nikon ZR FX L](https://rawdb.dnglab.org/sets/Nikon/ZR) at ISO 400 (CC0). From each 6048 × 4032 import, take the same 64 × 45 pixels at (5522, 1418), enlarge them eight times without smoothing and save an sRGB PNG. Use 0.12.0 for the first picture and 0.13.0 for the second.

### 0.16.0

Both comparisons use Colour, As Shot and Exposure −2. For the [Nikon photo by nonophuran](https://discuss.pixls.us/t/55262), take 898 × 798 pixels at (1001, 1950). For the [Canon EOS 700D sunset by dqpcoxeas](https://discuss.pixls.us/t/60662), take 228 × 130 pixels at (2242, 1700) and enlarge three times without smoothing. The Releases page shows a wider comparison of the Nikon photo. The originals and all these crops are [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).

### Pictures on the roadmap and releases pages

`orientation` is 796 × 332 at (452, 784) of `screenshots/library`.

Show one change per version at 12∶5, from a working build, at 1320 × 550. Leave the picture out while there is nothing real to show. Save the crop as a PNG outside the site and use `sips` as above. Keep both files below 120 KB and put their size in pixels on the image. Git ignores JPEGs so that private photos stay out. Add a new public one with `git add -f` and its full name.

## Preview and publish the website

[flowstate.rocks](https://flowstate.rocks/) serves only the static files in `website/`: the home page, Features, Blog, Releases, Roadmap, Install and a page for each feature or plan. They need no build step.

Give each new `website/NAME/index.html` a `<title>`, `<meta name="description" content="…">` and `<main>` with a heading in `<h1>`. [website.py](../Scripts/website.py) supplies the rest, including the link metadata, sitemap and feed. Change the menu, header or footer there. Run `python3 Scripts/link_previews.py` to draw new or changed cards, then `python3 Scripts/website.py`.

CI runs `python3 Scripts/website.py --check`, which names what is wrong with a page. It can't check facts. Lead with what the photographer can do, explain why and give the limits. Check every claim against the app, the changelog or a test, and leave out what you can’t back. Say about Lightroom only what [the coverage list](lightroom-coverage.md) or our own measurements show.

Inside `<main>`, use the layout that fits the text: `steps` for things done in order, `prose` for reasons and limits, `beside` for one point next to a picture (`beside small` if the picture is under 1,000 pixels wide), `facts` only for a list of equal things, `strip` for the same photo in several versions and `shortcuts` for keys. Leave out any part a page doesn’t need. Put `data-gap="what is missing"` on a paragraph you can’t finish yet. The check fails until it’s gone. A page that would say less than half of [Heal](../website/features/heal/index.html) belongs on the page next to it.

A page for a feature or a plan goes in `website/features/NAME/` and keeps that address when the feature ships. Put the state on top: **Since 0.5.0** or **Planned for 0.6.0**. A planned page says what is decided and what is open, with a sketch at most.

At a release:

1. Write the post under `website/blog/` (for example `0-7-0/`), with `article:published_time` set to when the release should go out. Say what changed for someone editing photos and what to know before updating. Link to the feature pages. Leave the full list to the changelog. Use the version followed by “Release Notes”, with one `<p class="line">` below it that names the two or three biggest things. Put an empty `<p class="get"></p>` where the download goes. website.py fills it in, and from then on the button of every older post offers the new version.
2. Move the version from Roadmap to Releases. The newest comes first and has the `released` class. Update it on the home page and under Install, and keep `id="next"` on the first upcoming release.
3. Change **Planned for** to **Since** on the pages of the features it adds.
4. Once the release is out, set `article:published_time` to its `publishedAt` on GitHub (`gh release view vX.Y.Z --json publishedAt`), in the commit that adds the stories of the release. They are sorted around that time. If the day changes, change it in the post and under Releases too.

A story goes in `website/blog/NAME/`. It has a `<title>` of at most 70 characters, a description of at most 110 that also stands below the headline, `article:published_time` for the work it describes, `article:modified_time` for the day it went online, a topic in `article:section`, its release in `article:tag` and at least one figure. No two posts share a minute. Blog lists only stories, newest first. Release notes are listed under Releases, and the feed has both. [stories.py](../Scripts/stories.py) adds the headline, the list under Blog, the links between stories and everything drawn from a table: charts, bytes and the links of code. Edit the text between `<!-- story -->` and `<!-- /story -->`, and never what stands between `<!-- drawn -->` and `<!-- /drawn -->`. `story.js` makes the figures playable, and each has to say the same without it. A code figure links to a full commit on main, so its lines stay where they are. `website.py` colours it by the ending of its file or by `data-language`, with [code_colours.py](../Scripts/code_colours.py). The colours are variables on `.story pre` in `style.css`.

Preview with `python3 -m http.server 8080 --directory website --bind 127.0.0.1`. The Cloudflare Worker configuration lives in `wrangler.jsonc`. Check the upload with `npx --yes wrangler@4.177.0 deploy --dry-run`. An authorised maintainer can publish the same directory by omitting `--dry-run`. The old address redirects here with the Worker in `website-redirect/`, published the same way with `--config website-redirect/wrangler.jsonc`.

## Link preview

Each page has its own `preview.jpg`, 1200 × 630, which chats show for a link. `Scripts/link_previews.py` draws it from the title, the state of a plan and the first picture on the page, using [link-preview.html](link-preview.html). Put `data-card="50% 20% 1.5"` on another picture to use that one instead, with its position and zoom, or `data-card="none"` for a card with just the title. A drawing named `preview.svg` beside the page comes first. The pictures and their credits are the ones listed above. A story puts `data-card` on one picture, drawing or chart. It uses [story-preview.html](story-preview.html) and gets `small.jpg` for the list as well.
