#!/usr/bin/env bash
# parallel_slots must cap concurrency at a finite cgroup quota, treat `max` and
# an absent cgroup as unlimited, and never read an existing but unreadable
# quota as unlimited (bc#10731).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/parallel-slots.sh
source "${ROOT_DIR}/scripts/lib/parallel-slots.sh"

work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
online="$(getconf _NPROCESSORS_ONLN)"
failures=0

# Build a fixture hierarchy where the leaf cgroup is /runner.slice/job and
# the leaf's cpu.max is "$1" ("absent" leaves it out, "unreadable" makes it a
# directory, which exists and cannot be read even by root).
fixture() {
  local name="$1" leaf="$2"
  local root="${work}/${name}"
  mkdir -p "${root}/runner.slice/job"
  case "${leaf}" in
    absent) ;;
    unreadable) mkdir "${root}/runner.slice/job/cpu.max" ;;
    *) printf '%s\n' "${leaf}" > "${root}/runner.slice/job/cpu.max" ;;
  esac
  printf '0::/runner.slice/job\n' > "${work}/${name}.proc"
}

expect() {
  local name="$1" want="$2" want_diag="$3" got diag
  got="$(PARALLEL_SLOTS_CGROUP_ROOT="${work}/${name}" PARALLEL_SLOTS_PROC_CGROUP="${work}/${name}.proc" \
    parallel_slots 2> "${work}/${name}.err")"
  diag="$(cat "${work}/${name}.err")"
  if [ "${got}" != "${want}" ]; then
    echo "FAIL ${name}: expected ${want} slots, got ${got}" >&2
    failures=$((failures + 1))
  fi
  if [ "${want_diag}" = yes ] && [[ "${diag}" != *"cpu.max exists but is unreadable or malformed"* ]]; then
    echo "FAIL ${name}: expected the unknown-quota diagnostic, got '${diag}'" >&2
    failures=$((failures + 1))
  elif [ "${want_diag}" = no ] && [ -n "${diag}" ]; then
    echo "FAIL ${name}: expected no diagnostic, got '${diag}'" >&2
    failures=$((failures + 1))
  fi
}

fixture finite "200000 100000"
expect finite "$((online < 2 ? online : 2))" no

fixture unlimited "max 100000"
expect unlimited "${online}" no

fixture absent absent
expect absent "${online}" no

fixture unreadable unreadable
expect unreadable 1 yes

fixture malformed "garbage"
expect malformed 1 yes

# A finite quota on an ancestor still caps an unlimited leaf.
fixture ancestor "max 100000"
printf '100000 100000\n' > "${work}/ancestor/runner.slice/cpu.max"
expect ancestor 1 no

# A runner allocation replaces listener division only when the kernel bounds
# both the runner and its parent within the reserved host budget.
fixture bounded "250000 100000"
printf '3000000 100000\n' > "$work/bounded/runner.slice/cpu.max"
bounded_slots() {
  PARALLEL_SLOTS_CGROUP_ROOT="$work/bounded" PARALLEL_SLOTS_PROC_CGROUP="$work/bounded.proc" \
    parallel_slots --bounded-parent 31
}
[[ "$(bounded_slots)" == "$((online < 2 ? online : 2))" ]] || exit 1
for parent in 'max 100000' '3200000 100000' garbage; do
  printf '%s\n' "$parent" > "$work/bounded/runner.slice/cpu.max"
  if bounded_slots >/dev/null 2>&1; then echo "FAIL unproved parent: $parent" >&2; exit 1; fi
done
printf '3000000 100000\n' > "$work/bounded/runner.slice/cpu.max"
printf 'max 100000\n' > "$work/bounded/runner.slice/job/cpu.max"
if bounded_slots >/dev/null 2>&1; then echo 'FAIL unbounded runner' >&2; exit 1; fi
rm "$work/bounded/runner.slice/job/cpu.max"
if bounded_slots >/dev/null 2>&1; then echo 'FAIL missing runner quota' >&2; exit 1; fi
printf '0::/runner.slice/../../outside\n' > "$work/bounded.proc"
if bounded_slots >/dev/null 2>&1; then echo 'FAIL escaping cgroup' >&2; exit 1; fi

# No cgroup v2 hierarchy at all: the documented fallback is the online count.
got="$(PARALLEL_SLOTS_CGROUP_ROOT="${work}/none" PARALLEL_SLOTS_PROC_CGROUP="${work}/missing.proc" parallel_slots)"
if [ "${got}" != "${online}" ]; then
  echo "FAIL no-cgroup: expected ${online} slots, got ${got}" >&2
  failures=$((failures + 1))
fi

mkdir "${work}/bin"
cat > "${work}/bin/node" <<'NODE'
#!/usr/bin/env bash
printf '%s\n' "$@"
NODE
chmod +x "${work}/bin/node"
for name in finite unreadable ancestor; do
  actual="$(PATH="${work}/bin:${PATH}" \
    PARALLEL_SLOTS_CGROUP_ROOT="${work}/${name}" \
    PARALLEL_SLOTS_PROC_CGROUP="${work}/${name}.proc" \
    bash "${ROOT_DIR}/scripts/run-node-tests.sh" 'fixture with spaces.ts' 2>"${work}/node.err")"
  want=1
  [ "${name}" != finite ] || want="$((online < 2 ? online : 2))"
  expected="$(printf '%s\n' --experimental-strip-types --no-warnings --test "--test-concurrency=${want}" 'fixture with spaces.ts')"
  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL node-${name}: budget or test arguments changed" >&2
    failures=$((failures + 1))
  fi
done

if [ "${failures}" -ne 0 ]; then
  echo "test_parallel_slots_sh: ${failures} failure(s)" >&2
  exit 1
fi
echo "test_parallel_slots_sh: OK"
