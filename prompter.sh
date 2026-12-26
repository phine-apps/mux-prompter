#!/usr/bin/env bash
# Mux Prompter - Fuzzy-pick and inject context-aware prompts into Herdr & tmux panes
# SPDX-License-Identifier: MIT

## Absolute path of this script to allow self-invocation after directory changes
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

# Multiplexer CLI paths & backend configuration
HERDR_BIN="${HERDR_BIN_PATH:-herdr}"
TMUX_BIN="${TMUX_BIN_PATH:-tmux}"
ZELLIJ_BIN="${ZELLIJ_BIN_PATH:-zellij}"
MUX_BACKEND_CONF="${MUX_BACKEND:-auto}"

# Export standard installation paths as fallback to ensure dependencies are found in tmux popups
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"

# Check dependencies
if ! command -v jq &> /dev/null; then
  echo "Error: 'jq' is required to run this plugin." >&2
  if [ -t 0 ] && [ -t 1 ] && [ -z "$CI" ] && [ -z "$BATS_VERSION" ] && [ -z "$PROMPTER_TEST_MODE" ]; then
    read -r -p "Press Enter to exit..."
  fi
  exit 1
fi

if ! command -v fzf &> /dev/null; then
  echo "Error: 'fzf' is required to run this plugin." >&2
  if [ -t 0 ] && [ -t 1 ] && [ -z "$CI" ] && [ -z "$BATS_VERSION" ] && [ -z "$PROMPTER_TEST_MODE" ]; then
    read -r -p "Press Enter to exit..."
  fi
  exit 1
fi

# Execute git safely without pagers
safe_git() {
  PAGER="cat" git --no-pager "$@"
}

# Replace target string with replacement string in content
# Handles special characters safely
safe_replace() {
  local content="$1"
  local target="$2"
  local replacement="$3"

  if [ -z "$target" ]; then
    printf '%s' "$content"
    return 0
  fi

  local t_file r_file rc=0
  t_file=$(mktemp) || return 1
  r_file=$(mktemp) || { rm -f "$t_file"; return 1; }

  if command -v python3 &>/dev/null; then
    printf '%s' "$target" > "$t_file"
    printf '%s' "$replacement" > "$r_file"
    printf '%s' "$content" | python3 -c 'import sys
with open(sys.argv[1], "rb") as tf:
    t = tf.read()
with open(sys.argv[2], "rb") as rf:
    r = rf.read()
sys.stdout.buffer.write(sys.stdin.buffer.read().replace(t, r))' "$t_file" "$r_file" || rc=$?
  else
    # Pass target/replacement via temp files with a trailing sentinel char to avoid E2BIG and preserve trailing newlines in BSD/GNU awk
    printf '%sx' "$target" > "$t_file"
    printf '%sx' "$replacement" > "$r_file"
    printf '%sx' "$content" | TFILE="$t_file" RFILE="$r_file" awk '
      function read_file_exact(path,    line, buf, first) {
        buf = ""
        first = 1
        while ((getline line < path) > 0) {
          buf = first ? line : buf "\n" line
          first = 0
        }
        close(path)
        if (length(buf) > 0) {
          buf = substr(buf, 1, length(buf) - 1)
        }
        return buf
      }
      BEGIN {
        t = read_file_exact(ENVIRON["TFILE"])
        r = read_file_exact(ENVIRON["RFILE"])
        content = ""
      }
      {
        content = (NR == 1) ? $0 : content "\n" $0
      }
      END {
        if (length(content) > 0) {
          content = substr(content, 1, length(content) - 1)
        }
        if (t == "") {
          printf "%s", content
          exit
        }
        len_t = length(t)
        out = ""
        while ((idx = index(content, t)) > 0) {
          out = out substr(content, 1, idx - 1) r
          content = substr(content, idx + len_t)
        }
        out = out content
        printf "%s", out
      }
    ' || rc=$?
  fi

  rm -f "$t_file" "$r_file"
  return "$rc"
}

# Strip ANSI CSI (including DEC private modes), OSC, charset sequences, and CR characters
strip_ansi_and_control() {
  if command -v python3 &>/dev/null; then
    python3 -c 'import re, sys
s = sys.stdin.read()
s = s.replace("\r\n", "\n").replace("\r", "")
s = re.sub(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", "", s)
s = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", s)
s = re.sub(r"\x1b[()][A-Za-z0-9]", "", s)
s = re.sub(r"\x1b[@-Z\\-_]", "", s)
sys.stdout.write(s)'
  else
    awk '{
      gsub(/\r/, "")
      gsub(/\033\][^\007\033]*(\007|\033\\)/, "")
      gsub(/\033\[[0-?]*[ -\/]*[@-~]/, "")
      gsub(/\033[()][A-Za-z0-9]/, "")
      gsub(/\033[@-Z\\-_]/, "")
      print
    }'
  fi
}

# Clean pane scrollback output: strip ANSI/control sequences, trim outer blank lines, collapse extra blank runs
clean_pane_logs() {
  strip_ansi_and_control | awk '
    {
      sub(/[ \t]+$/, "")
      lines[NR] = $0
    }
    END {
      first = 1
      while (first <= NR && lines[first] == "") first++
      last = NR
      while (last >= first && lines[last] == "") last--
      blank_run = 0
      for (i = first; i <= last; i++) {
        if (lines[i] == "") {
          blank_run++
          if (blank_run <= 1) print ""
        } else {
          blank_run = 0
          print lines[i]
        }
      }
    }
  '
}

# Extract error lines with +/- 3 lines of context from cleaned pane logs
extract_error_logs() {
  local logs="$1"
  local empty_msg="${2:-No errors found in the last 100 lines of logs.}"
  local filtered
  filtered=$(printf '%s\n' "$logs" | grep -i -B 3 -A 3 -E "error|fail|exception|fatal|panic")
  if [ -z "$filtered" ]; then
    printf '%s' "$empty_msg"
  else
    printf '%s' "$filtered"
  fi
}

# Detect active multiplexer backend (herdr, tmux, or zellij)
detect_backend() {
  case "$MUX_BACKEND_CONF" in
    tmux|herdr|zellij)
      echo "$MUX_BACKEND_CONF"
      return 0
      ;;
  esac

  # Auto-detection based on environment variables and active CLI responsiveness
  # Prioritize explicit Herdr plugin runtime context over inherited tmux/Zellij env vars
  if [ -n "$HERDR_PLUGIN_CONTEXT_JSON" ]; then
    echo "herdr"
  elif [ -n "$TMUX" ]; then
    echo "tmux"
  elif [ -n "$ZELLIJ" ] || [ -n "$ZELLIJ_SESSION_NAME" ]; then
    echo "zellij"
  elif command -v "$TMUX_BIN" &>/dev/null && "$TMUX_BIN" info &>/dev/null; then
    echo "tmux"
  elif command -v "$HERDR_BIN" &>/dev/null; then
    echo "herdr"
  elif command -v "$TMUX_BIN" &>/dev/null; then
    echo "tmux"
  elif command -v "$ZELLIJ_BIN" &>/dev/null; then
    echo "zellij"
  else
    echo "herdr"
  fi
}

CURRENT_BACKEND=$(detect_backend)

# Invoke `zellij action`, scoping to $ZELLIJ_SESSION_NAME when set
zellij_action() {
  if [ -n "$ZELLIJ_SESSION_NAME" ]; then
    "$ZELLIJ_BIN" --session "$ZELLIJ_SESSION_NAME" action "$@"
  else
    "$ZELLIJ_BIN" action "$@"
  fi
}

# Normalize a Zellij pane identifier (bare integer or terminal_<id>) to terminal_<id>
zellij_normalize_pane_id() {
  local pid="$1"
  if [[ "$pid" =~ ^[0-9]+$ ]]; then
    echo "terminal_${pid}"
  else
    echo "$pid"
  fi
}

# Abstracted Multiplexer Operations

