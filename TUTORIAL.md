# Seestar Studio — a walk-through

A guided tour from a boxed Seestar to a processed image, then on to running the whole thing
unattended. Parts 1–4 need no telescope connection at all — they work on captures copied from the
Seestar's storage — so you can do all of it with sample data.

---

## Part 1 — First capture, in and stacked

1. **Get frames onto the Mac.** Either connect the Seestar over USB (it mounts like a disk) or copy
   its captures across manually. Seestar Studio watches the mount: when new sessions appear, an import
   sheet offers them. Tick the sessions you want — they're copied into
   `~/Pictures/SeestarStudio Library`, along with any master darks the Seestar made.
   *Tip: turn on "Save every frame" in the Seestar app first — raw subs are what get stacked.*
2. **Targets** (sidebar) lists everything you've shot, with total integration time per target across
   nights.
3. Open a target, tick the nights you want, choose a quality preset, press **Stack**:
   - *Balanced* — the default; sigma-clipped integration with auto-rejection of blurry/cloudy/trailed subs.
   - *Maximum detail* — 2× Bayer drizzle; slower, finer stars, needs more frames to shine.
   - *Keep every frame* — no rejection; for when you trust the night completely.
4. **Activity** shows the stack being built; when it finishes, **Open in Studio**.

Not sure which subs survived and why? Open the session's **Frames** tab: every frame gets FWHM,
star count, sky level and eccentricity charts, and bad ones can be excluded by hand and re-stacked.

## Part 2 — Studio: from stack to picture

Everything here is non-destructive — the stack underneath never changes, and you can export the
original at any time.

A reasonable order of operations:

1. **Gradient removal** first, while the background is still the dominant problem (light pollution,
   moon glow).
2. **Colour calibration** — photometric: fits your stars' colours against the Tycho-2 catalogue and
   sets white to G2V. It runs *under a linked stretch* by design; leave Auto stretch linked or the
   calibration gets normalised away. The report tells you which fallback ran if the star field was
   too sparse.
3. **Stretch** — Auto, GHS, or arcsinh. This is where the image "appears"; take your time here.
4. **Detail**: deconvolution (stars first, then lightly), noise reduction (luma/chroma separately),
   star reduction or removal if stars are stealing attention.
5. **Local tone mapping** protects bright cores — galaxy centres compress with their neighbourhood
   while stars stay put — and **curves** for the final look.
6. **Before/after** compare, object annotations for sharing, then export: TIFF (keep), PNG/JPEG
   (share), FITS (take elsewhere).

Mosaics (`*_mosaic_sub` sessions) stack the same way: panels are stacked, plate-solved, reprojected
onto one canvas, background-matched and blended automatically.

## Part 3 — Knowing what you have

- **Sky atlas** places every image you've made on the sky.
- **Sky survey** is a zoomable DSS colour atlas of the whole sky. Objects are coloured by what they
  mean to you: already imaged, on tonight's plan, or in clear sky from your yard tonight. Click any
  object for size vs. the Seestar's field of view, magnitude, and an **Add to plan** button.
  Tiles are cached locally after first view, so it keeps working offline.

## Part 4 — Live control (telescope connected)

For this and everything after, put the Seestar in **"Seestar Alpaca" mode** on the same Wi-Fi as the
Mac. If macOS blocks the connection: System Settings → Privacy & Security → Local Network → allow
Seestar Studio.

**Live control** shows mount status, and gives you explicit controls for the arm (open/close),
tracking, filter, dew heater, Go-to (slew + plate-solve centring), and single test frames from
either camera. **Stop** halts everything, wherever it is.

## Part 5 — Map your sky (the horizon sweep)

*Sky map & plan* → **Map my sky**. The scope sweeps the whole sky with its wide-angle camera
(26 frames, about 5 minutes), stitches them into one panorama and recognises what's sky and what's
tree, roof, wall or fence. It works from twilight into the night, on the alt-az mount or the
equatorial wedge (frames are de-rotated automatically).

