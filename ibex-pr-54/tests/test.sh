#!/bin/bash
# Verifier for hwe-bench harbor task. Mirrors the official fix-run.sh flow:
#   1. Capture agent's working-tree diff vs base_sha as /logs/verifier/model_patch.diff
#   2. git reset --hard ; git clean -fdx ; git checkout <base_sha> ; submodule update
#   3. git apply <agent patch>
#   4. bash tb_script.sh
#   5. Parse HWE_BENCH_RESULTS_START..END section using parse_test_markers semantics
#      (unique test names, PASS / FAIL / SKIP statuses)
#   6. Emit /logs/verifier/reward.json with {"reward": passed/(passed+failed), ...}
set -u

REPO=/home/ibex
BASE_SHA="cd15ce88beba8ed8496f414af361f664764f47e2"
INSTANCE_ID="lowRISC/ibex:pr-54"
VERIFIER_DIR=/logs/verifier
mkdir -p "$VERIFIER_DIR"

write_reward() {
  local reward="$1" status="$2" passed="$3" failed="$4" skipped="$5" total="$6" tb_rc="$7"
  cat > "$VERIFIER_DIR/reward.json" <<EOF
{
  "reward": $reward,
  "status": "$status",
  "passed": $passed,
  "failed": $failed,
  "skipped": $skipped,
  "total": $total,
  "tb_rc": $tb_rc,
  "instance_id": "$INSTANCE_ID"
}
EOF
  echo "$reward" > "$VERIFIER_DIR/reward.txt"
}
# Default reward; will be overwritten on success/partial. trap also covers SIGTERM/SIGINT.
write_reward 0.0 init 0 0 0 0 -1
trap 'rc=$?; if ! grep -q "\"status\": \"\\(pass\\|fail\\|partial\\|no_results\\|missing_tb\\|patch_apply_fail\\)\"" "$VERIFIER_DIR/reward.json" 2>/dev/null; then write_reward 0.0 trap 0 0 0 0 "$rc"; fi' EXIT

cd "$REPO"

# ----- Step 1: capture agent's patch (working-tree vs BASE_SHA) -----
cat >> .git/info/exclude <<'EXCLUDE'
build/
build*/
obj_dir/
sim_build/
jgproject/
_build/
scratch/
csrc/
simv
simv.*
simv.daidir/
DVEfiles/
ucli.key
transcript
*.vcd
*.fst
*.vlt
*.verilator_*
.tb_*
.hwe_*
.claude/
.codex/
.aider*
*.log
*.swp
*~
*.bak
__pycache__/
.pytest_cache/
.venv/
.cache/
.Xil/
EXCLUDE

git -c core.fileMode=false add -A 2>/dev/null || true
AGENT_PATCH=$(mktemp /tmp/agent_patch.XXXXXX.diff)
git -c core.fileMode=false diff "$BASE_SHA" --cached --no-ext-diff --no-color > "$AGENT_PATCH" 2>/dev/null || true
cp "$AGENT_PATCH" "$VERIFIER_DIR/model_patch.diff" 2>/dev/null || true

# ----- Step 2: reset to BASE_SHA, mirror official fix-run.sh -----
git reset --hard >/dev/null 2>&1 || true
git clean -fdx >/dev/null 2>&1 || true
git checkout "$BASE_SHA" >/dev/null 2>&1 || true
git submodule update --init --recursive >/dev/null 2>&1 || true

# OpenTitan-only: VCS 2024.09's stricter SV-OHCM detection flags the
# auto-generated chip_ral_pkg's `read` overrides as hiding uvm_reg::read.
# OT's vcs.hjson explicitly elevates SV-OHCM from warning to a hard error,
# which blocks elaboration on this toolchain (8 tasks: pr-9772, 10675,
# 11182, 12424, 14681, 15117, 16176, 16775). Demote back to a warning so
# the build proceeds; the underlying RAL pattern is benign. Gated by file
# existence so this is a no-op for non-OT tasks.
if [ -f hw/dv/tools/dvsim/vcs.hjson ] && grep -q -- '-error=SV-OHCM' hw/dv/tools/dvsim/vcs.hjson; then
  sed -i '/-error=SV-OHCM/d' hw/dv/tools/dvsim/vcs.hjson
