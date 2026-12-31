# Importing RAWs and pairs

A camera preview can be readable even when the RAW isn’t. Import checks the [recorded image and camera settings](raw-formats.md) before using that preview. An unreadable lens correction needn’t stop the photo opening. Check [Profile in Develop](camera-profiles.md) before applying the same edits to a shoot.

A single RAW and a single JPEG in one folder with the same name before the extension share a tick, ignoring capitalisation. If two JPEGs match, keep all three files separate. Count a pair once when both originals take part. A virtual copy counts separately.

Export also checks the camera and capture time. A disagreement keeps both photos so a matching name can’t hide a different shot. When a pair makes one JPEG, only edits to the RAW alone switch the source to the RAW. If both files have edits, the filename line says “JPEG (RAW edits skipped)”. [Which file makes the JPEG](https://flowstate.rocks/features/export/#pairs)

## Reading copied RAWs

Copy adds a RAW with its camera preview once the copies are checked. The RAW’s own pixels are read afterwards. Until then the project has the key `unread/<contents>` in `catalogue_metadata`, written in the transaction that adds the photo. A finished preview would say the same only as long as nobody clears the previews and the disk has room for it.

Opening the project and a drive that comes back start the reading again. A missing or changed file, or a graphics failure, says nothing about the pixels, so the key stays. Once they’ve been read, the key goes. If they can’t be, the key keeps the reason. flowstate names that photo once and marks its thumbnail each time the project opens. It tries again on opening, because a newer version may manage it. A file that somebody replaced has other contents and shows as changed. Removing the last photo with those contents removes the key and Undo brings it back. Earlier versions ignore it.

Reading gives way while somebody edits and for a second after the last change, but for ten seconds at most.

## Photos the project already has

A photo that Import leaves out can go with the card, so it needs evidence. Name, size, capture time, camera and serial number are enough if the card and the project have all of them and they agree. If one is missing on either side, compare the contents. Next to a connected original, the first megabyte decides. It has the maker’s notes and the camera’s picture or image data, which differ even between two photos of one burst. [This check](../Scripts/test_first_megabyte.py) compares real photos from each format. If the drive is away, read the whole file on the card and compare its checksum with the one in the project. If nothing matches, the photo is new and keeps its tick.

Copy leaves out a second entry only after it has read the project’s original and its checksum matches. An original of the same size can hold anything.
