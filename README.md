# Printer Statistics for HelixScreen

> **Parts:** the printers, boards, readers and other gear that go with this project are listed at [projects.die-hard.net/gear](https://projects.die-hard.net/gear) (Amazon affiliate links).

A [HelixScreen](https://github.com/prestonbrown/helixscreen) plugin that turns
your printer's print history into a statistics page and a home tile.

![Overview](docs/screenshots/overview.png)

## What it shows

| Card | What's in it |
|---|---|
| Overview | Print hours, filament length and weight, number of prints, share completed |
| Results | Completed, canceled and failed prints, the failure reasons (errors, Klipper shutdowns, disconnects, interruptions), and how many stopped in the first 5 minutes |
| Most used colors | The top five colors by weight, matched to the nearest named color |
| Materials | PLA, PETG, TPU and so on, by weight |
| Records | Longest and heaviest print, the file printed most, your nemesis (the file stopped most often), the busiest day, current and best success streak, layers printed, time spent heating and paused, average print, first print |
| Milestones | Badges for prints, hours, kilograms and kilometers, progress to the next one, and how far your filament would reach ("That's the Eiffel Tower 13 times over") |
| When you print | Prints per weekday and per time of day, the busiest day and time, night-owl prints |
| Per month | Prints in each of the last 12 months, and the busiest month |
| Slicer estimates | How close the real print times came to the slicer's estimate |
| Cost and power | Filament cost from Spoolman spool prices (or a price per kg), and electricity from the printer's watts and your price per kWh |

The home tile shows the print hours, prints and success rate. Make it two
rows tall to add the filament length and weight. Tap it to open the page.

<p>
<img src="docs/screenshots/records-milestones.png" width="49%" alt="Records and milestones">
<img src="docs/screenshots/when-you-print.png" width="49%" alt="When you print">
</p>

## Install

The easiest way is **Helix Plugins Manager**
([DIEHARDave/helix-plugin-manager](https://github.com/DIEHARDave/helix-plugin-manager)):
open its Get Plugins tab and tap Install next to Printer Statistics. Don't
have it yet? Its README shows how to install it.

By hand: download `helix-printer-stats-vX.Y.Z.zip` from the
[latest release](https://github.com/DIEHARDave/helix-printer-stats/releases/latest),
unzip it, and upload the `printer-stats` folder to
`printer_data/config/helixscreen/plugins/` with Mainsail or Fluidd's file
manager.

Then turn it on in **Settings > Plugins > Printer Statistics** and add the
tile from the home screen's widget catalog (Plugins). The plugin's settings
also have an **Open the statistics** button.

It needs HelixScreen 1.1.0 or newer.

### The permission it asks for

HelixScreen lets a plugin read only a few Moonraker methods without asking,
and the print history is not one of them. So the plugin asks for
**"Change printer settings through Moonraker"** (`moonraker_write`). It uses
it only to read `server.history.list`, `server.history.totals` and
Spoolman's spool list. It never writes, deletes or starts anything.

## Settings

| Setting | Default | What it does |
|---|---|---|
| Time zone | UTC | Weekdays, hours and months use it. HelixScreen plugins can't read the printer's clock settings, so pick yours. US, EU, south-east Australia and New Zealand zones follow daylight saving time |
| Currency symbol | `$` | Shown before every cost |
| Filament price per kg | 20 | For filament whose Spoolman spool has no price, or when Spoolman isn't used |
| Printer's average power use in watts | 0 | 0 leaves power out of the cost |
| Electricity price per kWh | 0.15 | |
| Use Spoolman spool prices | on | Prices, colors and materials from the spools Moonraker recorded for each print |

## How the numbers are worked out

- **Hours, length and number of prints** come from Moonraker's history
  totals, which keep counting after you delete jobs from the history.
  Everything else comes from the jobs still in the history.
- **Weight**: the slicer's weight for the file, times the share of the file
  that printed (a print canceled halfway counts half). Files without a
  weight count 2.98 g per meter (1.75 mm PLA).
- **Colors and materials** come from the slicer metadata of each file: the
  weight of each filament the file used. Files that list only one color or
  one material count whole. Some slicer profiles (the stock FLSun ones, for
  example) don't record colors at all; the card then says how much of the
  filament it knows the color of.
- **Failed** means anything that isn't completed or canceled: errors, Klipper
  shutdowns and disconnects, interrupted prints.
- **Success rate** = completed / (completed + canceled + failed).
- **Slicer estimates** compare completed prints' print time (pauses left out)
  with the slicer's `estimated_time`.
- **Power** uses each job's whole time, heating and pauses included.
- **Layers printed** come from the slicer's object height, layer height and
  first layer height, times the share of the file that printed. Files
  without them are left out, and the line says how many prints it counted.
- **Nemesis** is the file canceled or failed most often (twice or more).
- **Busiest day** is the day with the most prints started, in your time zone.
- **Heating and pauses** is Moonraker's total job time minus its total print
  time.

The plugin reads the history when the screen connects, a few seconds after a
print ends, and when you tap **Read again**. Reading 500 jobs takes a couple
of seconds; it reads 50 at a time so the screen stays responsive.

## Development

- `printer-stats/stats.lua` does all the counting. It is pure Lua, so it
  runs on a PC.
- `tests/harness.lua` runs `main.lua` against a fake HelixScreen API:

  ```sh
  lua5.4 tests/harness.lua printer-stats            # built-in history
  lua5.4 tests/harness.lua printer-stats histories/ # saved histories
  ```

  A histories folder holds `hist_<name>.json` (`GET
  /server/history/list?limit=1000`) and `tot_<name>.json` (`GET
  /server/history/totals`) from real printers.
- `tools/make_assets.py` writes the page, the five color swatches, the
  palette and the icon (needs Pillow). Edit it, not the generated files.
- Plugin XML can't bind an arbitrary color, so each color swatch is a stack
  of 25 fixed-color circles, one per palette entry, and Lua shows the
  nearest. The palette is the same as LaneTag for HelixScreen's.

## License

GPL-3.0
