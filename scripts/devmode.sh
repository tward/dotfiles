#!/usr/bin/env bash
#
# Toggle "developer mode" — the OmniWM window manager + macOS cosmetic changes.
#
# Usage:
#   devmode.sh on      Start OmniWM and apply cosmetic defaults
#   devmode.sh off     Quit OmniWM and restore macOS defaults
#   devmode.sh status  Show whether OmniWM is running
#
# OmniWM's own "Start at Login" setting must stay off, or it runs regardless of
# this toggle (that setting is managed by macOS, not by omniwm/settings.toml).
#
# Stage Manager and menu bar are toggled via UI scripting (osascript) because
# defaults write does not apply these changes live on Tahoe.

set -e

if [[ "$(uname)" != "Darwin" ]]; then
  echo "devmode is macOS only."
  exit 1
fi

STATE_DIR="$HOME/.dotfiles-state"
STATE_FILE="$STATE_DIR/state.json"

ensure_state_file() {
  mkdir -p "$STATE_DIR"
  if [[ ! -f "$STATE_FILE" ]]; then
    echo '{}' > "$STATE_FILE"
  fi
}

read_state() {
  ensure_state_file
  jq -r "$1 // empty" "$STATE_FILE"
}

write_state() {
  ensure_state_file
  local tmp
  tmp=$(jq "$1" "$STATE_FILE")
  echo "$tmp" > "$STATE_FILE"
}

# Read a defaults value, returning a fallback if unset
read_default() {
  defaults read "$1" "$2" 2>/dev/null || echo "$3"
}

is_running() {
  pgrep -x "$1" &>/dev/null
}

# Run a step that is allowed to fail without aborting the toggle.
#
# `set -e` means any non-zero exit kills the script mid-way, which leaves
# devmode half-applied and unrecoverable: one failed step used to abort `off`
# before the remaining services were stopped or any defaults were restored.
try() {
  if ! "$@"; then
    warn "'$*' failed (continuing)"
  fi
}

WARNINGS=0

warn() {
  echo "  warning: $*" >&2
  WARNINGS=$((WARNINGS + 1))
}

# Say so at the end if any step failed, so "ON"/"OFF" is not read as a clean run.
report_warnings() {
  if ((WARNINGS > 0)); then
    echo "  $WARNINGS step(s) failed, see the warnings above." >&2
  fi
}

# OmniWM is a regular app (cask), not a launchd service: `open` starts it and a
# quit stops it. The name is both the app name and its process name.
OMNIWM_APP="OmniWM"

# Seconds to wait for OmniWM to appear after `open`, or to exit after a quit.
# A heuristic, not a measured bound.
OMNIWM_TIMEOUT=10

# The macOS menu bar used to be auto-hidden to make room for sketchybar. That is
# switched off while OmniWM's own bar is being tried; set to true to restore it.
MANAGE_MENU_BAR=false

# Wait until OmniWM is in the wanted state: "running" or "stopped".
wait_for_omniwm() {
  local want="$1" waited=0 state
  while ((waited < OMNIWM_TIMEOUT)); do
    if is_running "$OMNIWM_APP"; then
      state="running"
    else
      state="stopped"
    fi
    if [[ "$state" == "$want" ]]; then
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

# Quit OmniWM the way its own menu does, so it gets the chance to tidy up
# before exiting; only terminate it if it ignores the request. The first run
# prompts once for permission to let the terminal control OmniWM.
quit_omniwm() {
  if ! is_running "$OMNIWM_APP"; then
    return 0
  fi
  osascript -e "tell application \"$OMNIWM_APP\" to quit" || warn "could not ask OmniWM to quit"
  if ! wait_for_omniwm stopped; then
    warn "OmniWM did not quit within ${OMNIWM_TIMEOUT}s; terminating it"
    try pkill -x "$OMNIWM_APP"
  fi
}

# Get the current menu bar auto-hide setting via defaults (for state capture)
get_menu_bar_setting() {
  local val
  val=$(defaults read com.apple.controlcenter AutoHideMenuBarOption 2>/dev/null || echo "2")
  case "$val" in
    0) echo "Always" ;;
    1) echo "On Desktop Only" ;;
    2) echo "In Full Screen Only" ;;
    3) echo "Never" ;;
    *) echo "In Full Screen Only" ;;
  esac
}

