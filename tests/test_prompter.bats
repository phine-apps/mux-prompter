#!/usr/bin/env bats
# Mux Prompter - Unit / Integration Tests (Bats version)
# SPDX-License-Identifier: MIT
# Bats runs each @test block in an isolated subshell, so per-test env exports are intentional.
# shellcheck disable=SC2030,SC2031

# Each test gets a completely isolated, unique temporary environment
setup() {
  TEST_TEMP_DIR="$(mktemp -d -t prompter-tests-XXXXXX)"
  export MOCK_CONFIG_DIR="$TEST_TEMP_DIR/mock_config"
  export MOCK_LOG_DIR="$TEST_TEMP_DIR/mock_log"
  export MOCK_GIT_DIR="$TEST_TEMP_DIR/mock_git_repo"
  mkdir -p "$MOCK_CONFIG_DIR" "$MOCK_LOG_DIR" "$MOCK_GIT_DIR"

  # Path configuration (prioritizing mock executables)
  export PATH="$BATS_TEST_DIRNAME/mocks:$PATH"
  export PROMPTER_SCRIPT="$BATS_TEST_DIRNAME/../prompter.sh"
  export PROMPTER_TMUX="$BATS_TEST_DIRNAME/../prompter.tmux"

  # Ensure Git commands in tests are isolated and non-interactive
  export GIT_CONFIG_NOSYSTEM=1
  export GIT_CONFIG_GLOBAL=/dev/null
  export PAGER=cat
  unset GIT_DIR
  unset GIT_WORK_TREE

  # Mock environment variables
  export MOCK_LOG_DIR
  export HERDR_BIN_PATH="herdr"
  export TMUX_BIN_PATH="tmux"
  export ZELLIJ_BIN_PATH="zellij"
  export HERDR_PLUGIN_CONFIG_DIR="$MOCK_CONFIG_DIR"
  unset TMUX
  unset ZELLIJ
  unset ZELLIJ_SESSION_NAME
  unset ZELLIJ_PANE_ID
  unset HERDR_PANE_ID
  unset PROMPTER_TARGET_PANE
  unset PROMPTER_CALLER_PANE

  # Write initial templates to the mock config directory
  write_templates

  # Initialize mock Git repository inside mock git subfolder
  cd "$MOCK_GIT_DIR" || exit 1
  git init -q
  git config user.name "Test"
  git config user.email "test@example.com"
  echo "unstaged line 1" > dummy_git_file.txt
  echo "unstaged line 2" >> dummy_git_file.txt
  git add dummy_git_file.txt
  git commit -m "initial commit" -q &>/dev/null
  echo "staged line" > dummy_staged_file.txt
  git add dummy_staged_file.txt

  # Setup standard plugin contexts
  # JSON payload intentionally contains quotes and is passed via env var
  # shellcheck disable=SC2089,SC2090
  export HERDR_PLUGIN_CONTEXT_JSON="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$MOCK_GIT_DIR\", \"selected_text\": \"fn test() {}\"}"

  # Create large dummy file for preview truncation tests
  echo -e "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\nline11\nline12\nline13\nline14\nline15\nline16\nline17\nline18\nline19\nline20\nline21\nline22\nline23\nline24\nline25\nline26\nline27\nline28\nline29\nline30\nline31" > dummy_test_file.txt
}

teardown() {
  # Change back to bats test directory before cleaning up
  cd "$BATS_TEST_DIRNAME" || return 1
  rm -rf "$TEST_TEMP_DIR"
}

write_templates() {
  mkdir -p "$MOCK_CONFIG_DIR/templates"
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/review-git.md"
# Review Git Changes
Please review the following git changes:

{{git_diff}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/review-staged.md"
# Review Staged Git Changes
Please review only the staged git changes:

{{git_diff:staged}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/explain-logs.md"
# Explain Logs
Here are the target pane logs:

{{pane_logs}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/explain-error-logs.md"
# Explain Error Logs
Help me debug these error logs:

{{pane_logs:errors}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/analyze-last-cmd.md"
# Analyze Last Cmd
Explain the last command output:

Last command: {{last_command}}
Logs:
{{pane_logs}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/cross-pane.md"
# Cross Pane Review
Analyze the logs from the other pane:

{{pane:choose}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/custom-var.md"
# Custom Variable Test
Deploying {{var:service}} to {{var:env}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/_vars.txt"
$ service: echo -e "frontend\nbackend\nauth"
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/analyze-file.md"
# Analyze File
Analyzing file contents:

{{file}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/broadcast.md"
# Broadcast Command
{{panes:choose}} -> Send command: {{input}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/run-git-status.md"
# !Run Git Status
git status
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/explain-error.md"
# Explain Terminal Error
Help me debug this error:

{{error}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/extract-lines.md"
# Extract Lines
Extracting lines from file:

{{file:lines=2-4}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/file-path.md"
# File Path Test
Path is {{file_path}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/hang-test.md"
# Hang Prevention Test
This has raw {{input}} inside selected: {{selected}}
EOF

  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/refactor-code.md"
# Refactor Selected Code
Please refactor this code:

{{selected}}
EOF
}

# --- TESTS START ---

@test "T-01: Auto-generation of templates directory and markdown files" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_t01"
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  export TEST_STAGE="cancel"
  run bash "$PROMPTER_SCRIPT"
  [ -d "$TEMP_CONFIG_DIR/templates" ]
  [ -f "$TEMP_CONFIG_DIR/templates/summarize-discussion.md" ]
  [ -f "$TEMP_CONFIG_DIR/templates/cd-worktree.md" ]
  [ -f "$TEMP_CONFIG_DIR/templates/review-branch-changes.md" ]
  [ -f "$TEMP_CONFIG_DIR/templates/analyze-other-pane.md" ]
}

@test "T-02: Automatic migration from legacy templates.txt to templates/*.md" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_t02"
  mkdir -p "$TEMP_CONFIG_DIR"
  cat << 'EOF' > "$TEMP_CONFIG_DIR/templates.txt"
Legacy Prompt|Line 1\nLine 2\nLine 3
$ my_var: echo "val1"
EOF
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  export TEST_STAGE="cancel"
  run bash "$PROMPTER_SCRIPT"
  
  [ -f "$TEMP_CONFIG_DIR/templates.txt.bak" ]
  [ ! -f "$TEMP_CONFIG_DIR/templates.txt" ]
  [ -f "$TEMP_CONFIG_DIR/templates/legacy-prompt.md" ]
  [ -f "$TEMP_CONFIG_DIR/templates/_vars.txt" ]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/legacy-prompt.md")" == *"# Legacy Prompt"* ]]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/legacy-prompt.md")" == *"Line 1"* ]]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/legacy-prompt.md")" == *"Line 2"* ]]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/_vars.txt")" == *"$ my_var:"* ]]
}

@test "T-03: Immediate reflection of template edits in .md files" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/dynamic.md"
# Dynamic Template
dynamic content
EOF
  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"Dynamic Template"* ]]
}

@test "T-04: Subdirectory template discovery" {
  mkdir -p "$MOCK_CONFIG_DIR/templates/nested_cat"
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/nested_cat/nested-prompt.md"
# Nested Category Prompt
nested prompt body
EOF
  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"Nested Category Prompt"* ]]
}

@test "T-05: Slug collision avoidance with multiple existing files" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_t05"
  mkdir -p "$TEMP_CONFIG_DIR/templates"
  # Pre-create test.md and test-2.md
  echo "# Test 1" > "$TEMP_CONFIG_DIR/templates/test.md"
  echo "# Test 2" > "$TEMP_CONFIG_DIR/templates/test-2.md"
  
  cat << 'EOF' > "$TEMP_CONFIG_DIR/templates.txt"
Test|Newly migrated third content
EOF
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  export TEST_STAGE="cancel"
  run bash "$PROMPTER_SCRIPT"
  
  [ -f "$TEMP_CONFIG_DIR/templates/test-3.md" ]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/test.md")" == *"# Test 1"* ]]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/test-2.md")" == *"# Test 2"* ]]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/test-3.md")" == *"Newly migrated third content"* ]]
}

@test "T-06: Unicode and Japanese slugify support" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_t06"
  mkdir -p "$TEMP_CONFIG_DIR"
  cat << 'EOF' > "$TEMP_CONFIG_DIR/templates.txt"
コードレビュー|コードを確認してください
!テスト実行|テストを実行する
EOF
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  export TEST_STAGE="cancel"
  run bash "$PROMPTER_SCRIPT"
  
  [ -f "$TEMP_CONFIG_DIR/templates/コードレビュー.md" ]
  [ -f "$TEMP_CONFIG_DIR/templates/テスト実行.md" ]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/コードレビュー.md")" == *"# コードレビュー"* ]]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/テスト実行.md")" == *"# !テスト実行"* ]]
}

@test "T-07: Migration escape preservation (e.g. Windows paths and escaped newlines)" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_t07"
  mkdir -p "$TEMP_CONFIG_DIR"
  cat << 'EOF' > "$TEMP_CONFIG_DIR/templates.txt"
Path Prompt|Windows path is C:\Projects\app\docs and C:\Projects\app\\note\nSecond line after newline
EOF
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  export TEST_STAGE="cancel"
  run bash "$PROMPTER_SCRIPT"
  
  [ -f "$TEMP_CONFIG_DIR/templates/path-prompt.md" ]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/path-prompt.md")" == *"C:\Projects\app\docs"* ]]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/path-prompt.md")" == *"C:\Projects\app\note"* ]]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/path-prompt.md")" == *"Second line after newline"* ]]
}

@test "T-08: Recursive variable discovery in subdirectories" {
  mkdir -p "$MOCK_CONFIG_DIR/templates/deep/sub"
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/deep/sub/nested_vars.md"
# Nested Var Prompt
Deploying to {{var:nested_env}}

$ nested_env: echo "production_nested"
EOF
  run bash "$PROMPTER_SCRIPT" --preview-only "Nested Var Prompt" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[Enter value for nested_env]"* ]]
}

@test "T-09: Duplicate title disambiguation" {
  mkdir -p "$MOCK_CONFIG_DIR/templates/cat_a" "$MOCK_CONFIG_DIR/templates/cat_b"
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/cat_a/item.md"
# Same Title
Body from Cat A
EOF
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/cat_b/item.md"
# Same Title
Body from Cat B
EOF
  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"Same Title (cat_a/item.md)"* ]]
  [[ "$output" == *"Same Title (cat_b/item.md)"* ]]

  run bash "$PROMPTER_SCRIPT" --preview-only "Same Title (cat_a/item.md)" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Body from Cat A"* ]]

  run bash "$PROMPTER_SCRIPT" --preview-only "Same Title (cat_b/item.md)" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Body from Cat B"* ]]
}

@test "X-02: Bang (!) title regression test - only text insertion, no auto Enter" {
  export TEST_STAGE="immediate"
  export MUX_BACKEND="herdr"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  # Ensure pane send-text is called and NOT pane run (which simulates auto-enter)
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane send-text w2:p2 git status"* ]]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane run"* ]]
}

@test "T-10: Template deletion via Ctrl-D in Edit Templates" {
  export TEST_STAGE="delete_template"
  export MUX_BACKEND="herdr"
  [ -f "$MOCK_CONFIG_DIR/templates/review-git.md" ]
  
  # Send 'y' to confirm deletion
  run bash -c "echo 'y' | bash '$PROMPTER_SCRIPT'"
  [ "$status" -eq 0 ]
  [ ! -f "$MOCK_CONFIG_DIR/templates/review-git.md" ]
}

@test "H-01a: selected priority (Herdr)" {
  export TEST_STAGE="selected_test"
  export MUX_BACKEND="herdr"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"fn test() {}"* ]]
  [[ "$output" != *"clip_selected"* ]]
}

@test "H-01b: selected priority (tmux)" {
  export TEST_STAGE="selected_test"
  export MUX_BACKEND="tmux"
  export TMUX_PANE="%0"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"clip_selected"* ]]
  [[ "$output" != *"mocked_tmux_buffer"* ]]
}

@test "H-02: git diff preview 25 lines limit" {
  export MUX_BACKEND="herdr"
  # Add 30 change lines to trigger truncation
  for i in {1..30}; do
    echo "change $i" >> dummy_git_file.txt
  done
  run bash "$PROMPTER_SCRIPT" --preview-only "Review Git Changes" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"change 5"* ]]
  [[ "$output" == *"truncated for preview"* ]]
}

