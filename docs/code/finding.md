---
navigation_title: "Finding"
description: "Find files by name and text in files, in the workspace."
---

# Finding

Both are modes of their own, drawn by Trim.

- **Files:** `<leader>ff`, ⌘P or `:TrimFind` lists the workspace's files (git's own list in a repository, the
  ignored ones left out) and ranks them as you type, the name counting above its folders.
- **Anything:** `g.` (or `:TrimJump`) is one list for all of it: files by name first, then the symbols the language servers know by that name (classes, methods, with their container and place), then, from three letters, the lines that hold it. Each row has its kind's icon. Return goes there.
- **Text:** `<leader>fg`, ⇧⌘F or `:TrimGrep` finds lines containing the text with `git grep`, so no ripgrep is
  needed.

Return opens the file (on the line), Escape goes back at once.
