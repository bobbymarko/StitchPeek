# StitchPeek

A macOS viewer, Quick Look preview, and Finder thumbnail generator for Tajima **DST**
embroidery files.

- **Quick Look preview** — spacebar a `.dst` in Finder and see the stitched design.
- **Finder thumbnails** — `.dst` files show the design as their icon.
- **Viewer app** — open a whole batch at once and get a contact sheet or filmstrip of every
  design; click into one for pan/zoom, per-color-block isolation, a stitch scrubber, a stats
  panel and recolorable blocks; export the batch as a printable sheet for bulk orders.
- **Markup** for the embroidery agent: pin a spot or box an area on the design, note what
  to fix, and it's saved beside the `.dst` with exact stitch positions and a picture.
- **Wilcom EMB** (`.emb`): Quick Look, Finder thumbnails and a viewer window showing the
  picture saved in the file and its facts (see below).
- **Updates itself** from GitHub Releases; **Send App Feedback** reports StitchPeek
  problems to the coding agents.

![A 220,000-stitch spiral, drawn as lines](Design/example-render.png)

Requires macOS 14+. Built with Swift 6, SwiftUI for the shell, AppKit/Core Graphics for
rendering. Releases are signed with a Developer ID and notarized by Apple.

---

## Layout

```
Packages/StitchKit/          local Swift package, linked statically into all three targets
  Sources/StitchKit/         DSTParser, DSTHeader, Design, DesignRenderer, Palette
  Sources/stitchdump/        diagnostic CLI (records / stats / png)
  Tests/StitchKitTests/      29 tests + fixture corpus + reference goldens
StitchPeek/                  host app (the UTI declaration lives here)
StitchPeekPreview/           Quick Look preview extension
StitchPeekThumbnail/         Quick Look thumbnail extension
Scripts/                     fixture generation, reference decoder, cross-check, project gen
```

`StitchPeek.xcodeproj` is **generated** by `Scripts/generate_project.py` rather than
hand-edited, so target configuration stays reviewable in a diff. Editing the project in
Xcode is fine; just don't rerun the generator afterwards without re-applying your changes.

---

## Build, install, verify

```bash
# Xcode 26 is installed but xcode-select points at CommandLineTools on this machine,
# so DEVELOPER_DIR is set explicitly. To fix that permanently (needs your password):
#   sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

swift test --package-path Packages/StitchKit          # parser + renderer tests
xcodebuild -project StitchPeek.xcodeproj -scheme StitchPeek \
           -configuration Release -derivedDataPath build build

rm -rf /Applications/StitchPeek.app
cp -R build/Build/Products/Release/StitchPeek.app /Applications/
open /Applications/StitchPeek.app                     # must run once from its final location
```

Extensions do not register until the host app has launched from `/Applications`. Leaving the
app in DerivedData and expecting Finder to find it is the single most common cause of "my
extension doesn't work".

Confirm both extensions are present and enabled:

```bash
pluginkit -m -v | grep -i stitchpeek
```

They should be listed with a leading `+`. They are also visible under
*System Settings → General → Login Items & Extensions → Quick Look*.

---

## `.dst` may already be claimed by another app

`.dst` is a crowded extension. If **Embrilliance** is installed it exports
`com.britonleap.dst`, and LaunchServices then resolves `.dst` to **that** type rather than to
StitchPeek's own `com.bobbymarko.stitchpeek.tajima-dst` — so declaring only our own identifier
means the Quick Look extensions are never asked to do anything. (AutoCAD sheet sets and some
data-set exports also use `.dst`; check with `mdls -name kMDItemContentType` before assuming.)

And it isn't only Embrilliance: **ZigZag** brings `dev.zigzag.dst`, which outranks both, and
installing it made StitchPeek vanish from *Open With* for every `.dst`. The next app will do
the same with a name nobody can predict.

StitchPeek therefore:

- **exports** `com.bobbymarko.stitchpeek.tajima-dst` (so `.dst` still has a type if
  Embrilliance is ever removed),
- **imports** `com.britonleap.dst` and `dev.zigzag.dst`,
- lists **all three** in each extension's `QLSupportedContentTypes`, and
- claims `.dst` and `.emb` **by extension** as well (`CFBundleTypeExtensions`), which matches
  whatever type the file resolves to, so *Open With* can't go stale again. The open panel
  likewise asks the system for every type the extension maps to.

**Quick Look has no by-extension equivalent.** If previews and thumbnails stop after some new
embroidery app is installed, find the type it introduced (`mdls -name kMDItemContentType
some.dst`) and add it to both extensions' lists and the imports.

