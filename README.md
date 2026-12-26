# Mux Prompter

<p align="center">
  <img src="assets/popup.png" alt="Mux Prompter Popup UI" width="600" />
</p>

<p align="center">
  <b>Fuzzy-pick and inject context-aware prompts into active Herdr, tmux, and Zellij panes.</b>
</p>

---

**Mux Prompter** is a prompt productivity plugin for terminal multiplexers ([Herdr](https://herdr.dev), [tmux](https://github.com/tmux/tmux), and [Zellij](https://zellij.dev)). It allows you to instantly pick and inject reusable prompt templates into your active terminal pane with a single keyboard shortcut.

Additionally, it can automatically resolve context placeholders—such as error logs, git diffs, file contents, and selected code—eliminating the hassle of manual copy-pasting when interacting with AI coding assistants.

By pressing a simple shortcut, a dynamic `fzf` UI pops up, allowing you to pick a prompt template. All context placeholders (if any) are **resolved automatically in real time**, and the finalized prompt is injected straight into your active terminal pane.

---

## ⚡ Quick Demo Flow

```text
[ Active Terminal Pane ]
  │
  ├── 1. Press shortcut (`prefix + P`)              ──► [ Prompter UI (fzf) ]
  │                                                       ├── Templates> (Default)
  │                                                       ├── History>   (Ctrl-R)
  │                                                       └── All>       (Ctrl-A)
  │                                                              │
  │                                                       Select Template with Live Preview
  │                                                              │
  └── 2. Safe Injection ◄────────────────────────────────────────┘
        • Automatically resolves context placeholders and inserts prompt into buffer
        • Review and edit in terminal before submitting
```

---

## ✨ Key Features

- ⚡ **Instant Prompt Launcher**: Quickly pick and insert reusable prompt templates into your terminal buffer.
- 📁 **Markdown-Based Template Management**: Manage templates as clean, multiline `.md` files under `templates/` (supports subfolder categories).
- 🔍 **Interactive Fuzzy Picking**: Search templates using `fzf` with a side-by-side live resolved preview.
- 🤖 **Auto-Context Resolution**: Automatically gathers terminal logs, git diffs, branch names, file contents, and error tracebacks via `{{placeholders}}`.
- 🎯 **Interactive Inputs**: Interactively prompt for missing variables, choose target panes, or pick files on-the-fly.
- 📂 **Project-Local Templates & Agent Import**: Automatically discovers `.mux-prompter/` templates and imports existing AI agent definitions (`.claude/commands`, `.claude/skills`, `.cursor/rules`, `.github/prompts`, `.windsurf/workflows`, `.codex/prompts`) plus `{{project_context}}`.
- 🤝 **Inter-Agent Handoff & Multi-Pane / Worktree Aggregation**: Hand off structured context (`{{handoff_context}}`) directly into another agent pane (`{{pane:target}}`), or aggregate logs/errors across multiple panes (`{{panes:logs}}`) and diffs/status across git worktrees (`{{git_worktrees:summary}}`, `{{git_worktrees:diff}}`).
- 📜 **Prompt History**: Automatically saves sent prompts so you can re-use previous prompts easily with `Ctrl-R`.

---

## 📦 Prerequisites

Ensure you have the following CLI tools installed:

- **`fzf`**: Command-line fuzzy finder.
- **`jq`**: Command-line JSON processor.
- *(Optional)* **`python3`**: Recommended for optimal string replacement performance (an automatic robust `awk` fallback is included if Python 3 is unavailable).

---

## 🚀 Installation & Setup

### 🟢 Herdr Setup

1. Install via Herdr CLI:
   ```bash
   herdr plugin install phine-apps/mux-prompter
   ```

2. Add keybinding to `~/.config/herdr/config.toml`:
   ```toml
   [[keys.command]]
   key = "prefix+P"
   type = "shell"
   command = "herdr plugin pane open --plugin github.phine-apps.mux-prompter --entrypoint picker"
   ```

---

### 🔲 tmux Setup & Plugin Distribution

Mux Prompter natively supports **TPM (Tmux Plugin Manager)** for one-line installation and distribution.

#### Option A: Install via TPM (Recommended)

Add to your `~/.tmux.conf`:

```tmux
set -g @plugin 'phine-apps/mux-prompter'
```

Then press `prefix` + `I` to fetch and install the plugin automatically!

*(Optional TPM Customizations in `~/.tmux.conf`)*:
```tmux
set -g @prompter-key 'P'       # Custom shortcut key (default: P)
set -g @prompter-width '80%'   # Custom popup width (default: 80%)
set -g @prompter-height '60%'  # Custom popup height (default: 60%)
```

---

#### Option B: Manual Installation

1. **Clone Repository**:
   ```bash
   git clone https://github.com/phine-apps/mux-prompter.git ~/apps/mux-prompter
   ```

2. **Add Keybinding to `~/.tmux.conf`**:
    ```tmux
    # Bind prefix + P (Shift+P) to open Mux Prompter in a popup window
    bind-key P display-popup -E -w 80% -h 60% "PROMPTER_CALLER_PANE='#{pane_id}' ~/apps/mux-prompter/prompter.sh"

    # Fallback for older tmux versions (< 3.2 without display-popup support):
    # bind-key P split-window -h -c "#{pane_current_path}" "PROMPTER_CALLER_PANE='#{pane_id}' ~/apps/mux-prompter/prompter.sh"
    ```

---

### 🟡 Zellij Setup (v0.44+ Recommended)

Mux Prompter supports **Zellij (0.44+)** across tabs and floating panes using `--pane-id` targeting, `paste --` bracketed injection, `dump-screen --full`, and `list-panes` / `list-tabs` JSON queries.

1. **Clone Repository**:
   ```bash
   git clone https://github.com/phine-apps/mux-prompter.git ~/apps/mux-prompter
   ```

2. **Add Keybinding to `~/.config/zellij/config.kdl`** (uses Zellij's built-in `tmux` mode so `Ctrl+b` → `P` works across platforms without conflicting with macOS `⌘P` Print or Option-key input):
   ```kdl
   keybinds {
       tmux {
           bind "P" {
               Run "bash" "-lc" "~/apps/mux-prompter/prompter.sh" {
                   floating true
                   close_on_exit true
               }
               SwitchToMode "Normal"
           }
       }
   }
   ```
   *(If you prefer `Alt p` under `shared`, enable "Option as Meta / Esc+" in your macOS terminal settings.)*

---

## 💡 How to Use

### Step 1: Open Prompter UI

Press your configured shortcut key (`prefix` + `P` in Herdr/tmux, or `Ctrl+b` then `P` in Zellij). The `fzf` UI overlay will appear at the top.

### Step 2: Switch Views (Optional)

Use the keyboard shortcuts shown in the top header:

- **`Ctrl-T`**: Show Prompt Templates (Default)
- **`Ctrl-R`**: Show History of previously executed prompts
- **`Ctrl-A`**: Show All (Templates + History)

### Step 3: Select Template & Confirm

As you move your selection cursor, the right preview panel dynamically displays how placeholders (like `{{git_diff}}` or `{{error}}`) will be resolved.

Press **Enter** to confirm:

- The generated text is safely pasted into your active terminal pane so you can inspect, edit, or submit it as needed.

---

## 🧩 Supported Placeholders

You can use any of the following placeholders inside your prompt templates:

### 🐙 Git & Workspace Context

| Placeholder           | Description                          | Example Output          |
| :-------------------- | :----------------------------------- | :---------------------- |
| `{{git_diff}}`        | Full `git diff` of unstaged changes                   | Diff of modified files  |
| `{{git_diff:staged}}` | `git diff` of staged changes only                     | Diff of staged files    |
| `{{git_diff:branch}}` | `git diff` between base branch and `HEAD` (`base...HEAD`) | Diff of branch commits  |
| `{{git_log}}`         | Recent commit history (`git log -n 10 --oneline`)     | `a1b2c3d feat: ...`     |
| `{{git_log:branch}}`  | Commits on current branch since diverging from base   | `e4f5a6b fix: ...`      |
| `{{git_status}}`      | Concise git status (`git status -s`)                  | ` M src/main.rs`        |
| `{{git_branch}}`      | Current active git branch name                        | `main` or `feature-xyz` |
| `{{git_conflicts}}`   | Extracts conflict blocks (`<<<<<<<`–`>>>>>>>`) with context | Conflicted hunks  |
| `{{git_worktrees:summary}}` | Aggregates branch, `git status -sb`, and recent commits across all git worktrees | Multi-worktree status overview |
| `{{project_context}}` | Collects project agent instructions (`AGENTS.md`, `CLAUDE.md`, `.claude/CLAUDE.md`, `GEMINI.md`, `.cursorrules`, `.github/copilot-instructions.md`) | Combined project rules |

### 🖥️ Terminal & Pane Context

| Placeholder            | Description                                          | Example Output                  |
| :--------------------- | :--------------------------------------------------- | :------------------------------ |
| `{{selected}}`         | Currently selected text/code block in Herdr          | _(Selected code block)_         |
| `{{pane_logs}}`        | Last 100 lines of cleaned scrollback from active pane | Terminal output                 |
| `{{pane_logs:lines=N}}` | Last `N` lines of cleaned scrollback from active pane | Recent `N` lines of output     |
| `{{pane_logs:errors}}` | Extracts error/warning lines from last 100 lines     | `Error: Connection refused`     |
| `{{last_command}}`     | Automatically parses the last executed shell command | `npm test` or `cat > /dev/null` |
| `{{error}}`            | Scans scrollback logs for recent errors/exceptions   | Stacktrace or panic log         |
| `{{handoff_context}}`  | Packages current workspace, source pane ID, branch, status, recent commits, diff stats, and last 30 lines of originating pane logs | Structured handoff bundle |

> **Note on TUI panes (`agy`, `claude`, `vim`, etc.)**: `{{pane_logs}}` reads the scrollback/screen of the *active* pane, so full-screen or fixed-header TUI apps will include their own UI chrome. When composing prompts inside an AI TUI pane, prefer `{{pane:choose}}` or `{{pane:choose:errors}}` to pull logs from another terminal pane.

### 🎯 Interactive Inputs & Choosers

| Placeholder           | Description                          | Behavior                                                                    |
| :-------------------- | :----------------------------------- | :-------------------------------------------------------------------------- |
| `{{pane:choose}}`     | Pick another pane (with live log preview) | `fzf` opens showing panes and live logs (current pane marked `[current]`). Imports cleaned logs of selected pane. |
| `{{pane:choose:lines=N}}` | Pick another pane with custom line count | `fzf` opens with live preview and imports the last `N` cleaned lines.       |
| `{{pane:choose:errors}}` | Pick another pane and extract errors | `fzf` opens with live preview and extracts error excerpts from the selected pane. |
| `{{pane:target}}`     | Pick a destination pane for handoff  | `fzf` opens with live preview and redirects prompt injection to the chosen pane (while keeping source context from the originating pane). |
| `{{panes:choose}}`    | Pick multiple panes for broadcasting | Multi-select `fzf` list (with live preview) to target multiple panes.       |
| `{{panes:logs}}`      | Aggregate logs from multiple panes   | Multi-select `fzf` list (with live preview). Aggregates cleaned logs from selected panes into labeled sections (`{{panes:logs:lines=N}}` and `{{panes:logs:errors}}` also supported) without changing injection target. |
| `{{file}}`            | Pick a file from repository          | `fzf` opens to select a file. Injects **full contents** of the file.        |
| `{{file_path}}`       | Pick a file from repository          | `fzf` opens to select a file. Injects **relative path** of the file.        |
| `{{file:lines=1-20}}` | Truncate specific lines from a file  | Injects lines 1 to 20 from selected file.                                   |
| `{{git_worktree}}`    | Pick a git worktree in repository    | `fzf` opens with branch/status/log preview. Injects **directory path** of the selected worktree (e.g. `cd "{{git_worktree}}"`). |
| `{{git_worktree:diff}}` | Pick a git worktree and import diff | `fzf` opens with worktree preview. Injects full diff and untracked files from the selected worktree. |
| `{{git_worktrees:diff}}` | Aggregate diffs from multiple worktrees | Multi-select `fzf` list with worktree preview. Aggregates diffs and untracked files across selected worktrees. |
| `{{git_commit}}`      | Pick a git commit from history       | `fzf` opens with `git show` preview. Injects **commit hash**.               |
| `{{git_commit:diff}}` | Pick a git commit from history       | `fzf` opens with `git show` preview. Injects **full commit patch** (`git show`). |
| `{{git_branch:choose}}` | Pick a local or remote git branch  | `fzf` opens with branch log preview. Injects **branch name**.               |
| `{{git_changed_file}}` | Pick a changed or untracked file    | `fzf` opens with diff/file preview. Injects **relative file path**.         |
| `{{input}}`           | Custom multi-line prompt input       | Prompts for manual input in terminal (Ctrl+D to finish).                    |
| `{{var:name}}`        | Interactive custom variable          | Prompts for value `name` (or shows `fzf` choices if generator is defined).  |

---

## 🛠️ Customization & Configuration

Templates are managed as individual Markdown files (`.md`) inside your plugin configuration directory:
`~/.config/mux-prompter/templates/` (or `~/.config/herdr/plugins/github.phine-apps.mux-prompter/templates/`)

```text
~/.config/mux-prompter/
├── templates/
│   ├── _vars.txt                    # Custom variable candidate generators
│   ├── fix-terminal-error.md
│   ├── refactor-selected-code.md
│   ├── review-git-changes.md
│   ├── summarize-discussion.md
│   └── git/                         # Subdirectories are automatically discovered
│       └── commit-helper.md
└── prompter_history.txt
```

### Template File Format (`.md`)

Each template file is a standard, clean Markdown document:

- **Title**: Defined by the first `# Heading` in the file. (If omitted, the file name without extension is used as the title.)
- **Body**: Everything following the heading line is the prompt body.

#### Example: `templates/fix-terminal-error.md`

```markdown
# Fix Terminal Error
I ran `{{last_command}}` and encountered this error:

```
{{error}}
```
Please analyze and fix this.
```

### Project-Local Templates & Auto-Importing Existing Agent Definitions

Mux Prompter automatically detects the current repository root (or working directory) and surfaces project-scoped prompts at the top of the `fzf` menu:

1. **Project-Local Templates (`📁 [Project]`)**: Any `.md` file under `<repo>/.mux-prompter/` (including `<repo>/.mux-prompter/templates/`) is loaded automatically.
2. **Existing AI Agent Definitions (`🤖 [...]`)**: Automatically imports reusable commands, skills, rules, and workflows (stripping YAML frontmatter and converting Claude Code's `$ARGUMENTS` to `{{input}}`):
   - **Claude Code**: `.claude/commands/**/*.md` (`/ns:cmd`), `.claude/skills/**/SKILL.md`
   - **Cursor**: `.cursor/commands/**/*.md`, `.cursor/rules/**/*.{mdc,md}`
   - **GitHub Copilot**: `.github/prompts/**/*.prompt.md`
   - **Windsurf**: `.windsurf/workflows/**/*.md`
   - **Codex**: `.codex/prompts/**/*.md`
3. **Project Context Placeholder (`{{project_context}}`)**: Automatically gathers `AGENTS.md`, `CLAUDE.md`, `.claude/CLAUDE.md`, `GEMINI.md`, `.cursorrules`, and `.github/copilot-instructions.md` from the project root.

> **Security note on project-local `_vars.txt`**: Because custom variable generators execute shell commands, project-local `.mux-prompter/_vars.txt` generators are **disabled by default**. To opt in safely for specific repositories, list their root paths in `export PROMPTER_TRUSTED_PROJECT_DIRS="/path/to/repo1:/path/to/repo2"` (avoid exporting `PROMPTER_ALLOW_PROJECT_VARS=1` globally in your shell profile, as it permits execution across all repositories; use it only for one-shot invocations).

### Edit & Delete Templates via UI

Select **`🔧 Edit Templates`** from the `fzf` UI to:
- **`Enter`**: Open and edit the selected template file in your `$VISUAL` or `$EDITOR` (`nvim`, `vi`, `nano`, or editors with flags like `code --wait`).
- **`Ctrl-D`**: Delete the selected global or project-local template file (with interactive `y/N` confirmation; imported agent definitions are protected from deletion).
- **`➕ [Create New Template]`**: Create and name a new global `.md` template on-the-fly.
- **`➕ [Create Project Template]`**: Create a new project-local `.md` template under `<repo>/.mux-prompter/templates/`.
- **`Esc`**: Return to the main template menu. Closing your editor also returns you to the main menu automatically.

### Custom Variable Candidate Generators (`$ name: command`)

You can define candidate command generators for custom variables (`{{var:name}}`) in `templates/_vars.txt` (or inside any template file):

```text
# Candidate generators ($ var_name: shell_command)
$ branch: git branch --format="%(refname:short)"
$ environment: echo -e "development\nstaging\nproduction"
```

When selecting a template containing `{{var:branch}}`, an `fzf` menu will automatically pop up with choices generated by `git branch`!

### Automatic Migration from Legacy `templates.txt`

If an existing single-file `templates.txt` is detected, Mux Prompter will **automatically convert** each line into its own `.md` file under `templates/`, migrate custom variables to `_vars.txt`, and safely back up the old file to `templates.txt.bak`.

---

## 🔀 Hybrid Multiplexer Support (Herdr, tmux & Zellij)

Mux Prompter natively supports **[Herdr](https://herdr.dev)**, **[tmux](https://github.com/tmux/tmux)**, and **[Zellij](https://zellij.dev)** multiplexers via a unified backend abstraction layer.

### Automatic Detection

By default, Mux Prompter automatically detects which terminal multiplexer environment is currently active:
- **`herdr`**: Detected first when `$HERDR_PLUGIN_CONTEXT_JSON` is present (even if `$TMUX` or `$ZELLIJ` is inherited from a parent shell).
- **`tmux`**: Detected when running inside a `tmux` session (`$TMUX` environment variable is set) or when `tmux` CLI responds.
- **`zellij`**: Detected when running inside a `zellij` session (`$ZELLIJ` or `$ZELLIJ_SESSION_NAME` is set).

### Environment Overrides

You can explicitly override the backend selection by setting the `MUX_BACKEND` environment variable:

```bash
export MUX_BACKEND="tmux"    # Force tmux backend
# or
export MUX_BACKEND="zellij"  # Force Zellij backend
# or
export MUX_BACKEND="herdr"   # Force Herdr backend
```

| Variable | Description | Default |
| :--- | :--- | :--- |
| `MUX_BACKEND` | `auto`, `tmux`, `zellij`, or `herdr` | `auto` |
| `TMUX_BIN_PATH` | Custom path to `tmux` executable | `tmux` |
| `ZELLIJ_BIN_PATH` | Custom path to `zellij` executable | `zellij` |
| `HERDR_BIN_PATH` | Custom path to `herdr` executable | `herdr` |
| `PROMPTER_CALLER_PANE` | Originating pane ID in tmux / Zellij (passed automatically by popup binding) | Current pane |
| `PROMPTER_TARGET_PANE` | Explicitly targets a specific pane ID for prompt injection | Detected active pane |
| `PROMPTER_DISABLE_PROJECT_TEMPLATES` | Set to `1` to disable project-local templates and agent definition auto-import (does not disable `{{project_context}}`) | `0` |
| `PROMPTER_IMPORT_AGENTS` | Set to `0` to disable auto-importing `.claude/`, `.cursor/`, `.github/prompts/`, etc. | `1` |
| `PROMPTER_TRUSTED_PROJECT_DIRS` | Colon-separated list of trusted repository roots allowed to execute project-local `$ var: cmd` generators | (empty) |
| `PROMPTER_ALLOW_PROJECT_VARS` | Set to `1` to allow executing project-local `$ var: cmd` generators globally (use per-invocation; prefer `PROMPTER_TRUSTED_PROJECT_DIRS`) | `0` |

---

## 🧪 Testing

### Unit Tests (Bats)

```bash
bats tests/test_prompter.bats < /dev/null
```

### Real-Multiplexer E2E Tests

Runs real `fzf` and real isolated multiplexer sessions (`tmux`, `zellij`, `herdr`) via PTY without touching live user sessions:

```bash
python3 tests/e2e_test.py --backend all
# Or target a single backend:
python3 tests/e2e_test.py --backend tmux
python3 tests/e2e_test.py --backend zellij
python3 tests/e2e_test.py --backend herdr
```

---

## 📄 License

This project is licensed under the [MIT License](LICENSE).