# Toggle Stage Manager via UI scripting
set_stage_manager() {
  local desired="$1" # "on" or "off"
  local current
  current=$(defaults read com.apple.WindowManager GloballyEnabled 2>/dev/null || echo "0")

  # Only toggle if current state doesn't match desired
  if [[ "$desired" == "off" && "$current" == "1" ]] || [[ "$desired" == "on" && "$current" == "0" ]]; then
    # osascript's stderr is left visible on purpose: it is the only clue when
    # UI scripting is refused (no Accessibility permission for the app running
    # this script) or the element path no longer matches System Settings.
    local toggled=true
    try open "x-apple.systempreferences:com.apple.Desktop-Settings"
    sleep 1
    osascript -e '
      tell application "System Settings" to activate
      delay 0.5
      tell application "System Events"
        tell process "System Settings"
          click checkbox "Stage Manager" of group 5 of scroll area 1 of group 1 of group 3 of splitter group 1 of group 1 of window "Desktop & Dock"
        end tell
      end tell
    ' >/dev/null || toggled=false
    sleep 3
    osascript -e 'tell application "System Settings" to quit' 2>/dev/null || true
    sleep 1
    if $toggled; then
      echo "  Stage Manager: $desired"
    else
      warn "could not turn Stage Manager $desired via UI scripting (continuing)"
    fi
  fi
}

# Set menu bar auto-hide via UI scripting
set_menu_bar() {
  local desired="$1" # e.g. "Always", "In Full Screen Only"
  local current
  current=$(get_menu_bar_setting)

  if [[ "$current" == "$desired" ]]; then
    return
  fi

  local changed=true
  try open "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension"
  sleep 1
  osascript -e "
    tell application \"System Settings\" to activate
    delay 0.5
    tell application \"System Events\"
      tell process \"System Settings\"
        set allElems to entire contents of window \"Menu Bar\"
        repeat with elem in allElems
          if class of elem is pop up button then
            if name of elem is \"Automatically hide and show the menu bar\" then
              click elem
              delay 0.3
              click menu item \"$desired\" of menu 1 of elem
              return \"Set to $desired\"
            end if
          end if
        end repeat
        error \"pop-up 'Automatically hide and show the menu bar' not found\"
      end tell
    end tell
  " >/dev/null || changed=false
  sleep 3
  osascript -e 'tell application "System Settings" to quit' 2>/dev/null || true
  sleep 1
  if $changed; then
    echo "  Menu bar: $desired"
  else
    warn "could not set menu bar auto-hide to '$desired' via UI scripting (continuing)"
  fi
}

status() {
  if is_running "$OMNIWM_APP"; then
    echo "  $OMNIWM_APP: running"
  else
    echo "  $OMNIWM_APP: stopped"
  fi

  local active
  active=$(read_state '.devmode.active')
  if [[ "$active" == "true" ]]; then
    echo "  devmode: on"
  else
    echo "  devmode: off"
  fi
}

capture_current_state() {
  local menu_bar_setting
  menu_bar_setting=$(get_menu_bar_setting)
  local sm_enabled
  sm_enabled=$(defaults read com.apple.WindowManager GloballyEnabled 2>/dev/null || echo "0")

  write_state "
    .devmode.active = true
    | .devmode.previous.stage_manager_enabled = ($sm_enabled == 1)
    | .devmode.previous.menu_bar_setting = \"$menu_bar_setting\"
    | .devmode.previous.dock_autohide = $(read_default com.apple.dock autohide 0)
    | .devmode.previous.dock_autohide_delay = $(read_default com.apple.dock autohide-delay -1)
    | .devmode.previous.dock_autohide_time_modifier = $(read_default com.apple.dock autohide-time-modifier -1)
    | .devmode.previous.dock_mru_spaces = $(read_default com.apple.dock mru-spaces 1)
    | .devmode.previous.key_repeat = $(read_default NSGlobalDomain KeyRepeat -1)
    | .devmode.previous.initial_key_repeat = $(read_default NSGlobalDomain InitialKeyRepeat -1)
    | .devmode.previous.press_and_hold = $(read_default NSGlobalDomain ApplePressAndHoldEnabled 1)
    | .devmode.previous.show_all_files = $(read_default com.apple.finder AppleShowAllFiles 0)
    | .devmode.previous.show_path_bar = $(read_default com.apple.finder ShowPathbar 0)
    | .devmode.previous.show_status_bar = $(read_default com.apple.finder ShowStatusBar 0)
    | .devmode.previous.show_all_extensions = $(read_default NSGlobalDomain AppleShowAllExtensions 0)
    | .devmode.previous.auto_spelling_correction = $(read_default NSGlobalDomain NSAutomaticSpellingCorrectionEnabled 1)
    | .devmode.previous.window_animations = $(read_default NSGlobalDomain NSAutomaticWindowAnimationsEnabled 1)
  "
}

