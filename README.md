# Seestar Studio

A native macOS app for stacking and processing **Seestar S50 / S50 Pro** captures.
It is file-based: it reads what the telescope saved and never sends commands to the scope.

![icon](SeestarStudio/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png)

## Install / run

```bash
./build.sh            # builds a Release app into ~/Applications/Seestar Studio.app and opens it
```

Requirements: Xcode 16+ (tested on Xcode 27 beta), `xcodegen` (`brew install xcodegen`).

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

Engine code lives in `Packages/StudioCore` (pure Swift + Metal, no dependencies) with tests:
`cd Packages/StudioCore && swift test`. `swift run -c release studio-cli stack <subs> <darks> out.fits` stacks from the command line.

## Credits

Tycho-2 catalogue (Høg et al. 2000, via CDS/VizieR) · OpenNGC by Mattia Verga (CC BY-SA 4.0) ·
constellation lines & star names from d3-celestial by Olaf Frohn (BSD-3). Catalogues are rebuilt
with `Tools/build_catalogs.py`.
