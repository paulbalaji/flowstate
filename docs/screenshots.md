# Workspace screenshots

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

The following photos appear only on the website. The sample download excludes them.

| Sample | Credit | Source |
|---|---|---|
| [Chief Mountain](https://www.flickr.com/photos/glaciernps/48490364537/) | National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASpring_Sunset_over_Glacier_National_Park_%2848490364537%29.jpg) |
| [Sun Point](https://www.flickr.com/photos/glaciernps/54005563175/) | Sophia Britto, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ASun_Point_and_St_Mary_Lake_%2854005563175%29.jpg) |
| [Alpenglow](https://www.flickr.com/photos/glaciernps/50299037863/) | National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3AMountain_Landscape_at_Sunset_-_Flickr_-_GlacierNPS.jpg) |
| Lodge | Jacob W. Frank, National Park Service | [Commons](https://commons.wikimedia.org/wiki/File%3ALake_McDonald_Lodge_%2819345505936%29.jpg) |
| Road, River, Hall and Stall: `ddddavid_95A4475.CR3`, `ddddavid_95A1895.CR3`, `ddddavid_95A3034.CR3` and `ddddavid_95A4903.CR3` from an EOS R6 Mark III | `ddddavid-he`, CC0 | [lightcraft-r6iii-cc0-samples](https://github.com/ddddavid-he/lightcraft-r6iii-cc0-samples) |

The About window uses the same public domain Howe Ridge photograph, credited to Jacob W. Frank, National Park Service.

## Refresh both surfaces

Run `Scripts/screenshots.sh` from the checkout on a Mac with the [build tools](../README.md#build). The first run downloads the twelve listed JPEGs into the ignored build directory and verifies SHA-256 before using them. Subsequent runs reuse those files.

The [capture tool](../Sources/Screenshots/Screenshots.swift) imports the samples into a disposable project and renders the real workspace in a separate window. It skips preset discovery and card monitoring. The inspector uses a fictional folder and omits camera serials. No desktop screenshot is taken.

Inspect both files under `website/screenshots/` before committing. Check for missing thumbnails, controls, histogram, rendering errors and unexpected metadata. Use a Retina display for the 2640 × 1660 captures. Keep the filenames stable so [the README](../README.md) and [the site](https://flowstate.rocks/) show the same views.

Use screenshots from the version offered for download. From the repository root, make the previews for the website and commit them alongside both full-size JPEGs.

```sh
(cd website/screenshots
for scene in develop library; do
    sips -s format avif -s formatOptions 55 "$scene.jpg" --out "$scene.avif" >/dev/null
    sips -s format avif -s formatOptions 55 --resampleWidth 1320 "$scene.jpg" --out "$scene-1320.avif" >/dev/null
    sips -s format jpeg -s formatOptions 75 --resampleWidth 1320 "$scene.jpg" --out "$scene-1320.jpg" >/dev/null
done)
```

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
| `compare` | Compare with Golden Valley, Fifty Mountain, Many Glacier and Mount Wilbur | 1080 × 1350 at (0, 78) |
| `grain` | Golden Valley at 100% in Develop. Grain is Speckled, Amount 45, Size 25, Roughness 50. The left panel and filmstrip are hidden. | 1040 × 1300 at (1120, 72) |
| `presets` | Many Glacier in Develop with four saved presets and Black and White applied. The presets and folders, including Landscape and Glacier, are examples created for the screenshot. The right panel and filmstrip are hidden. | 1040 × 1300 at (0, 72) |
| `lightroom` | Library after importing a made-up Lightroom catalogue with eleven samples and one virtual copy. The right panel and filmstrip are hidden. | 1040 × 1300 at (0, 72) |
| `heal-tool` | Grinnell at 100% in Develop with Heal open, centred on (84%, 65.5%), after the eleven clicks above. The first repair is selected. The left panel and filmstrip are hidden. | 944 × 1180 at (380, 104) |

Save the phone crops as `-tall.avif`, with an even width and height. Use `sips` as above at quality 55 for AVIF, and 70 at 1000 pixels wide for JPEG.

## Feature page pictures

Each page under `website/features/` has at least one picture of its own. Exports are from 0.5.0 unless noted, with only the settings below changed. Crops are in pixels from the top left of the export.

| File | Sample | How to remake it |
|---|---|---|
| `lodge-before`, `lodge-after` | Lodge | Export at 3608 on the long edge. Take 2405 × 1603 at (0, 150) before and at (0, 0) after, then resize to 1800 × 1200. The guides run from (6%, 52%) to (7.5%, 44%) and from (74.5%, 12%) to (76.5%, 54%). |
| `road-before`, `road-after` | Road | Exposure +0.70, Highlights −60, Shadows +60. 1800 × 1200 |
| `flowers-colour`, `flowers-mono` | Clements | Colour and Monochrome, nothing else. 1024 × 682 |
| `grain-standard`, `grain-speckled`, `grain-coarse`, `grain-night` | Saint Mary | Amount 60, Size 35, Roughness 50. Export at 2400 on the long edge, take 440 × 330 at (820, 1190) and double it without smoothing |
| `glow-diffusion`, `glow-bloom`, `glow-halation`, `glow-motion`, `glow-streak` | Sun Point | Amount 70, Range 50, Spread 60. 800 wide |

These show the workspace, captured offscreen like the pictures above.

| File | Workspace | Crop |
|---|---|---|
| `compare-100` | Compare at 100% with Golden Valley and Fifty Mountain | None |
| `masks-subject` | Lodge with Subject and the overlay on | Phone 1040 × 1300 at (600, 72) |
| `crop-tool` | Fifty Mountain in Crop, turned 3.5° | Phone 1160 × 920 at (430, 120) |
| `guides` | The Guides sheet with the two guides above | 2100 × 1370 at (30, 30) |
| `save-preset` | Save Preset with Clements open | 1500 × 1050 at (330, 190) |
| `recall` | Find Exported Edit with Oldman Lake. The renamed export is in Colour and the photo is now in Monochrome | 2060 × 1000 at (50, 230) |
| `capture-time` | Adjust capture time on three photos in Library | 1500 × 1000 at (100, 300). Phone 1040 × 640 at (560, 470) |
| `lightroom-review` | The review for the made-up Lightroom catalogue, before Import | 1560 × 900 at (300, 270) |

The pictures for 0.6.0 come from full window captures at 2640 × 1660, with a narrower one at 1640 × 1000.

| File | Workspace | Crop |
|---|---|---|
| `stacks` | Library with four copies of Golden Valley, named Valley 01 to 04, in a closed stack beside eleven samples | None. 2160 wide. Phone 1040 × 980 at (450, 76) |
| `stacks-open` | The same with the stack open | 1580 × 664 at (450, 76) |
| `try-preset` | Try with fifteen samples, the made-up preset Evening Warmth and Fifty Mountain left out | 2640 × 1420 at (0, 0), resized to 2160 wide. Phone 910 × 1000 at (730, 0) of the narrow capture |
| `import-photographers` | Import on Copy with ten samples, four made-up photographers and Ann Lee ticked. The samples on the card and her photo in the project have the same made-up camera serial number | 1380 × 552 at (1256, 94). Phone 836 × 552 at (1800, 94). Leave out the source path and the free space, which are those of the Mac |

The blog uses tighter crops of these captures to show just the dialogue.

| File | From | Crop |
|---|---|---|
| `post-find-edit` | The capture for `recall` | 1992 × 926 at (84, 258) |
| `post-guides` | The capture for `guides`, with Lodge open | 744 × 608 at (708, 186) |
| `post-capture-time` | The capture for `capture-time` | 985 × 409 at (588, 516) |

The files ending in `-sketch.svg` are drawings. Say so under any picture of something that isn’t in the app yet.

## Roadmap pictures

In `website/releases/index.html`, put the newest release first and give it the `released` class for the red mark. The home page repeats that release. In `website/roadmap/index.html`, keep `id="next"` on the first upcoming release. Show one change per version at 12∶5, with the same framing on phones and laptops. Use a working build for upcoming tools and replace the picture if the tool changes before release. Leave the picture out while there is nothing real to show.

Use sRGB and measure crops in pixels from the top left. For tagged screenshots, use `git show v0.1.0:website/screenshots/library.jpg` or `git show v0.2.0:website/screenshots/develop.jpg` and redirect the output to a temporary file.

| Version | File | How to remake it |
|---|---|---|
| 0.6.0 | `stacks-row` | From the capture for `stacks`, take 1584 × 660 at (452, 76) and resize to 1320 × 550. |
| 0.3.1 | `orientation` | In 0.3.1 run `Scripts/zig.sh screenshots -- OUTPUT` followed by the paths to Sun Road, Fifty Mountain, Saint Mary and Mount Wilbur, in that order. From Library take 1008 × 284 at (932, 84) and centre it on the grid grey (`#131313`) at 1008 × 420. Saint Mary is a portrait JPEG. The Nikon ZR checks used rotated copies of landscape RAWs. |
| 0.3.0 | `profiles` | From the two Grinnell AVIF exports, take 720 × 600 at (180, 280) from `grinnell-edited` and 720 × 600 at (900, 280) from `grinnell-mono`. Join left to right and resize to 960 × 400. |
| 0.2.0 | `balance` | From Develop with Golden Valley open, centre the 552 × 160 white balance panel at (2052, 672) on a 600 × 250 dark grey background (`#282828`). |
| 0.1.0 | `flags` | From Library take 792 × 330 at (451, 99), covering Golden Valley and Oldman Lake. |
| 0.4.0 | `crop` | Turn a copy of Apgar 6.5° anticlockwise and take the central 5600 × 2200 pixels. Open it in Crop at 2300 × 1512 and unlock the aspect ratio. Centre a frame 84% of the width and 72% of the height. Capture at +6.30° while turning so the waterline is level and the fine grid shows. Take 1320 × 550 at (418, 369). |
| 0.5.0 | `gradient` | In 0.5.0, open Oldman Lake in Develop at 1110 × 1080 points. Drag a linear gradient from (45%, 9%) to (54%, 50%) of the photo, measured from the top left. Show the red overlay and draw the window offscreen at three pixels per point, 3330 × 3240. Take 1500 × 625 at (632, 843) and resize to 1320 × 550. Like the Features pictures, it needs a scene of its own. |

Save each crop as a PNG outside the site, then use `sips` as above, at quality 64 for AVIF (68 for Crop) and 82 for JPEG (69 for Crop, 66 for the gradient, 92 for flags and white balance, 40 for stacks). Keep both files below 120 KB each and use their pixel dimensions on the image.

## Preview and publish the website

[flowstate.rocks](https://flowstate.rocks/) serves only the static files in `website/`: the home page, Features, Blog, Releases, Roadmap, Install and a page for each feature or plan. They need no build step.

Each page has its own title, description and `<main>`. [`Scripts/website.py`](../Scripts/website.py) writes everything around that, plus the sitemap and the blog feed. Change the header, menu or footer there, then run `python3 Scripts/website.py`. To add a page, create `website/NAME/index.html` with these parts and run it again. A preview picture is optional and has to be a JPEG.

```html
<title>Heal and clone small spots · flowstate</title>
<meta name="description" content="One or two sentences for search results and shared links.">
<meta property="og:image" content="/photos/heal-after.jpg">
<meta property="og:image:alt" content="What the picture shows">
<main>
</main>
```

CI runs it with `--check`. It fails if:

- a shared part is out of date, a link or picture is missing or nothing links to a page
- two pages share a title, or more than two start with the same photo
- a feature page has no picture of its own, or an AVIF has an odd width or height, which some browsers leave blank
- a page sends readers to a GitHub issue or the README instead of a page here
- the roadmap skips a version
- a feature page names a menu item the app doesn’t have, or an ISO setting for a camera that isn’t in the README
- a small picture would be stretched
- the text has a dash as punctuation, two full stops in a row, a word that says nothing or a mention of who asked for something

Check the facts separately. Lead with what the photographer can do, explain why and give the limits. Check every claim against the app, the changelog or a test, and leave out what you can’t back. Say about Lightroom only what [the coverage list](lightroom-coverage.md) or our own measurements show.

Inside `<main>`, use the layout that fits the text: `steps` for things done in order, `prose` for reasons and limits, `beside` for one point next to a picture (`beside small` if the picture is under 1,000 pixels wide), `facts` only for a list of equal things, `strip` for the same photo in several versions and `shortcuts` for keys. Leave out any part a page doesn’t need. A page that would say less than half of [Heal](../website/features/heal/index.html) belongs on the page next to it.

A page for a feature or a plan goes in `website/features/NAME/` and keeps that address when the feature ships. Put the state on top: **Since 0.5.0** or **Planned for 0.6.0**. A planned page says what is decided and what is open, with a sketch at most.

At a release:

1. Write the post in `website/blog/0-7-0/`, with `article:published_time` set to when the release went out, and add it to `website/blog/index.html`. Say what changed for someone editing photos, why, and what to know before updating. Link to the feature pages. Leave the full list to the changelog. The headline is always “What’s new in flowstate 0.7.0”, with one `<p class="line">` below it that names the two or three biggest things, and the blog list repeats both.
2. Move the version from Roadmap to Releases and update it on the home page and under Install.
3. Change **Planned for** to **Since** on the pages of the features it adds.

Preview with `python3 -m http.server 8080 --directory website --bind 127.0.0.1`. The Cloudflare Worker configuration lives in `wrangler.jsonc`. Check the upload with `npx --yes wrangler@4.177.0 deploy --dry-run`. An authorised maintainer can publish the same directory by omitting `--dry-run`. The old address redirects here with the Worker in `website-redirect/`, published the same way with `--config website-redirect/wrangler.jsonc`.

## Link preview

Each page has its own `preview.jpg`, 1200 × 630, which chats show for a link. `Scripts/link_previews.py` draws it from the title, the state of a plan and the first picture on the page, using [link-preview.html](link-preview.html). Put `data-card="50% 20% 1.5"` on another picture to use that one instead, with its position and zoom, or `data-card="none"` for a card with just the title. A drawing named `preview.svg` beside the page comes first. The pictures and their credits are the ones listed above.