fi

# OpenTitan-only: chip_sw_* tests run bazel sw_build which fetches Python
# wheels via rules_python's hermetic pip. Two issues to handle:
#
# (a) `types-*` and `git+...` lines in python-requirements.txt: types-* are
#     mypy stubs only (pr-16176 fails with "No matching distribution" when
#     bazel's hermetic Python tries to fetch types-pkg_resources==0.1.3);
#     git+ entries (fusesoc) are already in the image's conda env. Both
#     produce malformed wheels with no real runtime use — strip them.
if [ -f python-requirements.txt ]; then
  sed -i '/^types-/d; /^git+/d' python-requirements.txt
fi

# (b) lowRISC/rules_python @ 07c3f854 (pinned by pr-14681 / pr-16176) has
#     None-handling bugs in its hermetic wheel/bazel.py — pkginfo returns
#     None for some wheels (newer wheel METADATA format the bundled pkginfo
#     can't parse), and the fork's Wheel.name property + bazel.py:453 don't
#     guard. Override rules_python with a locally-patched copy.
#
#     IMPORTANT: skip when the dataset's tb_script.sh already has its own
#     rules_python wheel.py patcher (e.g. pr-16176). Our override breaks
#     the tb_script's `find "${outbase}/external/rules_python"` lookup.
RULES_PYTHON_PIN=07c3f8547abbd5b97839a48af226a0fbcfaa5e7c
RP_DIR=/tmp/rules_python_patched
TB_SCRIPT_PEEK="$(cd "$(dirname "$0")" && pwd)/tb_script.sh"
TB_HAS_OWN_RP_PATCH=0
if [ -f "$TB_SCRIPT_PEEK" ] && grep -q 'patch_rules_python_wheel\|rules_python wheel.py' "$TB_SCRIPT_PEEK" 2>/dev/null; then
  TB_HAS_OWN_RP_PATCH=1
fi
if [ "$TB_HAS_OWN_RP_PATCH" = "0" ] && [ -f third_party/python/repos.bzl ] && grep -q "$RULES_PYTHON_PIN" third_party/python/repos.bzl && [ ! -d "$RP_DIR" ]; then
  mkdir -p /tmp/rp_dl
  if curl -fSL --max-time 300 --retry 3 \
      "https://github.com/lowRISC/rules_python/archive/${RULES_PYTHON_PIN}.tar.gz" \
      -o /tmp/rp_dl/rp.tar.gz; then
    tar -xzf /tmp/rp_dl/rp.tar.gz -C /tmp/rp_dl
    mv "/tmp/rp_dl/rules_python-${RULES_PYTHON_PIN}" "$RP_DIR"
    python3 - "$RP_DIR" <<'PYEOF'