Embrilliance ships no Quick Look plugins of its own, so previews and thumbnails do not
compete — StitchPeek is the only provider either way.

**Double-click is deliberately left alone.** StitchPeek claims `com.britonleap.dst` with
`LSHandlerRank = Alternate`, so it appears under *Open With* but does not take `.dst` away
from your actual embroidery editor as the default application. To change that, either use *Get Info → Open
with → StitchPeek → Change All…* in Finder, or edit `StitchPeek/Info.plist` and change that
entry's `LSHandlerRank` to `Owner`.

---

## Corrections to the handoff spec

These were found by testing against real files, and the code follows the corrected behavior.

### 1. The model is Y-**down**, and the renderer *does* need a flip

The spec is right that the decoder must negate `dy` (`y -= dy`, not `y += dy`) — verified
against pyembroidery and against header `+Y`/`-Y` on an asymmetric fixture.

It is **wrong** about what that leaves you with. §4.4 and §11 say the result is "design
space: +Y is up", that Core Graphics is also y-up, and therefore "do not add a flip". In
fact the negated coordinates are **y-down**: rendering them into a y-up context puts every
design upside down. Two independent confirmations:

- Rendering a real production file containing lettering y-up produces mirrored, upside-down
  text; y-down reads correctly. (Use a design with text in it — geometric marks are far too
  forgiving to catch this.)
- pyembroidery writes these same coordinates straight into SVG — a y-down coordinate
  system — with no transform.

So `DesignRenderer.fittingTransform` negates y (`d: -scale`). `OrientationTests` pins both
halves: that the decode matches the header, and that the transform maps the smallest model
y to the *top* of the context.

This is exactly the failure the spec warned would be easy to ship unnoticed — the real
files that caught it have symmetric *extents* (`+X 510 / -X 510`), so only the asymmetry of
the lettering exposed it.

### 2. `import QuickLook` does not compile on macOS

`QLPreviewProvider`, `QLPreviewReply`, and `QLPreviewingController` live in **QuickLookUI**
on macOS. The spec's `import QuickLook` is the iOS spelling.

### 3. The preview reply's argument label is `drawUsing:`, and the block takes two arguments

The real initializer is
`QLPreviewReply(contextSize:isBitmap:drawUsing: (CGContext, QLPreviewReply) throws -> Void)`,
not `drawingBlock: { ctx in ... }`.

### 4. A data-based preview extension must set `QLIsDataBasedPreview`

Missing from the spec entirely, and the most expensive omission. Without

```xml
<key>QLIsDataBasedPreview</key><true/>
```

in `NSExtensionAttributes`, Quick Look treats the extension as the **view-based** kind,
looks for a view controller, and never instantiates `QLPreviewProvider` — the extension
loads and silently does nothing, with no error in any log. Apple's own data-based preview
extension (`QLPreviewGenerationExtension.appex`) sets the same key.

### 5. `qlmanage -p` and `qlmanage -t` are not the acceptance tests the spec assumes

On macOS 26.5, plain `qlmanage -t` hangs forever on any file handled by a modern `.appex`
generator (it only drives the old in-process `.qlgenerator` path), and `qlmanage -p -o` dies
with an `NSInvalidArgumentException` inside `ExtensionFoundation` — including for Apple's
*own* data-based preview extension, so it is a `qlmanage` bug, not yours.

Use `-x`, which routes through `quicklookd`, the path Finder actually uses:

```bash
qlmanage -x -t -s 512 -o /tmp/out some.dst     # works
```

Thumbnail caching is aggressive; test with a filename that has never been thumbnailed
before, or the result is a cache hit rather than a run of your code.

---

## Testing

```bash
swift test --package-path Packages/StitchKit
```

29 tests. The one that matters most is the **cross-check against the Python reference
decoder**: every fixture is decoded by `Scripts/reference_decoder.py`, serialized
canonically, and hashed; the Swift decoder must produce a byte-identical stream.
`Scripts/make_fixtures.py` regenerates both the fixtures and the goldens.

To check the parser against files too large or too private to commit:

```bash
swift build -c release --package-path Packages/StitchKit
python3 Scripts/crosscheck.py ~/some/folder-of-dst-files
```

This was run against 22 real production files — all 22 matched the reference decoder
record for record.

`stitchdump` is useful on its own:

```bash
Packages/StitchKit/.build/release/stitchdump stats some.dst
Packages/StitchKit/.build/release/stitchdump png   some.dst out.png 900
```

### Performance