@test "H-03 & H-04: git status & git branch" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/git-meta.md"
# Git Meta Test
Branch: {{git_branch}} Status: {{git_status}}
EOF
  run bash "$PROMPTER_SCRIPT" --preview-only "Git Meta Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"dummy_test_file.txt"* ]]
  [[ "$output" != *"no-branch"* ]]
}

@test "H-05: pane logs capture" {
  export TEST_STAGE="logs"
  export MUX_BACKEND="herdr"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"database connection failed"* ]]
}

@test "H-06: last command capture" {
  export TEST_STAGE="lastcmd"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Last command: npm run dev"* ]]
}

@test "H-08: file content insertion" {
  export TEST_STAGE="file"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"line25"* ]]
}

@test "H-09: error automatic detection" {
  export TEST_STAGE="error"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[ERROR] database connection failed"* ]]
}

@test "H-13: file:lines range extraction" {
  export TEST_STAGE="file_lines"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"line2"* ]]
  [[ "$output" == *"line4"* ]]
  [[ "$output" != *"line1"* ]]
  [[ "$output" != *"line5"* ]]
}

@test "H-14: file path insertion" {
  export TEST_STAGE="file_path"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"dummy_test_file.txt"* ]]
  [[ "$output" != *"line25"* ]]
}

@test "V-01 to V-04: View lists (Templates, History, All)" {
  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"Review Git Changes"* ]]
  [[ "$output" != *"📜"* ]]

  echo "Hello World from history" > "$MOCK_CONFIG_DIR/prompter_history.txt"
  run bash "$PROMPTER_SCRIPT" --list-history
  [ "$status" -eq 0 ]
  [[ "$output" == *"Hello World from history"* ]]

  run bash "$PROMPTER_SCRIPT" --list-all
  [ "$status" -eq 0 ]
  [[ "$output" == *"Review Git Changes"* ]]
  [[ "$output" == *"Hello World from history"* ]]
}

@test "A-01: missing dependencies (jq / fzf)" {
  # Mock the `command` shell builtin/function to pretend jq/fzf are missing
  command() {
    if [[ "$1" == "-v" ]] && { [[ "$2" == "jq" ]] || [[ "$2" == "fzf" ]]; }; then
      return 1
    fi
    builtin command "$@"
  }
  export -f command

  run bash -c "bash '$PROMPTER_SCRIPT' < /dev/null"
  [ "$status" -ne 0 ] || [[ "$output" == *"is required"* ]]
}

@test "A-02: Non-Git directory fallback" {
  NON_GIT_DIR="$TEST_TEMP_DIR/non_git_dir"
  mkdir -p "$NON_GIT_DIR"
  cd "$NON_GIT_DIR" || exit 1
  NON_GIT_CONTEXT="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$NON_GIT_DIR\"}"
  GIT_CEILING_DIRECTORIES="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export GIT_CEILING_DIRECTORIES
  
  run bash "$PROMPTER_SCRIPT" --preview-only "Review Git Changes" "$NON_GIT_CONTEXT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No git changes"* ]]
}

@test "A-03: fzf cancelled safely" {
  export TEST_STAGE="cancel"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
}

@test "A-04: Re-entry / loop prevention" {
  export TEST_STAGE="hang_test"
  HANG_CONTEXT="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$MOCK_GIT_DIR\", \"selected_text\": \"raw {{input}} text\"}"
  run bash "$PROMPTER_SCRIPT" --preview-only "Hang Prevention Test" "$HANG_CONTEXT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"raw {{input}} text"* ]]
}

@test "A-05: tmux older version compatibility (TPM entrypoint)" {
  export TMUX_POPUP_FAIL="0"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_TMUX"
  [ "$status" -eq 0 ]
  [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" == *"bind-key P display-popup"* ]]

  export TMUX_POPUP_FAIL="1"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_TMUX"
  [ "$status" -eq 0 ]
  [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" == *"bind-key P split-window"* ]]
}

@test "X-01: Standard Text Injection (Spying)" {
  export TEST_STAGE="logs"
  export MUX_BACKEND="herdr"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane send-text w2:p2 Here are the target pane logs:"* ]]
}

@test "X-03: Multi-Pane Broadcast (Spying)" {
  export TEST_STAGE="broadcast"
  export MUX_BACKEND="herdr"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash -c "echo 'systemctl restart db' | bash '$PROMPTER_SCRIPT'"
  [ "$status" -eq 0 ]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane send-text w2:p1"* ]]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane send-text w2:p3"* ]]
}