import sys
RP_DIR = sys.argv[1]
W = f"{RP_DIR}/python/pip_install/extract_wheels/lib/wheel.py"
B = f"{RP_DIR}/python/pip_install/extract_wheels/lib/bazel.py"
src = open(W).read()
# Patch .name property to fall back to filename parse when pkginfo returns None
src = src.replace(
    "@property\n    def name(self) -> str:\n        return str(self.metadata.name)",
    "@property\n    def name(self) -> str:\n        n = self.metadata.name\n        if n is None:\n            import os as _os\n            n = _os.path.basename(self._path).split(\"-\")[0]\n        return str(n)"
)
# Patch entry_points format string to handle None metadata.name/.version
src = src.replace(
    "name = \"{}-{}\".format(metadata.name.replace(\"-\", \"_\"), metadata.version)",
    "import os as _os\n            _bn = _os.path.basename(self._path).split(\"-\")\n            _n = metadata.name if metadata.name is not None else _bn[0]\n            _v = metadata.version if metadata.version is not None else (_bn[1] if len(_bn) > 1 else \"0\")\n            name = \"{}-{}\".format(_n.replace(\"-\", \"_\"), _v)"
)
open(W, "w").write(src)
src = open(B).read()
src = src.replace(
    "tags=[\"pypi_name=\" + whl.name, \"pypi_version=\" + whl.metadata.version]",
    "tags=[\"pypi_name=\" + (whl.name or \"unknown\"), \"pypi_version=\" + str(whl.metadata.version or \"0\")]"
)
# OT-fork pkginfo sometimes drops Requires-Dist on built wheels (mako has
# Requires-Dist: MarkupSafe>=0.9.2 in METADATA but generated BUILD lacks
# it, breaking regtool with ModuleNotFoundError). Append known-needed
# fallback deps to every wheel's deps list so transitive imports succeed.
src = src.replace(
    "sanitised_dependencies = [\n            sanitised_library_label(d, prefix=repo_prefix) for d in whl_deps\n        ]",
    "sanitised_dependencies = [\n            sanitised_library_label(d, prefix=repo_prefix) for d in whl_deps\n        ]\n        # OT-fork fallback deps (transitive imports the BUILD generator misses)\n        for _fb in ['MarkupSafe']:\n            _lbl = sanitised_library_label(_fb, prefix=repo_prefix)\n            if _lbl not in sanitised_dependencies and whl.name.lower() != _fb.lower():\n                sanitised_dependencies.append(_lbl)"
)
src = src.replace(
    "sanitised_wheel_file_dependencies = [\n            sanitised_file_label(d, prefix=repo_prefix) for d in whl_deps\n        ]",
    "sanitised_wheel_file_dependencies = [\n            sanitised_file_label(d, prefix=repo_prefix) for d in whl_deps\n        ]\n        for _fb in ['MarkupSafe']:\n            _lbl = sanitised_file_label(_fb, prefix=repo_prefix)\n            if _lbl not in sanitised_wheel_file_dependencies and whl.name.lower() != _fb.lower():\n                sanitised_wheel_file_dependencies.append(_lbl)"
)
open(B, "w").write(src)
print("rules_python patched OK")
PYEOF
  fi
fi
if [ "$TB_HAS_OWN_RP_PATCH" = "0" ] && [ -d "$RP_DIR" ] && ! grep -q 'override_repository=rules_python=' .bazelrc 2>/dev/null; then
  echo "common --override_repository=rules_python=$RP_DIR" >> .bazelrc
fi

# (c) rules_python's BUILD generator skips transitive Requires-Dist in this
#     fork (mako's BUILD lacks pypi__markupsafe dep, so regtool fails at
#     sw_build with ModuleNotFoundError 'markupsafe'). action_env=PYTHONPATH
#     doesn't propagate through bazel's py_binary sandbox. Direct fix:
#     pre-fetch the hermetic Python and pip-install the runtime-needed
#     transitive deps into its site-packages, so any py_binary action's
#     hermetic interpreter can import them via its own site search.
if [ "$TB_HAS_OWN_RP_PATCH" = "0" ] && [ -f third_party/python/repos.bzl ] && grep -q "$RULES_PYTHON_PIN" third_party/python/repos.bzl; then
  ./bazelisk.sh fetch @python3//:python3 >/dev/null 2>&1 || true
  HERMETIC_PY=$(find /root/.cache/bazel -name 'python3' -type f -executable -path '*python3_x86_64*/bin/*' 2>/dev/null | head -1)
  if [ -n "$HERMETIC_PY" ] && [ -x "$HERMETIC_PY" ]; then
    "$HERMETIC_PY" -m pip install --quiet markupsafe Mako PyYAML hjson tabulate 2>/dev/null || true
  fi
fi

