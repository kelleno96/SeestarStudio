# Setting up Seestar Studio

This gets you from nothing to a first planned night. It takes about 20 minutes, plus a clear evening
for mapping your sky. For what each page does once you're set up, see the [walk-through](TUTORIAL.md).

## 1. What you need

- **A Mac with macOS 15 or later.** Apple silicon or Intel; stacking runs on the GPU through Metal.
- **Xcode 16 or later** from the App Store. Open it once and let it install its components.
- **xcodegen:** `brew install xcodegen`. This needs [Homebrew](https://brew.sh).
- **A Seestar.** Built and tested with an S50. Plan mode measures your camera's field of view the first
  time it plate-solves, so framing matches your model. Until then it assumes the S50's 44′ × 77′.
- **About 5 GB of free space** for your library to begin with. Raw frames add up quickly: each one is
  about 16 MB.

## 2. Build and install

```bash
git clone https://github.com/kelleno96/SeestarStudio.git
cd SeestarStudio
./build.sh
```

`build.sh` builds a Release copy and installs it as `~/Applications/Seestar Studio.app`, then opens it.
Run it again to update after a `git pull`. Quit the app first. Pass `--no-open` to build without opening it.

Your library is created at `~/Pictures/SeestarStudio Library`. You can move it in
*Seestar Studio › Settings › Library*.

## 3. Set up the Seestar

In the **Seestar app** on your phone:

1. **Turn on "Save every frame".** Seestar Studio stacks the raw frames. Without this setting, the Seestar
   keeps only its own stack.
2. **Let it know where you are.** The Seestar takes its location from your phone when the Seestar app
   connects, and plan mode uses that location. If you'd rather plan before the scope has ever connected,
   type your location into *Settings › Location* in Seestar Studio instead.
3. **Turn on Seestar Alpaca** if you want Live control, sky mapping, plan mode runs or the agent tools. The
   scope must be on the same Wi-Fi network as your Mac. Alpaca is the standard ASCOM network protocol; it
   needs a recent Seestar firmware.

## 4. Bring in your first captures

Connect the Seestar to the Mac over USB. It mounts like a disk, and Seestar Studio notices. An import
sheet offers the new sessions: pick the ones you want and they're copied into your library. Master
darks and the Seestar's own stacks are copied with them.

Then open a target and press **Stack**. Part 1 of the [walk-through](TUTORIAL.md) covers this in detail.

## 5. Connect over the network

With the Seestar in Alpaca mode, open **Live control** and press **Connect**. The app finds the scope on
your network by itself.

- **"Offline" or nothing found:** macOS may be blocking the app from your local network. Go to
  *System Settings › Privacy & Security › Local Network* and turn on Seestar Studio. A fresh build
  sometimes needs this switched on again.
- **Pointing:** the first slew after a power cycle can be several degrees off. The app plate-solves and
  corrects it automatically when you **Go to** a target.
- **Mount mode:** the app reads whether you're on the equatorial wedge or alt-az. In plan mode you can
  switch it by hand to preview framing for the other setup.

## 6. Map your sky (one clear evening)

On *Sky map & plan*, open **Your sky** and press **Map my sky**. Do this from the end of twilight into
the night. The scope sweeps the whole sky with its wide-angle camera (about 5 minutes) and works out which
parts are open sky and which are trees, roofs and walls. Everything in plan mode depends on this map.

- **The first time,** it offers to download the sky-recognition model (about 110 MB from Hugging Face).
  NVIDIA licenses that model for non-commercial use only, so it isn't shipped with the app. Without it,
  mapping still works, but only well at twilight.
- **Fixing mistakes:** paint corrections on the panorama or the chart with **Paint clear** and
  **Paint blocked**. Your fixes survive re-mapping.
- **Daylight:** the sweep won't start while it's still too bright.

## 7. Plan and run your first night

1. **Pick targets:** on *Sky map & plan*, **Discover** lists what's good tonight and when each object
   is in clear sky from your spot. Add a few targets with **+**, or turn on **Fill the night for me**.
2. **Set times (optional):** on the **Schedule**, drag along a target's row to choose exactly when to
   image it.
3. **Do a test run:** in **Run the plan**, choose the sub length and filter, then press
   **5-minute test**. That checks the whole chain: slew, centring, capture, saving, closing the arm.
4. **Start the run:** when the test looks right, press **Start tonight's plan**.
   - The scope images each target in its slot and saves every frame to your library.
   - It takes darks if the sensor's temperature drifts outside your darks' range.
   - It folds the arm at dawn.
   - The Mac has to stay awake and on the network all night.
5. **Stack in the morning:** next day, stack the night's frames from **Targets**.

## 8. Optional: talk to it from an AI agent

Seestar Studio runs a small [MCP](https://modelcontextprotocol.io) server on your Mac, at
`http://127.0.0.1:47860/mcp`. An agent connected to it can:

- see what's good tonight and when each object is clear of your trees;
- read your plan and your imaging history;
- edit the plan.

Scope control is a separate option, off by default.

Turn the server on or off, and allow scope control, in *Settings › Agents*. When scope control is
allowed, the app still asks you to confirm every go-to, start and stop.

```bash
# Claude Code
claude mcp add --transport http seestar-studio http://127.0.0.1:47860/mcp
# pi
pi mcp add seestar-studio --url http://127.0.0.1:47860/mcp --exposure direct
```

Any other MCP client that supports streamable HTTP works the same way. The server listens only on
this Mac (`127.0.0.1`) and refuses requests from web pages.

## Privacy: what leaves your Mac

- **Sky pictures** in plan mode come from CDS (hips2fits). They're requested by an object's sky
  position only, then cached.
- **The Sky survey page** fetches DSS tiles from ESA once, then caches them.
- **The sky-recognition model** is downloaded once from Hugging Face.
- **Nothing else goes anywhere.** There's no account, analytics or telemetry. The app talks to your
  Seestar only on your local network.

**Your location stays on this Mac.** It's stored in your library (with the sky map) and in the app's
preferences. Two things to know:

- **Agents get a rounded location.** A connected agent receives it rounded to about 10 km. Bear in mind
  that the agent sends what it's given to its model provider.
- **Raw frames carry your exact location.** Every frame the Seestar or the app saves records it in the
  `SITELAT`/`SITELONG` header fields. That's normal for astronomy files, but strip those fields before
  sharing raw frames publicly if your observing spot is your home. Exported pictures (TIFF, PNG, JPEG)
  don't include it.
