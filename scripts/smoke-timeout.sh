#!/usr/bin/env bash

smoke_request_max_time() {
  local elapsed="$1"
  local total="$2"
  local maximum="$3"
  local remaining

  [[ "$elapsed" =~ ^[0-9]+$ && "$total" =~ ^[0-9]+$ && "$maximum" =~ ^[0-9]+$ ]] || return 2
  remaining=$((total - elapsed))
  ((remaining > 0)) || return 1
  ((maximum <= remaining)) || maximum="$remaining"
  printf '%s\n' "$maximum"
}
