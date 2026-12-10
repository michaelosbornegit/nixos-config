#!/usr/bin/env bash
# Claude Code status line — shares the Starship prompt directory and Git colours

input=$(cat)

cwd=$(echo "$input" | jq -r '.workspace.current_dir // .cwd // empty')
used_pct=$(echo "$input" | jq -r '.context_window.used_percentage // empty')
session_name=$(echo "$input" | jq -r '.session_name // empty')
model=$(echo "$input" | jq -r '.model.display_name // .model.id // empty')
five_hour=$(echo "$input" | jq -r '.rate_limits.five_hour.used_percentage // empty')
weekly=$(echo "$input" | jq -r '.rate_limits.seven_day.used_percentage // empty')

# Shorten path: replace $HOME with ~
short_cwd="${cwd/#$HOME/\~}"

# Git branch and status (skip optional locks)
git_branch=""
git_status=""
if [ -n "$cwd" ] && git -C "$cwd" -c core.fsmonitor=false rev-parse --git-dir >/dev/null 2>&1; then
  git_branch=$(git -C "$cwd" -c core.fsmonitor=false symbolic-ref --short HEAD 2>/dev/null || git -C "$cwd" -c core.fsmonitor=false rev-parse --short HEAD 2>/dev/null)

  if [ -n "$git_branch" ]; then
    # Collect status indicators
    status_flags=""
    porcelain=$(git -C "$cwd" -c core.fsmonitor=false status --porcelain 2>/dev/null)

    staged=$(echo "$porcelain" | grep -c '^[MADRC]' 2>/dev/null || true)
    unstaged=$(echo "$porcelain" | grep -c '^.[MD]' 2>/dev/null || true)
    untracked=$(echo "$porcelain" | grep -c '^??' 2>/dev/null || true)

    [ "$staged" -gt 0 ] 2>/dev/null    && status_flags="${status_flags}+${staged}"
    [ "$unstaged" -gt 0 ] 2>/dev/null  && status_flags="${status_flags} !${unstaged}"
    [ "$untracked" -gt 0 ] 2>/dev/null && status_flags="${status_flags} ?${untracked}"
    status_flags="${status_flags# }"  # trim leading space

    # Ahead/behind tracking
    upstream=$(git -C "$cwd" -c core.fsmonitor=false rev-parse --abbrev-ref '@{upstream}' 2>/dev/null)
    if [ -n "$upstream" ]; then
      ahead=$(git -C "$cwd" -c core.fsmonitor=false rev-list --count "@{upstream}..HEAD" 2>/dev/null || echo 0)
      behind=$(git -C "$cwd" -c core.fsmonitor=false rev-list --count "HEAD..@{upstream}" 2>/dev/null || echo 0)
      [ "$ahead" -gt 0 ] 2>/dev/null  && status_flags="${status_flags:+${status_flags} }^${ahead}"
      [ "$behind" -gt 0 ] 2>/dev/null && status_flags="${status_flags:+${status_flags} }v${behind}"
    fi

    git_status="$status_flags"
  fi
fi

# Use the same truecolor blocks and white text as the Starship prompt.
# Print user-supplied values as arguments, never as printf format strings.
block() {
  printf '\033[48;2;%s;38;2;255;255;255m %s \033[0m' "$1" "$2"
}

if [ -n "$short_cwd" ] || [ -n "$git_branch" ]; then
  [ -n "$short_cwd" ] && block '8;111;224' "$short_cwd"
  if [ -n "$git_branch" ]; then
    block '40;116;61' "$git_branch${git_status:+ $git_status}"
  fi
  printf '\n'
fi

if [ -n "$used_pct" ] || [ -n "$session_name" ] || [ -n "$model" ] || [ -n "$five_hour" ] || [ -n "$weekly" ]; then
  if [ -n "$used_pct" ]; then
    pct_int=${used_pct%.*}
    if [ "$pct_int" -ge 80 ] 2>/dev/null; then
      ctx_color='166;49;49'
    elif [ "$pct_int" -ge 50 ] 2>/dev/null; then
      ctx_color='149;112;30'
    else
      ctx_color='72;130;84'
    fi
    block "$ctx_color" "ctx ${used_pct}%"
  fi
  [ -n "$session_name" ] && block '43;126;158' "$session_name"
  [ -n "$model" ] && block '112;118;127' "$model"
  [ -n "$five_hour" ] && block '149;112;30' "5h $(awk -v used="$five_hour" 'BEGIN {printf "%.0f", 100-used}')% left"
  [ -n "$weekly" ] && block '149;112;30' "weekly $(awk -v used="$weekly" 'BEGIN {printf "%.0f", 100-used}')% left"
  printf '\n'
fi
