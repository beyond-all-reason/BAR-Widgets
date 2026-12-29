# Area Mex Pathing

Draw a line where you want to expand. Your constructors build every metal extractor along it, in a good order.

It improves BAR's area mex command rather than replacing it: same button, same hotkey. If this widget is switched off,
or a game does not allow it, area mex works as usual.

## Use

Select constructors and start area mex as usual (press the mex key twice), then:

| Do | To |
|---|---|
| Drag a line | Build mexes along it, in the direction you draw, up to 600 to either side |
| Scroll while dragging | Change that distance |
| Click | Take every metal spot within that distance |
| Alt-drag | Draw the usual circle |
| Hold shift | Add to the queue |
| Press escape or another mouse button while dragging | Cancel |

It works on the picture-in-picture minimap too. There, scrolling zooms the minimap and a click does nothing.

## What it does

- **Order:** picks the route that gets metal coming in earliest, using the game's own paths for your constructor. It
  knows about cliffs, hills and shallow water.
- **Placement:** puts each mex where the constructor has to leave its way the least, still getting all of the metal,
  and not on top of trees or rocks that would have to be cleared first.
- **Direction:** the route starts where you started drawing and hardly ever doubles back.
- **Different constructors:** bots, vehicles and planes in one selection each get their own route, with only the metal
  spots they can get to. A message tells you what was left out.

This goes for circles as well. In automated tests against the current area mex, metal came in about 3% earlier on
average with circles of 3 to 9 mexes. Often there is little difference, sometimes a lot.

## Settings

Under **Settings > Plugins**:

- **Distance from the line:** 600 by default. Scrolling while drawing changes it too.
- **Draw a line by default:** switch it off to drag circles as usual, and draw lines with alt.

## Good to know

- It gives orders, so it does not run in games that turn off "Allow Custom 'Unit Control' Widgets".
- On maps with small metal spots, mexes stay near the middle: anywhere else they would get less metal.
- Ordering about 20 mexes at once takes around a tenth of a second to plan. Whole maps at once take longer.
- It does nothing on maps with metal everywhere.

## Credits

Written with help from Claude Code. Parts are from BAR's Area Mex by Hobo Joe, Google Frog, NTG, Chojin, Doo, Floris,
Tarte, Baldric and eun-ice. GPL v2 or later.

Source, tests and measurements: <https://github.com/Nixhah/areamexfix>
