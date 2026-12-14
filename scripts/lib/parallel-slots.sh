#!/usr/bin/env bash
# How many independent suites this process may run at once (bc#10731): the
# tightest cgroup v2 `cpu.max` quota on its cgroup path, which is what a
# self-hosted runner's slice sets, else the online CPU count.
#
# Each `cpu.max` on the path is one of three things. Absent, or `max`, sets no
# limit. A finite `quota period` caps the count at quota/period, at least one.
# Present but unreadable means the limit is unknown, and an unknown limit is
# never read as none: the caller gets one slot and a named diagnostic, so the
# suites run serially instead of oversubscribing a small runner.
#
# PARALLEL_SLOTS_CGROUP_ROOT and PARALLEL_SLOTS_PROC_CGROUP exist for the
# fixture test; production reads /sys/fs/cgroup and /proc/self/cgroup.
# --bounded-parent <cores> requires a finite leaf quota and a finite ancestor
# within that host budget. Unknown or unbounded allocation returns failure.

parallel_slots() {
  local root="${PARALLEL_SLOTS_CGROUP_ROOT:-/sys/fs/cgroup}"
  local proc="${PARALLEL_SLOTS_PROC_CGROUP:-/proc/self/cgroup}"
  local slots cgroup dir quota period limit parent_budget="" leaf parent_bounded=0
  if [ "$#" -gt 0 ]; then
    [[ "$#" == 2 && "$1" == --bounded-parent && "$2" =~ ^[1-9][0-9]*$ ]] || return 1
    parent_budget="$2"
  fi
  slots="$(getconf _NPROCESSORS_ONLN)"
  cgroup="$(sed -n 's/^0:://p' "${proc}" 2>/dev/null || true)"
  if [ -z "$cgroup" ]; then
    [ -z "$parent_budget" ] || return 1
    echo "$((slots > 0 ? slots : 1))"; return 0
  fi
  case "$cgroup" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$cgroup" in *'/../'*|*/..|*'/./'*|*/.|*//*|*$'\n'*) return 1 ;; esac
  root="${root%/}"
  dir="${root}${cgroup%/}"
  leaf="$dir"
  while :; do
    if [ -e "${dir}/cpu.max" ]; then
      if ! { read -r quota period < "${dir}/cpu.max"; } 2>/dev/null \
        || ! [[ "${quota}" =~ ^([1-9][0-9]*|max)$ && "${period}" =~ ^[1-9][0-9]*$ ]]; then
        echo "parallel_slots: ${dir}/cpu.max exists but is unreadable or malformed; the CPU quota is unknown, running suites one at a time" >&2
        [ -z "$parent_budget" ] || return 1
        echo 1
        return 0
      fi
      if [ "${quota}" != max ]; then
        limit=$((quota / period))
        [ "${limit}" -ge 1 ] || limit=1
        [ "${limit}" -ge "${slots}" ] || slots="${limit}"
        if [[ -n "$parent_budget" && "$dir" != "$leaf" ]] &&
           (( quota <= parent_budget * period )); then
          parent_bounded=1
        fi
      elif [[ -n "$parent_budget" && "$dir" == "$leaf" ]]; then
        return 1
      fi
    elif [[ -n "$parent_budget" && "$dir" != "$root" ]]; then
      return 1
    fi
    [ "${dir}" != "${root}" ] || break
    dir="$(dirname "${dir}")"
  done
  if [[ -n "$parent_budget" && "$parent_bounded" != 1 ]]; then return 1; fi
  echo "$((slots > 0 ? slots : 1))"
}
