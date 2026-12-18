# Recovering damaged photos and video

Run **Deep Scan** when Quick Scan misses a file. Keep the source read-only and choose a different drive for exports. The ordinary Recover action saves the bytes RecoverD located. A damaged file can still be unplayable after that export. Keep the raw copy if you plan to try another repair.

## Choosing results

Deep Scan automatically checks all supported signatures. The **Quality** menu changes the results immediately, including while a scan is running.

| Quality | What RecoverD found |
| --- | --- |
| High confidence | A plausible file boundary from the format structure or reliable filesystem metadata. Check the contents before relying on the copy. |
| Partial | A surviving section, incomplete structure, or a deleted entry with usable location information. Some of these files can still be complete. |
| Uncertain | Weak size or location information, or an image embedded in another file such as a video frame. A guessed boundary can include unrelated data. |

**High + partial** is the default. Choose **All matches** to add uncertain candidates or **Uncertain** to review them separately. The uncertain count reflects the current search and file type filters. **Select All Matches** selects the visible list. Changing a filter preserves previous selections, and the export sheet reports any hidden selections.

## Saving a usable copy

| What survived | Action in RecoverD | What the copy contains |
| --- | --- | --- |
| Camera RAW with a recognized embedded preview | Choose **Save Embedded JPEG…** in the preview | The embedded JPEG without re-encoding. It can have a lower resolution than the camera original. **Recover Selected** saves the RAW candidate separately. |
| JPEG with a readable header and part of the compressed image | Open the preview and choose **Save Partial JPEG…** if offered | A new JPEG from the preview, up to 4096 pixels on its longest side. Gray or distorted areas can remain. Original camera metadata is omitted. |
| MP4/MOV with media data and a missing or incomplete index | Use the repair wrench. Choose a healthy H.264 recording from the same device with matching settings. Save after reviewing the report. | A new index and the samples identified in the damaged clip. Timing is inferred. Audio may be absent or distorted. |
| Motion JPEG AVI with intact stream headers and some whole frames | Open the preview and choose **Save Silent AVI…** | A new AVI with the surviving frames at the declared rate. It omits audio and closes gaps left by missing frames. The search covers the first 128 MiB of the first RIFF section. |

The partial exports use the in-memory recovery path and write through [ExportManager](../Sources/RecoverDEngine/Export/ExportManager.swift) only on explicit save. A successful save means the file was written. Check playback, frame order and visible damage before relying on the result.

## Findings from the code review

### File discovery and boundaries

