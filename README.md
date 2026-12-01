# Vishy Gopal — blog

A personal blog built by a small static-site generator written in Zig (0.16,
standard library only). It's published to GitHub Pages at
https://vg-fish.github.io/.

## Everyday use

```sh
./blog serve                 # preview at http://localhost:8080 (drafts visible)
./blog publish               # build, check, commit everything, push → live in ~1 min
./blog publish "Got the MAC array timing-clean"   # with your own commit message
```

While `serve` is running, edit any file in `content/` and refresh the browser.
Problems (missing images, bad dates) show in a yellow banner at the top of the
page and in the terminal. `publish` refuses to go live if there are any.

## Writing

### Add an entry to the accelerator log (series)

```sh
./blog new entry dendrite-accelerator "first RTL in sim"
# → content/posts/dendrite-accelerator/2026-12-01-first-rtl-in-sim/index.md
```

Write markdown in `index.md` and drop images and files into the same folder:

- `![Caption](scope.png)` shows an image inline with a caption. Several image
  lines in a row become a side-by-side grid. Filenames with spaces work.
- Any image in the folder that you **don't** reference is added to a
  **Gallery** at the bottom, sorted by filename.
- Other files (`.pdf`, `.csv`, `.v`, `.sv`, `.vcd`, `.zip`, …) that you don't
  link to are listed under **Files** as downloads.
- Subfolders (e.g. `waveforms/`) work too.

### Series or one long post: you choose

- **Series** (`content/posts/<name>/_series.md` + one folder per entry). In
  `_series.md`, `display: list` shows an index of entries and `display: full`
  shows every entry on one long page. Each entry also keeps its own page with
  prev/next links. `order: oldest-first` flips the order.
- **Single long log**: `./blog new log my-log` creates one `index.md` with
  `log: true`. Add a `## YYYY-MM-DD — Title` section per update. A table of
  contents and the "updated" date are generated from those headings.
- **Normal post**: `./blog new post some-slug`.
- **New series**: `./blog new series some-slug`.
- **Pages**: any `content/<name>.md` (like `about.md`) becomes `/<name>/` and
  shows up in the nav.

### Front matter (all optional)

```yaml
---
title: MAC array passes simulation   # default: from the folder name
date: 2026-12-01                     # default: YYYY-MM-DD prefix of the folder
summary: One line for lists and RSS.
draft: true                          # hidden on the live site, shown in `serve`
log: true                            # single long post with dated sections
---
```

The repo is public, so drafts can't be seen on the site but can be read on GitHub.

### Markdown extras

- **Math:** `$a_i b_i$` inline and `$$ … $$` blocks, rendered by KaTeX.
  A plain `$5` stays literal.
- **Code:** fenced blocks with a language (` ```verilog `, `systemverilog`,
  `vhdl`, `tcl`, `python`, `c`, …) are highlighted.
- **Tables** (GFM, with `:---:` alignment), task lists (`- [x]`),
  `~~strike~~`, bare URLs, and raw HTML (e.g. `<video controls src="run.mp4">`).
- **Times in the reader's timezone:** `{{time='12/1/26 12:41AM'}}` is read in
  your `timezone:` from `site.conf` (America/Indiana/Indianapolis) and shown
  to each visitor in their own local time (e.g. "Nov 30, 2026, 9:41 PM PST" in
  California). Hovering shows your original time. Accepted forms include
  `12/1/2026 00:41`, `2026-12-01 12:41 pm`, and seconds (`12:41:05AM`). Add a
  zone after the time to override: `PST`, `UTC`, `+05:30`, or `Europe/Berlin`.
  A date with no time (`{{time='12/1/26'}}`) is shown as written. RSS readers
  and no-JavaScript browsers see your time with its zone ("12:41 AM EST").
  An unreadable time or unknown zone stops `publish` with an error.
- An RSS feed is generated at `/feed.xml`.

## How it works

| Path | What it is |
|---|---|
| `site.conf` | Title, author, URL, description |
| `content/` | Everything you write |
| `src/markdown.zig` | Markdown → HTML (unit tested: `zig build test`) |
| `src/site.zig` | Finds posts, copies assets, builds the gallery and attachments, checks links |
| `src/render.zig`, `src/templates/` | Page HTML and `style.css` (change the look here) |
| `src/serve.zig` | Preview server |
| `.github/workflows/pages.yml` | On each push, GitHub builds the site and deploys it to Pages |

`public/` (production build) and `.preview/` (preview build) are generated
and not committed.