# ----- Step 3: apply agent patch on top of base -----
# Strip incomplete binary hunks ("Binary files X and Y differ" without a
# GIT binary patch payload) — git apply otherwise aborts the entire patch
# with "cannot apply binary patch ... without full index line".
PATCH_FILTERED=$(mktemp /tmp/agent_patch_filtered.XXXXXX.diff)
awk '
  function flush() {
    if (buf != "" && !is_binary) printf "%s", buf
    buf = ""; is_binary = 0
  }
  /^diff --git / { flush() }
  /^Binary files .+ and .+ differ$/ { is_binary = 1 }
  { buf = buf $0 ORS }
  END { flush() }
' "$AGENT_PATCH" > "$PATCH_FILTERED"

PATCH_APPLIED=true
if [ -s "$PATCH_FILTERED" ]; then
  if ! git apply --whitespace=nowarn "$PATCH_FILTERED" 2>"$VERIFIER_DIR/patch_apply.err"; then
    PATCH_APPLIED=false
  fi
fi
rm -f "$PATCH_FILTERED"

# Apply dataset's test_patch by DEFAULT — many tasks (caliptra-rtl-pr-633,
# opentitan-pr-10702, pr-11151, etc.) need it for compile (test_patch adds
# missing test-side definitions or DV harness fixes). Skip ONLY when an
# opt-out marker (tests/.skip-test-patch) is present — used for the few
# tasks where test_patch introduces stricter regression-test checks that
# break the verifier even with fix_patch applied (e.g. opentitan-pr-21872).
SKIP_TP_MARKER="$(cd "$(dirname "$0")" && pwd)/.skip-test-patch"
TEST_PATCH_LOCAL="$(cd "$(dirname "$0")" && pwd)/test.patch"
if [ ! -f "$SKIP_TP_MARKER" ] && [ -s "$TEST_PATCH_LOCAL" ]; then
  TP_FILTERED=$(mktemp /tmp/test_patch_filtered.XXXXXX.diff)
  awk '
    function flush() {
      if (buf != "" && !is_binary) printf "%s", buf
      buf = ""; is_binary = 0
    }
    /^diff --git / { flush() }
    /^Binary files .+ and .+ differ$/ { is_binary = 1 }
    { buf = buf $0 ORS }
    END { flush() }
  ' "$TEST_PATCH_LOCAL" > "$TP_FILTERED"
  git apply --whitespace=nowarn "$TP_FILTERED" 2>>"$VERIFIER_DIR/patch_apply.err" || true
  rm -f "$TP_FILTERED"
fi

# ----- Step 4: run tb_script (sibling of this file) -----
TB_SCRIPT="$(cd "$(dirname "$0")" && pwd)/tb_script.sh"
TB_LOG="$VERIFIER_DIR/tb_run.log"
if [ ! -f "$TB_SCRIPT" ]; then
  write_reward 0.0 missing_tb 0 0 0 0 -1
  exit 0
fi
chmod +x "$TB_SCRIPT" 2>/dev/null || true

if ! $PATCH_APPLIED; then
  echo "[WARN] git apply failed; running tb_script against base anyway" > "$TB_LOG"
fi

# Inherit company HTTP proxy so tools like Mill / sbt can pull artifacts from
# repo1.maven.org etc. (XiangShan/rocket-chip Chisel builds). Internal hosts
# (msh.team, aliyuncs.com, etc.) are listed in NO_PROXY so they stay LAN.
# OpenTitan images already have these baked in; setting them here is a no-op
# but harmless for non-opentitan tasks where they were missing.
if [ -z "${http_proxy:-}" ]; then
  export http_proxy=http://10.84.223.241:6039
  export https_proxy=http://10.84.223.241:6039
  export HTTP_PROXY=http://10.84.223.241:6039
  export HTTPS_PROXY=http://10.84.223.241:6039
  export no_proxy=localhost,127.0.0.1,msh.team,msh.work,launchpad,svc,ksyuncs.cn,aliyuncs.com,tos-cn-beijing.ivolces.com,tos-s3-cn-beijing.ivolces.com,s3.zz2stor5.paratera.com,mos-sp01lf-xshdd.sspaas.com,ksyun.cn,volces.com,aliyun.com,goproxy.cn,goproxy.io,registry.npmmirror.com,google.cn,edu.cn
  export NO_PROXY="$no_proxy"