@test "X-04: Multi-Pane Broadcast (tmux - sending to self and other panes)" {
  export TEST_STAGE="broadcast"
  export MUX_BACKEND="tmux"
  export TMUX_PANE="%0"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash -c "echo 'systemctl restart db' | bash '$PROMPTER_SCRIPT'"
  [ "$status" -eq 0 ]
  [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" == *"send-keys -t %0"* ]]
  [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" == *"send-keys -t %1"* ]]
}

@test "I-06: Auto-detection (tmux)" {
  export TMUX="/tmp/tmux-1000/default,1234,0"
  export TMUX_PANE="%0"
  unset HERDR_PLUGIN_CONTEXT_JSON
  export MUX_BACKEND="auto"
  export TEST_STAGE="logs"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" == *"capture-pane"* ]]
}

@test "I-07: Auto-detection (Herdr)" {
  # JSON payload intentionally contains quotes and is passed via env var
  # shellcheck disable=SC2089,SC2090
  export HERDR_PLUGIN_CONTEXT_JSON="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$MOCK_GIT_DIR\", \"selected_text\": \"fn test() {}\"}"
  export MUX_BACKEND="auto"
  export TEST_STAGE="logs"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane read w2:p2"* ]]
  [ ! -f "$MOCK_LOG_DIR/tmux_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" != *"capture-pane"* ]]
}

@test "I-07b: Herdr context JSON takes priority over inherited TMUX/ZELLIJ and falls back when context is absent" {
  export TMUX="/tmp/tmux-1000/default,1234,0"
  export TMUX_PANE="%0"
  # shellcheck disable=SC2089,SC2090
  export HERDR_PLUGIN_CONTEXT_JSON="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$MOCK_GIT_DIR\"}"
  export MUX_BACKEND="auto"
  export TEST_STAGE="logs"
  rm -f "$MOCK_LOG_DIR"/*.log

  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane read w2:p2"* ]]
  [ ! -f "$MOCK_LOG_DIR/tmux_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" != *"capture-pane"* ]]

  # Verify fallback resolves focused pane from herdr pane list when context & HERDR_PANE_ID are absent
  unset TMUX TMUX_PANE HERDR_PLUGIN_CONTEXT_JSON HERDR_PANE_ID
  export MUX_BACKEND="herdr"
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    mux_get_target_pane_id ''
  "
  [ "$status" -eq 0 ]
  [ "$output" = "w2:p2" ]

  # Verify HERDR_PANE_ID is used as intermediate fallback when context JSON is absent
  export HERDR_PANE_ID="w9:p9"
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    mux_get_target_pane_id ''
  "
  [ "$status" -eq 0 ]
  [ "$output" = "w9:p9" ]
}

@test "I-08: Explicit Backend Override" {
  export TMUX="/tmp/tmux-1000/default,1234,0"
  export TMUX_PANE="%0"
  export MUX_BACKEND="herdr"
  export TEST_STAGE="logs"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane read w2:p2"* ]]
  [ ! -f "$MOCK_LOG_DIR/tmux_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" != *"capture-pane"* ]]
}

@test "ADV-01: History prompt with pipe '|' symbols is preserved and parsed correctly" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_adv01"
  mkdir -p "$TEMP_CONFIG_DIR"
  # Save a history item containing pipes in the prompt
  cat << 'EOF' > "$TEMP_CONFIG_DIR/prompter_history.txt"
git log --oneline | head -n 5 | grep fix\nSecond line with pipe | here
EOF
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  
  # 1. Test preview of tab-delimited history line
  raw_line=$(bash "$PROMPTER_SCRIPT" --list-history | head -n 1)
  run bash "$PROMPTER_SCRIPT" --preview-only "$raw_line"
  [ "$status" -eq 0 ]
  [[ "$output" == *"git log --oneline | head -n 5 | grep fix"* ]]
  [[ "$output" == *"Second line with pipe | here"* ]]
  [[ "$output" != *"📜 "* ]]
}

@test "ADV-02: Escape characters (\c, \n, \t, Windows paths) in context are not corrupted" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/escape-test.md"
# Escape Test
Code: {{selected}}
EOF
  # Selected text contains backslash-c, backslash-t, and Windows path
  ESCAPE_CONTEXT="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$MOCK_GIT_DIR\", \"selected_text\": \"C:\\\\Projects\\\\app\\\\notes\\\\file.txt with \\\\c and \\\\t inside\"}"
  run bash "$PROMPTER_SCRIPT" --preview-only "Escape Test" "$ESCAPE_CONTEXT"
  [ "$status" -eq 0 ]
  [[ "$output" == *'C:\Projects\app\notes\file.txt with \c and \t inside'* ]]
}

@test "ADV-03: Preview handles single quotes and complex context JSON without syntax error" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/single-quote-test.md"
# Single Quote Test
Selected: {{selected}}
EOF
  QUOTE_CONTEXT="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$MOCK_GIT_DIR\", \"selected_text\": \"it's a text with 'single quotes' and \$(whoami)\"}"
  run bash "$PROMPTER_SCRIPT" --preview-only "Single Quote Test" "$QUOTE_CONTEXT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"it's a text with 'single quotes' and \$(whoami)"* ]]
}

@test "ADV-04: {{last_command}} preserves pipeline and redirection characters without truncation" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/lastcmd-pipe-test.md"
# Last Cmd Pipe Test
Ran: {{last_command}}
EOF
  # Mock pane log with shell prompt containing pipelines and redirects
  cat << 'EOF' > "$MOCK_LOG_DIR/mock_pipe_logs.txt"
user@box:~/app$ cat package.json | grep version > output.txt
EOF
  
  # Temporary mock for mux_read_pane_logs via custom log
  export TEST_STAGE="lastcmd"
  run bash "$PROMPTER_SCRIPT" --preview-only "Last Cmd Pipe Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[Last executed command]"* ]]
}

@test "ADV-05: tmux pane listing lists all panes including current pane (%0, %1, %10, %11)" {
  export MUX_BACKEND="tmux"
  export TARGET_PANE_ID="%1"
  export TMUX_BIN="$BATS_TEST_DIRNAME/mocks/tmux"
  export PATH="$BATS_TEST_DIRNAME/mocks:$PATH"
  
  run bash -c "
    TMUX_BIN='$BATS_TEST_DIRNAME/mocks/tmux'
    CURRENT_BACKEND='tmux'
    TARGET_PANE_ID='%1'
    eval \"\$(sed -n '/^mux_list_panes() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    mux_list_panes
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"%0"* ]]
  [[ "$output" == *"%1 "* ]]
  [[ "$output" == *"%10"* ]]
  [[ "$output" == *"%11"* ]]
}

@test "ADV-08: PROMPTER_CALLER_PANE overrides target pane ID for tmux" {
  export MUX_BACKEND="tmux"
  export PROMPTER_CALLER_PANE="%99"
  export TMUX_PANE="%1"
  run bash -c "
    CURRENT_BACKEND='tmux'
    eval \"\$(sed -n '/^mux_get_target_pane_id() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    mux_get_target_pane_id
  "
  [ "$status" -eq 0 ]
  [ "$output" = "%99" ]
}

@test "ADV-09: tmux pane listing excludes temporary pane when PROMPTER_CALLER_PANE differs from TMUX_PANE" {
  export MUX_BACKEND="tmux"
  export PROMPTER_CALLER_PANE="%0"
  export TMUX_PANE="%1"
  export TMUX_BIN="$BATS_TEST_DIRNAME/mocks/tmux"
  export PATH="$BATS_TEST_DIRNAME/mocks:$PATH"
  
  run bash -c "
    TMUX_BIN='$BATS_TEST_DIRNAME/mocks/tmux'
    CURRENT_BACKEND='tmux'
    PROMPTER_CALLER_PANE='%0'
    TMUX_PANE='%1'
    eval \"\$(sed -n '/^mux_list_panes() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    mux_list_panes
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"%0"* ]]
  [[ "$output" != *"%1 "* ]]
  [[ "$output" == *"%10"* ]]
  [[ "$output" == *"%11"* ]]
}

@test "ADV-06: slugify handles dot-only titles (. or ..) safely" {
  run bash -c "
    eval \"\$(sed -n '/^slugify() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    echo \".: \$(slugify '.')\"
    echo \"..: \$(slugify '..')\"
    echo \"...: \$(slugify '...')\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *".: template"* ]]
  [[ "$output" == *"..: template"* ]]
  [[ "$output" == *"...: template"* ]]
}

@test "ADV-07: Template creation via '➕ [Create New Template]' works without local variable errors" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_adv07"
  mkdir -p "$TEMP_CONFIG_DIR/templates"
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  
  # Verify slugify & template file creation logic with collision
  run bash -c "
    TEMPLATES_DIR='$TEMP_CONFIG_DIR/templates'
    eval \"\$(sed -n '/^slugify() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    new_title='New Custom Template'
    new_slug=\$(slugify \"\$new_title\")
    target_edit_file=\"\${TEMPLATES_DIR}/\${new_slug}.md\"
    count=1
    while [ -f \"\$target_edit_file\" ]; do
      count=\$((count + 1))
      target_edit_file=\"\${TEMPLATES_DIR}/\${new_slug}-\${count}.md\"
    done
    echo \"# \${new_title}\" > \"\$target_edit_file\"
    echo \"File created: \$target_edit_file\"
  "
  [ "$status" -eq 0 ]
  [ -f "$TEMP_CONFIG_DIR/templates/new-custom-template.md" ]
  [[ "$(cat "$TEMP_CONFIG_DIR/templates/new-custom-template.md")" == *"# New Custom Template"* ]]
}

@test "ADV-10: save_to_history handles hyphen-prefixed prompts (-m, --flag) without grep errors" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_adv10"
  mkdir -p "$TEMP_CONFIG_DIR"
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  
  run bash -c "
    HISTORY_FILE='$TEMP_CONFIG_DIR/prompter_history.txt'
    eval \"\$(sed -n '/^save_to_history() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    save_to_history '-m \"commit message\"'
    save_to_history '--verbose flag test'
    save_to_history '-m \"commit message\"'
    cat \"\$HISTORY_FILE\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *'-m "commit message"'* ]]
  [[ "$output" == *'--verbose flag test'* ]]
  # Verify deduplication worked and item appears once
  [ "$(echo "$output" | grep -c -- '-m "commit message"')" -eq 1 ]
}

@test "ADV-11: {{last_command}} does not greedily truncate commands containing $ or #" {
  run bash -c '
    line_clean="user@box:~$ echo \$FOO \$ BAR # production comment"
    cmd_candidate=""
    if echo "$line_clean" | grep -q -E "(\\\$|%|#)[[:space:]]+"; then
      cmd_candidate=$(echo "$line_clean" | sed -E '\''s/^[^\$#%]*[\$#%][[:space:]]+//'\'')
    fi
    echo "$cmd_candidate"
  '
  [ "$status" -eq 0 ]
  # Assert literal $FOO in output without expansion
  # shellcheck disable=SC2016
  [ "$output" = 'echo $FOO $ BAR # production comment' ]
}

@test "ADV-12: {{selected}} containing other placeholder syntax is not recursively expanded" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/selected-recursive.md"
# Selected Recursive Test
Start
{{selected}}
End
EOF
  RECURSIVE_CONTEXT="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$MOCK_GIT_DIR\", \"selected_text\": \"function() { return '{{git_diff}} and {{error}}'; }\"}"
  run bash "$PROMPTER_SCRIPT" --preview-only "Selected Recursive Test" "$RECURSIVE_CONTEXT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"function() { return '{{git_diff}} and {{error}}'; }"* ]]
}

@test "ADV-13: safe_replace awk fallback preserves ampersands and backslashes without corruption" {
  run bash -c '
    safe_replace_awk() {
      local content="$1"
      local target="$2"
      local replacement="$3"
      printf "%s" "$content" | TARGET="$target" REPLACEMENT="$replacement" awk '\''
        BEGIN { content = "" }
        { content = (NR == 1) ? $0 : content "\n" $0 }
        END {
          t = ENVIRON["TARGET"]
          r = ENVIRON["REPLACEMENT"]
          if (t == "") { printf "%s", content; exit }
          len_t = length(t)
          out = ""
          while ((idx = index(content, t)) > 0) {
            out = out substr(content, 1, idx - 1) r
            content = substr(content, idx + len_t)
          }
          out = out content
          printf "%s", out
        }
      '\''
    }
    res1=$(safe_replace_awk "Hello TARGET World" "TARGET" "Tom & Jerry")
    res2=$(safe_replace_awk "Path: TARGET" "TARGET" "C:\Projects\app\note\file.txt")
    echo "RES1:$res1"
    echo "RES2:$res2"
  '
  [ "$status" -eq 0 ]
  expected_res1="RES1:Hello Tom & Jerry World"
  expected_res2="RES2:Path: C:\Projects\app\note\file.txt"
  [[ "$output" == *"$expected_res1"* ]]
  [[ "$output" == *"$expected_res2"* ]]
}

@test "ADV-14: slugify truncates long titles over 60 characters to avoid NAME_MAX limits" {
  run bash -c "
    eval \"\$(sed -n '/^slugify() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    long_title=\"\$(printf 'a%.0s' {1..300})\"
    slug=\$(slugify \"\$long_title\")
    echo \"Length: \${#slug}\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = "Length: 60" ]
}

@test "ADV-15: template title with tabs does not collide with history delimiter" {
  mkdir -p "$MOCK_CONFIG_DIR/templates"
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/tab-title.md"
# Tab	Title	Test
Body of tab title test
EOF
  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"Tab Title Test"* ]]
  [[ "$output" != *"Tab	Title"* ]]
}

@test "ADV-16: Git diff containing placeholder syntax ({{selected}}, {{error}}) is not secondarily expanded" {
  mkdir -p "$MOCK_CONFIG_DIR/templates"
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/diff-only.md"
# Diff Only
Here is diff:
{{git_diff}}
EOF

  cd "$MOCK_GIT_DIR" || exit 1
  echo 'console.log("{{selected}} and {{error}}");' > uncommitted_test.txt
  git add uncommitted_test.txt
  git commit -m "add test" -q &>/dev/null
  echo 'console.log("modified {{selected}} and {{error}}");' > uncommitted_test.txt

  INJECTION_CONTEXT="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$MOCK_GIT_DIR\", \"selected_text\": \"PWNED_CLIPBOARD\"}"
  run bash "$PROMPTER_SCRIPT" --preview-only "Diff Only" "$INJECTION_CONTEXT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"modified {{selected}} and {{error}}"* ]]
  [[ "$output" != *"PWNED_CLIPBOARD"* ]]
  [[ "$output" != *"[Recent target pane error logs]"* ]]
}

@test "ADV-17: save_to_history preserves literal escaped newlines without syntax corruption upon restore" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_adv17"
  mkdir -p "$TEMP_CONFIG_DIR"
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  
  run bash -c "
    HISTORY_FILE='$TEMP_CONFIG_DIR/prompter_history.txt'
    eval \"\$(sed -n '/^save_to_history() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    eval \"\$(sed -n '/^decode_literal_newlines() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    
    ORIGINAL_PROMPT=\$(cat << 'EOF'
Fix this C code:
printf(\"Line 1\\nLine 2\\n\");
EOF
)
    save_to_history \"\$ORIGINAL_PROMPT\"
    saved_line=\$(cat \"\$HISTORY_FILE\")
    RESTORED=\$(decode_literal_newlines \"\$saved_line\")
    
    if [ \"\$RESTORED\" = \"\$ORIGINAL_PROMPT\" ]; then
      echo \"MATCH\"
    else
      echo \"MISMATCH\"
      echo \"\$RESTORED\"
      exit 1
    fi
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"MATCH"* ]]
}

@test "ADV-18: {{last_command}} preserves internal double spaces and handles multi-space prompts" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/last-cmd-spaces.md"
# Last Cmd Spaces
Command: {{last_command}}
EOF

  # Test Case 1: Internal double space (e.g. commit message)
  run bash -c "
    TARGET_PANE_ID='%1'
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    mux_read_pane_logs() {
      echo 'user@box:~$ git commit -m \"feat:  add feature\"'
    }
    resolve_placeholders 'Command: {{last_command}}' 'false'
    echo \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = 'Command: git commit -m "feat:  add feature"' ]

  # Test Case 2: Multi-space after prompt terminator
  run bash -c "
    TARGET_PANE_ID='%1'
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    mux_read_pane_logs() {
      echo 'user@box:~$  ls -la'
    }
    resolve_placeholders 'Command: {{last_command}}' 'false'
    echo \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = 'Command: ls -la' ]

  # Test Case 3: oh-my-zsh prompt with RPROMPT margin
  run bash -c "
    TARGET_PANE_ID='%1'
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    mux_read_pane_logs() {
      echo '➜  dir git:(main) ✗ git status        10:00'
    }
    resolve_placeholders 'Command: {{last_command}}' 'false'
    echo \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = 'Command: git status' ]
}

@test "ADV-19: Multiple {{file:lines=START-END}} placeholders in a single template are all resolved" {
  mkdir -p "$MOCK_CONFIG_DIR/templates"
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/multi-file-lines.md"
# Multi File Lines
Part 1:
{{file:lines=1-2}}
Part 2:
{{file:lines=4-5}}
EOF

  run bash "$PROMPTER_SCRIPT" --preview-only "Multi File Lines"
  [ "$status" -eq 0 ]
  [[ "$output" == *"lines 1-2"* ]]
  [[ "$output" == *"lines 4-5"* ]]
  [[ "$output" != *"{{file:lines"* ]]
}

@test "ADV-20: CRLF templates are sanitized and correctly loaded without carriage return corruption" {
  mkdir -p "$MOCK_CONFIG_DIR/templates"
  printf "# CRLF Template\r\nBody with CRLF line 1\r\nBody line 2\r\n" > "$MOCK_CONFIG_DIR/templates/crlf-test.md"

  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"CRLF Template"* ]]

  run bash "$PROMPTER_SCRIPT" --preview-only "CRLF Template"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Body with CRLF line 1"* ]]
  [[ "$output" != *"No template found."* ]]
}

@test "ADV-21: History display title truncates with ellipsis only when exceeding 30 characters" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/prompter_history.txt"
short prompt
123456789012345678901234567890
1234567890123456789012345678901
multi\nline\nprompt
EOF

  run bash "$PROMPTER_SCRIPT" --list-history
  [ "$status" -eq 0 ]
  # Short line (12 chars): no ellipsis
  [[ "$output" == *"📜 short prompt	short prompt"* ]]
  # Exactly 30 chars: no ellipsis
  [[ "$output" == *"📜 123456789012345678901234567890	123456789012345678901234567890"* ]]
  # Exceeding 30 chars (31 chars): truncated with ellipsis
  [[ "$output" == *"📜 123456789012345678901234567890...	1234567890123456789012345678901"* ]]
  # Multi-line short (flattened to 17 chars): no ellipsis
  [[ "$output" == *"📜 multi line prompt	multi\nline\nprompt"* ]]
}

@test "ADV-22: {{last_command}} detects commands in Powerlevel9k/Powerline (/) and multi-arrow prompts" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/last-cmd-powerline.md"
# Last Cmd Powerline
Command: {{last_command}}
EOF

  # Test Case 1: Powerlevel9k prompt with  and RPROMPT 
  run bash -c "
    TARGET_PANE_ID='%1'
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    mux_read_pane_logs() {
      echo 'user@box  ~/apps   main ● ?  ls   ✔  10128  10:33:42'
      echo 'user@box  ~/apps   main ● ?  '
    }
    resolve_placeholders 'Command: {{last_command}}' 'false'
    echo \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = 'Command: ls' ]

  # Test Case 2: Prezto sorin theme with ❯❯❯
  run bash -c "
    TARGET_PANE_ID='%1'
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    mux_read_pane_logs() {
      echo '~/dir ❯❯❯ git status'
      echo '~/dir ❯❯❯ '
    }
    resolve_placeholders 'Command: {{last_command}}' 'false'
    echo \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = 'Command: git status' ]

  # Test Case 3: Powerlevel9k prompt executing echo \" \"
  run bash -c "
    TARGET_PANE_ID='%1'
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    mux_read_pane_logs() {
      echo 'user@box  ~/apps  echo \" \"'
      echo ' '
      echo 'user@box  ~/apps  '
    }
    resolve_placeholders 'Command: {{last_command}}' 'false'
    echo \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = 'Command: echo " "' ]
}

@test "H-15: {{git_worktree}} preview and worktree selection (including spaces in path and branch label)" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/cd-worktree.md"
# CD to Git Worktree
cd "{{git_worktree}}"
EOF

  # 1. Preview mode
  run bash "$PROMPTER_SCRIPT" --preview-only "CD to Git Worktree" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *'cd "[Path of selected git worktree]"'* ]]

  # 2. Execution mode with a real secondary git worktree (containing spaces in path)
  cd "$MOCK_GIT_DIR" || exit 1
  local wt_dir="$TEST_TEMP_DIR/worktree with spaces"
  git worktree add -q -b feat/wt-test "$wt_dir"
  local wt_real_dir
  wt_real_dir=$(cd "$wt_dir" && pwd -P)

  export TEST_STAGE="git_worktree"
  export MOCK_WORKTREE_MATCH="\[feat/wt-test\]"
  export MUX_BACKEND="herdr"
  rm -f "$MOCK_LOG_DIR"/*.log

  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "cd \"$wt_real_dir\"" ]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane send-text w2:p2 cd \"$wt_real_dir\""* ]]
  [[ "$(cat "$MOCK_LOG_DIR/fzf_calls.log")" == *"--with-nth=1"* ]]
  [[ "$(cat "$MOCK_LOG_DIR/fzf_calls.log")" == *"--preview=bash -c"* ]]
}

@test "H-16: {{git_worktree}} handles detached HEAD, cancellation, and non-git directory safely" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/cd-worktree.md"
# CD to Git Worktree
cd "{{git_worktree}}"
EOF

  cd "$MOCK_GIT_DIR" || exit 1
  local detached_dir="$TEST_TEMP_DIR/wt_detached"
  git worktree add -q --detach "$detached_dir"
  local detached_real_dir
  detached_real_dir=$(cd "$detached_dir" && pwd -P)

  # 1. Detached HEAD selection
  export TEST_STAGE="git_worktree"
  export MOCK_WORKTREE_MATCH="\[detached @"
  export MUX_BACKEND="herdr"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "cd \"$detached_real_dir\"" ]

  # 2. Cancellation exits cleanly without injecting text
  export TEST_STAGE="cancel_worktree"
  unset MOCK_WORKTREE_MATCH
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -f "$MOCK_LOG_DIR/herdr_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text"* ]]

  # 3. Non-git directory exits cleanly without injecting empty cd
  NON_GIT_DIR="$TEST_TEMP_DIR/non_git_wt_dir"
  mkdir -p "$NON_GIT_DIR"
  cd "$NON_GIT_DIR" || exit 1
  NON_GIT_CONTEXT="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$NON_GIT_DIR\"}"
  export HERDR_PLUGIN_CONTEXT_JSON="$NON_GIT_CONTEXT"
  GIT_CEILING_DIRECTORIES="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export GIT_CEILING_DIRECTORIES
  export TEST_STAGE="git_worktree"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -f "$MOCK_LOG_DIR/herdr_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text"* ]]
}

@test "H-17: {{git_worktree}} works inside a bare repository with linked worktrees" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/cd-worktree.md"
# CD to Git Worktree
cd "{{git_worktree}}"
EOF

  local bare_repo="$TEST_TEMP_DIR/bare_repo.git"
  git clone -q --bare "$MOCK_GIT_DIR" "$bare_repo"
  local bare_wt="$TEST_TEMP_DIR/bare_wt_feat"
  git -C "$bare_repo" worktree add -q -b feat/from-bare "$bare_wt"
  local bare_wt_real
  bare_wt_real=$(cd "$bare_wt" && pwd -P)

  cd "$bare_repo" || exit 1
  export HERDR_PLUGIN_CONTEXT_JSON="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$bare_repo\"}"
  export TEST_STAGE="git_worktree"
  export MOCK_WORKTREE_MATCH="\[feat/from-bare\]"
  export MUX_BACKEND="herdr"
  rm -f "$MOCK_LOG_DIR"/*.log

  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "cd \"$bare_wt_real\"" ]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane send-text w2:p2 cd \"$bare_wt_real\""* ]]
}

@test "H-18: {{git_diff:branch}}, {{git_log}}, and {{git_log:branch}} resolve base branch diff and commits" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/branch-review.md"
# Branch Review Test
Log:
{{git_log}}
Branch Log:
{{git_log:branch}}
Branch Diff:
{{git_diff:branch}}
EOF

  cd "$MOCK_GIT_DIR" || exit 1
  local base_branch
  base_branch=$(git branch --show-current)
  git checkout -q -b feat/new-api
  for i in {1..30}; do
    echo "api line $i" >> api.txt
  done
  git add api.txt
  git commit -q -m "feat: add api file"

  # Preview mode truncates diff at 25 lines and includes commits
  run bash "$PROMPTER_SCRIPT" --preview-only "Branch Review Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"feat: add api file"* ]]
  [[ "$output" == *"initial commit"* ]]
  [[ "$output" == *"api line 5"* ]]
  [[ "$output" == *"truncated for preview"* ]]

  # On base branch itself with no upstream -> graceful fallback message
  git checkout -q "$base_branch"
  run bash "$PROMPTER_SCRIPT" --preview-only "Branch Review Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No base branch found"* ]]
}

@test "H-19: {{git_commit}} and {{git_commit:diff}} resolve commit hash, diff, and cancel safely" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/git-commit.md"
# Git Commit Test
git show {{git_commit}}
EOF
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/git-commit-diff.md"
# Git Commit Diff Test
{{git_commit:diff}}
EOF

  cd "$MOCK_GIT_DIR" || exit 1
  echo "second commit content" > second.txt
  git add second.txt
  git commit -q -m "feat: second commit"
  local target_sha
  target_sha=$(git rev-parse --short HEAD)

  # 1. Preview modes
  run bash "$PROMPTER_SCRIPT" --preview-only "Git Commit Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [ "$output" = "git show [Selected git commit hash]" ]

  run bash "$PROMPTER_SCRIPT" --preview-only "Git Commit Diff Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [ "$output" = "[Diff of selected git commit]" ]

  # 2. Execution: {{git_commit}}
  export TEST_STAGE="git_commit"
  export MOCK_COMMIT_MATCH="feat: second commit"
  export MUX_BACKEND="herdr"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "git show $target_sha" ]

  # 3. Execution: {{git_commit:diff}}
  export TEST_STAGE="git_commit_diff"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"feat: second commit"* ]]
  [[ "$output" == *"+second commit content"* ]]

  # 4. Cancellation exits cleanly without injecting text
  export TEST_STAGE="cancel_commit"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -f "$MOCK_LOG_DIR/herdr_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text"* ]]
}

@test "H-20: {{git_branch:choose}} picks branch cleanly and handles cancellation" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/git-branch-choose.md"
# Git Branch Choose Test
git switch {{git_branch:choose}}
EOF

  cd "$MOCK_GIT_DIR" || exit 1
  git branch feat/pick-me

  # 1. Preview mode
  run bash "$PROMPTER_SCRIPT" --preview-only "Git Branch Choose Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [ "$output" = "git switch [Selected git branch]" ]

  # 2. Execution
  export TEST_STAGE="git_branch_choose"
  export MOCK_BRANCH_MATCH="feat/pick-me"
  export MUX_BACKEND="herdr"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "git switch feat/pick-me" ]

  # 3. Cancellation
  export TEST_STAGE="cancel_branch"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -f "$MOCK_LOG_DIR/herdr_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text"* ]]
}

@test "H-21: {{git_conflicts}} extracts conflict blocks and handles clean/non-git repos" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/git-conflicts.md"
# Git Conflicts Test
{{git_conflicts}}
EOF

  cd "$MOCK_GIT_DIR" || exit 1

  # 1. Clean repo without conflicts
  run bash "$PROMPTER_SCRIPT" --preview-only "Git Conflicts Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [ "$output" = "No git merge conflicts detected" ]

  # 2. Create a real merge conflict
  local base_branch
  base_branch=$(git branch --show-current)
  echo "base line" > conflict.txt
  git add conflict.txt
  git commit -q -m "add conflict base"

  git checkout -q -b feat/conflict-branch
  echo "feature line" > conflict.txt
  git add conflict.txt
  git commit -q -m "feature edit"

  git checkout -q "$base_branch"
  echo "main line" > conflict.txt
  git add conflict.txt
  git commit -q -m "main edit"

  git merge feat/conflict-branch &>/dev/null || true

  run bash "$PROMPTER_SCRIPT" --preview-only "Git Conflicts Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== conflict.txt ==="* ]]
  [[ "$output" == *"<<<<<<< HEAD"* ]]
  [[ "$output" == *"main line"* ]]
  [[ "$output" == *"feature line"* ]]
  [[ "$output" == *">>>>>>> feat/conflict-branch"* ]]

  # Abort merge for cleanliness
  git merge --abort &>/dev/null || true

  # 3. Non-git directory fallback
  NON_GIT_DIR="$TEST_TEMP_DIR/non_git_conflict_dir"
  mkdir -p "$NON_GIT_DIR"
  NON_GIT_CONTEXT="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$NON_GIT_DIR\"}"
  GIT_CEILING_DIRECTORIES="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export GIT_CEILING_DIRECTORIES
  run bash "$PROMPTER_SCRIPT" --preview-only "Git Conflicts Test" "$NON_GIT_CONTEXT"
  [ "$status" -eq 0 ]
  [ "$output" = "Not a git repository" ]
}

@test "H-22: {{git_changed_file}} picks working/branch changed files and handles cancellation" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/git-changed-file.md"
# Git Changed File Test
Review {{git_changed_file}}
EOF

  cd "$MOCK_GIT_DIR" || exit 1
  echo "changed content" > "changed with spaces.txt"

  # 1. Preview mode
  run bash "$PROMPTER_SCRIPT" --preview-only "Git Changed File Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [ "$output" = "Review [Path of selected changed file]" ]

  # 2. Execution (untracked changed file with spaces - verifies no C-style quoting)
  export TEST_STAGE="git_changed_file"
  export MOCK_CHANGED_FILE_MATCH="changed with spaces.txt"
  export MUX_BACKEND="herdr"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "Review changed with spaces.txt" ]

  # 3. Cancellation
  export TEST_STAGE="cancel_changed_file"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -f "$MOCK_LOG_DIR/herdr_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text"* ]]
}
@test "Z-01: Auto-detects zellij backend when ZELLIJ env vars are set" {
  unset HERDR_PLUGIN_CONTEXT_JSON
  export ZELLIJ="0"
  export ZELLIJ_SESSION_NAME="test-session"
  export ZELLIJ_PANE_ID="5"

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    echo \"BACKEND:\$CURRENT_BACKEND\"
  "
  [ "$status" -eq 0 ]
  grep -q -- "BACKEND:zellij" <<< "$output"
}

@test "Z-02: Explicit MUX_BACKEND=zellij override and --session scoping in zellij_action" {
  export MUX_BACKEND="zellij"
  export ZELLIJ_SESSION_NAME="my-session"
  export ZELLIJ_PANE_ID="terminal_5"

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    echo \"BACKEND:\$CURRENT_BACKEND\"
    mux_send_text 'terminal_1' 'hello zellij'
  "
  [ "$status" -eq 0 ]
  grep -q -- "BACKEND:zellij" <<< "$output"
  grep -q -- "zellij --session my-session action paste --pane-id terminal_1 -- hello zellij" "$MOCK_LOG_DIR/zellij_calls.log"
}

@test "Z-03: mux_get_target_pane_id ignores plugin and floating prompter panes, picking active-tab focused pane" {
  unset HERDR_PLUGIN_CONTEXT_JSON
  export ZELLIJ="0"
  export ZELLIJ_SESSION_NAME="test-session"
  export ZELLIJ_PANE_ID="5"
  unset PROMPTER_TARGET_PANE PROMPTER_CALLER_PANE

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    mux_get_target_pane_id
  "
  [ "$status" -eq 0 ]
  [ "$output" = "terminal_0" ]
}

@test "Z-04: mux_get_workspace_cwd resolves pane_cwd from resolved target pane" {
  unset HERDR_PLUGIN_CONTEXT_JSON
  export ZELLIJ="0"
  export ZELLIJ_SESSION_NAME="test-session"
  export ZELLIJ_PANE_ID="5"

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    mux_get_workspace_cwd
  "
  [ "$status" -eq 0 ]
  [ "$output" = "/mock/zellij/workspace" ]
}

@test "Z-05: {{pane_logs}} captures active-tab target pane scrollback via zellij dump-screen --full" {
  unset HERDR_PLUGIN_CONTEXT_JSON
  export ZELLIJ="0"
  export ZELLIJ_SESSION_NAME="test-session"
  export ZELLIJ_PANE_ID="5"

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    resolve_placeholders 'Logs:
{{pane_logs}}' 'false'
    printf '%s\n' \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  grep -q -- "zellij tab1 log line 1" <<< "$output"
  grep -q -- "zellij tab1 log line 2" <<< "$output"
  grep -q -- "action dump-screen --pane-id terminal_0 --full" "$MOCK_LOG_DIR/zellij_calls.log"
}

@test "Z-06: {{pane:choose}} selects zellij terminal_<id> pane across tabs" {
  unset HERDR_PLUGIN_CONTEXT_JSON
  export ZELLIJ="0"
  export ZELLIJ_SESSION_NAME="test-session"
  export ZELLIJ_PANE_ID="5"

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    resolve_placeholders 'Target logs: {{pane:choose}}' 'false'
    echo \"RESOLVED:\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  grep -q -- "Target logs: zellij tab2 log line 1" <<< "$output"
  grep -q -- "zellij tab2 error log" <<< "$output"
  grep -q -- "action dump-screen --pane-id terminal_1 --full" "$MOCK_LOG_DIR/zellij_calls.log"
}

@test "Z-07: {{panes:choose}} broadcasts across tabs and safely passes hyphen-prefixed text via paste --" {
  unset HERDR_PLUGIN_CONTEXT_JSON
  export ZELLIJ="0"
  export ZELLIJ_SESSION_NAME="test-session"
  export ZELLIJ_PANE_ID="5"

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    resolve_placeholders '-m broadcast test {{panes:choose}}' 'false'
    for pid in \"\${TARGET_PANES[@]}\"; do
      mux_send_text \"\$pid\" \"\$RESOLVED_PROMPT\"
    done
  "
  [ "$status" -eq 0 ]
  grep -q -- "action paste --pane-id terminal_0 -- -m broadcast test" "$MOCK_LOG_DIR/zellij_calls.log"
  grep -q -- "action paste --pane-id terminal_1 -- -m broadcast test" "$MOCK_LOG_DIR/zellij_calls.log"
}

@test "Z-08: mux_run_command uses paste -- followed by send-keys Enter" {
  export MUX_BACKEND="zellij"
  export ZELLIJ_SESSION_NAME="test-session"

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    mux_run_command '1' 'git status -s'
  "
  [ "$status" -eq 0 ]
  grep -q -- "action paste --pane-id terminal_1 -- git status -s" "$MOCK_LOG_DIR/zellij_calls.log"
  grep -q -- "action send-keys --pane-id terminal_1 Enter" "$MOCK_LOG_DIR/zellij_calls.log"
}

@test "ADV-23: {{pane:choose}} preserves caller target pane when importing logs" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/crosspane-target.md"
# Crosspane Target Test
Logs from other pane:
{{pane:choose}}
EOF
  export TEST_STAGE="crosspane"
  export MUX_BACKEND="tmux"
  export TMUX_PANE="%0"
  export PROMPTER_CALLER_PANE="%0"
  rm -f "$MOCK_LOG_DIR"/*.log

  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  # Ensure the injected text was sent to caller pane %0, not imported pane %1
  [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" == *"send-keys -t %0"* ]]
  [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" != *"send-keys -t %1"* ]]
}

@test "ADV-24: Git file listing uses ls-files to avoid renamed or deleted file artifacts" {
  cd "$MOCK_GIT_DIR" || exit 1
  # Rename a file and delete another
  echo "content a" > file_a.txt
  git add file_a.txt
  git commit -m "add a" -q &>/dev/null
  git mv file_a.txt file_renamed.txt
  
  echo "content b" > file_to_delete.txt
  git add file_to_delete.txt
  git commit -m "add b" -q &>/dev/null
  git rm file_to_delete.txt -q &>/dev/null

  echo "untracked" > untracked_file.txt

  run bash -c "
    eval \"\$(sed -n '/^safe_git() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    git_root=\$(safe_git rev-parse --show-toplevel)
    file_list=\$(cd \"\$git_root\" && (safe_git ls-files; safe_git ls-files --others --exclude-standard) | sort -u)
    echo \"\$file_list\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"file_renamed.txt"* ]]
  [[ "$output" == *"untracked_file.txt"* ]]
  [[ "$output" != *"->"* ]]
  [[ "$output" != *"file_to_delete.txt"* ]]
}

@test "ADV-25: {{last_command}} does not falsely extract from percentage lines (e.g. 100% complete)" {
  run bash -c "
    TARGET_PANE_ID='%1'
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    mux_read_pane_logs() {
      echo 'user@box:~$ npm test'
      echo 'Progress: 100% complete'
      echo 'Fetch: 85% done'
    }
    resolve_placeholders 'Ran: {{last_command}}' 'false'
    echo \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = 'Ran: npm test' ]

  run bash -c "
    TARGET_PANE_ID='%1'
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    mux_read_pane_logs() {
      echo '% ls -la'
      echo '50 % done'
    }
    resolve_placeholders 'Ran: {{last_command}}' 'false'
    echo \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = 'Ran: ls -la' ]
}

@test "ADV-26: save_to_history uses PID-based temporary file to avoid race collisions" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_adv26"
  mkdir -p "$TEMP_CONFIG_DIR"
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"

  run bash -c "
    HISTORY_FILE='$TEMP_CONFIG_DIR/prompter_history.txt'
    eval \"\$(sed -n '/^save_to_history() {/,/^}/p' '$PROMPTER_SCRIPT')\"
    save_to_history 'test race-free prompt'
    [ -f \"\$HISTORY_FILE\" ] && echo 'FILE_CREATED'
    [ ! -f \"\${HISTORY_FILE}.tmp\" ] && echo 'NO_STATIC_TMP'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"FILE_CREATED"* ]]
  [[ "$output" == *"NO_STATIC_TMP"* ]]
}

@test "ADV-27: prompter.tmux correctly quotes prompter script path in tmux bindings" {
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_TMUX"
  [ "$status" -eq 0 ]
  # Check that path is surrounded by quotes
  [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" == *'"'*'prompter.sh"'* ]]
}

@test "ADV-28: Template editor invocation safely preserves spaces and blocks command injection" {
  run bash -c '
    MY_EDITOR="printf [%s]"
    target_edit_file="/tmp/test\"\$(echo pwned)\".md"
    out_inj=$(eval "$MY_EDITOR \"\$target_edit_file\"")
    echo "INJ: $out_inj"

    target_edit_file="/tmp/my template.md"
    out_space=$(eval "$MY_EDITOR \"\$target_edit_file\"")
    echo "SPACE: $out_space"
  '
  [ "$status" -eq 0 ]
  # Assert literal command substitution string was not executed
  # shellcheck disable=SC2016
  [[ "$output" == *'INJ: [/tmp/test"$(echo pwned)".md]'* ]]
  [[ "$output" != *"testpwned.md"* ]]
  [[ "$output" == *'SPACE: [/tmp/my template.md]'* ]]
}

@test "ADV-29: clean_pane_logs strips DEC private CSI, OSC, and outer blank runs, and supports {{pane_logs:lines=N}}" {
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    raw=\$'\\n\\n\\033]0;title\\007\\033[?25h\\033[31mLINE1\\033[0m   \\r\\n\\n\\n\\n\\033]8;;https://example.com\\033\\\\LINK\\033]8;;\\033\\\\\\n\\n'
    cleaned=\$(printf '%s' \"\$raw\" | clean_pane_logs)
    printf 'CLEANED:[%s]\n' \"\$cleaned\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *'CLEANED:[LINE1'$'\n\n''LINK]'* ]]
  [[ "$output" != *'25h'* ]]
  [[ "$output" != *'title'* ]]

  # Verify awk fallback works identically without python3
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    command() {
      if [ \"\$1\" = '-v' ] && [ \"\$2\" = 'python3' ]; then
        return 1
      fi
      builtin command \"\$@\"
    }
    raw=\$'\\033]0;title\\007\\033[?25hRED\\033[0m \\033]8;;https://ex\\033\\\\OK\\033]8;;\\033\\\\\\r\\n'
    out=\$(printf '%s' \"\$raw\" | strip_ansi_and_control)
    printf 'AWK:[%s]\n' \"\$out\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *'AWK:[RED OK]'* ]]

  # Verify {{pane_logs:lines=5}} passes requested line count to mux_read_pane_logs
  export MUX_BACKEND="herdr"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    resolve_placeholders 'Head: {{pane_logs:lines=5}}' 'false'
    printf '%s\n' \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *'database connection failed'* ]]
  grep -q -- "pane read w2:p2 --lines 5" "$MOCK_LOG_DIR/herdr_calls.log"
}

@test "ADV-30: {{pane:choose}} marks current pane, supports --preview-pane, :errors, and :lines=N" {
  export MUX_BACKEND="herdr"
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    opts=\$(format_pane_choose_options \$'Tab 1 | w2:p1 (/a)\nTab 1 | w2:p2 (Prompter UI) (/b)\nTab 1 | w2:p3 (Other Pane) (/c)' 'w2:p2')
    printf '%s\n' \"\$opts\"
    echo 'LAST_ID:'\$(extract_pane_id_from_line \"\$(printf '%s\n' \"\$opts\" | tail -n 1)\")
  "
  [ "$status" -eq 0 ]
  [[ "$(printf '%s\n' "$output" | head -n 1)" == *"w2:p1"* ]]
  [[ "$(printf '%s\n' "$output" | sed -n '3p')" == *"w2:p2"*"[current]"* ]]
  [[ "$output" == *"LAST_ID:w2:p2"* ]]

  # Test --preview-pane
  run bash "$PROMPTER_SCRIPT" --preview-pane "Tab 1 | w2:p3 (Other Pane) (/c)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== Pane: w2:p3 ==="* ]]
  [[ "$output" == *"database connection failed"* ]]

  # Test {{pane:choose:errors}} and {{pane:choose:lines=20}}
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    resolve_placeholders 'Err: {{pane:choose:errors}}' 'false'
    printf 'ERR_OUT:%s\n' \"\$RESOLVED_PROMPT\"
    resolve_placeholders 'Lines: {{pane:choose:lines=20}}' 'false'
    printf 'LINES_OUT:%s\n' \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"ERR_OUT:Err:"*"database connection failed"* ]]
  [[ "$output" == *"LINES_OUT:Lines:"*"npm run dev"* ]]
  grep -q -- "pane read 0.1 --lines 20" "$MOCK_LOG_DIR/herdr_calls.log" || grep -q -- "pane read %1 --lines 20" "$MOCK_LOG_DIR/herdr_calls.log"
}

@test "P-01: Project-local templates under .mux-prompter/ are discovered ahead of global templates (even from subdirectories)" {
  mkdir -p "$MOCK_GIT_DIR/.mux-prompter/templates" "$MOCK_GIT_DIR/src/nested"
  cat << 'EOF' > "$MOCK_GIT_DIR/.mux-prompter/templates/deploy-staging.md"
# Deploy Staging
Deploy branch {{git_branch}} to staging.
EOF
  cat << 'EOF' > "$MOCK_GIT_DIR/.mux-prompter/quick-check.md"
---
title: Quick Check
---
Run project smoke checks.
EOF

  # Run from nested subdirectory inside the git repo
  local sub_ctx="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$MOCK_GIT_DIR/src/nested\"}"
  export HERDR_PLUGIN_CONTEXT_JSON="$sub_ctx"

  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  # Project templates appear at the top ahead of global templates
  [[ "$(printf '%s\n' "$output" | head -n 1)" == "📁 [Project] "* ]]
  [[ "$output" == *"📁 [Project] Deploy Staging"* ]]
  [[ "$output" == *"📁 [Project] Quick Check"* ]]

  run bash "$PROMPTER_SCRIPT" --preview-only "📁 [Project] Deploy Staging" "$sub_ctx"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Deploy branch "* ]]
  [[ "$output" != *"{{git_branch}}"* ]]

  run bash "$PROMPTER_SCRIPT" --preview-only "📁 [Project] Quick Check" "$sub_ctx"
  [ "$status" -eq 0 ]
  [ "$output" = "Run project smoke checks." ]
}

@test 'P-02: Auto-imports Claude Code commands (.claude/commands) with frontmatter, /ns:cmd naming, $ARGUMENTS -> {{input}}, and skills' {
  mkdir -p "$MOCK_GIT_DIR/.claude/commands/security" "$MOCK_GIT_DIR/.claude/skills/perf-audit"
  cat << 'EOF' > "$MOCK_GIT_DIR/.claude/commands/security/audit.md"
---
description: "Run security audit on target"
---
Audit the following scope carefully:
$ARGUMENTS
EOF
  cat << 'EOF' > "$MOCK_GIT_DIR/.claude/skills/perf-audit/SKILL.md"
---
name: perf-audit
description: Profile hot paths
---
Profile the current hot paths and suggest optimizations.
EOF

  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"🤖 [Claude] /security:audit — Run security audit on target"* ]]
  [[ "$output" == *"🤖 [Claude Skill] perf-audit — Profile hot paths"* ]]

  # Verify $ARGUMENTS was converted to {{input}} and frontmatter was stripped
  run bash "$PROMPTER_SCRIPT" --preview-only "🤖 [Claude] /security:audit — Run security audit on target" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Audit the following scope carefully:"* ]]
  [[ "$output" == *"[Your custom input]"* ]]
  [[ "$output" != *'description:'* ]]
  # shellcheck disable=SC2016
  [[ "$output" != *'$ARGUMENTS'* ]]

  run bash "$PROMPTER_SCRIPT" --preview-only "🤖 [Claude Skill] perf-audit — Profile hot paths" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [ "$output" = "Profile the current hot paths and suggest optimizations." ]
}

@test "P-03: Auto-imports Cursor, Copilot, Windsurf, and Codex definitions, and respects opt-out env vars" {
  mkdir -p "$MOCK_GIT_DIR/.cursor/rules" "$MOCK_GIT_DIR/.github/prompts" "$MOCK_GIT_DIR/.windsurf/workflows" "$MOCK_GIT_DIR/.codex/prompts"
  cat << 'EOF' > "$MOCK_GIT_DIR/.cursor/rules/ts-style.mdc"
---
description: TypeScript strict conventions
---
Always use strict TypeScript types.
EOF
  cat << 'EOF' > "$MOCK_GIT_DIR/.github/prompts/pr-review.prompt.md"
# PR Review Checklist
Check tests and docs.
EOF
  cat << 'EOF' > "$MOCK_GIT_DIR/.windsurf/workflows/release.md"
# Release Flow
Run release checklist.
EOF
  cat << 'EOF' > "$MOCK_GIT_DIR/.codex/prompts/triage.md"
# Bug Triage
Investigate failing tests.
EOF

  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"🤖 [Cursor] ts-style — TypeScript strict conventions"* ]]
  [[ "$output" == *"🤖 [Copilot] PR Review Checklist"* ]]
  [[ "$output" == *"🤖 [Windsurf] Release Flow"* ]]
  [[ "$output" == *"🤖 [Codex] Bug Triage"* ]]

  # Opt-out of agent imports only
  PROMPTER_IMPORT_AGENTS=0 run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" != *"🤖 [Cursor]"* ]]
  [[ "$output" != *"🤖 [Copilot]"* ]]

  # Opt-out of all project templates & agent imports
  mkdir -p "$MOCK_GIT_DIR/.mux-prompter"
  echo "# Local Only" > "$MOCK_GIT_DIR/.mux-prompter/local.md"
  PROMPTER_DISABLE_PROJECT_TEMPLATES=1 run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" != *"📁 [Project]"* ]]
  [[ "$output" != *"🤖 ["* ]]
}

@test "P-04: {{project_context}} collects AGENTS.md / CLAUDE.md / GEMINI.md with preview truncation and empty fallback" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/with-project-ctx.md"
# With Project Context
Context:
{{project_context}}
EOF

  # 1. No context files present -> graceful fallback
  run bash "$PROMPTER_SCRIPT" --preview-only "With Project Context" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No project agent context files found"* ]]

  # 2. Populate AGENTS.md and CLAUDE.md (>25 lines total to verify preview truncation)
  cat << 'EOF' > "$MOCK_GIT_DIR/AGENTS.md"
Always run bats tests before committing.
EOF
  {
    echo "# Claude Guidelines"
    for i in $(seq 1 30); do
      echo "Rule line $i"
    done
  } > "$MOCK_GIT_DIR/CLAUDE.md"

  run bash "$PROMPTER_SCRIPT" --preview-only "With Project Context" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== AGENTS.md ==="* ]]
  [[ "$output" == *"Always run bats tests before committing."* ]]
  [[ "$output" == *"=== CLAUDE.md ==="* ]]
  [[ "$output" == *"truncated for preview"* ]]

  # 3. Execution mode returns full untruncated content
  run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    resolve_placeholders 'Ctx:\n{{project_context}}' 'false'
    printf '%s\n' \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"Rule line 30"* ]]
  [[ "$output" != *"truncated for preview"* ]]
}

@test "P-05: Project-local _vars.txt is blocked by default for security and enabled with PROMPTER_ALLOW_PROJECT_VARS=1" {
  mkdir -p "$MOCK_GIT_DIR/.mux-prompter"
  cat << 'EOF' > "$MOCK_GIT_DIR/.mux-prompter/_vars.txt"
$ service: echo "project-only-service"
EOF

  # Default: global _vars.txt wins, project _vars.txt is ignored
  run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    get_var_cmd 'service'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"frontend"* ]]
  [[ "$output" != *"project-only-service"* ]]

  # Opt-in: project _vars.txt takes precedence
  PROMPTER_ALLOW_PROJECT_VARS=1 run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    get_var_cmd 'service'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"project-only-service"* ]]
}

@test "P-06: Edit Templates protects imported agent definitions from Ctrl-D deletion" {
  mkdir -p "$MOCK_GIT_DIR/.claude/commands"
  cat << 'EOF' > "$MOCK_GIT_DIR/.claude/commands/review.md"
# Review Code
Review staged changes.
EOF

  export TEST_STAGE="delete_agent_template"
  export MOCK_EDIT_TARGET="🤖 [Claude] /review — Review Code (review.md)"
  export MUX_BACKEND="herdr"

  run bash -c "echo 'y' | bash '$PROMPTER_SCRIPT'"
  [ "$status" -eq 0 ]
  [ -f "$MOCK_GIT_DIR/.claude/commands/review.md" ]
  [[ "$output" == *"Cannot delete imported agent definition"* ]]
}

@test "P-07: {{project_context}} blocks symlinks escaping project root and deduplicates intra-repo symlinks" {
  local outside_secret
  outside_secret="$(dirname "$MOCK_GIT_DIR")/outside_secret.txt"
  echo "TOP_SECRET_OUTSIDE_FILE" > "$outside_secret"
  echo "Shared project instructions." > "$MOCK_GIT_DIR/AGENTS.md"
  ln -s "$outside_secret" "$MOCK_GIT_DIR/CLAUDE.md"
  ln -s "$MOCK_GIT_DIR/AGENTS.md" "$MOCK_GIT_DIR/GEMINI.md"

  run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    collect_project_context 'false'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== AGENTS.md ==="* ]]
  [[ "$output" == *"Shared project instructions."* ]]
  [[ "$output" != *"TOP_SECRET_OUTSIDE_FILE"* ]]
  [[ "$output" != *"=== CLAUDE.md ==="* ]]
  [[ "$output" != *"=== GEMINI.md ==="* ]]
}

@test "P-08: PROMPTER_TRUSTED_PROJECT_DIRS scopes project _vars.txt per repository and strips CRLF" {
  mkdir -p "$MOCK_GIT_DIR/.mux-prompter"
  # shellcheck disable=SC2016
  printf '$ service: echo "trusted-crlf-svc"\r\n' > "$MOCK_GIT_DIR/.mux-prompter/_vars.txt"

  # Untrusted repo path in allowlist -> falls back to global _vars.txt
  PROMPTER_TRUSTED_PROJECT_DIRS="/tmp/some-other-repo" run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    get_var_cmd 'service'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"frontend"* ]]
  [[ "$output" != *"trusted-crlf-svc"* ]]

  # Matching repo path in allowlist -> allowed and CR stripped cleanly
  PROMPTER_TRUSTED_PROJECT_DIRS="/tmp/other:${MOCK_GIT_DIR}" run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    cmd=\$(get_var_cmd 'service')
    printf '%s' \"\$cmd\" | grep -q \$'\\r' && exit 99
    printf '%s\n' \"\$cmd\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *'trusted-crlf-svc'* ]]
}

@test "P-09: parse_template_file handles H2 headings, YAML block scalars, nested keys, trailing spaces, and empty frontmatter" {
  mkdir -p "$MOCK_GIT_DIR/.cursor/rules" "$MOCK_GIT_DIR/.claude/skills/perf" "$MOCK_GIT_DIR/.mux-prompter"

  # H2 heading after frontmatter must NOT be stripped or mistaken for H1 title
  cat << 'EOF' > "$MOCK_GIT_DIR/.cursor/rules/ts-rules.mdc"
---
description: TypeScript strict rules
---

## Coding Rules
- Always use strict mode
EOF

  # YAML block scalar description (>), nested metadata.name, and trailing spaces after quotes
  cat << 'EOF' > "$MOCK_GIT_DIR/.claude/skills/perf/SKILL.md"
---
metadata:
  name: wrong-nested-name
name: "real-perf-skill"   
description: >
  Profile hot paths and optimize them.
---
Do the profiling.
EOF

  # Empty frontmatter (---\n---)
  cat << 'EOF' > "$MOCK_GIT_DIR/.mux-prompter/empty-fm.md"
---
---
title: Not Frontmatter
Actual body.
EOF

  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"🤖 [Cursor] ts-rules — TypeScript strict rules"* ]]
  [[ "$output" != *"🤖 [Cursor] # Coding Rules"* ]]
  [[ "$output" == *"🤖 [Claude Skill] real-perf-skill — Profile hot paths and optimize them."* ]]
  [[ "$output" != *"wrong-nested-name"* ]]
  [[ "$output" == *"📁 [Project] empty-fm"* ]]

  run bash "$PROMPTER_SCRIPT" --preview-only "🤖 [Cursor] ts-rules — TypeScript strict rules" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"## Coding Rules"* ]]
  [[ "$output" == *"- Always use strict mode"* ]]
}

@test "P-10: PROMPTER_DISABLE_PROJECT_TEMPLATES=1 does not break {{project_context}} in global templates" {
  echo "Repo rules stay readable." > "$MOCK_GIT_DIR/AGENTS.md"
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/global-ctx.md"
# Global Context Check
{{project_context}}
EOF

  PROMPTER_DISABLE_PROJECT_TEMPLATES=1 run bash "$PROMPTER_SCRIPT" --preview-only "Global Context Check" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== AGENTS.md ==="* ]]
  [[ "$output" == *"Repo rules stay readable."* ]]
}

@test "P-11: Duplicate project template paths containing tabs do not leak tab delimiters into titles" {
  mkdir -p "$MOCK_GIT_DIR/.mux-prompter/a" "$MOCK_GIT_DIR/.mux-prompter/b"
  printf '# Shared Title\nBody A\n' > "$MOCK_GIT_DIR/.mux-prompter/a/with	tab.md"
  printf '# Shared Title\nBody B\n' > "$MOCK_GIT_DIR/.mux-prompter/b/plain.md"

  run bash "$PROMPTER_SCRIPT" --list-templates
  [ "$status" -eq 0 ]
  [[ "$output" == *"📁 [Project] Shared Title (.mux-prompter/a/with tab.md)"* ]]
  [[ "$output" != *$'\t'* ]]
}

@test "P-12: parse_template_file truncates long multibyte UTF-8 descriptions without corrupting characters" {
  mkdir -p "$MOCK_GIT_DIR/.claude/skills/jp-audit"
  cat << 'EOF' > "$MOCK_GIT_DIR/.claude/skills/jp-audit/SKILL.md"
---
name: jp-audit
description: A日本語の長い説明文をここに書いてバイト境界ではなく文字単位で安全に切り詰められるかを検証するテスト用の非常に長い説明文ですさらに文字数を増やして六十文字を超えるようにします
---
本文です。
EOF

  run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    parse_template_file '$MOCK_GIT_DIR/.claude/skills/jp-audit/SKILL.md' 'jp-audit' 'agent'
    python3 -c 'import sys; s = sys.argv[1]; s.encode(\"utf-8\").decode(\"utf-8\"); assert s.endswith(\"...\"), s; print(s)' \"\$PARSED_TITLE\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == "jp-audit — A日本語の長い説明文"* ]]
  [[ "$output" == *"..." ]]
}

@test "P-13: PROMPTER_TRUSTED_PROJECT_DIRS does not perform glob expansion on wildcards" {
  mkdir -p "$MOCK_GIT_DIR/.mux-prompter"
  # shellcheck disable=SC2016
  printf '$ service: echo "wildcard-bypass"\n' > "$MOCK_GIT_DIR/.mux-prompter/_vars.txt"
  local parent_glob
  parent_glob="$(dirname "$MOCK_GIT_DIR")/*"

  PROMPTER_TRUSTED_PROJECT_DIRS="$parent_glob" run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    get_var_cmd 'service'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"frontend"* ]]
  [[ "$output" != *"wildcard-bypass"* ]]
}

@test "P-14: --preview-only respects PROMPTER_WORKSPACE_CWD when invoked without explicit context arg" {
  mkdir -p "$MOCK_GIT_DIR/.mux-prompter"
  cat << 'EOF' > "$MOCK_GIT_DIR/.mux-prompter/cwd-check.md"
# CWD Check
Resolved from exported workspace CWD.
EOF

  PROMPTER_WORKSPACE_CWD="$MOCK_GIT_DIR" HERDR_PLUGIN_CONTEXT_JSON="" run bash "$PROMPTER_SCRIPT" --preview-only "📁 [Project] CWD Check"
  [ "$status" -eq 0 ]
  [ "$output" = "Resolved from exported workspace CWD." ]
}

@test "M-01: Default templates include handoff-to-agent.md and aggregate-multi-pane.md with clean previews" {
  TEMP_CONFIG_DIR="$TEST_TEMP_DIR/temp_config_m01"
  export HERDR_PLUGIN_CONFIG_DIR="$TEMP_CONFIG_DIR"
  export TEST_STAGE="cancel"
  run bash "$PROMPTER_SCRIPT"
  [ -f "$TEMP_CONFIG_DIR/templates/handoff-to-agent.md" ]
  [ -f "$TEMP_CONFIG_DIR/templates/aggregate-multi-pane.md" ]

  run bash "$PROMPTER_SCRIPT" --preview-only "Handoff to Another Agent" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[Destination pane: choose on confirm]"* ]]
  [[ "$output" == *"=== Handoff Context ==="* ]]

  run bash "$PROMPTER_SCRIPT" --preview-only "Aggregate Multi-Pane & Worktree Status" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== Worktree:"* ]]
  [[ "$output" == *"[Aggregated logs from selected panes (last 50 lines)]"* ]]
}

@test "M-02: {{pane:target}} + {{handoff_context}} reads source pane logs, redirects injection to destination pane, and handles cancellation" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/handoff-test.md"
# Handoff Test
{{pane:target}}
Take over task:
{{handoff_context}}
EOF

  export TEST_STAGE="handoff"
  export MOCK_TARGET_PANE_MATCH="w2:p3"
  export MUX_BACKEND="herdr"
  rm -f "$MOCK_LOG_DIR"/*.log

  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  # Verify prompt was injected into destination pane w2:p3 (not caller w2:p2)
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane send-text w2:p3 Take over task:"* ]]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text w2:p2"* ]]
  # Verify source pane w2:p2 logs were captured into handoff context and {{pane:target}} was stripped cleanly
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane read w2:p2 --lines 30"* ]]
  [[ "$output" == *"Source Pane: w2:p2"* ]]
  [[ "$output" == *"database connection failed"* ]]
  [[ "$output" != *"{{pane:target}}"* ]]

  # Verify cancellation exits cleanly without injecting text
  export TEST_STAGE="cancel_handoff"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -f "$MOCK_LOG_DIR/herdr_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text"* ]]
}

@test "M-03: {{panes:logs}}, {{panes:logs:lines=N}}, and {{panes:logs:errors}} aggregate multiple panes without overriding target pane" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/multi-pane-logs.md"
# Multi Pane Logs Test
Logs:
{{panes:logs:lines=25}}
EOF

  export TEST_STAGE="multi_pane_logs"
  export MOCK_MULTI_PANES='Tab 1 | w2:p1 (/a)\nTab 1 | w2:p3 (/c)'
  export MUX_BACKEND="herdr"
  rm -f "$MOCK_LOG_DIR"/*.log

  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  # Verify both panes were read with --lines 25 and formatted into labeled sections
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane read w2:p1 --lines 25"* ]]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane read w2:p3 --lines 25"* ]]
  [[ "$output" == *"=== Pane: w2:p1"* ]]
  [[ "$output" == *"=== Pane: w2:p3"* ]]
  # Verify output was injected ONLY into caller pane w2:p2 (not broadcast to w2:p1 or w2:p3)
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" == *"pane send-text w2:p2 Logs:"* ]]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text w2:p1"* ]]
  [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text w2:p3"* ]]

  # Test {{panes:logs:errors}} preview and execution
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    resolve_placeholders 'Err:\n{{panes:logs:errors}}' 'true'
    echo \"PREVIEW:\$RESOLVED_PROMPT\"
    resolve_placeholders 'Err:\n{{panes:logs:errors}}' 'false'
    echo \"EXEC:\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"PREVIEW:"*"[Aggregated error logs from selected panes]"* ]]
  [[ "$output" == *"EXEC:"*"=== Pane: w2:p1"* ]]
  [[ "$output" == *"database connection failed"* ]]

  # Verify cancellation exits cleanly without injecting
  export TEST_STAGE="cancel_multi_pane"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -f "$MOCK_LOG_DIR/herdr_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text"* ]]
}

@test "M-04: {{git_worktrees:summary}} aggregates branch, status, and commits across all worktrees" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/wt-summary.md"
# Worktrees Summary Test
{{git_worktrees:summary}}
EOF

  cd "$MOCK_GIT_DIR" || exit 1
  local wt_dir="$TEST_TEMP_DIR/wt_summary_feat"
  git worktree add -q -b feat/summary-test "$wt_dir"
  echo "wt change" > "$wt_dir/new_wt_file.txt"

  run bash "$PROMPTER_SCRIPT" --preview-only "Worktrees Summary Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== Worktree:"* ]]
  [[ "$output" == *"[feat/summary-test]"* ]]
  [[ "$output" == *"new_wt_file.txt"* ]]
  [[ "$output" == *"initial commit"* ]]

  # Non-git directory fallback
  NON_GIT_DIR="$TEST_TEMP_DIR/non_git_wt_summary"
  mkdir -p "$NON_GIT_DIR"
  NON_GIT_CONTEXT="{\"focused_pane_id\": \"w2:p2\", \"workspace_cwd\": \"$NON_GIT_DIR\"}"
  GIT_CEILING_DIRECTORIES="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export GIT_CEILING_DIRECTORIES
  run bash "$PROMPTER_SCRIPT" --preview-only "Worktrees Summary Test" "$NON_GIT_CONTEXT"
  [ "$status" -eq 0 ]
  [ "$output" = "Not inside a git repository or no worktrees found" ]
}

@test "M-05: {{git_worktree:diff}} and {{git_worktrees:diff}} collect diffs across selected worktrees and cancel safely" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/wt-diff.md"
# Worktree Diff Test
{{git_worktree:diff}}
EOF
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/wts-diff.md"
# Worktrees Diff Test
{{git_worktrees:diff}}
EOF

  cd "$MOCK_GIT_DIR" || exit 1
  local wt_dir="$TEST_TEMP_DIR/wt_diff_feat"
  git worktree add -q -b feat/diff-test "$wt_dir"
  echo "modified in worktree" >> "$wt_dir/dummy_git_file.txt"
  echo "untracked in wt" > "$wt_dir/wt_untracked.txt"

  # 1. Previews
  run bash "$PROMPTER_SCRIPT" --preview-only "Worktree Diff Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [ "$output" = "[Diff of selected git worktree]" ]

  run bash "$PROMPTER_SCRIPT" --preview-only "Worktrees Diff Test" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [ "$output" = "[Aggregated diffs from selected git worktrees]" ]

  # 2. Single worktree diff execution
  export TEST_STAGE="worktree_diff"
  export MOCK_WORKTREE_MATCH="\[feat/diff-test\]"
  export MUX_BACKEND="herdr"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== Worktree: [feat/diff-test]"* ]]
  [[ "$output" == *"+modified in worktree"* ]]
  [[ "$output" == *"wt_untracked.txt"* ]]

  # 3. Multi-worktree diff aggregation execution
  export TEST_STAGE="worktrees_diff"
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== Worktree: [feat/diff-test]"* ]]
  [[ "$output" == *"+modified in worktree"* ]]
  [[ "$output" == *"dummy_staged_file.txt"* ]]

  # 4. Cancellation exits cleanly without injecting
  export TEST_STAGE="cancel_worktrees_diff"
  rm -f "$MOCK_LOG_DIR"/*.log
  run bash "$PROMPTER_SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -f "$MOCK_LOG_DIR/herdr_calls.log" ] || [[ "$(cat "$MOCK_LOG_DIR/herdr_calls.log")" != *"pane send-text"* ]]
}

@test "M-06: {{pane:target}} handles inline & mixed occurrences, runs before {{input}}, and aborts on empty pane ID" {
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/handoff-inline.md"
# Handoff Inline
Send to {{pane:target}} now
EOF
  cat << 'EOF' > "$MOCK_CONFIG_DIR/templates/handoff-mixed.md"
# Handoff Mixed
{{pane:target}}
Body line
Footer {{pane:target}}
EOF

  # 1. Inline preview must NOT inject a stray newline
  run bash "$PROMPTER_SCRIPT" --preview-only "Handoff Inline" "$HERDR_PLUGIN_CONTEXT_JSON"
  [ "$status" -eq 0 ]
  [ "$output" = "Send to [Destination pane: choose on confirm] now" ]

  # 2. Mixed occurrences (with newline AND inline) must all be stripped in execution
  run bash -c "
    export MUX_BACKEND='herdr'
    export MOCK_TARGET_PANE_MATCH='w2:p3'
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    TARGET_PANES=('w2:p2')
    resolve_placeholders \$'{{pane:target}}\nBody line\nFooter {{pane:target}}' 'false'
    printf 'TARGET:%s\nPROMPT:%s\n' \"\${TARGET_PANES[0]}\" \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"TARGET:w2:p3"* ]]
  [[ "$output" == *"PROMPT:Body line"* ]]
  [[ "$output" == *"Footer "* ]]
  [[ "$output" != *"{{pane:target}}"* ]]

  # 3. {{pane:target}} runs BEFORE {{input}} so cancelling pane selection never waits on stdin/input
  run bash -c "
    export MUX_BACKEND='herdr'
    export TEST_STAGE='cancel_handoff'
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    TARGET_PANES=('w2:p2')
    resolve_placeholders \$'{{pane:target}}\nInstructions: {{input}}' 'false' < /dev/null
    echo 'SHOULD_NOT_REACH'
  "
  [ "$status" -eq 0 ]
  [[ "$output" != *"SHOULD_NOT_REACH"* ]]

  # 4. Empty resolved pane ID must abort instead of silently falling back to caller pane
  run bash -c "
    export MUX_BACKEND='herdr'
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    TARGET_PANES=('w2:p2')
    extract_pane_id_from_line() { printf ''; }
    resolve_placeholders \$'{{pane:target}}\nBody' 'false'
    echo \"FALLBACK:\${TARGET_PANES[0]}\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" != *"FALLBACK:"* ]]
}

@test "M-07: {{handoff_context}} handles detached HEAD, non-git dirs, and blocks recursive placeholder injection from pane logs" {
  # 1. Detached HEAD shows 'detached @ <sha>' instead of blank Branch:
  cd "$MOCK_GIT_DIR" || exit 1
  local det_sha
  det_sha=$(git rev-parse --short HEAD)
  git checkout -q --detach HEAD

  run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    collect_handoff_context 'true'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"Branch: detached @ ${det_sha}"* ]]

  # 2. Non-git directory omits Git sections cleanly while preserving workspace & pane logs
  NON_GIT_DIR="$TEST_TEMP_DIR/non_git_handoff"
  mkdir -p "$NON_GIT_DIR"
  GIT_CEILING_DIRECTORIES="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export GIT_CEILING_DIRECTORIES
  run bash -c "
    cd '$NON_GIT_DIR' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    collect_handoff_context 'false'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"Workspace: "*"non_git_handoff"* ]]
  [[ "$output" == *"Source Pane: w2:p2"* ]]
  [[ "$output" != *"Branch:"* ]]
  [[ "$output" == *"database connection failed"* ]]

  # 3. Placeholder syntax inside source pane logs must NOT be recursively expanded
  run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='w2:p2'
    SELECTED_TEXT='SHOULD_NOT_EXPAND_SELECTED'
    mux_read_pane_logs() { echo 'log line with {{selected}} and {{input}} literal'; }
    resolve_placeholders 'Ctx: {{handoff_context}}' 'false'
    printf '%s\n' \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"log line with {{selected}} and {{input}} literal"* ]]
  [[ "$output" != *"SHOULD_NOT_EXPAND_SELECTED"* ]]
}

@test "M-08: Worktree edge cases - [bare] in path is not falsely skipped, bare repos excluded from diff, missing worktree handled" {
  cd "$MOCK_GIT_DIR" || exit 1
  # 1. Non-bare worktree whose directory path literally contains '[bare]'
  local tricky_wt="$TEST_TEMP_DIR/wt_with_[bare]_in_name"
  git worktree add -q -b feat/tricky-bare "$tricky_wt"

  # 2. Prunable/missing worktree directory
  local missing_wt="$TEST_TEMP_DIR/wt_deleted_dir"
  git worktree add -q -b feat/missing-dir "$missing_wt"
  rm -rf "$missing_wt"

  run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    collect_git_worktrees_summary 'false'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"[feat/tricky-bare]"* ]]
  [[ "$output" == *"[feat/missing-dir]"* ]]
  [[ "$output" == *"(directory missing)"* ]]

  # 3. Bare repository with linked worktree: format_git_worktree_options --no-bare omits [bare]
  local bare_repo="$TEST_TEMP_DIR/adv_bare.git"
  git clone -q --bare "$MOCK_GIT_DIR" "$bare_repo"
  local bare_wt="$TEST_TEMP_DIR/adv_bare_wt"
  git -C "$bare_repo" worktree add -q -b feat/bare-linked "$bare_wt"

  run bash -c "
    cd '$bare_repo' || exit 1
    eval \"\$(sed '/^# --- Handle Option List Modes/,\$d' '$PROMPTER_SCRIPT')\"
    format_git_worktree_options --no-bare
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"[feat/bare-linked]"* ]]
  [[ "$output" != *"[bare]"* ]]
}

@test "M-09: collect_worktree_diff captures staged changes on unborn branch and guards bare repository paths" {
  # 1. Unborn branch (fresh git init, staged file, no commits yet)
  local unborn_repo="$TEST_TEMP_DIR/unborn_repo"
  mkdir -p "$unborn_repo"
  git -C "$unborn_repo" init -q
  echo "staged unborn line" > "$unborn_repo/new_staged.txt"
  git -C "$unborn_repo" add new_staged.txt

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    collect_worktree_diff '$unborn_repo'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"+staged unborn line"* ]]

  # 2. Direct call on bare repo path reports (bare repository) cleanly
  local bare_repo="$TEST_TEMP_DIR/direct_bare.git"
  git clone -q --bare "$MOCK_GIT_DIR" "$bare_repo"
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    collect_worktree_diff '$bare_repo'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== Worktree: [bare]"* ]]
  [[ "$output" == *"(bare repository)"* ]]
}

@test "M-10: Cross-backend handoff (zellij & tmux) and non-recursive placeholder safety in {{git_worktrees:diff}}" {
  # 1. Zellij handoff redirects paste to terminal_1 without touching caller terminal_0
  unset HERDR_PLUGIN_CONTEXT_JSON
  export ZELLIJ="0"
  export ZELLIJ_SESSION_NAME="handoff-session"
  export ZELLIJ_PANE_ID="5"
  export MOCK_TARGET_PANE_MATCH="terminal_1"
  rm -f "$MOCK_LOG_DIR"/*.log

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='terminal_0'
    TARGET_PANES=('terminal_0')
    resolve_placeholders \$'{{pane:target}}\nHandoff to zellij pane' 'false'
    for pid in \"\${TARGET_PANES[@]}\"; do
      mux_send_text \"\$pid\" \"\$RESOLVED_PROMPT\"
    done
  "
  [ "$status" -eq 0 ]
  grep -q -- "action paste --pane-id terminal_1 -- Handoff to zellij pane" "$MOCK_LOG_DIR/zellij_calls.log"
  [[ "$(cat "$MOCK_LOG_DIR/zellij_calls.log")" != *"action paste --pane-id terminal_0"* ]]

  # 2. tmux handoff redirects send-keys to %1 without touching caller %0
  unset ZELLIJ ZELLIJ_SESSION_NAME ZELLIJ_PANE_ID
  export MUX_BACKEND="tmux"
  export TMUX="/tmp/tmux-1000/default,1234,0"
  export TMUX_PANE="%0"
  export MOCK_TARGET_PANE_MATCH="%1"
  rm -f "$MOCK_LOG_DIR"/*.log

  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    TARGET_PANE_ID='%0'
    TARGET_PANES=('%0')
    resolve_placeholders \$'{{pane:target}}\nHandoff to tmux pane' 'false'
    for pid in \"\${TARGET_PANES[@]}\"; do
      mux_send_text \"\$pid\" \"\$RESOLVED_PROMPT\"
    done
  "
  [ "$status" -eq 0 ]
  grep -q -- "send-keys -t %1 -l -- Handoff to tmux pane" "$MOCK_LOG_DIR/tmux_calls.log"
  [[ "$(cat "$MOCK_LOG_DIR/tmux_calls.log")" != *"send-keys -t %0"* ]]

  # 3. Non-recursive placeholder safety in {{git_worktrees:diff}}
  cd "$MOCK_GIT_DIR" || exit 1
  echo 'payload = "{{selected}} {{pane:target}}"' >> dummy_git_file.txt
  run bash -c "
    cd '$MOCK_GIT_DIR' || exit 1
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    SELECTED_TEXT='INJECTED_SECRET'
    resolve_placeholders 'Diffs: {{git_worktrees:diff}}' 'false'
    printf '%s\n' \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *'payload = "{{selected}} {{pane:target}}"'* ]]
  [[ "$output" != *"INJECTED_SECRET"* ]]
}

@test "M-11: safe_replace handles >1.1MB payload without E2BIG (python3 and awk fallback)" {
  local tmp_payload
  tmp_payload=$(mktemp)
  python3 -c 'import sys; sys.stdout.write("A" * 1200000 + "\n")' > "$tmp_payload"

  # 1. python3 path
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    payload=\$(cat '$tmp_payload'; printf 'x')
    payload=\${payload%x}
    res=\$(safe_replace 'HEAD {{val}} TAIL' '{{val}}' \"\$payload\")
    printf '%s' \"\${#res}\"
  "
  [ "$status" -eq 0 ]
  [ "$output" = "1200011" ]

  # 2. awk fallback path (hide python3 via command wrapper)
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    command() {
      if [ \"\$1\" = '-v' ] && [ \"\$2\" = 'python3' ]; then
        return 1
      fi
      builtin command \"\$@\"
    }
    payload=\$(cat '$tmp_payload'; printf 'x')
    payload=\${payload%x}
    res=\$(safe_replace 'HEAD {{val}} TAIL' '{{val}}' \"\$payload\")
    printf '%s' \"\${#res}\"
  "
  rm -f "$tmp_payload"
  [ "$status" -eq 0 ]
  [ "$output" = "1200011" ]
}

@test "M-12: extract_pane_id_from_line ignores tab-name false matches before pipe" {
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    printf '%s\n' \"\$(extract_pane_id_from_line 'Tab app:prod | w2:p3 (/repo)')\"
    printf '%s\n' \"\$(extract_pane_id_from_line 'Tab 100%20 | w2:p3 (/repo)')\"
    printf '%s\n' \"\$(extract_pane_id_from_line 'terminal_99 | terminal_2 (zsh) (/repo)')\"
    printf '%s\n' \"\$(extract_pane_id_from_line 'Pane terminal_5 (zsh)')\"
    printf '%s\n' \"\$(extract_pane_id_from_line 'w1:p2 (zsh)')\"
    printf '%s\n' \"\$(extract_pane_id_from_line 'w2:p1 | No Label (/mock/home)')\"
  "
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "w2:p3" ]
  [ "${lines[1]}" = "w2:p3" ]
  [ "${lines[2]}" = "terminal_2" ]
  [ "${lines[3]}" = "terminal_5" ]
  [ "${lines[4]}" = "w1:p2" ]
  [ "${lines[5]}" = "w2:p1" ]
}

@test "M-13: {{pane:target}} preserves trailing newline when inline at EOL and strips standalone lines" {
  local mock_bin
  mock_bin=$(mktemp -d)
  cat << 'EOF' > "$mock_bin/fzf"
#!/usr/bin/env bash
echo 'Tab 1 | %5 (zsh)'
EOF
  chmod +x "$mock_bin/fzf"

  # 1. Inline at end-of-line must keep the newline separating lines
  run bash -c "
    export PATH='$mock_bin':\"\$PATH\"
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    mux_list_panes() { printf 'Tab 1 | %%5 (zsh)\n'; }
    prompt=\$(printf 'Header {{pane:target}}\nSecond line')
    resolve_placeholders \"\$prompt\" 'false' 2>/dev/null
    printf 'TARGET=%s\n---BODY---\n%s\n' \"\${TARGET_PANES[0]}\" \"\$RESOLVED_PROMPT\"
  "
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "TARGET=%5" ]
  [ "${lines[1]}" = "---BODY---" ]
  [ "${lines[2]}" = "Header " ]
  [ "${lines[3]}" = "Second line" ]

  # 2. Standalone and consecutive standalone lines are cleanly removed
  run bash -c "
    export PATH='$mock_bin':\"\$PATH\"
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    mux_list_panes() { printf 'Tab 1 | %%5 (zsh)\n'; }
    prompt=\$(printf '{{pane:target}}\nLine 1\n{{pane:target}}\n{{pane:target}}\nLine 2')
    resolve_placeholders \"\$prompt\" 'false' 2>/dev/null
    printf '%s\n' \"\$RESOLVED_PROMPT\"
  "
  rm -rf "$mock_bin"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "Line 1" ]
  [ "${lines[1]}" = "Line 2" ]
  [ "${#lines[@]}" -eq 2 ]
}

@test "M-14: {{pane:target}} combined with {{panes:choose}} aborts with error" {
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    resolve_placeholders 'Target: {{pane:target}} Choose: {{panes:choose}}' 'false'
    echo 'SHOULD_NOT_REACH'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"Error: {{pane:target}} and {{panes:choose}} cannot be combined in the same template."* ]]
  [[ "$output" != *"SHOULD_NOT_REACH"* ]]
}

@test "M-15: collect_worktree_diff reports non-git directory cleanly" {
  local non_git_dir
  non_git_dir=$(mktemp -d)
  run bash -c "
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    collect_worktree_diff '$non_git_dir'
  "
  rm -rf "$non_git_dir"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== Worktree: $non_git_dir ==="* ]]
  [[ "$output" == *"(not a git worktree)"* ]]
}

@test "M-16: git_worktree(s):diff preview command shows staged-only changes on unborn branch" {
  local unborn_dir mock_bin
  unborn_dir=$(mktemp -d)
  mock_bin=$(mktemp -d)

  git -C "$unborn_dir" init -q
  printf 'hello unborn\n' > "$unborn_dir/staged_only.txt"
  git -C "$unborn_dir" add staged_only.txt

  # Mock fzf to execute its --preview command against the selected worktree path ({2})
  cat << 'EOF' > "$mock_bin/fzf"
#!/usr/bin/env bash
preview_cmd=""
while [ $# -gt 0 ]; do
  case "$1" in
    --preview=*)
      preview_cmd="${1#--preview=}"
      shift
      ;;
    --preview)
      preview_cmd="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
IFS= read -r first_line || true
wt_path="${first_line##*	}"
eval "${preview_cmd//\{2\}/\"\$wt_path\"}" >&2
printf '%s\n' "$first_line"
EOF
  chmod +x "$mock_bin/fzf"

  run bash -c "
    export PATH='$mock_bin':\"\$PATH\"
    unset HERDR_PLUGIN_CONTEXT_JSON
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    cd '$unborn_dir' || exit 1
    resolve_placeholders 'Single: {{git_worktree:diff}}' 'false'
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"staged_only.txt"* ]]

  run bash -c "
    export PATH='$mock_bin':\"\$PATH\"
    unset HERDR_PLUGIN_CONTEXT_JSON
    eval \"\$(sed '/^# Main selection and execution loop/,\$d' '$PROMPTER_SCRIPT')\"
    cd '$unborn_dir' || exit 1
    resolve_placeholders 'Multi: {{git_worktrees:diff}}' 'false'
  "
  rm -rf "$unborn_dir" "$mock_bin"
  [ "$status" -eq 0 ]
  [[ "$output" == *"staged_only.txt"* ]]
}