[EXFATParser](../Sources/RecoverDEngine/Filesystems/EXFATParser.swift) cleared the in-use bit, then looked for stream and filename entries with values 0x06 and 0x01. The secondary-entry bit survives that mask. The correct masked values are 0x40 and 0x41, corresponding to live 0xC0 and 0xC1. The original fixture repeated the error. With standard bytes the previous code found neither test file. The corrected parser also follows contiguous subdirectories when NoFatChain is set and limits files to initialized, readable bytes. See the [Microsoft exFAT specification, sections 6 and 7](https://learn.microsoft.com/en-us/windows/win32/fileio/exfat-specification).

[ScanEngine](../Sources/RecoverDEngine/Scanning/ScanEngine.swift) previously stopped Deep Scan if the filesystem parser threw. It now records a warning and continues searching raw bytes for format signatures. Quick Scan still reports the failure. Known file extents are used for MP4 inspection and repair, including the reference recording. Outside FAT12/16/32, RecoverD associates deleted MP4-family names with carved videos only on a unique exact size match.

[FAT12/16/32](../Sources/RecoverDEngine/Filesystems/FAT32Parser.swift) checks the active allocation table. A deleted entry can supply a contiguous prefix only up to the first allocated or unavailable cluster or the end of the readable volume. If the first cluster is missing or allocated, Quick Scan skips that entry. A JPEG, AVI, MP4, M4V or MOV with an unrecognized header appears under **Uncertain**. Free clusters may still contain overwritten data.

Deep Scan can suggest a deleted name when the location is missing, in use or has the wrong header. It requires one deleted entry and one high-confidence match of the same format and exact size starting at a cluster boundary and entirely in free space. **Possible deleted name** means the association and date are tentative. Check the preview. Deep Scan also lists independent signature matches, which may include live files or overlap other data.

### Format-specific boundaries

- [Camera RAW and TIFF](../Sources/RecoverDEngine/Carving/CameraRawCarver.swift) use image dimensions, strip or tile ranges, subdirectories and manufacturer tags. Recognizable DNG, Nikon and Sony files get their own extensions. RAF and X3F use their own directories. Unsupported vendor layouts, fragmented data and missing metadata can still prevent recovery.
- [GIF and ZIP](../Sources/RecoverDEngine/Carving/ArchiveCarver.swift) use block boundaries and archive directory records. ZIP checks member headers, offsets and sizes without extracting the contents. Individual members inside a recovered archive do not generate additional ZIP rows. Some Office packages receive document extensions. Split archives and large streamed members with unknown sizes can be missed.
- [MP3 and Ogg](../Sources/RecoverDEngine/Carving/AudioCarver.swift) use consecutive Layer III frames or checksummed Ogg pages and stream identifiers. MP3 discovery also works without ID3 tags. [FLAC](../Sources/RecoverDEngine/Carving/FLACFrames.swift) checks stream information, frame continuity, sample counts and checksums.
- [MPEG program streams](../Sources/RecoverDEngine/Carving/MPEGProgramCarver.swift) stop at a program end code or the last complete packet. A missing end code earns a Partial label even when a player can decode the whole recording.

### JPEG

A missing end marker could make the old fallback absorb the next photo or a long stretch of unrelated data. [JPEGSegmentWalker](../Sources/RecoverDEngine/Carving/JPEGSegmentWalker.swift) now distinguishes a complete image from a plausible partial scan. It skips length-delimited metadata, recognizes stuffed bytes and restart markers, and can stop at a second image start. A partial result needs a frame header, a scan header and compressed data. Valid multi-picture files retain separate handling.

[ImageDecoding](../Sources/RecoverDApp/Support/ImageDecoding.swift) supplies an end marker in RAM and asks ImageIO for an oriented preview. This follows the premature-end strategy used in [libjpeg-turbo's input manager](https://github.com/libjpeg-turbo/libjpeg-turbo/blob/main/src/jdatasrc.c). The marker lets a decoder finish with available data. It cannot recreate missing pixels. Preview inspection is limited to 64 MiB. Corrupt tables, a missing scan header or a failed decode can prevent partial export. A plausible end marker alone cannot establish that the middle survived.

### MP4 and MOV

The scanner could cross into a following recording, accept a torn movie index or offer repair with no media. It now stops at the next file-type box on a box boundary and checks for a movie header, a track and a nonempty media payload. These are structural checks. They do not verify every sample offset or decode a frame.

[MP4MediaScanner](../Sources/RecoverDEngine/Repair/MP4MediaScanner.swift) previously required ten pictures and assumed the reference's largest sample was a reliable upper bound after scaling. A low-motion reference can have much smaller compressed frames. The scanner now supports short H.264 access-unit delimiters, allows more variation in sample size, starts video at an IDR keyframe and accepts as few as three candidate pictures. Skipped ranges are excluded from the output. [MP4Rebuilder](../Sources/RecoverDEngine/Repair/MP4Rebuilder.swift) recalculates offsets, writes the track duration in [movie time units](https://developer.apple.com/documentation/quicktime-file-format/track_header_atom/duration) and includes the extended header in [large media box sizes](https://developer.apple.com/documentation/quicktime-file-format/movie_data_atom/size).

The reference provides decoder settings and timing. Missing in-band sequence parameters are reported as unverified. Four-byte H.264 lengths, one picture per coded slice, the first media box and approximately constant timing are important assumptions. Multiple slices, reordered frames, variable frame rates, HEVC and interleaved audio can invalidate frame counts or playback. A repair report counts recognized samples, not independently decoded frames.

### AVI

RecoverD asks macOS whether it can play the AVI and decode a video track. If playback fails, the preview looks for a complete Motion JPEG frame in the first MiB and shows it as a still. You can try **Save Silent AVI…** even when the player cannot open the original.

The old scanner trusted a single RIFF length. That could cut off a large recording or include unrelated bytes after an interrupted write. The [AVI RIFF specification](https://learn.microsoft.com/en-us/windows/win32/directshow/avi-riff-file-reference) describes the movie data and the optional index. [OpenDML AVI](https://www.loc.gov/preservation/digital/formats/fdd/fdd000442.shtml) also uses continuation sections.

[AVIRecovery](../Sources/RecoverDEngine/Repair/AVIRecovery.swift) follows adjacent, complete AVIX sections for raw recovery. With an implausible RIFF length it looks for complete chunks within a bounded range. Silent export uses the stream headers, padded chunk lengths, stream number and JPEG start/end markers to select frames and build a fresh index. A damaged interior can still pass these checks. Other codecs and recordings with missing stream headers need a different repair path.

## Reproducing the checks

Run `swift test` for the in-memory fixtures. Run `RECOVERD_FFMPEG=1 swift test --filter MediaRecoveryTests` with FFmpeg including libx264, libmp3lame and libopus available for an independent decode check. The [integration test](../Tests/RecoverDAppTests/MediaRecoveryTests.swift) generates synthetic patterns in a temporary directory, makes only the first two thirds of each source readable to Deep Scan and saves through the app's export code. A separate mixed-image test compares exported files byte for byte with the generated originals and decodes them with FFmpeg. FFmpeg is a test dependency only.

| Generated source | Result observed on this Mac |
| --- | --- |
| 36 H.264 frames, 320 × 240, 12 fps, no B-frames or audio, separate color-bar reference | 24 frames. Every decoded frame hash matched the corresponding original. |
| 24 Motion JPEG frames, 320 × 240, 12 fps | 15 frames. Every decoded frame hash matched the corresponding original. |
| 640 × 480 JPEG | The saved JPEG decoded at 640 × 480. Mean absolute RGB error in 40-row bands was 1.1–1.8 out of 255 over the top 320 rows and 82–127 over the bottom 160. |

These examples measure one cut point on generated media. They cannot estimate recovery rates on a particular camera or card. The separate mounted exFAT test was blocked by macOS denying disk-image creation. The exFAT results here use in-memory fixtures.

## Remaining opportunities, in priority order

1. **Distinguish missing data from readable data.** Record bad sectors and missing ranges, retry smaller reads after I/O errors, and extend the FAT allocation checks to exFAT. A deleted FAT or exFAT file can be fragmented or overwritten. A contiguous estimate can silently mix files. Ordinary raw export may include unrelated bytes.
2. **Use surviving indexes before guessing.** Validate MP4 sample tables against readable ranges, retain complete keyframe groups, and recover timestamps from surviving tables. Handle logical [fragmented MP4](https://www.w3.org/TR/mse-byte-stream-format-isobmff/) separately using its initialization section and movie fragments. Physical [camera file fragmentation](https://www.cgsecurity.org/testdisk_doc/photorec_video.html) needs evidence linking nonadjacent ranges. Carving currently starts at a file-type box and can miss isolated media payloads.
3. **Verify decoded output.** Check multiple points in each recovered video and report gaps. For JPEGs, try embedded thumbnails when the main image fails and use restart markers to isolate damage. For AVI, extend frame recovery across AVIX sections. Build a fixture library from consenting camera owners with known originals, partial overwrites, truncation, deleted metadata and separated extents.
4. **Bound memory on large exports.** Stream verified ranges through ExportManager and keep a compact sample index. The current MP4 rebuild and ordinary export can allocate buffers proportional to the file size. The AVI preview action deliberately limits the search window.