fi
# JVM (Mill/sbt for XiangShan/rocket-chip Chisel) ignores http_proxy env vars;
# system properties via JAVA_TOOL_OPTIONS are needed for Maven Central fetches.
# Scoped to chisel repos only — OpenTitan dvsim writes the inherited env into
# build/env_vars files and sources them; the | and *.host glob in
# nonProxyHosts trip bash word-splitting and break the simulate phase.
case "$REPO" in
  /home/xiangshan|/home/rocket-chip)
    if [ -z "${JAVA_TOOL_OPTIONS:-}" ]; then
      export JAVA_TOOL_OPTIONS="-Dhttp.proxyHost=10.84.223.241 -Dhttp.proxyPort=6039 -Dhttps.proxyHost=10.84.223.241 -Dhttps.proxyPort=6039 -Dhttp.nonProxyHosts=localhost|127.0.0.1|*.msh.team|*.msh.work|*.aliyuncs.com|*.aliyun.com|*.edu.cn"
    fi
    ;;
esac

# pr-5830 tb_script reads /home/test.patch at runtime; pr-2246 tb_script
# reads /home/fix.patch to discover updated submodule gitlinks (since
# `git apply` silently skips submodule pointer entries, the captured
# agent diff loses them — stage the canonical dataset fix_patch instead).
TEST_PATCH_LOCAL="$(cd "$(dirname "$0")" && pwd)/test.patch"
FIX_PATCH_LOCAL="$(cd "$(dirname "$0")" && pwd)/fix.patch"
if [ -f "$TEST_PATCH_LOCAL" ]; then
  cp "$TEST_PATCH_LOCAL" /home/test.patch 2>/dev/null || true
fi
if [ -f "$FIX_PATCH_LOCAL" ]; then
  cp "$FIX_PATCH_LOCAL" /home/fix.patch 2>/dev/null || true
fi

# SV-OHCM demotion attempt was reverted: VCS only accepts the no<ID> form
# combined with `all`, but `-error=all,no<ID>` upgrades every other warning
# to a hard error and breaks unrelated tasks (saw ~8 false fails in 14219
# with Error-[BMII] for unknown msg ids etc.). The 8 OpenTitan SV-OHCM tasks
# are accepted as known-broken on this VCS toolchain version (see per-task
# task.toml metadata.msh.known_broken). No surgical workaround found that
# avoids destabilizing the rest of the suite.

# Some tb_scripts (esp. rocket-chip — pr-1176, 1761, 2167, 387, etc.) hard-code
# `timeout 1100` / `timeout 1200` around sbt invocations. Cold maven caches
# under the company HTTP proxy regularly exceed these. Bump any internal
# `timeout N` where N < 3600 to 3600 in a runtime copy (source file untouched).
TB_RUN_SCRIPT=$(mktemp /tmp/tb_run.XXXXXX.sh)
python3 - "$TB_SCRIPT" "$TB_RUN_SCRIPT" <<'PY'
import re, sys
src, dst = sys.argv[1], sys.argv[2]
text = open(src).read()
# Match `timeout N`, `timeout Ns`, `timeout Nm`, `timeout Nh`. The trailing
# unit (s/m/h) is a word char so the bare \b at the digit boundary doesn't
# fire — anchor explicitly with the optional unit and a whitespace
# lookahead. Convert to seconds for the < 5400 threshold.
_unit = {'': 1, 's': 1, 'm': 60, 'h': 3600}
def bump(m):
    n = int(m.group(2)) * _unit[m.group(3)]
    return f"{m.group(1)} 5400" if n < 5400 else m.group(0)