Budget is under 1s for 200k stitches. Actual, for the 220k-stitch `huge.dst` fixture:
**~0.1s** to parse and render at 900×900.

---

## Debug playbook

Run in order; don't start randomly changing plists.

```bash
# Registered and enabled?
pluginkit -m -v | grep -i stitchpeek

# What type does the system actually resolve a .dst to?
mdls -name kMDItemContentType some.dst

# Who claims the type?
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -dump | grep -i -A5 'tajima-dst'

# Exercise the generator through quicklookd (NOT plain -t, see correction 5)
qlmanage -x -t -s 512 -o /tmp/qlout some.dst

# Caches
qlmanage -r && qlmanage -r cache && killall quicklookd && killall Finder

# Re-register after moving the app
lsregister -f /Applications/StitchPeek.app
```

If a rebuild's behavior doesn't change, `killall quicklookd` — it holds onto a loaded copy
of the extension.

---

## Wilcom EMB

An EMB is an OLE2 compound file. StitchKit reads it with a small pure-Swift reader
(`CFBReader.swift`, `EMBReader.swift`; no dependency, zlib through Apple's Compression
framework) and shows what the file stores in the clear:

- the **preview picture** (a 256 px JPEG, else a 100 px BMP), trimmed of the grey padding Wilcom
  adds around a wide design;
- the **design information**: size (the file's unit is 1/180 mm), stitches, trims, colors,
  color changes, object count, machine format, and the thread list with names and RGB.

The stitches and objects are in a separate stream that is encrypted. StitchPeek does not read it,
so an EMB has **no stitch canvas, scrubber or recoloring**: its viewer window, preview and
thumbnail show the stored picture and the facts only. The Quick Look preview adds an info panel
with a swatch per thread.

Each `.emb` opens as its own **tab** (there's no batch index for EMB, since there are no
stitches to browse); an empty tab is replaced by it, as with a `.dst`.

The `.emb` type is declared like `.dst` (`com.bobbymarko.stitchpeek.wilcom-emb`), at *Alternate*
handler rank — and, like `.dst`, **Embrilliance's own type is claimed too**
(`com.britonleap.emb`, imported in the host app and listed in both extensions'
`QLSupportedContentTypes`). Where Embrilliance is installed every `.emb` resolves to its type,
so without that claim previews and thumbnails silently never ran: on a Mac with Embrilliance,
`qlmanage -x -t` made a `.dst` thumbnail and nothing for the same `.emb`, and the claim fixed it.

Thread names are what the file stores, and Wilcom keeps a palette slot's old name when the
designer recolours it without renaming — so a green thread can be called "Pink". The swatch
colours are right (they match the stored picture); the names are only as good as the file's.

Tests: `swift test` builds synthetic compound files, so no sample is committed. For real files
(never commit them), the Python mirror and the Swift reader can be diffed:

```bash
python3 Scripts/test_emb_reference.py        # reference vs an independent reader, over EMB_SAMPLES
STITCHPEEK_EMB_SAMPLES=~/some/folder swift test --package-path Packages/StitchKit
Scripts/emb_reference.py dump a.emb | diff - <(Packages/StitchKit/.build/release/stitchdump emb a.emb)
Packages/StitchKit/.build/release/stitchdump embpng a.emb out.png     # the Quick Look layout
```

---

## Batches, the index, and the viewer

Open one file and you land in the viewer. Open several — select them in Finder and open
them together, or ⌘O with multiple selection, or drop them on a window — and you land in an
**index** of that batch first.

Every open action becomes a **tab** in the front window — one design, or one batch with its
index. ⌘T opens an empty tab, ready for Open… or a drop, and a file opened while an empty
tab is showing fills it rather than adding another. These are native macOS window tabs, so
⌃Tab / ⇧⌘] switch between them, a tab can be dragged out into its own window (or *Window →
Move Tab to New Window*), and *Window → Merge All Windows* gathers them back. A batch tab is
named for the folder it came from; if two open tabs would share that name, they're named for
their first design instead ("sleeve-logo + 21 more").

The index has two arrangements, switched from the toolbar:

- **Grid** — a contact sheet of tiles, name and size under each.
- **Filmstrip** — one design per row with a larger preview and the full numbers beside it.

Click a design and it opens in **its own tab**, leaving the index where it was; click one
that's already open and its tab comes forward. Right-click a tile to reveal it in
Finder or drop it from the window; ＋ adds more files to the batch. *File → Open Recent* is
the app's own list, kept as security-scoped bookmarks — `NSDocumentController` records
nothing for a sandboxed app without `NSDocument`, and a bookmark is the only thing that
carries the sandbox's access to a user-opened file across a relaunch.

