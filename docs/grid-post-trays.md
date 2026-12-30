# The media grid: one tile for each media, a post on its tray

What every app draws in its media grids, and where. Four engines compute it (Apple, Windows, web and
Linux, Flutter); [grid-post-trays-cases.json](grid-post-trays-cases.json) has examples worked out by
hand, and the unit tests of all four read that file. A change here changes the file and all four.

## Order

A grid shows a tile for each media. The media of a post are next to each other: posts in the order in
which the list first mentions them, the media of a post by `ordinal`. The viewer pages in the same
order. A media without a post (`postId` empty or starting with `loose:`) is a post of its own.

A tile knows its post (`postKey`), its place in it (`postIndex`, from 0) and how many media of that
post are in this grid (`postCount`, which can be fewer than the post has). Star, video mark and
selection are the media's own.

## Constants

| name | value |
|---|---|
| gap `g` | 2 points, rounded to pixels |
| `cornerRadius` `R` | 2.5 |
| `trayOutset` `e` | `g / 2`: a tray reaches the middle of the gaps around it. Not rounded |
| `innerRadius` `r` | `0.3 R` |
| `trayShowFrom`, `trayShowFull` | 44, 56 |
| `tabHeight(side)` `H` | `0.2 side` rounded to pixels, at least 14, at most 18 |

`v = smoothstep(44, 56, side)` is how visible trays and tabs are, for the side the tiles have in this
frame. At 0 there are none. `rv = R + (r − R) v`.

## Corners of a tile

Everything here is within one layer (one number of columns).

- `postStart`: no media before it, or one of another post. `postEnd`: the same after it.
- `fL = clamp(x / R, 0, 1)` in the first column, else 1. `fR` the same at the right edge, in the last
  column: tiles at the edge of the screen are square there.
- Left corners `fL · (postStart ? R : rv)`, right corners `fR · (postEnd ? R : rv)`.

So a post has round corners where it begins and ends, and tight ones everywhere else, also where it
goes on in the next row.

## Trays

Only posts with two or more media in this grid. A *run* is the part of a post in one row, including
what is outside the screen. Each run is one rounded rectangle: from the first tile's left − `e` to the
last tile's right + `e`, from top − `e` to bottom + `e`. Its left corners are `fL · (R + e)` where the
post begins, 0 where it goes on from the row above; the right ones likewise.

Runs touch in the middle of a gap and never overlap. Between a tray and a single tile, half of the gap
is tray and half background.

At rest and in a zoom two neighbours are linked when the second is not in the first column of its
layer. In an animation that moves tiles they are linked when they are of the same post and in this
frame less than half a pixel off from lying exactly side by side. This is decided before tiles outside
the screen are left out, and includes the copies that slide in at the start of a row.

The colour is the background mixed with 13 % black, or 18 % white in a dark app.

## Tabs

A post with a tray has a tab on its first media, with `postCount`: a rectangle with round left corners
(`R + e`) that ends in a point on the right.

- Left `x − e`. Top `y − g − 5`: over the gap and 5 points into the row above, clear of the star and
  the video mark there (these are 6 points from the bottom of a tile). In the first row of the layer
  the top is `y − e`.
- Height `H`. Width: `0.4 H`, the digits, `0.25 H`, the point `0.45 H`. A digit is `0.55 H` wide and
  `0.62 H` high, semibold, in the main text colour. The rest has the colour of the tray.
- Tabs lie over all tiles of their layer. A click on one is a click on that first media.
- Tab and number are drawn as one picture, at opacity `v`.

A tile whose media is away (in the viewer, or lifted by a menu) only lacks its picture. Its links, its
tray and its tab stay.

## Drawing

The tiles of all layers share their places, so a layer has to hide the gaps of the one under it too.
Each layer is put together as a whole:

1. The view is cleared with the background.
2. From the lowest layer up. A layer with an alpha of 0.999 or more is drawn on the picture. Any other
   (there is at most one, the topmost) is drawn into a clear buffer, which then goes on the picture
   with that alpha.
3. In a layer: a plate of background colour, from half a gap left of its first column to half a gap
   right of its last, over the full height (the lowest layer needs none); its trays; its tiles; its
   tabs. Tiles are drawn with their own opacity, 1 unless they are being removed.
4. All runs of a layer are filled as one shape: one path with one fill, or their coverage added up in
   a buffer that is then coloured once, at `v`. Filled one by one, two edges that meet would let the
   background through as a thin line.

## While tiles move

- **Realigning**: all tiles slide in reading order; the copies at the ends of rows take part. The tab
  goes with every copy of the first tile.
- **Removing**: a tile being removed keeps the corners it had, has a run of its own, and fades with
  its tray and tab. Order: trays of the removed, the removed, trays, tiles, tabs. The others link as
  they come to lie. A tab that stays shows the new number at once; one that is new fades in, one whose
  post no longer has it fades out.
- Flutter has neither animation.