text = re.sub(r'\b(timeout) (\d+)([smh]?)(?=\s)', bump, text)
open(dst, 'w').write(text)
PY
chmod +x "$TB_RUN_SCRIPT"

set +e
bash "$TB_RUN_SCRIPT" >> "$TB_LOG" 2>&1
TB_RC=$?
set -e
rm -f "$TB_RUN_SCRIPT"

# ----- Step 5: parse_test_markers (unique names within RESULTS_START..END) -----
SECTION=$(mktemp /tmp/tb_section.XXXXXX)
awk '
  /HWE_BENCH_RESULTS_START/ { flag=1; next }
  /HWE_BENCH_RESULTS_END/   { flag=0 }
  flag
' "$TB_LOG" > "$SECTION"
if [ ! -s "$SECTION" ]; then
  cp "$TB_LOG" "$SECTION"
fi

PASSED=$(awk -F'\\.\\.\\.' '/^TEST:/{name=$1; gsub("TEST:","",name); gsub(/^[ \t]+|[ \t]+$/,"",name); status=$2; gsub(/^[ \t]+|[ \t]+$/,"",status); if(status=="PASS")print name}' "$SECTION" | sort -u | wc -l)
FAILED=$(awk -F'\\.\\.\\.' '/^TEST:/{name=$1; gsub("TEST:","",name); gsub(/^[ \t]+|[ \t]+$/,"",name); status=$2; gsub(/^[ \t]+|[ \t]+$/,"",status); if(status=="FAIL")print name}' "$SECTION" | sort -u | wc -l)
SKIPPED=$(awk -F'\\.\\.\\.' '/^TEST:/{name=$1; gsub("TEST:","",name); gsub(/^[ \t]+|[ \t]+$/,"",name); status=$2; gsub(/^[ \t]+|[ \t]+$/,"",status); if(status=="SKIP")print name}' "$SECTION" | sort -u | wc -l)
TOTAL=$((PASSED + FAILED))

# ----- Step 6: emit reward.json -----
if ! $PATCH_APPLIED; then
  write_reward 0.0 patch_apply_fail "$PASSED" "$FAILED" "$SKIPPED" "$TOTAL" "$TB_RC"
elif [ "$TOTAL" -eq 0 ]; then
  write_reward 0.0 no_results 0 0 "$SKIPPED" 0 "$TB_RC"
elif [ "$FAILED" -eq 0 ]; then
  write_reward 1.0 pass "$PASSED" 0 "$SKIPPED" "$TOTAL" "$TB_RC"
elif [ "$PASSED" -eq 0 ]; then
  write_reward 0.0 fail 0 "$FAILED" "$SKIPPED" "$TOTAL" "$TB_RC"
else
  R=$(awk -v p="$PASSED" -v t="$TOTAL" 'BEGIN{printf "%.4f", p/t}')
  write_reward "$R" partial "$PASSED" "$FAILED" "$SKIPPED" "$TOTAL" "$TB_RC"
fi

if [ -s "$VERIFIER_DIR/model_patch.diff" ]; then
  LINES=$(wc -l < "$VERIFIER_DIR/model_patch.diff")
  echo "{\"instance_id\":\"$INSTANCE_ID\",\"patch_lines\":$LINES,\"tb_rc\":$TB_RC,\"passed\":$PASSED,\"failed\":$FAILED,\"skipped\":$SKIPPED}" > "$VERIFIER_DIR/detail.json"
else
  echo "{\"instance_id\":\"$INSTANCE_ID\",\"error\":\"empty_patch\",\"tb_rc\":$TB_RC,\"passed\":$PASSED,\"failed\":$FAILED,\"skipped\":$SKIPPED}" > "$VERIFIER_DIR/detail.json"
fi

rm -f "$AGENT_PATCH" "$SECTION"
exit 0