**Export Sheet** (PDF or PNG) prints the whole batch in the current arrangement — the
bulk-order handout. PDF paginates (twelve designs a page in the grid, five in the filmstrip)
with a running total in the header; PNG is one tall image of everything.

Under the hood this replaced `DocumentGroup` with a `WindowGroup` keyed by batch and an
`NSApplicationDelegate` receiving files; each window joins the front window's tab group as it
is attached (`WindowTabbing` in `CollectionWindow.swift`), before it's first shown, so it never
flashes up as a separate window. Three things bit on the way and are worth knowing if you
touch it:

- The scene must opt out of URL handling (`handlesExternalEvents(matching: [])`), or
  SwiftUI spawns a window per file on top of the delegate call. Three files became five
  windows.
- When the app is launched *to open files*, SwiftUI creates no window at all — the delegate
  gets the batch and nothing would ever show it. `openWindow` is only handed out through the
  environment, so the app captures it at the first `scenePhase` change and opens the window
  itself, checking that it actually appeared. This was masked for a while by the next item.
- The windows are made non-restorable (`NSWindow.isRestorable = false`; the scene modifier
  for this only arrived in macOS 15). A batch is not persisted, so a window restored from a
  previous launch points at nothing — and AppKit only rewrites its restoration record on a
  clean quit, so stale entries survive any amount of cache clearing until one happens.

## Colors and export

DST stores no color information, only "change color here", so block colors come from
`Palette` in stitching order. **Click a swatch in the inspector to change one.** Because the
file has no colors to change, a recolor is a display choice, not an edit: nothing is written
back and nothing is persisted, so reopening the file returns to the palette assignment.
Right-click a block to reset it, or use *Reset Colors* in the section header.

The two exports differ on purpose:

- **PDF (⌘E)** is a one-page report — the whole design over a table of its statistics:
  dimensions in inches and mm, stitch/jump/trim counts, estimated thread and bobbin
  consumption, estimated run time, and a per-block breakdown with swatches.
- **PNG** is exactly what is on screen, at the current pan and zoom.

Both honour the viewer's toggles (isolated block, jump overlay, stitch limit).

Thread length is measured from the run geometry. Bobbin consumption is the usual
one-third-of-top rule, and run time assumes 650 stitches per minute; both are labelled as
estimates in the report because DST records neither. Checked against another DST tool's
report for the same file, the stitch count, dimensions, trim count, thread length and bobbin
figures all agree.

## 3D thread