mux_get_target_pane_id() {
  local context_json="${1:-$HERDR_PLUGIN_CONTEXT_JSON}"
  if [ "$CURRENT_BACKEND" = "tmux" ]; then
    if [ -n "$PROMPTER_TARGET_PANE" ] && [[ "$PROMPTER_TARGET_PANE" != \#\{* ]]; then
      echo "$PROMPTER_TARGET_PANE"
    elif [ -n "$PROMPTER_CALLER_PANE" ] && [[ "$PROMPTER_CALLER_PANE" != \#\{* ]]; then
      echo "$PROMPTER_CALLER_PANE"
    elif [ -n "$TMUX_PANE" ]; then
      echo "$TMUX_PANE"
    elif command -v "$TMUX_BIN" &>/dev/null; then
      local pid
      pid=$("$TMUX_BIN" display-message -p '#{pane_id}' 2>/dev/null)
      echo "${pid:-current}"
    else
      echo "current"
    fi
  elif [ "$CURRENT_BACKEND" = "zellij" ]; then
    if [ -n "$PROMPTER_TARGET_PANE" ]; then
      zellij_normalize_pane_id "$PROMPTER_TARGET_PANE"
    elif [ -n "$PROMPTER_CALLER_PANE" ]; then
      zellij_normalize_pane_id "$PROMPTER_CALLER_PANE"
    elif command -v "$ZELLIJ_BIN" &>/dev/null && command -v jq &>/dev/null; then
      local tabs_json panes_json self_num="" pid=""
      [ -n "$ZELLIJ_PANE_ID" ] && self_num="${ZELLIJ_PANE_ID#terminal_}"
      tabs_json=$(zellij_action list-tabs --all --json 2>/dev/null)
      panes_json=$(zellij_action list-panes --all --json 2>/dev/null)
      if [ -n "$tabs_json" ] && [ -n "$panes_json" ]; then
        pid=$(printf '%s' "$panes_json" | jq -r --argjson tabs "$tabs_json" --arg self "$self_num" '
          ([$tabs[] | select(.active == true) | .tab_id][0] // null) as $active_tab |
          [
            .[] |
            select(.is_plugin == false) |
            select($self == "" or (.id | tostring) != $self) |
            select($active_tab == null or .tab_id == $active_tab)
          ] as $candidates |
          (
            [$candidates[] | select(.is_focused == true and .is_floating == false)] +
            [$candidates[] | select(.is_focused == true)] +
            [$candidates[] | select(.is_floating == false)] +
            $candidates
          )[0].id // empty |
          if . != null and . != "" then "terminal_\(.)" else empty end
        ' 2>/dev/null)
      fi
      if [ -n "$pid" ]; then
        echo "$pid"
      elif [ -n "$ZELLIJ_PANE_ID" ]; then
        zellij_normalize_pane_id "$ZELLIJ_PANE_ID"
      else
        echo "current"
      fi
    elif [ -n "$ZELLIJ_PANE_ID" ]; then
      zellij_normalize_pane_id "$ZELLIJ_PANE_ID"
    else
      echo "current"
    fi
  else
    if [ -n "$PROMPTER_TARGET_PANE" ]; then
      echo "$PROMPTER_TARGET_PANE"
    elif [ -n "$PROMPTER_CALLER_PANE" ]; then
      echo "$PROMPTER_CALLER_PANE"
    else
      local pid=""
      if [ -n "$context_json" ]; then
        pid=$(printf '%s' "$context_json" | jq -r '.focused_pane_id // .focused_pane.id // empty' 2>/dev/null)
      fi
      if [ -z "$pid" ] && [ -n "$HERDR_PANE_ID" ]; then
        pid="$HERDR_PANE_ID"
      fi
      if [ -z "$pid" ] && command -v "$HERDR_BIN" &>/dev/null && command -v jq &>/dev/null; then
        pid=$("$HERDR_BIN" pane list 2>/dev/null | jq -r '[.result.panes[] | select(.focused == true) | .pane_id][0] // empty' 2>/dev/null)
      fi
      echo "${pid:-current}"
    fi
  fi
}

mux_get_workspace_cwd() {
  local context_json="${1:-$HERDR_PLUGIN_CONTEXT_JSON}"
  if [ "$CURRENT_BACKEND" = "tmux" ]; then
    if command -v "$TMUX_BIN" &>/dev/null; then
      local pid cwd target_opt=()
      pid=$(mux_get_target_pane_id "$context_json")
      if [ -n "$pid" ] && [ "$pid" != "current" ]; then
        target_opt=(-t "$pid")
      fi
      cwd=$("$TMUX_BIN" display-message "${target_opt[@]}" -p '#{pane_current_path}' 2>/dev/null)
      echo "${cwd:-$PWD}"
    else
      echo "$PWD"
    fi
  elif [ "$CURRENT_BACKEND" = "zellij" ]; then
    local cwd=""
    if command -v "$ZELLIJ_BIN" &>/dev/null && command -v jq &>/dev/null; then
      local pid num_id panes_json
      pid=$(mux_get_target_pane_id "$context_json")
      num_id="${pid#terminal_}"
      if [[ "$num_id" =~ ^[0-9]+$ ]]; then
        panes_json=$(zellij_action list-panes --all --json 2>/dev/null)
        if [ -n "$panes_json" ]; then
          cwd=$(printf '%s' "$panes_json" | jq -r --argjson id "$num_id" '[.[] | select(.is_plugin == false and .id == $id) | .pane_cwd // empty][0] // empty' 2>/dev/null)
        fi
      fi
    fi
    echo "${cwd:-$PWD}"
  else
    local cwd=""
    if [ -n "$context_json" ]; then
      cwd=$(printf '%s' "$context_json" | jq -r '.workspace_cwd // .workspace.cwd // empty' 2>/dev/null)
    fi
    echo "${cwd:-$PWD}"
  fi
}

mux_get_selected_text() {
  local context_json="${1:-$HERDR_PLUGIN_CONTEXT_JSON}"
  local sel=""

  if [ "$CURRENT_BACKEND" = "herdr" ]; then
    # For herdr, prioritize editor selection context_json over OS clipboard to prevent regression
    if [ -n "$context_json" ]; then
      sel=$(printf '%s' "$context_json" | jq -r '.selected_text // .selected.text // .selected // empty' 2>/dev/null)
    fi
    if [ -z "$sel" ]; then
      sel=$(get_clipboard_text)
    fi
  else
    # For tmux/zellij, prioritize OS clipboard over show-buffer to prevent inserting stale buffer history
    sel=$(get_clipboard_text)
    if [ -z "$sel" ] && [ "$CURRENT_BACKEND" = "tmux" ] && command -v "$TMUX_BIN" &>/dev/null; then
      sel=$("$TMUX_BIN" show-buffer 2>/dev/null)
    fi
  fi
  echo "$sel"
}

mux_read_pane_logs() {
  local pane_id="$1"
  local lines="${2:-100}"
  if [ "$CURRENT_BACKEND" = "tmux" ]; then
    local target_opt=()
    if [ -n "$pane_id" ] && [ "$pane_id" != "current" ]; then
      target_opt=(-t "$pane_id")
    fi
    "$TMUX_BIN" capture-pane "${target_opt[@]}" -p -S -"$lines" 2>/dev/null
  elif [ "$CURRENT_BACKEND" = "zellij" ]; then
    local pane_opt=()
    if [ -n "$pane_id" ] && [ "$pane_id" != "current" ]; then
      pane_opt=(--pane-id "$(zellij_normalize_pane_id "$pane_id")")
    fi
    zellij_action dump-screen "${pane_opt[@]}" --full 2>/dev/null | tail -n "$lines"
  else
    if [ "$pane_id" != "current" ]; then
      "$HERDR_BIN" pane read "$pane_id" --lines "$lines" 2>/dev/null
    fi
  fi
}

mux_list_panes() {
  if [ "$CURRENT_BACKEND" = "tmux" ]; then
    if command -v "$TMUX_BIN" &>/dev/null; then
      local exclude_pane=""
      if [ -n "$PROMPTER_CALLER_PANE" ] && [ -n "$TMUX_PANE" ] && [ "$PROMPTER_CALLER_PANE" != "$TMUX_PANE" ]; then
        exclude_pane="$TMUX_PANE"
      fi
      "$TMUX_BIN" list-panes -s -F '#{window_index}.#{pane_index} | #{pane_id} (#{pane_current_path})' 2>/dev/null | awk -v exclude="$exclude_pane" '
        {
          if (exclude != "") {
            split($0, parts, "|")
            gsub(/^[ \t]+|[ \t]+$/, "", parts[2])
            split(parts[2], pane_info, " ")
            if (pane_info[1] == exclude) {
              next
            }
          }
          print $0
        }
      ' | sed 's/^[[:space:]]*//'
    fi
  elif [ "$CURRENT_BACKEND" = "zellij" ]; then
    if command -v "$ZELLIJ_BIN" &>/dev/null && command -v jq &>/dev/null; then
      local panes_json
      panes_json=$(zellij_action list-panes --all --json 2>/dev/null)
      if [ -n "$panes_json" ]; then
        local self_num=""
        [ -n "$ZELLIJ_PANE_ID" ] && self_num="${ZELLIJ_PANE_ID#terminal_}"
        printf '%s' "$panes_json" | jq -r --arg self "$self_num" '
          [.[] | select(.is_plugin == false) | select($self == "" or (.id | tostring) != $self)]
          | sort_by(.tab_position, .id)
          | .[]
          | "\(.tab_name // ("Tab " + (.tab_position | tostring))) | terminal_\(.id)\(if .title and .title != "" then " (\(.title))" else "" end)\(if .pane_cwd and .pane_cwd != "" then " (\(.pane_cwd))" else "" end)"
        ' 2>/dev/null
      fi
    fi
  else
    local panes_json
    panes_json=$("$HERDR_BIN" pane list 2>/dev/null)
    if [ -n "$panes_json" ]; then
      local tabs_json
      tabs_json=$("$HERDR_BIN" tab list 2>/dev/null || echo "{}")
      echo "$panes_json" | jq -r --argjson tabs_obj "$tabs_json" '
        [.result.panes[] |
        . as $pane |
        (($tabs_obj.result.tabs[]? | select(.tab_id == $pane.tab_id)) // {}) as $tab |
        {
          tab_num: ($tab.number // 999),
          pane_id: $pane.pane_id,
          line: "Tab \($tab.label // $tab.number // "??") | \($pane.pane_id)\(if $pane.label and $pane.label != "" and $pane.label != $pane.pane_id then " (\($pane.label))" else "" end) (\($pane.cwd))"
        }] | sort_by(.tab_num, .pane_id)[].line
      ' 2>/dev/null
    fi
  fi
}

mux_send_text() {
  local target_pid="$1"
  local text="$2"
  if [ "$CURRENT_BACKEND" = "tmux" ]; then
    local target_opt=()
    if [ -n "$target_pid" ] && [ "$target_pid" != "current" ]; then
      target_opt=(-t "$target_pid")
    fi
    local same_tty=false
    if [ -n "$TMUX_PANE" ] && [ "$target_pid" = "$TMUX_PANE" ] && [ -t 1 ]; then
      local current_tty pane_tty
      current_tty=$(tty 2>/dev/null || true)
      pane_tty=$("$TMUX_BIN" display-message -p -t "$TMUX_PANE" '#{pane_tty}' 2>/dev/null || true)
      if [ -z "$pane_tty" ] || [ -z "$current_tty" ] || [ "$current_tty" = "$pane_tty" ]; then
        same_tty=true
      fi
    fi
    if [ "$same_tty" = true ]; then
      (trap '' HUP; sleep 0.05 && "$TMUX_BIN" send-keys "${target_opt[@]}" -l -- "$text") &>/dev/null &
    else
      "$TMUX_BIN" send-keys "${target_opt[@]}" -l -- "$text" 2>/dev/null
    fi
  elif [ "$CURRENT_BACKEND" = "zellij" ]; then
    local pane_opt=()
    local norm_pid=""
    if [ -n "$target_pid" ] && [ "$target_pid" != "current" ]; then
      norm_pid=$(zellij_normalize_pane_id "$target_pid")
      pane_opt=(--pane-id "$norm_pid")
    fi
    local self_norm=""
    [ -n "$ZELLIJ_PANE_ID" ] && self_norm=$(zellij_normalize_pane_id "$ZELLIJ_PANE_ID")
    if [ -n "$self_norm" ] && [ "$norm_pid" = "$self_norm" ] && [ -t 1 ]; then
      (trap '' HUP; sleep 0.05 && zellij_action paste "${pane_opt[@]}" -- "$text") &>/dev/null &
    else
      zellij_action paste "${pane_opt[@]}" -- "$text" 2>/dev/null
    fi
  else
    if [ "$target_pid" != "current" ]; then
      "$HERDR_BIN" pane send-text "$target_pid" "$text" 2>/dev/null
    fi
  fi
}

mux_run_command() {
  local target_pid="$1"
  local text="$2"
  if [ "$CURRENT_BACKEND" = "tmux" ]; then
    local target_opt=()
    if [ -n "$target_pid" ] && [ "$target_pid" != "current" ]; then
      target_opt=(-t "$target_pid")
    fi
    "$TMUX_BIN" send-keys "${target_opt[@]}" -l -- "$text" 2>/dev/null
    "$TMUX_BIN" send-keys "${target_opt[@]}" Enter 2>/dev/null
  elif [ "$CURRENT_BACKEND" = "zellij" ]; then
    local pane_opt=()
    if [ -n "$target_pid" ] && [ "$target_pid" != "current" ]; then
      pane_opt=(--pane-id "$(zellij_normalize_pane_id "$target_pid")")
    fi
    zellij_action paste "${pane_opt[@]}" -- "$text" 2>/dev/null
    zellij_action send-keys "${pane_opt[@]}" "Enter" 2>/dev/null
  else
    if [ "$target_pid" != "current" ]; then
      "$HERDR_BIN" pane run "$target_pid" "$text" 2>/dev/null
    fi
  fi
}

# Configuration directories
if [ -n "${HERDR_PLUGIN_CONFIG_DIR}" ]; then
  CONFIG_DIR="${HERDR_PLUGIN_CONFIG_DIR}"
else
  CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/mux-prompter"
fi
mkdir -p "$CONFIG_DIR" 2>/dev/null || true

TEMPLATES_DIR="${CONFIG_DIR}/templates"
LEGACY_TEMPLATES_FILE="${CONFIG_DIR}/templates.txt"
VARS_FILE="${TEMPLATES_DIR}/_vars.txt"
HISTORY_FILE="${CONFIG_DIR}/prompter_history.txt"

# Generate safe filename slug from title (supporting Unicode and avoiding filesystem prohibited characters)
slugify() {
  local title="$1"
  # Strip leading bang ! if present
  local clean_title="${title#!}"
  # Replace filesystem prohibited characters (/\:*?"<>|) and control chars and spaces with hyphens
  local slug
  slug=$(printf '%s' "$clean_title" | tr '[:upper:]' '[:lower:]' | sed -E 's/[/\\:*?"<>|[:cntrl:][:space:]]+/-/g' | sed -E 's/^-+|-+$//g')
  # Truncate to maximum 60 characters to prevent filesystem filename length limits (NAME_MAX)
  slug=$(printf '%s' "$slug" | cut -c1-60 | sed -E 's/-+$//')
  # Guard against slugs consisting solely of dots
  slug=$(printf '%s' "$slug" | sed -E 's/^\.+$//')
  if [ -z "$slug" ]; then
    slug="template"
  fi
  echo "$slug"
}

# Safe newline decoder: decodes literal '\n' to actual newlines, preserving escaped '\\n' as '\n' without touching other escapes
decode_literal_newlines() {
  local str="$1"
  if command -v python3 &>/dev/null; then
    printf '%s' "$str" | python3 -c 'import sys
s = sys.stdin.read()
s = s.replace(r"\\n", "\x00LITERAL_BS_N\x00")
s = s.replace(r"\n", "\n")
s = s.replace("\x00LITERAL_BS_N\x00", r"\n")
sys.stdout.write(s)
'
  else
    printf '%s' "$str" | awk '
      BEGIN { content = "" }
      { content = (NR == 1) ? $0 : content "\n" $0 }
      END {
        len = length(content)
        out = ""
        for (i = 1; i <= len; i++) {
          if (substr(content, i, 3) == "\\\\n") {
            out = out "\\n"
            i += 2
          } else if (substr(content, i, 2) == "\\n") {
            out = out "\n"
            i++
          } else {
            out = out substr(content, i, 1)
          }
        }
        printf "%s", out
      }
    '
  fi
}

# Migrate legacy templates.txt to templates/*.md and backup to templates.txt.bak
migrate_legacy_templates() {
  if [ -f "$LEGACY_TEMPLATES_FILE" ]; then
    mkdir -p "$TEMPLATES_DIR" 2>/dev/null || true
    while IFS= read -r line || [ -n "$line" ]; do
      line=$(printf '%s' "$line" | tr -d '\r')
      [[ "$line" =~ ^[[:space:]]*$ ]] && continue
      [[ "$line" =~ ^# ]] && continue
      
      # Migrate custom variable generator ($ var: cmd)
      if [[ "$line" =~ ^\$ ]]; then
        echo "$line" >> "$VARS_FILE"
        continue
      fi
      
      # Migrate template entry (Title|Body\n...)
      if [[ "$line" == *"|"* ]]; then
        local title body
        title=$(echo "$line" | cut -d'|' -f1)
        body=$(echo "$line" | cut -d'|' -f2-)
        
        local slug
        slug=$(slugify "$title")
        local target_file="${TEMPLATES_DIR}/${slug}.md"
        local count=1
        
        # Check if identical template already exists to avoid redundant duplication
        local already_migrated=false
        if [ -f "$target_file" ]; then
          local existing_body
          existing_body=$(sed '1d' "$target_file" | awk 'NF {found=1} found {print}')
          local decoded_body
          decoded_body=$(decode_literal_newlines "$body")
          if [ "$existing_body" == "$decoded_body" ]; then
            already_migrated=true
          fi
        fi
        
        if [ "$already_migrated" = false ]; then
          while [ -f "$target_file" ]; do
            count=$((count + 1))
            target_file="${TEMPLATES_DIR}/${slug}-${count}.md"
          done
          
          {
            echo "# ${title}"
            echo ""
            decode_literal_newlines "$body"
            echo ""
          } > "$target_file"
        fi
      fi
    done < "$LEGACY_TEMPLATES_FILE"
    
    # Rename legacy templates file to .bak
    mv "$LEGACY_TEMPLATES_FILE" "${LEGACY_TEMPLATES_FILE}.bak"
  fi
}

# Initialize default markdown templates in templates directory
init_default_templates() {
  mkdir -p "$TEMPLATES_DIR" 2>/dev/null || true
  
  cat << 'EOF' > "${TEMPLATES_DIR}/summarize-discussion.md"
# Summarize Discussion
Please summarize the key points of our discussion so far.
EOF

  cat << 'EOF' > "${TEMPLATES_DIR}/fix-terminal-error.md"
# Fix Terminal Error
I ran `{{last_command}}` and encountered this error:

```
{{error}}
```
Please analyze and fix this.
EOF

  cat << 'EOF' > "${TEMPLATES_DIR}/refactor-selected-code.md"
# Refactor Selected Code
Please refactor this code to improve readability and performance:

```
{{selected}}
```
EOF

  cat << 'EOF' > "${TEMPLATES_DIR}/review-git-changes.md"
# Review Git Changes
Please review the following git changes:

```
{{git_diff}}
```
EOF

  cat << 'EOF' > "${TEMPLATES_DIR}/review-branch-changes.md"
# Review Branch Changes
Please review the changes on branch `{{git_branch}}`.

Commits:
```
{{git_log:branch}}
```

Diff:
```
{{git_diff:branch}}
```
EOF

  cat << 'EOF' > "${TEMPLATES_DIR}/ask-custom-question.md"
# Ask Custom Question
{{input}}
EOF

  cat << 'EOF' > "${TEMPLATES_DIR}/cd-worktree.md"
# CD to Git Worktree
cd "{{git_worktree}}"
EOF

  cat << 'EOF' > "${TEMPLATES_DIR}/analyze-other-pane.md"
# Analyze Other Pane Errors
Please inspect the recent errors from another terminal pane and explain the cause:

```
{{pane:choose:errors}}
```
EOF

  cat << 'EOF' > "${TEMPLATES_DIR}/handoff-to-agent.md"
# Handoff to Another Agent
{{pane:target}}
Please take over this task with the following context:

{{handoff_context}}

Next steps / instructions:
{{input}}
EOF

  cat << 'EOF' > "${TEMPLATES_DIR}/aggregate-multi-pane.md"
# Aggregate Multi-Pane & Worktree Status
Please review the aggregated status and logs across panes/worktrees and summarize issues or next actions.

## Worktrees
{{git_worktrees:summary}}

## Pane Logs
{{panes:logs:lines=50}}
EOF

  cat << 'EOF' > "$VARS_FILE"
# Custom variable candidate generators ($ var_name: shell_command):
# $ branch: git branch --format="%(refname:short)"
EOF
}

# Resolve current project root (git repository root, or current working directory if safe)
resolve_project_root() {
  local git_root=""
  if safe_git rev-parse --is-inside-work-tree &>/dev/null; then
    git_root=$(safe_git rev-parse --show-toplevel 2>/dev/null)
    if [ -n "$git_root" ] && [ -d "$git_root" ]; then
      (cd "$git_root" 2>/dev/null && pwd -P) || echo "$git_root"
      return 0
    fi
  fi

  local cur_dir
  cur_dir=$(pwd -P 2>/dev/null || echo "$PWD")
  local home_real=""
  if [ -n "${HOME:-}" ] && [ -d "$HOME" ]; then
    home_real=$(cd "$HOME" 2>/dev/null && pwd -P)
  fi
  if [ -n "$cur_dir" ] && [ "$cur_dir" != "/" ] && [ "$cur_dir" != "${HOME:-}" ] && [ "$cur_dir" != "$home_real" ]; then
    echo "$cur_dir"
    return 0
  fi

  return 1
}

# Resolve canonical file path and verify it stays strictly within the given root directory
resolve_realpath_in_root() {
  local target="$1"
  local root="$2"
  local real_path=""

  if command -v python3 &>/dev/null; then
    real_path=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$target" 2>/dev/null)
  else
    local cur="$target"
    local hop=0
    while [ -L "$cur" ] && [ "$hop" -lt 40 ]; do
      local link_target
      link_target=$(readlink "$cur" 2>/dev/null) || return 1
      case "$link_target" in
        /*) cur="$link_target" ;;
        *)  cur="$(dirname "$cur")/$link_target" ;;
      esac
      hop=$((hop + 1))
    done
    [ -L "$cur" ] && return 1
    local dir_real
    dir_real=$(cd "$(dirname "$cur")" 2>/dev/null && pwd -P) || return 1
    real_path="${dir_real}/$(basename "$cur")"
  fi

  [ -n "$real_path" ] || return 1
  case "$real_path" in
    "${root%/}/"*)
      printf '%s' "$real_path"
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Check whether project-local variable generators are permitted for the given project root
is_project_vars_allowed() {
  local project_root="$1"
  if [ "${PROMPTER_ALLOW_PROJECT_VARS:-0}" = "1" ]; then
    return 0
  fi
  if [ -n "${PROMPTER_TRUSTED_PROJECT_DIRS:-}" ] && [ -n "$project_root" ]; then
    local trusted_entries=()
    IFS=':' read -r -a trusted_entries <<< "$PROMPTER_TRUSTED_PROJECT_DIRS"
    local entry entry_real
    for entry in "${trusted_entries[@]}"; do
      [ -z "$entry" ] && continue
      if [ -d "$entry" ]; then
        entry_real=$(cd "$entry" 2>/dev/null && pwd -P) || entry_real="$entry"
      else
        entry_real="${entry%/}"
      fi
      if [ "${entry_real%/}" = "${project_root%/}" ]; then
        return 0
      fi
    done
  fi
  return 1
}

# Parse a template or agent markdown file (with optional YAML frontmatter and # Heading)
# Sets PARSED_TITLE and PARSED_BODY in the caller scope using a single awk pass.
parse_template_file() {
  local file="$1"
  local default_title="$2"
  local agent_mode="${3:-none}" # none | agent | claude_cmd

  local parsed_out
  parsed_out=$(LC_ALL=C DEFAULT_TITLE="$default_title" AGENT_MODE="$agent_mode" awk '
    function trim(s) {
      sub(/^[ \t]+/, "", s)
      sub(/[ \t]+$/, "", s)
      return s
    }
    function unquote(s,    n, c1, c2) {
      s = trim(s)
      n = length(s)
      if (n >= 2) {
        c1 = substr(s, 1, 1)
        c2 = substr(s, n, 1)
        if ((c1 == "\"" && c2 == "\"") || (c1 == "\047" && c2 == "\047")) {
          s = substr(s, 2, n - 2)
        }
      }
      return s
    }
    function utf8_truncate(s, max_chars, cut_chars,    n, p, b, chars, cut_byte) {
      n = length(s)
      chars = 0
      cut_byte = n
      for (p = 1; p <= n; p++) {
        b = substr(s, p, 1)
        if (b !~ /^[\200-\277]$/) {
          chars++
          if (chars == cut_chars + 1) {
            cut_byte = p - 1
          }
          if (chars > max_chars) {
            return substr(s, 1, cut_byte) "..."
          }
        }
      }
      return s
    }
    function extract_fm_val(idx, close_idx,    raw, j, cand) {
      raw = lines[idx]
      sub(/^[^:]*:[ \t]*/, "", raw)
      raw = trim(raw)
      if (raw ~ /^[>|][+-]?$/) {
        for (j = idx + 1; j < close_idx; j++) {
          if (lines[j] ~ /^[ \t]*$/) continue
          if (lines[j] ~ /^[ \t]+/) {
            cand = trim(lines[j])
            if (cand != "") return cand
          } else {
            break
          }
        }
        return ""
      }
      return unquote(raw)
    }
    {
      line = $0
      if (NR == 1) sub(/^\357\273\277/, "", line)
      gsub(/\r/, "", line)
      lines[NR] = line
      total = NR
    }
    END {
      default_title = ENVIRON["DEFAULT_TITLE"]
      agent_mode = ENVIRON["AGENT_MODE"]
      fm_title = ""; fm_name = ""; fm_desc = ""
      body_start = 1

      if (total >= 2 && lines[1] ~ /^---[ \t]*$/) {
        close_line = 0
        for (i = 2; i <= total; i++) {
          if (lines[i] ~ /^---[ \t]*$/ || lines[i] ~ /^\.\.\.[ \t]*$/) {
            close_line = i
            break
          }
        }
        if (close_line > 0) {
          for (i = 2; i < close_line; i++) {
            if (fm_title == "" && lines[i] ~ /^title[ \t]*:/) {
              fm_title = extract_fm_val(i, close_line)
            } else if (fm_name == "" && lines[i] ~ /^name[ \t]*:/) {
              fm_name = extract_fm_val(i, close_line)
            } else if (fm_desc == "" && lines[i] ~ /^description[ \t]*:/) {
              fm_desc = extract_fm_val(i, close_line)
            }
          }
          body_start = close_line + 1
        }
      }

      while (body_start <= total && lines[body_start] ~ /^[ \t]*$/) {
        body_start++
      }

      title = ""
      if (body_start <= total && lines[body_start] ~ /^#[ \t]+[^ \t]/) {
        if (agent_mode == "none" || (fm_title == "" && fm_desc == "")) {
          title = lines[body_start]
          sub(/^#[ \t]+/, "", title)
          body_start++
          while (body_start <= total && lines[body_start] ~ /^[ \t]*$/) {
            body_start++
          }
        }
      }

      if (title == "") {
        if (fm_title != "") {
          title = fm_title
        } else if (agent_mode != "none") {
          base_label = (agent_mode == "claude_cmd" || fm_name == "") ? default_title : fm_name
          if (fm_desc != "") {
            short_desc = utf8_truncate(fm_desc, 60, 57)
            title = base_label " — " short_desc
          } else {
            title = base_label
          }
        } else if (fm_name != "") {
          title = fm_name
        } else {
          title = default_title
        }
      } else if (agent_mode == "claude_cmd" && default_title != "") {
        title = default_title " — " title
      }

      gsub(/[\t\r\n]/, " ", title)
      title = trim(title)
      print title

      for (i = body_start; i <= total; i++) {
        bline = lines[i]
        if (agent_mode == "claude_cmd") {
          gsub(/\$ARGUMENTS/, "{{input}}", bline)
        }
        print bline
      }
    }
  ' "$file")

  PARSED_TITLE="${parsed_out%%$'\n'*}"
  if [[ "$parsed_out" == *$'\n'* ]]; then
    PARSED_BODY="${parsed_out#*$'\n'}"
  else
    PARSED_BODY=""
  fi
}

# Collect project-level AI agent instruction files (AGENTS.md, CLAUDE.md, GEMINI.md, etc.)
collect_project_context() {
  local is_preview="$1"
  local project_root
  project_root=$(resolve_project_root 2>/dev/null) || {
    printf '%s' "No project agent context files found"
    return 0
  }

  local candidates=(
    "AGENTS.md"
    "CLAUDE.md"
    ".claude/CLAUDE.md"
    "GEMINI.md"
    ".cursorrules"
    ".github/copilot-instructions.md"
  )

  local out=""
  local seen_real_paths=$'\n'
  local rel_path abs_path real_path file_content section
  for rel_path in "${candidates[@]}"; do
    abs_path="${project_root}/${rel_path}"
    if [ -f "$abs_path" ] && [ -r "$abs_path" ] && [ -s "$abs_path" ]; then
      # Reject symlinks escaping project_root and deduplicate symlinks to the same file
      real_path=$(resolve_realpath_in_root "$abs_path" "$project_root") || continue
      if [[ "$seen_real_paths" == *$'\n'"${real_path}"$'\n'* ]]; then
        continue
      fi
      seen_real_paths+="${real_path}"$'\n'

      file_content=$(tr -d '\r' < "$abs_path" 2>/dev/null)
      [ -z "$file_content" ] && continue
      section="=== ${rel_path} ==="$'\n'"${file_content}"
      if [ -n "$out" ]; then
        out="${out}"$'\n\n'"${section}"
      else
        out="${section}"
      fi
    fi
  done

  if [ -z "$out" ]; then
    printf '%s' "No project agent context files found"
    return 0
  fi

  if [ "$is_preview" == "true" ]; then
    local line_count
    line_count=$(printf '%s\n' "$out" | wc -l)
    if [ "$line_count" -gt 25 ]; then
      printf '%s\n...(truncated for preview)' "$(printf '%s\n' "$out" | head -n 25)"
      return 0
    fi
  fi

  printf '%s' "$out"
}

# Load templates from project-local dirs, existing agent definitions, and global templates dir
load_templates() {
  TEMPLATES_TITLES=()
  TEMPLATES_BODIES=()
  TEMPLATES_PATHS=()
  TEMPLATES_KINDS=()

  # Run migration if legacy templates.txt exists
  migrate_legacy_templates

  # Check if global templates directory has any .md files
  local md_files=()
  if [ -d "$TEMPLATES_DIR" ]; then
    while IFS= read -r -d '' f; do
      md_files+=("$f")
    done < <(find "$TEMPLATES_DIR" -type f -name "*.md" -print0 2>/dev/null | sort -z)
  fi

  if [ "${#md_files[@]}" -eq 0 ]; then
    init_default_templates
    while IFS= read -r -d '' f; do
      md_files+=("$f")
    done < <(find "$TEMPLATES_DIR" -type f -name "*.md" -print0 2>/dev/null | sort -z)
  fi

  local raw_titles=()
  local raw_bodies=()
  local raw_paths=()
  local raw_rel_paths=()
  local raw_kinds=()

  local project_root=""
  if [ "${PROMPTER_DISABLE_PROJECT_TEMPLATES:-0}" != "1" ]; then
    project_root=$(resolve_project_root 2>/dev/null) || project_root=""
  fi

  # 1. Project-local templates (.mux-prompter/**/*.md)
  if [ -n "$project_root" ] && [ -d "${project_root}/.mux-prompter" ]; then
    local proj_files=()
    while IFS= read -r -d '' f; do
      proj_files+=("$f")
    done < <(find "${project_root}/.mux-prompter" -type f -name "*.md" -print0 2>/dev/null | sort -z)

    for file in "${proj_files[@]}"; do
      [ ! -f "$file" ] && continue
      parse_template_file "$file" "$(basename "$file" .md)" "none"
      raw_titles+=("📁 [Project] ${PARSED_TITLE}")
      raw_bodies+=("$PARSED_BODY")
      raw_paths+=("$file")
      raw_rel_paths+=("${file#"${project_root}/"}")
      raw_kinds+=("project")
    done
  fi

  # 2. Auto-imported existing agent definitions (Claude, Cursor, Copilot, Windsurf, Codex)
  if [ -n "$project_root" ] && [ "${PROMPTER_IMPORT_AGENTS:-1}" != "0" ]; then
    local agent_specs=(
      ".claude/commands|🤖 [Claude]|*.md|claude_cmd"
      ".claude/skills|🤖 [Claude Skill]|SKILL.md|skill"
      ".cursor/commands|🤖 [Cursor]|*.md|agent"
      ".cursor/rules|🤖 [Cursor]|*.mdc|agent"
      ".cursor/rules|🤖 [Cursor]|*.md|agent"
      ".github/prompts|🤖 [Copilot]|*.prompt.md|agent"
      ".windsurf/workflows|🤖 [Windsurf]|*.md|agent"
      ".codex/prompts|🤖 [Codex]|*.md|agent"
    )

    local spec sub_dir badge glob_pat mode abs_dir af rel_sub def_title parse_mode
    for spec in "${agent_specs[@]}"; do
      IFS='|' read -r sub_dir badge glob_pat mode <<< "$spec"
      abs_dir="${project_root}/${sub_dir}"
      [ ! -d "$abs_dir" ] && continue

      local agent_files=()
      while IFS= read -r -d '' af; do
        agent_files+=("$af")
      done < <(find "$abs_dir" -type f -name "$glob_pat" -print0 2>/dev/null | sort -z)

      for af in "${agent_files[@]}"; do
        [ ! -f "$af" ] && continue
        rel_sub="${af#"${abs_dir}/"}"
        parse_mode="agent"
        if [ "$mode" = "claude_cmd" ]; then
          def_title="${rel_sub%.md}"
          def_title="/${def_title//\//:}"
          parse_mode="claude_cmd"
        elif [ "$mode" = "skill" ]; then
          def_title="$(basename "$(dirname "$af")")"
        else
          def_title="$(basename "$af")"
          def_title="${def_title%.prompt.md}"
          def_title="${def_title%.mdc}"
          def_title="${def_title%.md}"
        fi
        parse_template_file "$af" "$def_title" "$parse_mode"
        raw_titles+=("${badge} ${PARSED_TITLE}")
        raw_bodies+=("$PARSED_BODY")
        raw_paths+=("$af")
        raw_rel_paths+=("${af#"${project_root}/"}")
        raw_kinds+=("agent")
      done
    done
  fi

  # 3. Global templates (~/.config/mux-prompter/templates/**/*.md)
  for file in "${md_files[@]}"; do
    [ ! -f "$file" ] && continue
    parse_template_file "$file" "$(basename "$file" .md)" "none"
    raw_titles+=("$PARSED_TITLE")
    raw_bodies+=("$PARSED_BODY")
    raw_paths+=("$file")
    raw_rel_paths+=("${file#"${TEMPLATES_DIR}/"}")
    raw_kinds+=("global")
  done

  # Resolve duplicate titles by appending relative path for unambiguous display & lookup
  for i in "${!raw_titles[@]}"; do
    local t="${raw_titles[$i]}"
    local p="${raw_paths[$i]}"
    local b="${raw_bodies[$i]}"
    local rel_p="${raw_rel_paths[$i]}"
    local k="${raw_kinds[$i]}"
    local dup_count=0
    for other_t in "${raw_titles[@]}"; do
      if [ "$other_t" == "$t" ]; then
        dup_count=$((dup_count + 1))
      fi
    done
    local display_title="$t"
    if [ "$dup_count" -gt 1 ]; then
      local safe_rel_p="$rel_p"
      safe_rel_p="${safe_rel_p//$'\t'/ }"
      safe_rel_p="${safe_rel_p//$'\r'/ }"
      safe_rel_p="${safe_rel_p//$'\n'/ }"
      display_title="${t} (${safe_rel_p})"
    fi
    TEMPLATES_TITLES+=("$display_title")
    TEMPLATES_BODIES+=("$b")
    TEMPLATES_PATHS+=("$p")
    TEMPLATES_KINDS+=("$k")
  done
}

# Resolve candidate generator command for custom variables
get_var_cmd() {
  local target_var="$1"
  local cmd_line=""

  # 0. Optional project-local variable generators (opt-in via PROMPTER_TRUSTED_PROJECT_DIRS or PROMPTER_ALLOW_PROJECT_VARS=1)
  if [ "${PROMPTER_DISABLE_PROJECT_TEMPLATES:-0}" != "1" ]; then
    local project_root=""
    project_root=$(resolve_project_root 2>/dev/null) || project_root=""
    if [ -n "$project_root" ] && [ -d "${project_root}/.mux-prompter" ] && is_project_vars_allowed "$project_root"; then
      local proj_vars_file
      for proj_vars_file in "${project_root}/.mux-prompter/_vars.txt" "${project_root}/.mux-prompter/templates/_vars.txt"; do
        if [ -f "$proj_vars_file" ]; then
          cmd_line=$(tr -d '\r' < "$proj_vars_file" 2>/dev/null | grep -E '^[$][[:space:]]*'"${target_var}"'[[:space:]]*:' | head -n 1)
          if [ -n "$cmd_line" ]; then
            echo "$cmd_line" | cut -d':' -f2- | sed 's/^[[:space:]]*//'
            return 0
          fi
        fi
      done
      while IFS= read -r -d '' f; do
        cmd_line=$(tr -d '\r' < "$f" 2>/dev/null | grep -E '^[$][[:space:]]*'"${target_var}"'[[:space:]]*:' | head -n 1)
        if [ -n "$cmd_line" ]; then
          echo "$cmd_line" | cut -d':' -f2- | sed 's/^[[:space:]]*//'
          return 0
        fi
      done < <(find "${project_root}/.mux-prompter" -type f -name "*.md" -print0 2>/dev/null | sort -z)
    fi
  fi

  # 1. Check global _vars.txt
  if [ -f "$VARS_FILE" ]; then
    cmd_line=$(tr -d '\r' < "$VARS_FILE" 2>/dev/null | grep -E '^[$][[:space:]]*'"${target_var}"'[[:space:]]*:' | head -n 1)
    if [ -n "$cmd_line" ]; then
      echo "$cmd_line" | cut -d':' -f2- | sed 's/^[[:space:]]*//'
      return 0
    fi
  fi
  # 2. Check across all global markdown templates (including subdirectories)
  if [ -d "$TEMPLATES_DIR" ]; then
    while IFS= read -r -d '' f; do
      cmd_line=$(tr -d '\r' < "$f" 2>/dev/null | grep -E '^[$][[:space:]]*'"${target_var}"'[[:space:]]*:' | head -n 1)
      if [ -n "$cmd_line" ]; then
        echo "$cmd_line" | cut -d':' -f2- | sed 's/^[[:space:]]*//'
        return 0
      fi
    done < <(find "$TEMPLATES_DIR" -type f -name "*.md" -print0 2>/dev/null | sort -z)
  fi
  return 1
}

# Load prompt history options for fzf menu
load_history_options() {
  if [ -f "$HISTORY_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      # Skip empty lines or lines with only whitespace
      [[ "$line" =~ ^[[:space:]]*$ ]] && continue
      # Replace literal \n with space for a clean display title
      local clean_disp="${line//\\n/ }"
      if [ "${#clean_disp}" -gt 30 ]; then
        clean_disp="${clean_disp:0:30}..."
      fi
      printf '📜 %s\t%s\n' "$clean_disp" "$line"
    done < "$HISTORY_FILE"
  fi
}

# Save prompt to history file (limit to 50 items, remove duplicate)
save_to_history() {
  local text="$1"
  local escaped_text
  if command -v python3 &>/dev/null; then
    escaped_text=$(printf '%s' "$text" | python3 -c 'import sys
text = sys.stdin.read()
print(text.replace(r"\n", r"\\n").replace("\n", r"\n"), end="")
')
  else
    escaped_text=$(printf '%s' "$text" | awk '
      BEGIN { first = 1; out = "" }
      {
        line = $0
        gsub(/\\n/, "\\\\n", line)
        if (first) {
          out = line
          first = 0
        } else {
          out = out "\\n" line
        }
      }
      END { printf "%s", out }
    ')
  fi
  
  # Skip saving if the text is empty or contains only whitespace/newlines
  local check_content
  check_content=$(printf '%s' "$escaped_text" | sed -E 's/[[:space:]]|\\n//g')
  if [ -n "$check_content" ]; then
    mkdir -p "$(dirname "$HISTORY_FILE")"
    # Write new item and append existing items excluding duplicates atomically
    if [ -f "$HISTORY_FILE" ]; then
      local tmp_file="${HISTORY_FILE}.$$.tmp"
      (echo "$escaped_text"; grep -vxF -e "$escaped_text" -- "$HISTORY_FILE" 2>/dev/null || true) | head -n 50 > "$tmp_file"
      mv "$tmp_file" "$HISTORY_FILE"
    else
      echo "$escaped_text" > "$HISTORY_FILE"
    fi
  fi
}

# Get text from clipboard as fallback for selected text
get_clipboard_text() {
  if command -v pbpaste &>/dev/null; then
    pbpaste
  elif [ -n "$WAYLAND_DISPLAY" ] && command -v wl-paste &>/dev/null; then
    wl-paste 2>/dev/null
  elif command -v xclip &>/dev/null; then
    xclip -selection clipboard -o 2>/dev/null
  elif command -v xsel &>/dev/null; then
    xsel --clipboard --output 2>/dev/null
  elif command -v powershell.exe &>/dev/null; then
    # Fallback for WSL or Git Bash on Windows
    powershell.exe -NoProfile -Command Get-Clipboard 2>/dev/null | tr -d '\r'
  fi
}

# Detect a base branch (main/master/develop/trunk or origin/HEAD) different from current branch
resolve_git_base_branch() {
  local current_branch
  current_branch=$(safe_git branch --show-current 2>/dev/null)

  local origin_head
  origin_head=$(safe_git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)
  if [ -n "$origin_head" ]; then
    local origin_short="${origin_head#origin/}"
    if [ "$origin_short" != "$current_branch" ] && safe_git show-ref --verify --quiet "refs/heads/${origin_short}"; then
      echo "$origin_short"
      return 0
    fi
    if [ "$origin_short" != "$current_branch" ] || [ "$(safe_git rev-parse HEAD 2>/dev/null)" != "$(safe_git rev-parse "$origin_head" 2>/dev/null)" ]; then
      echo "$origin_head"
      return 0
    fi
  fi

  local candidate
  for candidate in main master develop trunk; do
    if [ "$candidate" != "$current_branch" ] && safe_git show-ref --verify --quiet "refs/heads/${candidate}"; then
      echo "$candidate"
      return 0
    fi
  done

  for candidate in origin/main origin/master origin/develop; do
    if safe_git show-ref --verify --quiet "refs/remotes/${candidate}"; then
      if [ "${candidate#origin/}" != "$current_branch" ] || [ "$(safe_git rev-parse HEAD 2>/dev/null)" != "$(safe_git rev-parse "$candidate" 2>/dev/null)" ]; then
        echo "$candidate"
        return 0
      fi
    fi
  done

  return 1
}

# Resolve git diff with unified 25-line preview truncation
resolve_git_diff_value() {
  local empty_msg="$1"
  local is_preview="$2"
  shift 2

  local diff_full
  diff_full=$(safe_git diff "$@" 2>/dev/null)
  if [ "$is_preview" == "true" ]; then
    if [ -z "$diff_full" ]; then
      printf '%s' "$empty_msg"
      return 0
    fi
    local line_count
    line_count=$(printf '%s\n' "$diff_full" | wc -l)
    if [ "$line_count" -gt 25 ]; then
      printf '%s\n...(truncated for preview)' "$(printf '%s\n' "$diff_full" | head -n 25)"
    else
      printf '%s' "$diff_full"
    fi
  else
    printf '%s' "$diff_full"
  fi
}

# Extract conflict hunks (with context) from all conflicted files
extract_git_conflicts() {
  local is_preview="$1"
  if ! safe_git rev-parse --is-inside-work-tree &>/dev/null; then
    printf '%s' "Not a git repository"
    return 0
  fi

  local git_root
  git_root=$(safe_git rev-parse --show-toplevel 2>/dev/null)
  local conflict_files=()
  while IFS= read -r -d '' rel_file; do
    [ -n "$rel_file" ] && conflict_files+=("$rel_file")
  done < <(safe_git diff --name-only --diff-filter=U -z 2>/dev/null)

  if [ "${#conflict_files[@]}" -eq 0 ]; then
    printf '%s' "No git merge conflicts detected"
    return 0
  fi

  local out=""
  for rel_file in "${conflict_files[@]}"; do
    local abs_file="${git_root}/${rel_file}"
    local section="=== ${rel_file} ==="
    if [ -f "$abs_file" ] && grep -q -E '^<<<<<<<' "$abs_file" 2>/dev/null; then
      local hunks
      hunks=$(awk '
        {
          lines[NR] = $0
        }
        /^<<<<<<</ {
          start = NR - 3
          if (start < 1) start = 1
          if (last_printed > 0 && start > last_printed + 1) print "--"
          if (start <= last_printed) start = last_printed + 1
          for (i = start; i <= NR; i++) {
            print lines[i]
            last_printed = i
          }
          in_conflict = 1
          post = 0
          next
        }
        in_conflict {
          print $0
          last_printed = NR
          if (/^>>>>>>>/) {
            in_conflict = 0
            post = 3
          }
          next
        }
        post > 0 {
          print $0
          last_printed = NR
          post--
        }
      ' "$abs_file")
      section="${section}"$'\n'"${hunks}"
    else
      section="${section}"$'\n'"(conflict without inline markers; check git status)"
    fi
    if [ -n "$out" ]; then
      out="${out}"$'\n\n'"${section}"
    else
      out="${section}"
    fi
  done

  if [ "$is_preview" == "true" ]; then
    local line_count
    line_count=$(printf '%s\n' "$out" | wc -l)
    if [ "$line_count" -gt 25 ]; then
      printf '%s\n...(truncated for preview)' "$(printf '%s\n' "$out" | head -n 25)"
      return 0
    fi
  fi
  printf '%s' "$out"
}

# List changed files (working tree, index, untracked, and current branch vs base)
list_git_changed_files() {
  local all_files=()
  local skip_next=0
  local rec
  while IFS= read -r -d '' rec; do
    if [ "$skip_next" -eq 1 ]; then
      skip_next=0
      continue
    fi
    [ -z "$rec" ] && continue
    local xy="${rec:0:2}"
    local p="${rec:3}"
    [ -n "$p" ] && all_files+=("$p")
    if [[ "$xy" == *R* ]] || [[ "$xy" == *C* ]]; then
      skip_next=1
    fi
  done < <(safe_git status --porcelain -uall -z 2>/dev/null)

  local base_branch
  base_branch=$(resolve_git_base_branch 2>/dev/null)
  if [ -n "$base_branch" ]; then
    local bf
    while IFS= read -r -d '' bf; do
      [ -n "$bf" ] && all_files+=("$bf")
    done < <(safe_git diff --name-only -z "${base_branch}...HEAD" 2>/dev/null)
  fi

  if [ "${#all_files[@]}" -gt 0 ]; then
    printf '%s\n' "${all_files[@]}" | awk 'NF && !seen[$0]++'
  fi
}

# Interactive fzf chooser for git commits (returns short commit SHA)
choose_git_commit() {
  local commits
  commits=$(safe_git log -n 200 --oneline --decorate 2>/dev/null)
  if [ -z "$commits" ]; then
    echo "No git commits found." >&2
    return 1
  fi
  local preview_cmd selected_line
  # fzf preview evaluates $1 in a subshell
  # shellcheck disable=SC2016
  preview_cmd='bash -c '\''git --no-pager show --stat --color=always "$1" 2>/dev/null; echo "---"; git --no-pager show --color=always "$1" 2>/dev/null | head -n 80'\'' _ {1}'
  selected_line=$(printf '%s\n' "$commits" | fzf \
    --layout=reverse \
    --header="Select a git commit:" \
    --preview="$preview_cmd" \
    --preview-window=right:50%:wrap)
  if [ -z "$selected_line" ]; then
    echo "Cancelled git commit selection." >&2
    return 1
  fi
  printf '%s' "$selected_line" | awk '{print $1}'
}

# Extract a multiplexer pane ID from a formatted mux_list_panes entry
extract_pane_id_from_line() {
  local line="$1"
  local clean_line="${line% \[current\]}"
  local pid=""
  if [[ "$clean_line" =~ ^Pane[[:space:]]+([a-zA-Z0-9_-]+) ]]; then
    pid="${BASH_REMATCH[1]}"
  elif [[ "$clean_line" == *"|"* ]]; then
    local lhs rhs rhs_first
    lhs="${clean_line%%|*}"
    rhs="${clean_line#*|}"
    rhs_first=$(printf '%s' "$rhs" | awk '{print $1}')
    if [[ "$rhs_first" =~ ^(%[0-9]+|terminal_[0-9]+|surface:[a-zA-Z0-9_-]+|[a-zA-Z0-9_-]+:p[a-zA-Z0-9_-]+)$ ]]; then
      pid="$rhs_first"
    else
      pid=$(printf '%s' "$rhs" | grep -oE "(%[0-9]+|terminal_[0-9]+|surface:[a-zA-Z0-9_-]+|[a-zA-Z0-9_-]+:p[a-zA-Z0-9_-]+)" | head -n 1)
    fi
    if [ -z "$pid" ]; then
      pid=$(printf '%s' "$lhs" | grep -oE "(%[0-9]+|terminal_[0-9]+|surface:[a-zA-Z0-9_-]+|[a-zA-Z0-9_-]+:p[a-zA-Z0-9_-]+)" | head -n 1)
    fi
  else
    pid=$(printf '%s' "$clean_line" | grep -oE "(%[0-9]+|terminal_[0-9]+|surface:[a-zA-Z0-9_-]+|[a-zA-Z0-9_-]+:p[a-zA-Z0-9_-]+)" | head -n 1)
  fi
  if [ -z "$pid" ]; then
    pid=$(printf '%s' "$clean_line" | awk -F'|' '{print $1}' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^Surface[[:space:]]*//')
  fi
  printf '%s' "$pid"
}

# Put other panes first and mark the current target pane at the end with [current]
format_pane_choose_options() {
  local raw_options="$1"
  local current_pid="${2:-$TARGET_PANE_ID}"
  local others=""
  local current_lines=""
  local line pid

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    pid=$(extract_pane_id_from_line "$line")
    if [ -n "$current_pid" ] && [ "$current_pid" != "current" ] && [ "$pid" = "$current_pid" ]; then
      current_lines+="${line} [current]"$'\n'
    else
      others+="${line}"$'\n'
    fi
  done <<< "$raw_options"

  printf '%s%s' "$others" "$current_lines"
}

# Choose pane-picker fzf preview layout based on terminal width to avoid truncating pane labels/headers
get_pane_preview_window() {
  local cols=""
  if [ -r /dev/tty ]; then
    cols=$({ stty size </dev/tty; } 2>/dev/null | awk '{print $2}')
  fi
  if [ -z "$cols" ] && [ -n "${COLUMNS:-}" ]; then
    cols="$COLUMNS"
  fi
  if [ -z "$cols" ] && command -v tput &>/dev/null; then
    cols=$(tput cols 2>/dev/null || true)
  fi
  if [[ "$cols" =~ ^[0-9]+$ ]] && [ "$cols" -ge 110 ]; then
    echo "right:55%:wrap"
  else
    echo "down:50%:wrap"
  fi
}

# Prompt user to pick a pane (with live log preview) and return cleaned logs or error excerpts
choose_pane_logs() {
  local mode="$1"
  local lines="${2:-100}"
  local header="$3"

  local pane_options
  pane_options=$(mux_list_panes)
  if [ -z "$pane_options" ]; then
    echo "No other panes found." >&2
    printf '%s' "No other panes"
    return 0
  fi

  local formatted_options preview_win selected_pane_line
  formatted_options=$(format_pane_choose_options "$pane_options" "$TARGET_PANE_ID")
  preview_win=$(get_pane_preview_window)
  selected_pane_line=$(printf '%s\n' "$formatted_options" | fzf \
    --layout=reverse \
    --header="$header" \
    --preview="bash \"$SCRIPT_PATH\" --preview-pane {}" \
    --preview-window="$preview_win")

  if [ -z "$selected_pane_line" ]; then
    echo "Cancelled pane selection." >&2
    return 1
  fi

  local selected_pane_id
  selected_pane_id=$(extract_pane_id_from_line "$selected_pane_line")
  local raw_logs cleaned_logs
  raw_logs=$(mux_read_pane_logs "$selected_pane_id" "$lines")
  cleaned_logs=$(printf '%s' "$raw_logs" | clean_pane_logs)

  if [ "$mode" == "errors" ]; then
    extract_error_logs "$cleaned_logs" "No errors found in the last ${lines} lines of pane ${selected_pane_id}."
  else
    printf '%s' "$cleaned_logs"
  fi
}

# Prompt user to pick multiple panes (with live log preview) and aggregate their cleaned logs or error excerpts
choose_multi_pane_logs() {
  local mode="$1"
  local lines="${2:-100}"
  local header="$3"

  local pane_options
  pane_options=$(mux_list_panes)
  if [ -z "$pane_options" ]; then
    echo "No other panes found." >&2
    printf '%s' "No other panes"
    return 0
  fi

  local formatted_options preview_win selected_panes_lines
  formatted_options=$(format_pane_choose_options "$pane_options" "$TARGET_PANE_ID")
  preview_win=$(get_pane_preview_window)
  selected_panes_lines=$(printf '%s\n' "$formatted_options" | fzf \
    --layout=reverse \
    -m \
    --header="$header" \
    --preview="bash \"$SCRIPT_PATH\" --preview-pane {}" \
    --preview-window="$preview_win")

  if [ -z "$selected_panes_lines" ]; then
    echo "Cancelled pane selection." >&2
    return 1
  fi

  local out=""
  local line clean_line pid raw_logs cleaned_logs body section
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    clean_line="${line% \[current\]}"
    pid=$(extract_pane_id_from_line "$line")
    [ -z "$pid" ] && continue
    raw_logs=$(mux_read_pane_logs "$pid" "$lines")
    cleaned_logs=$(printf '%s' "$raw_logs" | clean_pane_logs)
    if [ "$mode" == "errors" ]; then
      body=$(extract_error_logs "$cleaned_logs" "No errors found in the last ${lines} lines of pane ${pid}.")
    else
      body="${cleaned_logs:-(No pane output)}"
    fi
    section="=== Pane: ${pid} (${clean_line}) ==="$'\n'"${body}"
    if [ -n "$out" ]; then
      out="${out}"$'\n\n'"${section}"
    else
      out="${section}"
    fi
  done <<< "$selected_panes_lines"

  printf '%s' "$out"
}

# Prompt user to pick a destination pane for inter-agent handoff (returns pane ID)
choose_target_pane() {
  local header="${1:-Select destination pane for handoff:}"
  local pane_options
  pane_options=$(mux_list_panes)
  if [ -z "$pane_options" ]; then
    echo "No other panes found." >&2
    return 1
  fi

  local formatted_options preview_win selected_pane_line
  formatted_options=$(format_pane_choose_options "$pane_options" "$TARGET_PANE_ID")
  preview_win=$(get_pane_preview_window)
  selected_pane_line=$(printf '%s\n' "$formatted_options" | fzf \
    --layout=reverse \
    --header="$header" \
    --preview="bash \"$SCRIPT_PATH\" --preview-pane {}" \
    --preview-window="$preview_win")

  if [ -z "$selected_pane_line" ]; then
    echo "Cancelled target pane selection." >&2
    return 1
  fi

  local dest_pid
  dest_pid=$(extract_pane_id_from_line "$selected_pane_line")
  if [ -z "$dest_pid" ]; then
    echo "Could not resolve destination pane ID." >&2
    return 1
  fi
  printf '%s' "$dest_pid"
}

# Format `git worktree list --porcelain` entries as tab-delimited fzf options: "marker[label] path<TAB>path"
# Optional arg: "--no-bare" omits bare repository entries.
format_git_worktree_options() {
  local skip_bare="0"
  if [ "${1:-}" = "--no-bare" ]; then
    skip_bare="1"
  fi

  local porcelain_out
  porcelain_out=$(safe_git worktree list --porcelain 2>/dev/null)
  if [ -z "$porcelain_out" ]; then
    return 1
  fi

  local current_wt=""
  current_wt=$(safe_git rev-parse --show-toplevel 2>/dev/null)
  if [ -n "$current_wt" ] && [ -d "$current_wt" ]; then
    current_wt=$(cd "$current_wt" 2>/dev/null && pwd -P)
  fi

  printf '%s\n' "$porcelain_out" | CUR_WT="$current_wt" SKIP_BARE="$skip_bare" awk '
    BEGIN {
      cur = ENVIRON["CUR_WT"]
      skip_bare = ENVIRON["SKIP_BARE"]
    }
    function flush_entry() {
      if (path == "") return
      if (is_bare && skip_bare == "1") {
        path = ""; head = ""; branch = ""; is_bare = 0; is_detached = 0
        return
      }
      if (is_bare) {
        label = "bare"
      } else if (branch != "") {
        sub(/^refs\/heads\//, "", branch)
        label = branch
      } else if (is_detached) {
        label = "detached" (head != "" ? " @ " substr(head, 1, 7) : "")
      } else {
        label = "unknown"
      }
      marker = (cur != "" && path == cur) ? "* " : "  "
      printf "%s[%s] %s\t%s\n", marker, label, path, path
      path = ""; head = ""; branch = ""; is_bare = 0; is_detached = 0
    }
    /^worktree / { flush_entry(); path = substr($0, 10); next }
    /^HEAD /     { head = substr($0, 6); next }
    /^branch /   { branch = substr($0, 8); next }
    /^bare$/     { is_bare = 1; next }
    /^detached$/ { is_detached = 1; next }
    /^[[:space:]]*$/ { flush_entry(); next }
    END { flush_entry() }
  '
}

# Collect diff and untracked file list for a single git worktree path
collect_worktree_diff() {
  local wt_path="$1"
  if [ ! -d "$wt_path" ]; then
    printf '=== Worktree: %s ===\n(directory missing)' "$wt_path"
    return 0
  fi
  if [ "$(safe_git -C "$wt_path" rev-parse --is-bare-repository 2>/dev/null)" = "true" ]; then
    printf '=== Worktree: [bare] %s ===\n(bare repository)' "$wt_path"
    return 0
  fi
  if [ "$(safe_git -C "$wt_path" rev-parse --is-inside-work-tree 2>/dev/null)" != "true" ]; then
    printf '=== Worktree: %s ===\n(not a git worktree)' "$wt_path"
    return 0
  fi

  local branch_label
  branch_label=$(safe_git -C "$wt_path" branch --show-current 2>/dev/null)
  if [ -z "$branch_label" ]; then
    local short_head
    short_head=$(safe_git -C "$wt_path" rev-parse --short HEAD 2>/dev/null || true)
    branch_label="${short_head:+detached @ ${short_head}}"
    branch_label="${branch_label:-unknown}"
  fi

  local diff_out=""
  if safe_git -C "$wt_path" rev-parse --verify HEAD &>/dev/null; then
    diff_out=$(safe_git -C "$wt_path" diff HEAD 2>/dev/null)
  else
    local cached_d unstaged_d
    cached_d=$(safe_git -C "$wt_path" diff --cached 2>/dev/null)
    unstaged_d=$(safe_git -C "$wt_path" diff 2>/dev/null)
    diff_out="$cached_d"
    if [ -n "$unstaged_d" ]; then
      diff_out="${diff_out:+${diff_out}$'\n'}${unstaged_d}"
    fi
  fi

  local untracked
  untracked=$(safe_git -C "$wt_path" ls-files --others --exclude-standard 2>/dev/null)

  local section="=== Worktree: [${branch_label}] ${wt_path} ==="
  if [ -n "$diff_out" ]; then
    section="${section}"$'\n'"${diff_out}"
  fi
  if [ -n "$untracked" ]; then
    section="${section}"$'\n'"--- Untracked files ---"$'\n'"${untracked}"
  fi
  if [ -z "$diff_out" ] && [ -z "$untracked" ]; then
    section="${section}"$'\n'"(no working tree changes)"
  fi
  printf '%s' "$section"
}

# Collect a summary of all non-bare git worktrees (branch, status, recent commits)
collect_git_worktrees_summary() {
  local is_preview="$1"
  local wt_options
  wt_options=$(format_git_worktree_options --no-bare 2>/dev/null) || {
    printf '%s' "Not inside a git repository or no worktrees found"
    return 0
  }
  if [ -z "$wt_options" ]; then
    printf '%s' "No non-bare git worktrees found"
    return 0
  fi

  local out=""
  local line display_part wt_path status_out log_out section
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    display_part=$(printf '%s' "$line" | awk -F'\t' '{print $1}' | sed 's/^[[:space:]]*//')
    wt_path=$(printf '%s' "$line" | awk -F'\t' '{print $NF}')
    if [ -d "$wt_path" ]; then
      status_out=$(safe_git -C "$wt_path" status -sb 2>/dev/null)
      log_out=$(safe_git -C "$wt_path" log -n 3 --oneline --decorate 2>/dev/null)
      section="=== Worktree: ${display_part} ==="$'\n'"${status_out}"
      if [ -n "$log_out" ]; then
        section="${section}"$'\n'"Recent commits:"$'\n'"${log_out}"
      fi
    else
      section="=== Worktree: ${display_part} ==="$'\n'"(directory missing)"
    fi
    if [ -n "$out" ]; then
      out="${out}"$'\n\n'"${section}"
    else
      out="${section}"
    fi
  done <<< "$wt_options"

  if [ -z "$out" ]; then
    printf '%s' "No non-bare git worktrees found"
    return 0
  fi

  if [ "$is_preview" == "true" ]; then
    local line_count
    line_count=$(printf '%s\n' "$out" | wc -l)
    if [ "$line_count" -gt 25 ]; then
      printf '%s\n...(truncated for preview)' "$(printf '%s\n' "$out" | head -n 25)"
      return 0
    fi
  fi

  printf '%s' "$out"
}

# Collect structured inter-agent handoff context (workspace, git state, recent commits, diff stat, originating pane logs)
collect_handoff_context() {
  local is_preview="$1"
  local cur_cwd
  cur_cwd=$(pwd -P 2>/dev/null || echo "$PWD")

  local out="=== Handoff Context ==="$'\n'"Workspace: ${cur_cwd}"
  if [ -n "$TARGET_PANE_ID" ] && [ "$TARGET_PANE_ID" != "current" ]; then
    out="${out}"$'\n'"Source Pane: ${TARGET_PANE_ID}"
  fi

  if safe_git rev-parse --is-inside-work-tree &>/dev/null; then
    local cur_branch status_short recent_log diff_stat staged_stat
    cur_branch=$(safe_git branch --show-current 2>/dev/null)
    if [ -z "$cur_branch" ]; then
      local short_head
      short_head=$(safe_git rev-parse --short HEAD 2>/dev/null || true)
      cur_branch="${short_head:+detached @ ${short_head}}"
      cur_branch="${cur_branch:-detached}"
    fi
    out="${out}"$'\n'"Branch: ${cur_branch}"

    status_short=$(safe_git status -s 2>/dev/null)
    if [ -n "$status_short" ]; then
      out="${out}"$'\n\n'"--- Git Status ---"$'\n'"${status_short}"
    fi

    recent_log=$(safe_git log -n 5 --oneline 2>/dev/null)
    if [ -n "$recent_log" ]; then
      out="${out}"$'\n\n'"--- Recent Commits ---"$'\n'"${recent_log}"
    fi

    diff_stat=$(safe_git diff --stat 2>/dev/null)
    staged_stat=$(safe_git diff --cached --stat 2>/dev/null)
    if [ -n "$staged_stat" ] || [ -n "$diff_stat" ]; then
      out="${out}"$'\n\n'"--- Diff Stat ---"
      [ -n "$staged_stat" ] && out="${out}"$'\n'"(staged)"$'\n'"${staged_stat}"
      [ -n "$diff_stat" ] && out="${out}"$'\n'"(unstaged)"$'\n'"${diff_stat}"
    fi
  fi

  if [ "$is_preview" == "true" ]; then
    out="${out}"$'\n\n'"--- Source Pane Logs ---"$'\n'"[Originating pane logs (last 30 lines)]"
    local line_count
    line_count=$(printf '%s\n' "$out" | wc -l)
    if [ "$line_count" -gt 25 ]; then
      printf '%s\n...(truncated for preview)' "$(printf '%s\n' "$out" | head -n 25)"
      return 0
    fi
  else
    local src_logs
    src_logs=$(mux_read_pane_logs "$TARGET_PANE_ID" 30 | clean_pane_logs)
    if [ -n "$src_logs" ]; then
      out="${out}"$'\n\n'"--- Source Pane Logs (last 30 lines) ---"$'\n'"${src_logs}"
    fi
  fi

  printf '%s' "$out"
}

# Resolve all placeholders using non-recursive sentinel substitution
resolve_placeholders() {
  local prompt="$1"
  local is_preview="$2" # "true" or "false"

  local nonce="MUXPH_${$}_${RANDOM}"
  local tokens=()
  local values=()

  # 1. Interactive variables {{var:name}}
  local vars
  vars=$(echo "$prompt" | grep -oE "\{\{var:[a-zA-Z0-9_]+\}\}" | sort -u)
  for v in $vars; do
    local var_name
    var_name=$(echo "$v" | sed -E 's/\{\{var:([a-zA-Z0-9_]+)\}\}/\1/')
    local tok="__${nonce}_VAR_${var_name}__"
    prompt=$(safe_replace "$prompt" "$v" "$tok")

    local user_val=""
    if [ "$is_preview" == "true" ]; then
      user_val="[Enter value for $var_name]"
    else
      local cmd
      cmd=$(get_var_cmd "$var_name")
      if [ -n "$cmd" ]; then
        local candidates
        candidates=$(eval "$cmd" 2>/dev/null)
        if [ -n "$candidates" ]; then
          local fzf_status=0
          user_val=$(echo "$candidates" | fzf --layout=reverse --header="Select value for $var_name (Esc to enter manually):") || fzf_status=$?
          if [ "$fzf_status" -eq 130 ]; then
            user_val=""
          fi
        fi
      fi
      if [ -z "$user_val" ]; then
        echo -n "Enter value for [$var_name]: " >&2
        read -r user_val
      fi
    fi
    tokens+=("$tok")
    values+=("$user_val")
  done

  # 1.5. {{pane:target}} (resolve destination pane early, before interactive {{input}}, so cancellation never discards typed input)
  if [[ "$prompt" == *"{{pane:target}}"* ]]; then
    if [ "$is_preview" != "true" ] && [[ "$prompt" == *"{{panes:choose}}"* ]]; then
      echo "Error: {{pane:target}} and {{panes:choose}} cannot be combined in the same template." >&2
      exit 0
    fi
    local tok_nl="__${nonce}_PANETARGET_NL__"
    local tok_inline="__${nonce}_PANETARGET__"
    local has_nl=0 has_inline=0
    while [[ "$prompt" == "{{pane:target}}"$'\n'* ]]; do
      prompt="${tok_nl}${prompt#"{{pane:target}}"$'\n'}"
      has_nl=1
    done
    while [[ "$prompt" == *"${tok_nl}{{pane:target}}"$'\n'* ]]; do
      prompt=$(safe_replace "$prompt" "${tok_nl}{{pane:target}}"$'\n' "${tok_nl}${tok_nl}")
      has_nl=1
    done
    while [[ "$prompt" == *$'\n'"{{pane:target}}"$'\n'* ]]; do
      prompt=$(safe_replace "$prompt" $'\n'"{{pane:target}}"$'\n' $'\n'"${tok_nl}")
      has_nl=1
      while [[ "$prompt" == *"${tok_nl}{{pane:target}}"$'\n'* ]]; do
        prompt=$(safe_replace "$prompt" "${tok_nl}{{pane:target}}"$'\n' "${tok_nl}${tok_nl}")
      done
    done
    if [[ "$prompt" == *"{{pane:target}}"* ]]; then
      prompt=$(safe_replace "$prompt" "{{pane:target}}" "$tok_inline")
      has_inline=1
    fi
    if [ "$is_preview" == "true" ]; then
      if [ "$has_nl" -eq 1 ]; then
        tokens+=("$tok_nl")
        values+=("[Destination pane: choose on confirm]"$'\n')
      fi
      if [ "$has_inline" -eq 1 ]; then
        tokens+=("$tok_inline")
        values+=("[Destination pane: choose on confirm]")
      fi
    else
      local dest_pid
      dest_pid=$(choose_target_pane "Select destination pane for handoff:") || exit 0
      if [ -z "$dest_pid" ]; then
        echo "Could not resolve destination pane ID." >&2
        exit 0
      fi
      TARGET_PANES=("$dest_pid")
      if [ "$has_nl" -eq 1 ]; then
        tokens+=("$tok_nl")
        values+=("")
      fi
      if [ "$has_inline" -eq 1 ]; then
        tokens+=("$tok_inline")
        values+=("")
      fi
    fi
  fi

  # 2. {{input}}
  if [[ "$prompt" == *"{{input}}"* ]]; then
    local tok="__${nonce}_INPUT__"
    prompt=$(safe_replace "$prompt" "{{input}}" "$tok")
    local user_input=""
    if [ "$is_preview" == "true" ]; then
      user_input="[Your custom input]"
    else
      echo "Enter your custom question/prompt (press Ctrl+D when finished):" >&2
      user_input=$(cat)
    fi
    tokens+=("$tok")
    values+=("$user_input")
  fi

  # 3. Git placeholders
  if [[ "$prompt" == *"{{git_diff:staged}}"* ]]; then
    local tok="__${nonce}_GITDIFFSTAGED__"
    prompt=$(safe_replace "$prompt" "{{git_diff:staged}}" "$tok")
    local diff_val
    diff_val=$(resolve_git_diff_value "No staged git changes" "$is_preview" --cached)
    tokens+=("$tok")
    values+=("$diff_val")
  fi

  if [[ "$prompt" == *"{{git_diff:branch}}"* ]]; then
    local tok="__${nonce}_GITDIFFBRANCH__"
    prompt=$(safe_replace "$prompt" "{{git_diff:branch}}" "$tok")
    local diff_val=""
    local base_branch
    base_branch=$(resolve_git_base_branch 2>/dev/null)
    if [ -n "$base_branch" ]; then
      diff_val=$(resolve_git_diff_value "No branch diff changes" "$is_preview" "${base_branch}...HEAD")
    else
      diff_val="No base branch found"
    fi
    tokens+=("$tok")
    values+=("$diff_val")
  fi

  if [[ "$prompt" == *"{{git_diff}}"* ]]; then
    local tok="__${nonce}_GITDIFF__"
    prompt=$(safe_replace "$prompt" "{{git_diff}}" "$tok")
    local diff_val
    diff_val=$(resolve_git_diff_value "No git changes" "$is_preview")
    tokens+=("$tok")
    values+=("$diff_val")
  fi

  if [[ "$prompt" == *"{{git_log:branch}}"* ]]; then
    local tok="__${nonce}_GITLOGBRANCH__"
    prompt=$(safe_replace "$prompt" "{{git_log:branch}}" "$tok")
    local log_val=""
    local base_branch
    base_branch=$(resolve_git_base_branch 2>/dev/null)
    if [ -n "$base_branch" ]; then
      log_val=$(safe_git log --oneline "${base_branch}..HEAD" 2>/dev/null)
      if [ -z "$log_val" ]; then
        log_val="No branch commits"
      fi
    else
      log_val="No base branch found"
    fi
    tokens+=("$tok")
    values+=("$log_val")
  fi

  if [[ "$prompt" == *"{{git_log}}"* ]]; then
    local tok="__${nonce}_GITLOG__"
    prompt=$(safe_replace "$prompt" "{{git_log}}" "$tok")
    local log_val
    log_val=$(safe_git log -n 10 --oneline 2>/dev/null)
    if [ -z "$log_val" ]; then
      log_val="No git commits found"
    fi
    tokens+=("$tok")
    values+=("$log_val")
  fi

  if [[ "$prompt" == *"{{git_status}}"* ]]; then
    local tok="__${nonce}_GITSTATUS__"
    prompt=$(safe_replace "$prompt" "{{git_status}}" "$tok")
    local status_val
    status_val=$(safe_git status -s 2>/dev/null || echo "Not a git repo")
    tokens+=("$tok")
    values+=("$status_val")
  fi

  if [[ "$prompt" == *"{{git_branch:choose}}"* ]]; then
    local tok="__${nonce}_GITBRANCHCHOOSE__"
    prompt=$(safe_replace "$prompt" "{{git_branch:choose}}" "$tok")
    local branch_val=""
    if [ "$is_preview" == "true" ]; then
      branch_val="[Selected git branch]"
    else
      local branches
      branches=$(safe_git for-each-ref --sort=-committerdate --format='%(refname:short)' refs/heads refs/remotes 2>/dev/null | grep -v -E '^origin/HEAD$|/HEAD$')
      if [ -z "$branches" ]; then
        echo "No git branches found." >&2
        exit 0
      fi
      local preview_cmd
      # fzf preview evaluates $1 in a subshell
      # shellcheck disable=SC2016
      preview_cmd='bash -c '\''git --no-pager log -n 20 --oneline --graph --decorate --color=always "$1" 2>/dev/null'\'' _ {}'
      branch_val=$(printf '%s\n' "$branches" | fzf \
        --layout=reverse \
        --header="Select a git branch:" \
        --preview="$preview_cmd" \
        --preview-window=right:50%:wrap)
      if [ -z "$branch_val" ]; then
        echo "Cancelled git branch selection." >&2
        exit 0
      fi
    fi
    tokens+=("$tok")
    values+=("$branch_val")
  fi

  if [[ "$prompt" == *"{{git_branch}}"* ]]; then
    local tok="__${nonce}_GITBRANCH__"
    prompt=$(safe_replace "$prompt" "{{git_branch}}" "$tok")
    local branch_val
    branch_val=$(safe_git branch --show-current 2>/dev/null || echo "no-branch")
    tokens+=("$tok")
    values+=("$branch_val")
  fi

  if [[ "$prompt" == *"{{git_commit:diff}}"* ]]; then
    local tok="__${nonce}_GITCOMMITDIFF__"
    prompt=$(safe_replace "$prompt" "{{git_commit:diff}}" "$tok")
    local commit_diff_val=""
    if [ "$is_preview" == "true" ]; then
      commit_diff_val="[Diff of selected git commit]"
    else
      local selected_sha
      selected_sha=$(choose_git_commit) || exit 0
      commit_diff_val=$(safe_git show "$selected_sha" 2>/dev/null)
    fi
    tokens+=("$tok")
    values+=("$commit_diff_val")
  fi

  if [[ "$prompt" == *"{{git_commit}}"* ]]; then
    local tok="__${nonce}_GITCOMMIT__"
    prompt=$(safe_replace "$prompt" "{{git_commit}}" "$tok")
    local commit_val=""
    if [ "$is_preview" == "true" ]; then
      commit_val="[Selected git commit hash]"
    else
      commit_val=$(choose_git_commit) || exit 0
    fi
    tokens+=("$tok")
    values+=("$commit_val")
  fi

  if [[ "$prompt" == *"{{git_conflicts}}"* ]]; then
    local tok="__${nonce}_GITCONFLICTS__"
    prompt=$(safe_replace "$prompt" "{{git_conflicts}}" "$tok")
    local conflicts_val
    conflicts_val=$(extract_git_conflicts "$is_preview")
    tokens+=("$tok")
    values+=("$conflicts_val")
  fi

  if [[ "$prompt" == *"{{git_changed_file}}"* ]]; then
    local tok="__${nonce}_GITCHANGEDFILE__"
    prompt=$(safe_replace "$prompt" "{{git_changed_file}}" "$tok")
    local changed_file_val=""
    if [ "$is_preview" == "true" ]; then
      changed_file_val="[Path of selected changed file]"
    else
      if ! safe_git rev-parse --is-inside-work-tree &>/dev/null; then
        echo "Not inside a git repository." >&2
        exit 0
      fi
      local git_root changed_files
      git_root=$(safe_git rev-parse --show-toplevel 2>/dev/null)
      changed_files=$(list_git_changed_files)
      if [ -z "$changed_files" ]; then
        echo "No changed files found." >&2
        exit 0
      fi
      local preview_cmd
      # fzf preview evaluates variables and $1 in a subshell
      # shellcheck disable=SC2016
      preview_cmd='bash -c '\''root="$PROMPTER_GIT_ROOT"; f="$1"; d=$(git --no-pager -C "$root" diff -- "$f" 2>/dev/null); dc=$(git --no-pager -C "$root" diff --cached -- "$f" 2>/dev/null); if [ -n "$d" ] || [ -n "$dc" ]; then [ -n "$dc" ] && echo "=== Staged ===" && printf "%s\n" "$dc"; [ -n "$d" ] && echo "=== Unstaged ===" && printf "%s\n" "$d"; elif [ -f "$root/$f" ]; then head -n 60 "$root/$f"; else echo "(deleted or missing)"; fi'\'' _ {}'
      changed_file_val=$(printf '%s\n' "$changed_files" | PROMPTER_GIT_ROOT="$git_root" fzf \
        --layout=reverse \
        --header="Select a changed file:" \
        --preview="$preview_cmd" \
        --preview-window=right:50%:wrap)
      if [ -z "$changed_file_val" ]; then
        echo "Cancelled changed file selection." >&2
        exit 0
      fi
    fi
    tokens+=("$tok")
    values+=("$changed_file_val")
  fi

  if [[ "$prompt" == *"{{git_worktrees:summary}}"* ]]; then
    local tok="__${nonce}_GITWORKTREESSUMMARY__"
    prompt=$(safe_replace "$prompt" "{{git_worktrees:summary}}" "$tok")
    local wt_summary_val
    wt_summary_val=$(collect_git_worktrees_summary "$is_preview")
    tokens+=("$tok")
    values+=("$wt_summary_val")
  fi

  if [[ "$prompt" == *"{{git_worktrees:diff}}"* ]]; then
    local tok="__${nonce}_GITWORKTREESDIFF__"
    prompt=$(safe_replace "$prompt" "{{git_worktrees:diff}}" "$tok")
    local wts_diff_val=""
    if [ "$is_preview" == "true" ]; then
      wts_diff_val="[Aggregated diffs from selected git worktrees]"
    else
      local wt_options
      wt_options=$(format_git_worktree_options --no-bare 2>/dev/null) || wt_options=""
      if [ -z "$wt_options" ]; then
        echo "Not inside a git repository or no worktrees found." >&2
        exit 0
      fi
      local preview_cmd selected_wt_lines
      # fzf preview evaluates $1 in a subshell
      # shellcheck disable=SC2016
      preview_cmd='bash -c '\''if [ -d "$1" ]; then git --no-pager -C "$1" status -sb 2>/dev/null || echo "(bare repository)"; echo "---"; if git --no-pager -C "$1" rev-parse --verify HEAD >/dev/null 2>&1; then git --no-pager -C "$1" diff --stat HEAD 2>/dev/null; else git --no-pager -C "$1" diff --cached --stat 2>/dev/null; git --no-pager -C "$1" diff --stat 2>/dev/null; fi; else echo "(directory missing)"; fi'\'' _ {2}'
      selected_wt_lines=$(printf '%s\n' "$wt_options" | fzf \
        --layout=reverse \
        -m \
        --delimiter=$'\t' \
        --with-nth=1 \
        --header="Select git worktrees to aggregate diffs (Tab to multi-select, Enter to confirm):" \
        --preview="$preview_cmd" \
        --preview-window=right:50%:wrap)
      if [ -z "$selected_wt_lines" ]; then
        echo "Cancelled git worktree selection." >&2
        exit 0
      fi
      local wt_line wt_p wt_sec
      while IFS= read -r wt_line; do
        [ -z "$wt_line" ] && continue
        wt_p=$(printf '%s' "$wt_line" | awk -F'\t' '{print $NF}')
        wt_sec=$(collect_worktree_diff "$wt_p")
        if [ -n "$wts_diff_val" ]; then
          wts_diff_val="${wts_diff_val}"$'\n\n'"${wt_sec}"
        else
          wts_diff_val="${wt_sec}"
        fi
      done <<< "$selected_wt_lines"
    fi
    tokens+=("$tok")
    values+=("$wts_diff_val")
  fi

  if [[ "$prompt" == *"{{git_worktree:diff}}"* ]]; then
    local tok="__${nonce}_GITWORKTREEDIFF__"
    prompt=$(safe_replace "$prompt" "{{git_worktree:diff}}" "$tok")
    local wt_diff_val=""
    if [ "$is_preview" == "true" ]; then
      wt_diff_val="[Diff of selected git worktree]"
    else
      local wt_options
      wt_options=$(format_git_worktree_options --no-bare 2>/dev/null) || wt_options=""
      if [ -z "$wt_options" ]; then
        echo "Not inside a git repository or no worktrees found." >&2
        exit 0
      fi
      local preview_cmd selected_wt_line
      # fzf preview evaluates $1 in a subshell
      # shellcheck disable=SC2016
      preview_cmd='bash -c '\''if [ -d "$1" ]; then git --no-pager -C "$1" status -sb 2>/dev/null || echo "(bare repository)"; echo "---"; if git --no-pager -C "$1" rev-parse --verify HEAD >/dev/null 2>&1; then git --no-pager -C "$1" diff --stat HEAD 2>/dev/null; else git --no-pager -C "$1" diff --cached --stat 2>/dev/null; git --no-pager -C "$1" diff --stat 2>/dev/null; fi; else echo "(directory missing)"; fi'\'' _ {2}'
      selected_wt_line=$(printf '%s\n' "$wt_options" | fzf \
        --layout=reverse \
        --delimiter=$'\t' \
        --with-nth=1 \
        --header="Select a git worktree to import diff from:" \
        --preview="$preview_cmd" \
        --preview-window=right:50%:wrap)
      if [ -z "$selected_wt_line" ]; then
        echo "Cancelled git worktree selection." >&2
        exit 0
      fi
      local wt_p
      wt_p=$(printf '%s' "$selected_wt_line" | awk -F'\t' '{print $NF}')
      wt_diff_val=$(collect_worktree_diff "$wt_p")
    fi
    tokens+=("$tok")
    values+=("$wt_diff_val")
  fi

  if [[ "$prompt" == *"{{git_worktree}}"* ]]; then
    local tok="__${nonce}_GITWORKTREE__"
    prompt=$(safe_replace "$prompt" "{{git_worktree}}" "$tok")
    local wt_val=""
    if [ "$is_preview" == "true" ]; then
      wt_val="[Path of selected git worktree]"
    else
      local wt_options
      wt_options=$(format_git_worktree_options 2>/dev/null) || wt_options=""
      if [ -z "$wt_options" ]; then
        echo "Not inside a git repository or no worktrees found." >&2
        exit 0
      fi

      local preview_cmd selected_wt_line
      # fzf preview evaluates $1 in a subshell
      # shellcheck disable=SC2016
      preview_cmd='bash -c '\''if [ -d "$1" ]; then git --no-pager -C "$1" status -sb 2>/dev/null || echo "(bare repository)"; echo "---"; git --no-pager -C "$1" log -n 5 --oneline --decorate 2>/dev/null; else echo "(directory missing)"; fi'\'' _ {2}'
      selected_wt_line=$(printf '%s\n' "$wt_options" | fzf \
        --layout=reverse \
        --delimiter=$'\t' \
        --with-nth=1 \
        --header="Select a git worktree:" \
        --preview="$preview_cmd" \
        --preview-window=right:50%:wrap)

      if [ -n "$selected_wt_line" ]; then
        wt_val=$(printf '%s' "$selected_wt_line" | awk -F'\t' '{print $NF}')
      else
        echo "Cancelled git worktree selection." >&2
        exit 0
      fi
    fi
    tokens+=("$tok")
    values+=("$wt_val")
  fi

  # 4. Scrollback context
  if [[ "$prompt" == *"{{pane_logs:errors}}"* ]]; then
    local tok="__${nonce}_PANELOGSERRORS__"
    prompt=$(safe_replace "$prompt" "{{pane_logs:errors}}" "$tok")
    local filtered_logs=""
    if [ "$is_preview" == "true" ]; then
      filtered_logs="[Target pane logs (Errors only)]"
    else
      local logs
      logs=$(mux_read_pane_logs "$TARGET_PANE_ID" 100 | clean_pane_logs)
      filtered_logs=$(extract_error_logs "$logs" "No errors found in the last 100 lines of logs.")
    fi
    tokens+=("$tok")
    values+=("$filtered_logs")
  fi

  local pane_lines_matches
  pane_lines_matches=$(printf '%s' "$prompt" | grep -oE "\{\{pane_logs:lines=[0-9]+\}\}" | sort -u)
  for plm in $pane_lines_matches; do
    if [[ "$plm" =~ \{\{pane_logs:lines=([0-9]+)\}\} ]]; then
      local n_lines="${BASH_REMATCH[1]}"
      local tok="__${nonce}_PANELOGSLINES_${n_lines}__"
      prompt=$(safe_replace "$prompt" "$plm" "$tok")
      local logs_val=""
      if [ "$is_preview" == "true" ]; then
        logs_val="[Target pane logs (last ${n_lines} lines)]"
      else
        logs_val=$(mux_read_pane_logs "$TARGET_PANE_ID" "$n_lines" | clean_pane_logs)
      fi
      tokens+=("$tok")
      values+=("$logs_val")
    fi
  done

  if [[ "$prompt" == *"{{pane_logs}}"* ]]; then
    local tok="__${nonce}_PANELOGS__"
    prompt=$(safe_replace "$prompt" "{{pane_logs}}" "$tok")
    local logs_val=""
    if [ "$is_preview" == "true" ]; then
      logs_val="[Target pane logs (last 100 lines)]"
    else
      logs_val=$(mux_read_pane_logs "$TARGET_PANE_ID" 100 | clean_pane_logs)
    fi
    tokens+=("$tok")
    values+=("$logs_val")
  fi

  if [[ "$prompt" == *"{{last_command}}"* ]]; then
    local tok="__${nonce}_LASTCOMMAND__"
    prompt=$(safe_replace "$prompt" "{{last_command}}" "$tok")
    local cmd_val=""
    if [ "$is_preview" == "true" ]; then
      cmd_val="[Last executed command]"
    else
      local logs
      logs=$(mux_read_pane_logs "$TARGET_PANE_ID" 100 | strip_ansi_and_control)
      local last_cmd=""
      while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        
        local cmd_candidate=""
        # Case A: oh-my-zsh style: ➜  dir git:(main) ✗ cmd
        if echo "$line" | grep -q -E "^➜[[:space:]]+.*git:\([^)]+\)[[:space:]]*[^[:space:]]*[[:space:]]+"; then
          cmd_candidate=$(echo "$line" | sed -E "s/^➜[[:space:]]+.*git:\([^)]+\)[[:space:]]*[^[:space:]]*[[:space:]]+//")
        # Case B: oh-my-zsh simple: ➜  dir cmd
        elif echo "$line" | grep -q -E "^➜[[:space:]]+"; then
          cmd_candidate=$(echo "$line" | sed -E "s/^➜[[:space:]]+[^[:space:]]+[[:space:]]+//")
        # Case C: Unicode prompt terminators (❯, ▶, )
        elif echo "$line" | grep -q -E "(❯|▶|)[[:space:]]+"; then
          cmd_candidate=$(echo "$line" | sed -E 's/^.*(❯|▶|)[[:space:]]+//')
        # Case D: Standard prompt terminator ($ or % or #) with trailing space
        elif echo "$line" | grep -q -E "(^|[^0-9[:space:]])[[:space:]]*(\\\$|#)[[:space:]]+|(^[[:space:]]*|[^0-9[:space:]][[:space:]]*)%[[:space:]]+"; then
          # Reject false positives where the only % is a numeric progress indicator (e.g. 100% done)
          if ! echo "$line" | grep -q -E "^[^$#%]*[0-9]+%[[:space:]]+[^$#%]*$"; then
            cmd_candidate=$(echo "$line" | sed -E 's/^[^\$#%]*[\$#%][[:space:]]+//')
          fi
        fi
        
        # Strip Powerline right-prompt ()
        cmd_candidate=$(echo "$cmd_candidate" | sed -E 's/[[:space:]]*.*$//')
        # Strip right-prompt (RPROMPT / timestamps separated by wide margin of 5+ spaces)
        cmd_candidate=$(echo "$cmd_candidate" | sed -E 's/[[:space:]]{5,}.*$//')
        cmd_candidate=$(echo "$cmd_candidate" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')
        
        if [ -n "$cmd_candidate" ]; then
          last_cmd="$cmd_candidate"
          break
        fi
      done <<< "$(echo "$logs" | tail -n 100 | awk '{a[i++]=$0} END {for (j=i-1; j>=0; j--) print a[j]}')"

      if [ -n "$last_cmd" ]; then
        cmd_val="$last_cmd"
      else
        echo "Could not detect last command automatically." >&2
        echo "Enter the command manually (press Enter):" >&2
        read -r manual_cmd
        cmd_val="$manual_cmd"
      fi
    fi
    tokens+=("$tok")
    values+=("$cmd_val")
  fi

  # 5. Cross-pane referencing & Multi-pane aggregation
  if [[ "$prompt" == *"{{panes:logs:errors}}"* ]]; then
    local tok="__${nonce}_PANESLOGSERRORS__"
    prompt=$(safe_replace "$prompt" "{{panes:logs:errors}}" "$tok")
    local panes_err_val=""
    if [ "$is_preview" == "true" ]; then
      panes_err_val="[Aggregated error logs from selected panes]"
    else
      panes_err_val=$(choose_multi_pane_logs "errors" 100 "Select panes to aggregate errors from (Tab to multi-select, Enter to confirm):") || exit 0
    fi
    tokens+=("$tok")
    values+=("$panes_err_val")
  fi

  local panes_logs_lines_matches
  panes_logs_lines_matches=$(printf '%s' "$prompt" | grep -oE "\{\{panes:logs:lines=[0-9]+\}\}" | sort -u)
  for pllm in $panes_logs_lines_matches; do
    if [[ "$pllm" =~ \{\{panes:logs:lines=([0-9]+)\}\} ]]; then
      local n_lines="${BASH_REMATCH[1]}"
      local tok="__${nonce}_PANESLOGSLINES_${n_lines}__"
      prompt=$(safe_replace "$prompt" "$pllm" "$tok")
      local panes_lines_val=""
      if [ "$is_preview" == "true" ]; then
        panes_lines_val="[Aggregated logs from selected panes (last ${n_lines} lines)]"
      else
        panes_lines_val=$(choose_multi_pane_logs "logs" "$n_lines" "Select panes to aggregate logs from (last ${n_lines} lines; Tab to multi-select):") || exit 0
      fi
      tokens+=("$tok")
      values+=("$panes_lines_val")
    fi
  done

  if [[ "$prompt" == *"{{panes:logs}}"* ]]; then
    local tok="__${nonce}_PANESLOGS__"
    prompt=$(safe_replace "$prompt" "{{panes:logs}}" "$tok")
    local panes_logs_val=""
    if [ "$is_preview" == "true" ]; then
      panes_logs_val="[Aggregated logs from selected panes]"
    else
      panes_logs_val=$(choose_multi_pane_logs "logs" 100 "Select panes to aggregate logs from (Tab to multi-select, Enter to confirm):") || exit 0
    fi
    tokens+=("$tok")
    values+=("$panes_logs_val")
  fi

  if [[ "$prompt" == *"{{panes:choose}}"* ]]; then
    local tok="__${nonce}_PANESCHOOSE__"
    prompt=$(safe_replace "$prompt" "{{panes:choose}}" "$tok")
    local panes_val=""
    if [ "$is_preview" == "true" ]; then
      panes_val="[Selected Broadcast Panes]"
    else
      local pane_options
      pane_options=$(mux_list_panes)
      if [ -n "$pane_options" ]; then
        # Multi-selection fzf with live pane log preview
        local preview_win selected_panes_lines
        preview_win=$(get_pane_preview_window)
        selected_panes_lines=$(echo "$pane_options" | fzf \
          --layout=reverse \
          -m \
          --header="Select target panes for broadcast (Tab to select multiple, Enter to confirm):" \
          --preview="bash \"$SCRIPT_PATH\" --preview-pane {}" \
          --preview-window="$preview_win")
        if [ -n "$selected_panes_lines" ]; then
          TARGET_PANES=()
          local pane_labels=""
          while read -r line; do
            [ -z "$line" ] && continue
            local pid
            pid=$(extract_pane_id_from_line "$line")
            [ -n "$pid" ] && TARGET_PANES+=("$pid") && pane_labels="${pane_labels}${pid} "
          done <<< "$selected_panes_lines"
          panes_val="${pane_labels}"
        else
          echo "Cancelled pane selection." >&2
          exit 0
        fi
      else
        echo "No other panes found." >&2
        panes_val="No other panes"
      fi
    fi
    tokens+=("$tok")
    values+=("$panes_val")
  fi

  if [[ "$prompt" == *"{{pane:choose:errors}}"* ]]; then
    local tok="__${nonce}_PANECHOOSEERRORS__"
    prompt=$(safe_replace "$prompt" "{{pane:choose:errors}}" "$tok")
    local pane_err_val=""
    if [ "$is_preview" == "true" ]; then
      pane_err_val="[Error logs from selected pane]"
    else
      pane_err_val=$(choose_pane_logs "errors" 100 "Select a pane to import logs from: (Errors only)") || exit 0
    fi
    tokens+=("$tok")
    values+=("$pane_err_val")
  fi

  local pane_choose_lines_matches
  pane_choose_lines_matches=$(printf '%s' "$prompt" | grep -oE "\{\{pane:choose:lines=[0-9]+\}\}" | sort -u)
  for pcm in $pane_choose_lines_matches; do
    if [[ "$pcm" =~ \{\{pane:choose:lines=([0-9]+)\}\} ]]; then
      local n_lines="${BASH_REMATCH[1]}"
      local tok="__${nonce}_PANECHOOSELINES_${n_lines}__"
      prompt=$(safe_replace "$prompt" "$pcm" "$tok")
      local pane_lines_val=""
      if [ "$is_preview" == "true" ]; then
        pane_lines_val="[Logs from selected pane (last ${n_lines} lines)]"
      else
        pane_lines_val=$(choose_pane_logs "logs" "$n_lines" "Select a pane to import logs from: (last ${n_lines} lines)") || exit 0
      fi
      tokens+=("$tok")
      values+=("$pane_lines_val")
    fi
  done

  if [[ "$prompt" == *"{{pane:choose}}"* ]]; then
    local tok="__${nonce}_PANECHOOSE__"
    prompt=$(safe_replace "$prompt" "{{pane:choose}}" "$tok")
    local pane_val=""
    if [ "$is_preview" == "true" ]; then
      pane_val="[Content of selected pane]"
    else
      pane_val=$(choose_pane_logs "logs" 100 "Select a pane to import logs from:") || exit 0
    fi
    tokens+=("$tok")
    values+=("$pane_val")
  fi

  # 6. Smart File truncation {{file:lines=START-END}}
  local file_lines_matches
  file_lines_matches=$(echo "$prompt" | grep -oE "\{\{file:lines=[0-9]+-[0-9]+\}\}" | sort -u)
  for flm in $file_lines_matches; do
    if [[ "$flm" =~ \{\{file:lines=([0-9]+)-([0-9]+)\}\} ]]; then
      local start_line="${BASH_REMATCH[1]}"
      local end_line="${BASH_REMATCH[2]}"
      local tok="__${nonce}_FILELINES_${start_line}_${end_line}__"
      prompt=$(safe_replace "$prompt" "$flm" "$tok")
      local fl_val=""
      if [ "$is_preview" == "true" ]; then
        fl_val="[Content of selected file (lines ${start_line}-${end_line})]"
      else
        local file_path=""
        if safe_git rev-parse --is-inside-work-tree &>/dev/null; then
          local git_root
          git_root=$(safe_git rev-parse --show-toplevel)
          file_path=$(cd "$git_root" && (safe_git ls-files; safe_git ls-files --others --exclude-standard) | sort -u | fzf --layout=reverse --header="Select a file to insert (lines ${start_line}-${end_line}):")
          if [ -n "$file_path" ]; then
            file_path="${git_root}/${file_path}"
          fi
        else
          file_path=$(fzf --layout=reverse --header="Select a file to insert (lines ${start_line}-${end_line}):" <<< "$(find . -maxdepth 3 -type f -not -path '*/.*' 2>/dev/null | sed 's|^\./||')")
        fi
        
        if [ -n "$file_path" ] && [ -f "$file_path" ]; then
          fl_val=$(sed -n "${start_line},${end_line}p" "$file_path")
        else
          echo "Cancelled file selection." >&2
          exit 0
        fi
      fi
      tokens+=("$tok")
      values+=("$fl_val")
    fi
  done

  # 7. File Content placeholder {{file}}
  if [[ "$prompt" == *"{{file}}"* ]]; then
    local tok="__${nonce}_FILE__"
    prompt=$(safe_replace "$prompt" "{{file}}" "$tok")
    local file_val=""
    if [ "$is_preview" == "true" ]; then
      file_val="[Content of selected file]"
    else
      local file_path=""
      if safe_git rev-parse --is-inside-work-tree &>/dev/null; then
        local git_root
        git_root=$(safe_git rev-parse --show-toplevel)
        file_path=$(cd "$git_root" && (safe_git ls-files; safe_git ls-files --others --exclude-standard) | sort -u | fzf --layout=reverse --header="Select a file to insert (Git Root: $(basename "$git_root")):")
        if [ -n "$file_path" ]; then
          file_path="${git_root}/${file_path}"
        fi
      else
        file_path=$(fzf --layout=reverse --header="Select a file to insert:" <<< "$(find . -maxdepth 3 -type f -not -path '*/.*' 2>/dev/null | sed 's|^\./||')")
      fi
      
      if [ -n "$file_path" ] && [ -f "$file_path" ]; then
        file_val=$(cat "$file_path")
      else
        echo "Cancelled file selection." >&2
        exit 0
      fi
    fi
    tokens+=("$tok")
    values+=("$file_val")
  fi

  # 8. File Path placeholder {{file_path}}, {{filepath}}, {{file:path}}
  if [[ "$prompt" == *"{{file_path}}"* ]] || [[ "$prompt" == *"{{filepath}}"* ]] || [[ "$prompt" == *"{{file:path}}"* ]]; then
    local tok="__${nonce}_FILEPATH__"
    prompt=$(safe_replace "$prompt" "{{file_path}}" "$tok")
    prompt=$(safe_replace "$prompt" "{{filepath}}" "$tok")
    prompt=$(safe_replace "$prompt" "{{file:path}}" "$tok")
    local path_val=""
    if [ "$is_preview" == "true" ]; then
      path_val="[Path of selected file]"
    else
      local file_path=""
      if safe_git rev-parse --is-inside-work-tree &>/dev/null; then
        local git_root
        git_root=$(safe_git rev-parse --show-toplevel)
        file_path=$(cd "$git_root" && (safe_git ls-files; safe_git ls-files --others --exclude-standard) | sort -u | fzf --layout=reverse --header="Select a file to insert path:")
      else
        file_path=$(fzf --layout=reverse --header="Select a file to insert path:" <<< "$(find . -maxdepth 3 -type f -not -path '*/.*' 2>/dev/null | sed 's|^\./||')")
      fi
      
      if [ -n "$file_path" ]; then
        path_val="$file_path"
      else
        echo "Cancelled file selection." >&2
        exit 0
      fi
    fi
    tokens+=("$tok")
    values+=("$path_val")
  fi

  # 9. {{error}}
  if [[ "$prompt" == *"{{error}}"* ]]; then
    local tok="__${nonce}_ERROR__"
    prompt=$(safe_replace "$prompt" "{{error}}" "$tok")
    local error_val=""
    if [ "$is_preview" == "true" ]; then
      error_val="[Recent target pane error logs]"
    else
      local pane_logs
      pane_logs=$(mux_read_pane_logs "$TARGET_PANE_ID" 50)
      if [ -n "$pane_logs" ]; then
        local pane_logs_clean
        pane_logs_clean=$(printf '%s' "$pane_logs" | strip_ansi_and_control)
        local err_info
        err_info=$(echo "$pane_logs_clean" | grep -i -E "error|fail|exception|fatal|panic|err:" | tail -n 15)
        if [ -z "$err_info" ]; then
          err_info="No explicit errors (error/fail/panic/exception) detected in the last 50 lines."
        fi
        error_val="$err_info"
      else
        echo "Could not read terminal output automatically." >&2
        echo "Enter the error message manually (press Ctrl+D when finished):" >&2
        local manual_error
        manual_error=$(cat)
        error_val="$manual_error"
      fi
    fi
    tokens+=("$tok")
    values+=("$error_val")
  fi

  # 10. {{selected}}
  if [[ "$prompt" == *"{{selected}}"* ]]; then
    local tok="__${nonce}_SELECTED__"
    prompt=$(safe_replace "$prompt" "{{selected}}" "$tok")
    tokens+=("$tok")
    values+=("$SELECTED_TEXT")
  fi

  # 10.5. {{project_context}} (project agent instruction files: AGENTS.md, CLAUDE.md, GEMINI.md, etc.)
  if [[ "$prompt" == *"{{project_context}}"* ]]; then
    local tok="__${nonce}_PROJECTCONTEXT__"
    prompt=$(safe_replace "$prompt" "{{project_context}}" "$tok")
    local ctx_val
    ctx_val=$(collect_project_context "$is_preview")
    tokens+=("$tok")
    values+=("$ctx_val")
  fi

  # 10.6. {{handoff_context}} (structured inter-agent handoff snapshot)
  if [[ "$prompt" == *"{{handoff_context}}"* ]]; then
    local tok="__${nonce}_HANDOFFCONTEXT__"
    prompt=$(safe_replace "$prompt" "{{handoff_context}}" "$tok")
    local handoff_val
    handoff_val=$(collect_handoff_context "$is_preview")
    tokens+=("$tok")
    values+=("$handoff_val")
  fi

  # 11. Final token replacement (single-pass non-recursive resolution)
  for i in "${!tokens[@]}"; do
    prompt=$(safe_replace "$prompt" "${tokens[$i]}" "${values[$i]}")
  done

  RESOLVED_PROMPT="$prompt"
}

# --- Handle Option List Modes (for fzf reload) ---
if [ "$1" == "--list-templates" ]; then
  LIST_CWD="${PROMPTER_WORKSPACE_CWD:-$(mux_get_workspace_cwd "$HERDR_PLUGIN_CONTEXT_JSON")}"
  if [ -n "$LIST_CWD" ] && [ -d "$LIST_CWD" ]; then
    cd "$LIST_CWD" || exit 1
  fi
  load_templates
  for title in "${TEMPLATES_TITLES[@]}"; do
    [ -n "$title" ] && echo "$title"
  done
  echo "🔧 Edit Templates"
  exit 0
fi

if [ "$1" == "--list-history" ]; then
  load_history_options
  exit 0
fi

if [ "$1" == "--list-all" ]; then
  LIST_CWD="${PROMPTER_WORKSPACE_CWD:-$(mux_get_workspace_cwd "$HERDR_PLUGIN_CONTEXT_JSON")}"
  if [ -n "$LIST_CWD" ] && [ -d "$LIST_CWD" ]; then
    cd "$LIST_CWD" || exit 1
  fi
  load_history_options
  load_templates
  for title in "${TEMPLATES_TITLES[@]}"; do
    [ -n "$title" ] && echo "$title"
  done
  echo "🔧 Edit Templates"
  exit 0
fi

# --- Handle Preview Mode ---
if [ "$1" == "--preview-pane" ]; then
  PREVIEW_PANE_ID=$(extract_pane_id_from_line "$2")
  if [ -z "$PREVIEW_PANE_ID" ]; then
    echo "Could not resolve pane ID."
    exit 0
  fi
  echo "=== Pane: ${PREVIEW_PANE_ID} ==="
  pane_preview_logs=$(mux_read_pane_logs "$PREVIEW_PANE_ID" 40 | clean_pane_logs | tail -n 30)
  if [ -n "$pane_preview_logs" ]; then
    printf '%s\n' "$pane_preview_logs"
  else
    echo "(No pane output)"
  fi
  exit 0
fi

if [ "$1" == "--preview-only" ]; then
  SELECTED_TITLE=$(printf '%s' "$2" | tr -d '\r')
  CONTEXT_JSON="${3:-$HERDR_PLUGIN_CONTEXT_JSON}"
  
  # Parse context for preview
  TARGET_PANE_ID=$(mux_get_target_pane_id "$CONTEXT_JSON")
  if [ -z "$3" ] && [ -n "${PROMPTER_WORKSPACE_CWD:-}" ]; then
    WORKSPACE_CWD="$PROMPTER_WORKSPACE_CWD"
  else
    WORKSPACE_CWD=$(mux_get_workspace_cwd "$CONTEXT_JSON")
  fi
  SELECTED_TEXT=$(mux_get_selected_text "$CONTEXT_JSON")
  
  if [ -n "$WORKSPACE_CWD" ] && [ -d "$WORKSPACE_CWD" ]; then
    cd "$WORKSPACE_CWD" || exit 1
  fi
  
  # Handle history item preview
  if [[ "$SELECTED_TITLE" == *"	"* ]]; then
    escaped_history=$(printf '%s' "$SELECTED_TITLE" | cut -d$'\t' -f2-)
    decode_literal_newlines "$escaped_history"
    exit 0
  elif [[ "$SELECTED_TITLE" == "📜 "* ]]; then
    escaped_history=$(printf '%s' "$SELECTED_TITLE" | cut -d'|' -f2- | sed 's/^[[:space:]]*//')
    decode_literal_newlines "$escaped_history"
    exit 0
  fi
  
  load_templates
  
  # Find matching template body
  TEMPLATE_BODY=""
  for i in "${!TEMPLATES_TITLES[@]}"; do
    if [ "${TEMPLATES_TITLES[$i]}" == "$SELECTED_TITLE" ]; then
      TEMPLATE_BODY="${TEMPLATES_BODIES[$i]}"
      break
    fi
  done
  
  if [ -z "$TEMPLATE_BODY" ]; then
    if [ "$SELECTED_TITLE" == "🔧 Edit Templates" ]; then
      echo "Global templates directory: $TEMPLATES_DIR"
      if [ "${PROMPTER_DISABLE_PROJECT_TEMPLATES:-0}" != "1" ]; then
        preview_proj_root=$(resolve_project_root 2>/dev/null) || preview_proj_root=""
        if [ -n "$preview_proj_root" ]; then
          echo "Project templates directory: ${preview_proj_root}/.mux-prompter/templates"
        fi
      fi
    else
      echo "No template found."
    fi
    exit 0
  fi
  
  # Output the preview
  resolve_placeholders "$TEMPLATE_BODY" "true"
  printf '%s\n' "$RESOLVED_PROMPT"
  exit 0
fi

# --- Standard Plugin Flow ---
# Parse context
TARGET_PANE_ID=$(mux_get_target_pane_id "$HERDR_PLUGIN_CONTEXT_JSON")
WORKSPACE_CWD=$(mux_get_workspace_cwd "$HERDR_PLUGIN_CONTEXT_JSON")
SELECTED_TEXT=$(mux_get_selected_text "$HERDR_PLUGIN_CONTEXT_JSON")

if [ -z "$TARGET_PANE_ID" ]; then
  TARGET_PANE_ID="current"
fi

if [ -n "$WORKSPACE_CWD" ] && [ -d "$WORKSPACE_CWD" ]; then
  cd "$WORKSPACE_CWD" || exit 1
fi

# Target Panes initialization
TARGET_PANES=("$TARGET_PANE_ID")

# Export variables for child fzf reload processes
PROMPTER_WORKSPACE_CWD="$WORKSPACE_CWD"
export HERDR_BIN
export TMUX_BIN
export ZELLIJ_BIN
export MUX_BACKEND
export CURRENT_BACKEND
export TARGET_PANE_ID
export CONFIG_DIR
export TEMPLATES_DIR
export VARS_FILE
export HISTORY_FILE
export HERDR_PLUGIN_CONTEXT_JSON
export PROMPTER_WORKSPACE_CWD
export SCRIPT_PATH

# Main selection and execution loop
while true; do
  load_templates

  # Build initial options in memory so SIGPIPE-ignored parents do not emit Broken pipe
  # if fzf exits before an upstream sed/subprocess pipe finishes flushing.
  initial_options=""
  for title in "${TEMPLATES_TITLES[@]}"; do
    [ -n "$title" ] && initial_options+="${title}"$'\n'
  done
  initial_options+="🔧 Edit Templates"

  # Run fzf with preview panel enabled and dynamic reload binding
  # Default view: Templates
  SELECTED_OPTION=$(fzf \
    --header="[${CURRENT_BACKEND}: ${TARGET_PANE_ID}]  [Ctrl-T] Templates  |  [Ctrl-R] History  |  [Ctrl-A] All Options" \
    --prompt="Templates> " \
    --layout=reverse \
    --delimiter=$'\t' \
    --with-nth=1 \
    --preview="bash \"$SCRIPT_PATH\" --preview-only {}" \
    --preview-window=right:50%:wrap \
    --bind "ctrl-r:reload(bash \"$SCRIPT_PATH\" --list-history)+change-prompt(History> )" \
    --bind "ctrl-t:reload(bash \"$SCRIPT_PATH\" --list-templates)+change-prompt(Templates> )" \
    --bind "ctrl-a:reload(bash \"$SCRIPT_PATH\" --list-all)+change-prompt(All> )" <<< "$initial_options")

  if [ -z "$SELECTED_OPTION" ]; then
    exit 0
  fi

  FINAL_PROMPT=""

  # Handle history selection
  if [[ "$SELECTED_OPTION" == *"	"* ]]; then
    escaped_prompt=$(printf '%s' "$SELECTED_OPTION" | cut -d$'\t' -f2-)
    FINAL_PROMPT=$(decode_literal_newlines "$escaped_prompt")
    
    # Re-save to push to top of history
    save_to_history "$FINAL_PROMPT"
    break
  elif [[ "$SELECTED_OPTION" == "📜 "* ]]; then
    # Fallback for legacy history line format
    escaped_prompt=$(printf '%s' "$SELECTED_OPTION" | cut -d'|' -f2- | sed 's/^[[:space:]]*//')
    FINAL_PROMPT=$(decode_literal_newlines "$escaped_prompt")
    
    # Re-save to push to top of history
    save_to_history "$FINAL_PROMPT"
    break
  elif [ "$SELECTED_OPTION" == "🔧 Edit Templates" ]; then
    MY_EDITOR="${VISUAL:-${EDITOR:-nano}}"
    editor_bin=$(echo "$MY_EDITOR" | awk '{print $1}')
    if ! command -v "$editor_bin" &>/dev/null; then
      if command -v nano &>/dev/null; then
        MY_EDITOR="nano"
      else
        MY_EDITOR="vi"
      fi
    fi
    
    edit_project_root=""
    if [ "${PROMPTER_DISABLE_PROJECT_TEMPLATES:-0}" != "1" ]; then
      edit_project_root=$(resolve_project_root 2>/dev/null) || edit_project_root=""
    fi

    # Prompt user to choose template to edit or create new template
    edit_choices=("➕ [Create New Template]")
    if [ -n "$edit_project_root" ]; then
      edit_choices+=("➕ [Create Project Template]")
    fi
    for i in "${!TEMPLATES_TITLES[@]}"; do
      rel_name=$(basename "${TEMPLATES_PATHS[$i]}")
      edit_choices+=("${TEMPLATES_TITLES[$i]} (${rel_name})")
    done
    
    edit_out=$(printf '%s\n' "${edit_choices[@]}" | fzf \
      --layout=reverse \
      --header="[Enter] Edit  |  [Ctrl-D] Delete  |  [Esc] Back" \
      --expect=ctrl-d)
    
    if [ -z "$edit_out" ]; then
      continue
    fi
    
    key_pressed=$(echo "$edit_out" | head -n 1)
    selected_edit=$(echo "$edit_out" | sed '1d')
    # Fallback if mock returns single line without header
    if [ -z "$selected_edit" ] && [ -n "$key_pressed" ] && [ "$key_pressed" != "ctrl-d" ]; then
      selected_edit="$key_pressed"
      key_pressed=""
    fi
    
    if [ -z "$selected_edit" ]; then
      continue
    fi
    
    # Handle deletion via Ctrl-D
    if [ "$key_pressed" == "ctrl-d" ]; then
      if [ "$selected_edit" == "➕ [Create New Template]" ] || [ "$selected_edit" == "➕ [Create Project Template]" ]; then
        continue
      fi
      target_del_file=""
      target_del_kind=""
      for i in "${!TEMPLATES_TITLES[@]}"; do
        rel_name=$(basename "${TEMPLATES_PATHS[$i]}")
        if [ "$selected_edit" == "${TEMPLATES_TITLES[$i]} (${rel_name})" ]; then
          target_del_file="${TEMPLATES_PATHS[$i]}"
          target_del_kind="${TEMPLATES_KINDS[$i]}"
          break
        fi
      done
      if [ "$target_del_kind" == "agent" ]; then
        echo "Cannot delete imported agent definition from Edit Templates." >&2
        continue
      fi
      if [ -n "$target_del_file" ] && [ -f "$target_del_file" ]; then
        echo -n "Delete template '$(basename "$target_del_file")'? [y/N]: " >&2
        read -r confirm_del
        if [[ "$confirm_del" =~ ^[yY] ]]; then
          rm -f "$target_del_file"
          echo "Deleted template $(basename "$target_del_file")" >&2
        fi
      fi
      continue
    fi
    
    target_edit_file=""
    if [ "$selected_edit" == "➕ [Create New Template]" ] || [ "$selected_edit" == "➕ [Create Project Template]" ]; then
      echo -n "Enter new template title (or Enter to cancel): " >&2
      read -r new_title
      if [ -z "$new_title" ]; then
        continue
      fi
      new_slug=$(slugify "$new_title")
      target_base_dir="$TEMPLATES_DIR"
      if [ "$selected_edit" == "➕ [Create Project Template]" ] && [ -n "$edit_project_root" ]; then
        target_base_dir="${edit_project_root}/.mux-prompter/templates"
        mkdir -p "$target_base_dir" 2>/dev/null || true
      fi
      target_edit_file="${target_base_dir}/${new_slug}.md"
      count=1
      while [ -f "$target_edit_file" ]; do
        count=$((count + 1))
        target_edit_file="${target_base_dir}/${new_slug}-${count}.md"
      done
      {
        echo "# ${new_title}"
        echo ""
        echo "Enter your prompt here..."
      } > "$target_edit_file"
    else
      for i in "${!TEMPLATES_TITLES[@]}"; do
        rel_name=$(basename "${TEMPLATES_PATHS[$i]}")
        if [ "$selected_edit" == "${TEMPLATES_TITLES[$i]} (${rel_name})" ]; then
          target_edit_file="${TEMPLATES_PATHS[$i]}"
          break
        fi
      done
    fi
    
    if [ -n "$target_edit_file" ]; then
      clear
      echo "Opening template: $target_edit_file"
      eval "$MY_EDITOR \"\$target_edit_file\""
    fi
    # Loop back to main menu after editor exits
    continue
  else
    # Find the matching template body
    TEMPLATE_BODY=""
    for i in "${!TEMPLATES_TITLES[@]}"; do
      if [ "${TEMPLATES_TITLES[$i]}" == "$SELECTED_OPTION" ]; then
        TEMPLATE_BODY="${TEMPLATES_BODIES[$i]}"
        break
      fi
    done

    # Resolve placeholders in execution mode
    resolve_placeholders "$TEMPLATE_BODY" "false"
    FINAL_PROMPT="$RESOLVED_PROMPT"
    
    # Save the finalized prompt (if not empty)
    if [ -n "$FINAL_PROMPT" ]; then
      save_to_history "$FINAL_PROMPT"
    fi
    break
  fi
done

# Inject into the target pane(s) (always safely insert into buffer)
for target_pid in "${TARGET_PANES[@]}"; do
  mux_send_text "$target_pid" "$FINAL_PROMPT"
done
