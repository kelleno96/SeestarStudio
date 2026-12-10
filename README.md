# Seestar Studio

A native macOS app for stacking and processing **Seestar S50 / S50 Pro** captures.
The core workflow is file-based: it reads what the telescope saved. An optional **Live mode**
also drives the scope over ASCOM Alpaca on your local network — horizon mapping, obstruction-aware
night planning and unattended runs — but nothing in the file-based workflow talks to the telescope.

![icon](SeestarStudio/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png)

## Install / run

```bash
./build.sh            # builds a Release app into ~/Applications/Seestar Studio.app and opens it
```

Requirements: macOS 15+, Xcode 16+, `xcodegen` (`brew install xcodegen`).

**New here? Start with [SETUP.md](SETUP.md)**: building, setting up the Seestar, mapping your sky and a
first planned night. [TUTORIAL.md](TUTORIAL.md) is the full walk-through of every page.

## Using it

1. **Connect the Seestar** (USB or mounted in Finder). New captures are detected automatically and
   an import sheet appears. Pick sessions → they're copied to `~/Pictures/SeestarStudio Library`.
   Master darks and the Seestar's own stacks come along automatically.
   *Turn on “Save every frame” in the Seestar app — the raw subs are what this app stacks.*
2. **Targets** shows everything you've shot, with total integration time across nights.
3. Open a target, tick the nights you want, press **Stack**. Choose *Balanced*, *Maximum detail*
   (2× Bayer drizzle) or *Keep every frame*. **Frames** on a session shows quality charts and lets
   you exclude bad subs.