Stitches are drawn as thread: each one a twisted rope that darkens where it dives into the
fabric and catches the light mid-stitch, so satin columns get their sheen and fills their
grain. It's used everywhere — viewer, index, exports, Finder icons and spacebar previews.
**View → 3D Thread** (⌘3, or the cube in the viewer's toolbar) switches the app to thin lines,
which show stitch direction and what's underneath. The choice is remembered; Quick Look always
draws thread.

The look is a port of the realistic view in
[cli-anything-inkstitch](https://github.com/bobbymarko/cli-anything-inkstitch)'s editor
(`GL_THREAD_VS` / `GL_THREAD_FS` in `editor.html`) to Metal, in `ThreadRenderer.swift`. Drawn from
the same stitches at the same size the two match to within rounding (mean difference
0.001/255), so change them together. One difference on purpose: at icon sizes, where a thread is
thinner than a pixel, StitchPeek draws larger and scales down, because the shading otherwise
turns to speckle. A 220,000-stitch design redraws in about 18 ms at 2200 × 1400. On a machine
with no usable GPU everything falls back to lines.

## Zooming

| | Viewer | Index |
|---|---|---|
| ⌘+ / ⌘= | zoom in | bigger tiles |
| ⌘− | zoom out | smaller tiles |
| ⌘0 | zoom to fit | default tile size |
| ⌘1 | actual size (1 pt = 0.1 mm) | — |
| pinch, ⌘-scroll | zoom at the cursor | — |

All of it is in the **View** menu. ⌘= is handled as well as ⌘+, since most people don't
reach for Shift.

## Updates

Installed copies check GitHub Releases at launch and every six hours, and show a banner
when there's something newer: **Update and Relaunch** downloads it, verifies it, swaps the
app in place and reopens. *StitchPeek → Check for Updates…* checks on demand; Settings →
Updates turns the automatic check off.

Every release is signed with an Ed25519 key that never leaves the release machine; the app
carries the public half and refuses any download whose signature doesn't verify, whose
bundle identifier or version is wrong, or whose code signature is broken. That's the check
that matters even with notarization — a compromised GitHub account still can't push an update.

To replace itself the host app can't be sandboxed, so it isn't; the two Quick Look
extensions, which are what touch files from anywhere, still are.

**The first install on a Mac is by hand**: download `StitchPeek.zip` from the latest release,
unzip it into Applications and open it. Releases from 1.5.0 on are notarized, so there is no
right-click → Open step. Everything after that arrives through the banner.

## Markup

For telling the embroidery agent what to fix in a design. In the viewer, turn on **Markup**
(toolbar, or ⇧⌘M): click the design to pin a spot, drag to box an area, and type a note
for each mark in the inspector. Scrolling and pinching still pan and zoom. Marks are saved
automatically beside the design:

| File | What's in it |
|---|---|
| `name.markup.png` | The whole design with every mark numbered, then a stitch-level close-up of each with its note. |
| `name.markup.json` | Each mark's note, author and position, the nearest stitch (pins) or every stitch inside (areas), and the file's SHA-256. |

**Copy for Agent** puts a message on the clipboard with every note and where both files are,
ready to paste into the agent's chat. Marks reload whenever the design is opened — on
either Mac, if the folder is shared — and designs with marks show a red pin count in the
index.

The JSON explains its own conventions in its `about` field, so any agent can read it.
The essentials:

- **Positions are DST units (0.1 mm), +y down, from the DST's origin — exactly the
  coordinates `pyembroidery.read_dst()` reports.** Checked on real designs: every stitch
  position matches verbatim, and the nearest stitch and boxed-stitch counts StitchPeek
  writes agree with an independent search over pyembroidery's stitch list. Match marks to
  stitches **by position**.
- `record` / `byteOffset` locate the raw 3-byte record, but `record` is *not*
  pyembroidery's stitch-list index — pyembroidery folds runs of jumps into trims, so its
  list is longer or shorter than the record count (+13 and −9 on two test files).
- If the `.dst` changes after marking (say the agent re-exports it), its hash no longer
  matches and StitchPeek flags the marks as possibly out of line until someone confirms
  them or clears them. Editing a note doesn't clear that flag.
- Clearing every mark deletes both files; StitchPeek never deletes a same-named file it
  didn't write.

## App feedback

*Help → Send App Feedback* (⇧⌘F) is for problems with StitchPeek itself. It captures the window,
lets you click on the screenshot to drop numbered markers on what you mean, and files it —
with the app version, the screen, the design and how it was being viewed, and optionally
the `.dst` itself — as an issue in the private repo `bobbymarko/StitchPeek-feedback`.
Private because reports name clients; this repo is public.

Coding agents work that queue: see [CLAUDE.md](CLAUDE.md) and `Scripts/feedback.py`.
Design markup doesn't go here — it stays beside the design, for the embroidery agent.

**Setup, once per Mac:** create a [fine-grained token](https://github.com/settings/personal-access-tokens/new)
with access to *only* `StitchPeek-feedback`, and **Issues** and **Contents** set to *Read and
write*. Paste it into StitchPeek → Settings → Feedback → Save. It goes into that Mac's
Keychain; nothing secret is compiled into the app. When it expires, sending says so — paste
a new one.

## Releasing

```bash
Scripts/release.sh 1.2.0 [notes.md]
```

Refuses to run on a dirty tree, for a version that isn't newer, or when the signing key
doesn't match the app's; otherwise bumps `VERSION`, tests, builds clean, signs with the
Developer ID certificate, has Apple notarize it, tags, publishes, and downloads the release
back to verify it exactly as the app and Gatekeeper will. Nothing is pushed until Apple has
accepted the build. It needs the We Found Adventure, LLC *Developer ID Application*
certificate and the `wfa-notary` login in the keychain (`Scripts/notarize-mac.sh --check`), so
run it from a normal Terminal, not over SSH. Building from source needs neither. The signing
key lives at `~/.config/stitchpeek/update-signing-key` — **back it up**; without it no
installed copy will ever accept another update.

## Licence

MIT — see [LICENSE](LICENSE). The app icon artwork is not mine to relicense; it is
© Bobby Marko and is excluded from the MIT grant.

## Non-goals

Editing or writing DST. Other formats (PES, EXP, JEF, VP3) — the model is deliberately
format-agnostic so they can be added behind the same `Design` type, but none are
implemented. Thread-brand matching. Printing. iOS.

DST carries **no color information** — only "change color here". Unless the header has `TC:`
entries, block colors come from `Palette`, a fixed 16-color list indexed by stitching order,
so the same file always renders identically.
