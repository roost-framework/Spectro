# Spectro website

The public site at **https://roost-framework.github.io/Spectro/**. Plain HTML,
CSS and a small progressive-enhancement script; no build step, package install,
analytics or external font service.

Preview locally:

```sh
python3 -m http.server 8000 --bind 127.0.0.1 --directory website
```

Check before pushing:

```sh
node --check website/assets/theme.js
node --check website/script.js
python3 website/check.py
python3 website/stamp_release.py --self-test
```

Pushing changes under `website/` to `main` deploys the site through
`.github/workflows/pages.yml`.

- The look follows the Roost site (`roost-framework/swift-roost`, `website/`):
  the charcoal and orange palette, the ridge masthead, light/dark themes and
  the section components. `style.css`, `script.js`, `assets/theme.js`,
  `assets/ridge.svg` and the fonts are copied from it, not linked; keep them in
  step by hand. `check.py` fails on CSS rules for classes the page doesn't use,
  so drop those after copying a newer Roost stylesheet.
- `assets/mark.svg` is the Spectro icon from the Roost ecosystem strip.
- Versions aren't edited by hand. Wrap each one in
  `<span data-release="roost-framework/<repo>">X.Y.Z</span>`: the deploy job runs
  `stamp_release.py`, which writes that repository's latest stable GitHub release
  (drafts and prereleases excluded) into `_site/index.html`. Publishing a release
  redeploys the site, so the new version appears without a commit. The value in
  the source is only a fallback for local previews or an unreachable API, and
  `check.py` rejects any other X.Y.Z in the pages.
- `assets/index-social.png` is a 1200×630 capture of the hero in the dark theme,
  with the version badge and install command hidden so it never shows an old
  version. Retake it when the hero changes.
- Code samples must compile against the latest release tag.