The first time, the app offers to **Download model**: sky recognition uses NVIDIA's SegFormer-B2
network (≈110 MB, fetched once from Hugging Face). NVIDIA licenses those weights for non-commercial
use only, which is why they're downloaded rather than shipped with the app. Without the model the
sweep still works, but judges sky by brightness alone — fine at twilight, unreliable at night, when
lit walls are as bright as the sky.

Before the sweep starts, the app meters the sky near the zenith: if it's still daylight-bright the
sweep refuses to run (every frame would classify as open sky and ruin the map). Each frame then gets
its own exposure, from milliseconds at dusk to a few seconds at high gain at night. A frame whose sky
still clips is re-shot at the end of the sweep.

What comes back is an all-sky chart (blue = clear, red = blocked, grey = not surveyed) and, below it,
the stitched **Panorama** with the map laid over it.

- The chart updates live as the sweep progresses.
- Anything wrong (a branch it called sky, a patch of sky it called roof) can be fixed with **Paint
  clear / Paint blocked** — drag on the panorama (you can see exactly what you're painting) or on
  the chart. Hand-painted cells survive re-mapping.
- **Rebuild from last sweep** re-stitches and re-recognises the saved frames without moving the arm.
- Re-map whenever the surroundings change (a new fence, a tree cut down) — your hand edits stay.

## Part 6 — Plan the night (obstruction-aware)

*Sky map & plan* opens on **Tonight**: how long it's dark, the Moon, how much of your sky above 25° is
open, and what's planned. Everything on the page follows one clock — the **night bar** under the
header. Drag it (or press play) and the chart, lists and details all move through the night with it.
The bar shades twilight, shows when the Moon is up, and draws each scheduled block in its target's colour.

**The sky chart** looks straight up from the scope: the real sky (stars and constellations) turning
through the night, your trees and roofs as a dark silhouette in front of it, and — as green dots —
the best objects that are in clear sky *at that moment* (hollow when something's in the way).
Planned targets are drawn with their paths for the night: solid where clear, dashed where blocked,
with a band over the scheduled stretch. The buttons top-right switch stars, suggestions and paths.

**Discover** answers "what should I image?":

- **Best tonight** — everything that looks good on a Seestar and gets real clear time from *your*
  spot, with a DSS picture of each, its type, size, filter, and a strip showing when it's clear.
- **Clear at 23:40** — what's in clear sky at the night bar's time and how long it stays clear.
  Scrub the bar to see what opens up later in the night.
- Filter by nebulae / galaxies / clusters / planetaries, or search ("Veil", "M 31", "globular").
- **+** adds it to the plan. Pictures come from the CDS sky survey (only catalogue coordinates
  are sent) and are cached, so they keep working offline.

Click anything (in a list or on the chart) for its **details**: a real picture with the Seestar frame
drawn the way it'll lie on the sky, an altitude chart for the night with the height of whatever is
in its direction (you can watch it sink behind the tree), its clear stretches, peak, Moon distance and
schedule, plus **Add to plan** and **Go to now**.

**Framing and mosaics.** Drag the picture to re-centre, turn it, and set the size to 1, 1.5 or 2
panels each way — 2 × 2 is a four-panel mosaic. On alt-az the frame turns with the sky (it's drawn
as it lies at the chosen time); on the equatorial wedge it stays lined up with north. **Match scope**
lines the picture up with the camera so the panels tile it exactly; **Fit object** sizes it to hold a
big object such as M 31. Framing something puts it on your plan. The planner then checks the whole
mosaic, not just the centre, against your trees.

**Plan** lists tonight's targets in order, each with its colour, windows, time and filter.

- **Fill the night for me** (on by default) adds good targets around your own picks whenever the sky
  is free. Choose **Deep** (a few targets, hours each), **Balanced** or **Variety**. Suggestions can
  be kept (pinned) or skipped for tonight; **Keep all** pins the lot.
- With it off, the plan is exactly your picks; set how much time you'd like for each.
- **Keep clear of the Moon** treats any target within 30° of a Moon brighter than 40 % as blocked.

The plan only images a target while it's above the altitude floor and its whole field is in surveyed
clear sky (checked every 5 minutes). The **Schedule** card below shows every target's row — scheduled
blocks, and clear vs blocked stretches (green and red).

**Setting times yourself.** The planner picks times unless you set them:

- **Drag along a target's row** to set a time for it. Draw more than one to come back to it later in the night.
- **Drag a block** to move it, or drag either end to make it longer or shorter. Dragging one of the
  planner's dashed blocks turns it into a time you've set.
- **Right-click** a block to remove it, or to let the planner choose again.
- In an object's details, **When** lists its times with exact start and end fields, plus **Add another
  time**.

A target with times set is imaged only at those times; everything else is planned around them. If you set
a time that's already taken by another target, that target gives the time up. A warning appears under the
schedule when a time you set falls where the target is low or behind something.

**Your sky** (at the bottom) holds the sky-map tools from Part 5: re-map, rebuild, the panorama, and
the Paint clear / Paint blocked brushes, which work on the chart above too.

## Part 7 — Run it unattended

Still on *Sky map & plan*, the **Run the plan** card:

1. Set sub length and gain (gain 200 matches the Seestar's own darks — see below). The sub length here
   is the whole night's default; a target can have stretches of its own — open it on the plan and set, say
   10 s for the first hour and 60 s after, so a change partway through the night doesn't mean stopping the
   run and re-slewing.
2. Pick the filter mode: **By target** (the default — LP for emission and planetary nebulae, IR-cut
   for galaxies, clusters and reflection nebulae), leave as is, IR-cut, LP, or **LP, then IR-cut** (LP for the first hours for
   hydrogen targets, then IR-cut — set how many hours).

A mosaic target moves round its panels, 10 minutes on each, re-centring each time; its frames are
saved as a mosaic session, so **Build mosaic** stitches them later.

The plan already accounts for ~3 minutes of slew + plate-solve centring after each target switch,
so the integration times it promises are the times you'll actually get.
3. **Take darks automatically** is on by default: when the sensor temperature leaves the range your
   dark library covers (at that gain), the run shoots a master dark through the built-in dark filter
   — the arm doesn't move for it.
4. **Start tonight's plan** — or press **5-minute test** first to prove the whole chain on whatever
   is clear right now.

While it runs you get: what it's doing, frames saved per target, distance from centre of the last
frame, and a **live quick-look stack** per target (click to enlarge).

At the end — or on **Stop & close arm**, or if anything fails — the run folds the arm and *keeps
retrying (reconnecting if needed) until the scope confirms it's closed*. Keep the Mac awake and on
the same Wi-Fi; the app holds off system sleep for the duration.

Frames land in the library under each target exactly like an import, so they stack with everything
else the next day.

---

## Tips & troubleshooting

- **Imaging at the scope?** Settings → Appearance → *Night vision* turns the whole app pure
  black-and-red, easy on dark-adapted eyes. (Photographs — thumbnails, the DSS sky survey — stay
  photographic.)

- **Clouds mid-run don't stop it.** A failed centre or a blank frame is logged and skipped; the plan
  re-checks on later frames.
- **"Frame came back blank"** usually means the camera hadn't finished streaming the previous read;
  it resolves itself.
- **Lost contact** is reported after a few failed polls; the run stops, but the arm-close still runs.
- **Stacking rejected everything?** Check the Frames tab — the rejection reasons (blurry, few stars,
  elongated, bright sky) tell you which night behaviour did it.
- The horizon map and plan live in the library (`horizon.json`), so switching libraries keeps them
  separate per site.

## Going further: the CLI

Everything in `Packages/StudioCore` runs head-less:

```bash
cd Packages/StudioCore
swift run -c release studio-cli stack <subs-dir> <darks-dir> out.fits   # stack
swift run -c release studio-cli live status                             # talk to a connected scope
swift run -c release studio-cli horizon map.json *.fits                 # build a horizon map from saved sweep frames
swift test                                                              # the test suite
```