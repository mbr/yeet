---
name: yeet
description: Use yeet when asked to share a file by link, publish a static website or preview, or delete an existing yeet upload.
---

# `yeet`

Only publish when the user asks to share something. Links are unlisted, not private. Anyone with the URL can read the upload. Check that the selected file or site contains only the intended material. Never upload secrets, read the token file, or ask the user to paste a token into chat.

- Share one file: `yeet -- report.pdf`.
- Publish a static site: `yeet --site -- ./dist`. Use the built output, not the project directory. The directory or ZIP must have `index.html` at its root. Directory uploads skip dotfiles and reject symlinks. Check the contents of a supplied ZIP before publishing it.
- Links expire after 30 days by default. For a requested lifetime, add `--expire 2h` or `--expire 7d` before `--`. Use `--qr` only when requested in a compatible terminal.

Return the URL printed by the command, not a reconstructed link. If authentication fails, ask the user to check their local `yeet` setup. Run `yeet --help` for the installed client's options.

Only run `yeet --delete 'URL'` when the user explicitly requests deletion and the target is unambiguous. Delete access applies to other people's uploads too. For a site, use the site root URL; this removes the entire site, not a single page.
