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

On the same page, **Tonight's targets** has two modes.

**Auto** (the default) picks for you: objects that look good through a Seestar — the classics (M42,
M31, the Pleiades…), big emission nebulae that shine through the light-pollution filter, frame-filling
bright galaxies — that stay in clear sky from *your* spot for long stretches tonight, and it fills the
night with them. Choose how to share the night: **Deep** (a few targets, hours each), **Balanced**,
or **Variety**. Each pick says why it was chosen, when it's scheduled and which filter it gets. The
Moon is taken into account (a bright Moon nearby counts against galaxies far more than against
nebulae shot through the LP filter). **Copy to my list** turns the picks into an editable list.

**My list**: type any catalogue name ("M 31", "NGC 7000") or pick from what's already in your
library, and set how much integration time you'd like per target.

The plan fills dusk-to-dawn with imaging blocks, but only while each target is:

- above 15° altitude, and
- in surveyed clear sky (the horizon map is consulted per target, per 5-minute step).

Read the chart:

- Each target's path across the night is drawn; green segments are clear sky, red means "up but
  behind something".
- Drag the time slider (or press play) to scrub through the night.
- Click a target to select it: its scheduled blocks, clear windows, peak altitude and current Moon
  separation appear below the chart.
- The timeline underneath shows every target's row — scheduled blocks, and clear vs blocked stretches.

The Moon is drawn on the chart and its distance from the selected target is shown. Tick **Keep
clear of the Moon** and the plan treats any target within 30° of a Moon brighter than 40 % as
blocked, scheduling it only once the Moon has moved away.

## Part 7 — Run it unattended

Still on *Sky map & plan*, the **Run the plan** card:

1. Set sub length and gain (gain 200 matches the Seestar's own darks — see below).
2. Pick the filter mode: **By target** (the default — LP for emission and planetary nebulae, IR-cut
   for galaxies, clusters and reflection nebulae), leave as is, IR-cut, LP, or **LP, then IR-cut** (LP for the first hours for
   hydrogen targets, then IR-cut — set how many hours).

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