restore_default() {
  local domain="$1" key="$2" type="$3" state_key="$4"
  local val
  val=$(read_state ".devmode.previous.$state_key")

  if [[ -z "$val" || "$val" == "-1" ]]; then
    defaults delete "$domain" "$key" 2>/dev/null || true
  elif [[ "$type" == "bool" ]]; then
    if [[ "$val" == "1" || "$val" == "true" ]]; then
      try defaults write "$domain" "$key" -bool true
    else
      try defaults write "$domain" "$key" -bool false
    fi
  else
    try defaults write "$domain" "$key" "-$type" "$val"
  fi
}

start() {
  echo "==> Starting developer mode..."

  # Capture all current settings before changing anything — but only when
  # devmode is not already on. On a re-run (e.g. after a partial start) the
  # current settings are devmode's own, and capturing them would overwrite the
  # real "previous" values that `off` needs to restore.
  if [[ "$(read_state '.devmode.active')" == "true" ]]; then
    echo "  devmode already marked on; keeping the previously saved settings"
  else
    capture_current_state
  fi

  # Disable Stage Manager (it fights a tiling window manager) via UI scripting
  set_stage_manager off
  if $MANAGE_MENU_BAR; then
    set_menu_bar "Always"
  fi

  try open -a "$OMNIWM_APP"
  if ! wait_for_omniwm running; then
    warn "OmniWM was opened but is not running after ${OMNIWM_TIMEOUT}s"
  fi

  # Cosmetic: hide Dock, fast key repeat
  defaults write NSGlobalDomain KeyRepeat -int 2
  defaults write NSGlobalDomain InitialKeyRepeat -int 15
  defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false
  defaults write com.apple.dock autohide -bool true
  defaults write com.apple.dock autohide-delay -float 0
  defaults write com.apple.dock autohide-time-modifier -float 0.4
  defaults write com.apple.dock mru-spaces -bool false
  defaults write com.apple.finder AppleShowAllFiles -bool true
  defaults write com.apple.finder ShowPathbar -bool true
  defaults write com.apple.finder ShowStatusBar -bool true
  defaults write NSGlobalDomain AppleShowAllExtensions -bool true
  defaults write NSGlobalDomain NSAutomaticSpellingCorrectionEnabled -bool false
  defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
  killall Dock Finder &>/dev/null || true

  echo "Developer mode ON."
  report_warnings
  status
}

stop() {
  echo "==> Stopping developer mode..."

  quit_omniwm

  # Restore Stage Manager and menu bar via UI scripting
  local sm_was_on
  sm_was_on=$(read_state '.devmode.previous.stage_manager_enabled')
  if [[ "$sm_was_on" == "true" ]]; then
    set_stage_manager on
  fi

  if $MANAGE_MENU_BAR; then
    local prev_menu
    prev_menu=$(read_state '.devmode.previous.menu_bar_setting')
    if [[ -n "$prev_menu" ]]; then
      set_menu_bar "$prev_menu"
    fi
  fi

  # Restore all previous settings
  echo "  Restoring previous settings..."
  restore_default NSGlobalDomain KeyRepeat int key_repeat
  restore_default NSGlobalDomain InitialKeyRepeat int initial_key_repeat
  restore_default NSGlobalDomain ApplePressAndHoldEnabled bool press_and_hold
  restore_default com.apple.dock autohide bool dock_autohide
  restore_default com.apple.dock autohide-delay float dock_autohide_delay
  restore_default com.apple.dock autohide-time-modifier float dock_autohide_time_modifier
  restore_default com.apple.dock mru-spaces bool dock_mru_spaces
  restore_default com.apple.finder AppleShowAllFiles bool show_all_files
  restore_default com.apple.finder ShowPathbar bool show_path_bar
  restore_default com.apple.finder ShowStatusBar bool show_status_bar
  restore_default NSGlobalDomain AppleShowAllExtensions bool show_all_extensions
  restore_default NSGlobalDomain NSAutomaticSpellingCorrectionEnabled bool auto_spelling_correction
  restore_default NSGlobalDomain NSAutomaticWindowAnimationsEnabled bool window_animations
  killall Dock Finder &>/dev/null || true

  write_state '.devmode.active = false'

  echo "Developer mode OFF."
  report_warnings
  status
}

case "${1:-}" in
  on)     start ;;
  off)    stop ;;
  status) status ;;
  *)
    echo "Usage: devmode.sh {on|off|status}"
    exit 1
    ;;
esac
