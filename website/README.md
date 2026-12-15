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
- `assets/index-social.png` is a 1200×630 capture of the hero in the dark
  theme. Retake it when the hero text or version changes.
- Keep the version numbers in the hero badge, install command, run notes and
  social image aligned with releases.
- Code samples must compile against the latest release tag.