4. **Activity** shows the stack building live, then *Open in Studio*.
5. **Studio**: non-destructive editing — gradient removal, photometric colour calibration,
   deconvolution, stretch (auto / GHS / arcsinh), star reduction/removal, noise reduction,
   curves, local tone mapping (highlights compressed by neighbourhood brightness, so galaxy cores
   don't blow out while stars stay), before/after compare, object annotations, export to TIFF/PNG/JPEG/FITS.
6. **Sky atlas**: every image you've made, placed on the sky.
7. **Sky survey**: a zoomable DSS colour atlas of the whole sky, marking what you've imaged,
   what's on tonight's plan, and what's in clear sky from your yard tonight.

Mosaic sessions (`*_mosaic_sub`) build mosaics automatically: panels are stacked, plate-solved,
reprojected onto one canvas, background-matched and blended.

## What happens under the hood

| Stage | Method |
|---|---|
| Calibration | Master dark nearest in exposure & temperature per frame, noise-optimised dark scaling, hot/cold pixel cosmetic correction on the raw CFA |
| Debayer | Malvar–He–Cutler gradient-corrected (Metal) |
| Frame analysis | Star detection, windowed centroids, FWHM / HFR / eccentricity, sky level & noise; auto-rejection of blurry, cloudy, trailed frames (judged per night & exposure) |
| Registration | Triangle asterism matching + RANSAC + least-squares affine (handles alt-az field rotation), Lanczos-3 warp with deringing (Metal) |
| Normalisation | Background offset + photometric scale from matched star fluxes, noise-based weights |
| Integration | Winsorized sigma clipping (auto-selects by frame count), streamed from a Float16 disk cache in row bands — hundreds of frames, little RAM; rejection map saved |
| Drizzle | 2× Bayer drizzle with outlier rejection against the regular stack |
| Plate solving | Hinted solver against Tycho-2 (2.5 M stars), pattern match restricted to catalogue stars inside the frame, scale recovered from the pattern when the header's focal length is off, TAN + SIP fit, ~0.1 s |
| Colour | Photometric: fits star colour vs catalogue B−V, white = G2V; background neutralisation. Applied under a linked stretch — an unlinked per-channel stretch re-normalises each channel to its own sky level and cancels it, so Auto stretch defaults to linked. The report says which fallback actually ran: no solution, or solved but too few usable catalogue stars (Tycho-2 is complete to V≈11) |
| Processing | Polynomial background model with nebula-aware sample rejection, Richardson–Lucy deconvolution, starlet wavelet denoise (luma/chroma), star separation with harmonic inpainting, local tone mapping (window-mean gain above an adaptive knee, small-scale detail untouched), GHS |

## Live mode (optional)

Put the Seestar in "Seestar Alpaca" mode on the same Wi-Fi as the Mac and connect from **Live control**.
This is the one part of the app that moves the hardware; every motion command is explicit.

- **Horizon map** — *Sky map & plan* sweeps the whole sky with the wide-angle camera (26 frames,
  about 5 minutes, twilight or night; alt-az or equatorial wedge), stitches the frames into one alt/az
  panorama and segments it into sky vs trees/roof/walls/fences, building an alt/az grid of clear-sky
  fractions for your exact spot. Exposure adapts per frame (gain 400 past one second at night). The
  panorama is shown in the app and you can paint fixes directly on it; hand edits survive re-mapping,
  and *Rebuild from last sweep* re-maps saved frames without moving the arm. A pre-flight probe
  refuses to start the sweep in daylight. The map is also exportable as the classic per-degree
  horizon profile; `studio-cli skymap` rebuilds one offline from a saved sweep.
  Sky recognition uses NVIDIA's SegFormer-B2 (ADE20K) weights, which are **not** part of this
  project: the app downloads them once from Hugging Face (≈110 MB) and they're under NVIDIA's
  non-commercial license (see License below). Without them it falls back to a brightness classifier
  that's fine at twilight but weak at night.
- **Plan mode** — *Tonight* scores the whole catalogue against your sky map and lists what's worth
  imaging and exactly when each object is clear of your trees and roofs (above 25°, every 5 minutes).
  - A night bar scrubs the whole page through the night.
  - The all-sky chart shows the real sky turning behind your obstructions.
  - Each object's details include an altitude-vs-obstruction chart.
  - **Framing** is drawn on a real sky picture at the angle the frame will actually lie, alt-az or wedge.
    The frame size is measured from your camera's own plate solves. Turn the frame, or grow it into a mosaic
    of up to 2 × 2 panels.
  - **Scheduling:** "Fill the night" adds good targets around your picks. You can also drag set times onto
    the schedule, for example to do one thing after another, or come back to a target later. The planner
    works around them.
- **Unattended run** — starts the plan and runs it: auto-centring by plate solve (the Seestar's
  pointing can be degrees off), per-target live quick-look stacks, filter switching (IR-cut / LP / LP→IR),
  master darks taken automatically when the sensor leaves the temperature range of your dark library,
  drift re-centring, and an arm-fold at the end that retries (and reconnects) until the scope confirms
  it's closed. A 5-minute test run exercises the whole chain.
- **Frames land in the library** exactly like an import, so tonight's run stacks with everything else.
- **Agents (MCP)** — the app serves the [Model Context Protocol](https://modelcontextprotocol.io) on
  `http://127.0.0.1:47860/mcp`, so an AI agent can talk through your night with you: what's good tonight,
  when it's clear, your history, editing the plan (changes show up live in the app). Scope control is off
  unless you allow it in Settings, and each go-to/start/stop is confirmed in the app. See [SETUP.md](SETUP.md#8-optional-talk-to-it-from-an-ai-agent).

CLI equivalents: `studio-cli live status|expose|darks` talks to a connected scope; `studio-cli livestack`
builds a quick-look stack from saved frames.

Engine code lives in `Packages/StudioCore` (pure Swift + Metal, no dependencies) with tests:
`cd Packages/StudioCore && swift test`. `swift run -c release studio-cli stack <subs> <darks> out.fits` stacks from the command line.

## License

MIT — see [LICENSE](LICENSE). Bundled catalogue data stays under its own licenses
(OpenNGC is CC BY-SA 4.0; details at the bottom of LICENSE).

The optional sky-recognition model is not included and not covered by the MIT license: it's
NVIDIA's SegFormer-B2 (ADE20K) checkpoint, downloaded by the app from Hugging Face on first use and
governed by the [NVIDIA Source Code License for SegFormer](https://github.com/NVlabs/SegFormer/blob/master/LICENSE),
which permits **non-commercial use only**. The code that runs it (`SkySegmenter.swift`) is MIT.

## Credits

Tycho-2 catalogue (Høg et al. 2000, via CDS/VizieR) · OpenNGC by Mattia Verga (CC BY-SA 4.0) ·
constellation lines & star names from d3-celestial by Olaf Frohn (BSD-3) · Sky survey tiles: DSS colour
survey via the ESA Sky tile service (skies.esac.esa.int), cached locally · Sky viewer built on
aladin.js · Sky recognition: SegFormer (Xie et al. 2021, NVIDIA). Catalogues are rebuilt with `Tools/build_catalogs.py`.
