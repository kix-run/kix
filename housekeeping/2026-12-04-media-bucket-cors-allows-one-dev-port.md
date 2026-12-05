# 2026-12-04 · `web/` videos · Videos from `media.kix.run` load only when the dev server runs on port 4321.

The bucket's CORS rule allows `https://kix.run` and `http://localhost:4321`.
The site's `<video>` elements set `crossorigin="anonymous"`, so on any other
port the poster, the video, and the captions all fail to load, and the player
shows an empty box with no error on the page. Astro picks another port when
4321 is taken, which happens whenever a second Astro site is running. The rule
is made by Terraform in the Lithus monorepo (`kix-media`).
