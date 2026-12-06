#!/usr/bin/env bash
set -euo pipefail

echo "::group::Apply SUSFS patches"

required_env=(
  KERNEL_PLATFORM_FOLDER
  COMMON_KERNEL_FOLDER
  SUSFS_FOLDER
  ARTIFACTS_FOLDER
  OP_MODEL
  OP_OS_VERSION
  KSU_FOLDER
  ANDROID_VER_LOCAL
  KERNEL_VER_LOCAL
)

for v in "${required_env[@]}"; do
  if [ -z "${!v:-}" ]; then
echo "::error::Required environment variable '$v' is not set"
exit 1
  fi
done

cd "$KERNEL_PLATFORM_FOLDER"

cp "$SUSFS_FOLDER/kernel_patches/fs/"* "$COMMON_KERNEL_FOLDER/fs/"
cp "$SUSFS_FOLDER/kernel_patches/include/linux/"* "$COMMON_KERNEL_FOLDER/include/linux/"

susfs_version="$(grep '#define SUSFS_VERSION' "$COMMON_KERNEL_FOLDER/include/linux/susfs.h" | awk -F'"' '{print $2}')"

{
  echo "SUSVER=$susfs_version"
} >> "$GITHUB_ENV"

echo "$susfs_version" >> "${ARTIFACTS_FOLDER}/${OP_MODEL}_${OP_OS_VERSION}.txt"

echo "SusFS Version: $susfs_version"

case "$susfs_version" in
  v2.1.0|v2.2.0|v2.3.0|v2.4.0)
    echo "Supported SUSFS version detected: $susfs_version"
    ;;
  *)
    echo "::error::This workflow step supports SUSFS v2.1.0, v2.2.0, v2.3.0, and v2.4.0. Detected: $susfs_version"
    exit 1
    ;;
esac

echo "NEED_HOOKS=false" >> "$GITHUB_ENV"

# =============================================================================
# Generic helpers
# =============================================================================

ensure_include_after_or_top() {
  local file="$1"
  local include="$2"
  local anchor="${3:-}"

  [ -f "$file" ] || return 0

  if grep -qxF "$include" "$file"; then
return 0
  fi

  if [ -n "$anchor" ] && grep -qF "$anchor" "$file"; then
sed -i "/$(printf '%s' "$anchor" | sed 's/[.[\*^$()+?{}|]/\\&/g')/a $include" "$file"
  else
sed -i "1i$include" "$file"
  fi
}

# =============================================================================
# SukiSU compatibility helpers
# =============================================================================

# SukiSU's ksu_late_loaded (LKM "late load" mode) has no meaning for these built-in,
# kprobe-hooked SUSFS builds. The susfs enable-patch strips it tree-wide (it removes
# the definition, the extern, the assignments and every branch), but those hunks reject
# against current SukiSU, so we replicate the removal by hand. Delete the definition and
# assignments (a bare `0 = ...;` would not compile), then force every remaining read to
# the built-in-always value: !ksu_late_loaded -> 1, ksu_late_loaded -> 0. Idempotent, so
# it is a no-op wherever the patch hunks happened to apply.
neutralize_ksu_late_loaded() {
  local target="$1"
  [ -f "$target" ] || return 0

  sed -i \
-e '/^[[:space:]]*bool[[:space:]]\+ksu_late_loaded[[:space:]]*;/d' \
-e '/^[[:space:]]*ksu_late_loaded[[:space:]]*=/d' \
"$target" || true

  sed -i \
-e 's/![[:space:]]*ksu_late_loaded/1/g' \
-e 's/\bksu_late_loaded\b/0/g' \
"$target" || true
}

fix_sukisu_init_c() {
  local target="$1"
  [ -f "$target" ] || return 0

  echo "Fixing SukiSU init compatibility in: $target"

  # Current SukiSU LSM-hook layouts do not expose the legacy init/exit pair.
  # SUSFS patch hunks may leave the exit call behind even when init was removed.
  sed -i \
    -e '/ksu_lsm_hook_init[[:space:]]*();/d' \
    -e '/ksu_lsm_hook_exit[[:space:]]*();/d' \
    "$target" || true

  sed -i \
-e 's/\bksu_syscall_hook_manager_init[[:space:]]*(/ksu_syscall_hook_init(/g' \
-e 's/\bksu_syscall_hook_manager_exit[[:space:]]*(/ksu_syscall_hook_exit(/g' \
"$target" || true

  neutralize_ksu_late_loaded "$target"

  local root_dir
  root_dir="$(dirname "$(dirname "$target")")"

  # The definition is gone, so drop the now-dangling extern in the tree's ksu.h too
  # (covers the KSU tree kernel/include/ksu.h and the mirror drivers/kernelsu/include/ksu.h).
  if [ -f "$root_dir/include/ksu.h" ]; then
sed -i '/extern[[:space:]]\+bool[[:space:]]\+ksu_late_loaded[[:space:]]*;/d' "$root_dir/include/ksu.h" || true
  fi

  if ! grep -Rqs '^[[:space:]]*\(void\|int\)[[:space:]]\+ksu_syscall_hook_init[[:space:]]*(' "$root_dir" --include='*.c' 2>/dev/null; then
sed -i '/ksu_syscall_hook_init[[:space:]]*();/d' "$target" || true
  fi

  if ! grep -Rqs '^[[:space:]]*\(void\|int\)[[:space:]]\+ksu_syscall_hook_exit[[:space:]]*(' "$root_dir" --include='*.c' 2>/dev/null; then
sed -i '/ksu_syscall_hook_exit[[:space:]]*();/d' "$target" || true
  fi

  if grep -nE 'ksu_lsm_hook_init|ksu_late_loaded|ksu_syscall_hook_manager_init|ksu_syscall_hook_manager_exit' "$target"; then
echo "::error::Legacy SukiSU-incompatible symbols remain in $target"
exit 1
  fi

  echo "✅ Fixed $target"
}

ensure_susfs_init_call() {
  local target="$1"
  [ -f "$target" ] || return 0

  echo "Ensuring susfs_init() is wired in: $target"

  if ! grep -q '#include <linux/susfs.h>' "$target"; then
if grep -q '#include "ksu.h"' "$target"; then
  sed -i '/#include "ksu.h"/a #include <linux/susfs.h>' "$target"
else
  sed -i '1i#include <linux/susfs.h>' "$target"
fi
  fi

  if ! grep -q 'susfs_init[[:space:]]*();' "$target"; then
if grep -q 'ksu_feature_init[[:space:]]*();' "$target"; then
  sed -i '/ksu_feature_init[[:space:]]*();/a #ifdef CONFIG_KSU_SUSFS\n    susfs_init();\n#endif' "$target"
elif grep -q 'ksu_supercalls_init[[:space:]]*();' "$target"; then
  sed -i '/ksu_supercalls_init[[:space:]]*();/i #ifdef CONFIG_KSU_SUSFS\n    susfs_init();\n#endif' "$target"
elif grep -q 'ksu_allowlist_init[[:space:]]*();' "$target"; then
  sed -i '/ksu_allowlist_init[[:space:]]*();/i #ifdef CONFIG_KSU_SUSFS\n    susfs_init();\n#endif' "$target"
else
  echo "::error::Could not find safe anchor for susfs_init() in $target"
  sed -n '1,180p' "$target"
  exit 1
fi
  fi

  if ! grep -q 'susfs_init[[:space:]]*();' "$target"; then
echo "::error::susfs_init() was not inserted into $target"
exit 1
  fi

  echo "✅ susfs_init() is present in $target"
}

# SUSFS v2.2.0: the SUSFS KernelSU-enable patch switches setuid/sucompat handling
# to the standalone inline entry points ksu_sucompat_init() and ksu_setuid_hook_init()
# (the latter only wires ksu_kernel_umount_init(); it does NOT install a second setuid
# hook, so there is no double-hook with SukiSU's syscall-redirect path). The enable
# patch's init.c hunk rejects against SukiSU, so kernelsu_init() is left without these
# calls. Wire them in after ksu_supercalls_init(), matching the patch's intended order.
#
# Every insert is guarded on the callee actually being DEFINED in the tree, so this is a
# no-op on SUSFS v2.1.0 (where these symbols may be absent) and only activates on v2.2.0.
ensure_sukisu_inline_hook_init() {
  local target="$1"
  [ -f "$target" ] || return 0

  local root_dir
  root_dir="$(dirname "$(dirname "$target")")"

  echo "Ensuring v2.2.0 inline hook init calls in: $target"

  _fn_defined() {
    # matches "void ksu_x_init(", "void __init ksu_x_init(", "int __init ksu_x_init(" ...
    grep -RqsE "\b(void|int)([[:space:]]+__[a-z_]+)*[[:space:]]+$1[[:space:]]*\(" \
      "$root_dir" --include='*.c'
  }

  _ensure_after_supercalls() {
    local fn="$1"
    grep -qE "\b${fn}[[:space:]]*\(" "$target" && return 0            # already called
    _fn_defined "$fn" || { echo "  (skip $fn: not defined in tree)"; return 0; }
    grep -q 'ksu_supercalls_init[[:space:]]*();' "$target" || {
      echo "::error::No ksu_supercalls_init() anchor for $fn in $target"; exit 1; }
    sed -i "/ksu_supercalls_init[[:space:]]*();/a\\    ${fn}();" "$target"
    echo "  (inserted $fn after ksu_supercalls_init)"
  }

  # Insert setuid_hook first, then sucompat, so the resulting order is:
  #   ksu_supercalls_init(); ksu_sucompat_init(); ksu_setuid_hook_init();
  _ensure_after_supercalls ksu_setuid_hook_init
  _ensure_after_supercalls ksu_sucompat_init

  echo "✅ inline hook init calls ensured in $target"
}

fix_sukisu_boot_event_c() {
  local target="$1"
  [ -f "$target" ] || return 0

  echo "Fixing SukiSU boot_event compatibility in: $target"

  if grep -q 'ksu_stop_input_hook_runtime[[:space:]]*();' "$target"; then
awk '
  {
    if ($0 ~ /^[[:space:]]*ksu_stop_input_hook_runtime[[:space:]]*\(\);/) {
      indent = $0
      sub(/ksu_stop_input_hook_runtime.*/, "", indent)
      print indent "if (static_key_enabled(&ksu_is_input_hook_enabled)) {"
      print indent "    static_branch_disable(&ksu_is_input_hook_enabled);"
      print indent "    pr_info(\"ksu_input_hook is disabled\\n\");"
      print indent "}"
      next
    }
    print
  }
' "$target" > "$target.tmp"
mv "$target.tmp" "$target"
  fi

  grep -q '#include <linux/jump_label.h>' "$target" || sed -i '1i#include <linux/jump_label.h>' "$target"

  if grep -q 'ksu_is_input_hook_enabled' "$target" && \
 ! grep -q 'extern struct static_key_true ksu_is_input_hook_enabled' "$target" && \
 ! grep -q 'extern struct static_key_false ksu_is_input_hook_enabled' "$target"; then
sed -i '/#include <linux\/jump_label.h>/a extern struct static_key_true ksu_is_input_hook_enabled;' "$target"
  fi

  if grep -n 'ksu_stop_input_hook_runtime' "$target"; then
echo "::error::ksu_stop_input_hook_runtime still remains in $target"
exit 1
  fi

  echo "✅ Fixed $target"
}

fix_sukisu_ksud_integration_c() {
  local target="$1"
  [ -f "$target" ] || return 0

  echo "Fixing SukiSU ksud_integration compatibility in: $target"

  # These hook keys are defined by the kernel-side SUSFS compatibility edits
  # in fs/stat.c and drivers/input/input.c. ksud_integration.c uses them to
  # disable the optional hooks, so it must declare them explicitly.
  if grep -q 'ksu_is_init_rc_hook_enabled' "$target" || grep -q 'ksu_is_input_hook_enabled' "$target"; then
    # These keys are owned by the kernel-side compatibility definitions,
    # not by ksud_integration.c. Keep the extern declarations and remove
    # any stale local DEFINE_STATIC_KEY_* definitions before compiling.
    sed -i -E '/^[[:space:]]*DEFINE_STATIC_KEY_(TRUE|FALSE)[[:space:]]*\([[:space:]]*(ksu_is_init_rc_hook_enabled|ksu_is_input_hook_enabled)[[:space:]]*\)[[:space:]]*;[[:space:]]*$/d' "$target"
    grep -q '#include <linux/jump_label.h>' "$target" || sed -i '1i#include <linux/jump_label.h>' "$target"
    if grep -q 'ksu_is_init_rc_hook_enabled' "$target" && ! grep -Eq 'extern[[:space:]]+struct[[:space:]]+static_key_(true|false)[[:space:]]+ksu_is_init_rc_hook_enabled' "$target"; then
      sed -i '/#include <linux\/jump_label.h>/a extern struct static_key_false ksu_is_init_rc_hook_enabled;' "$target"
    fi
    if grep -q 'ksu_is_input_hook_enabled' "$target" && ! grep -Eq 'extern[[:space:]]+struct[[:space:]]+static_key_(true|false)[[:space:]]+ksu_is_input_hook_enabled' "$target"; then
      sed -i '/#include <linux\/jump_label.h>/a extern struct static_key_false ksu_is_input_hook_enabled;' "$target"
    fi
  fi

  neutralize_ksu_late_loaded "$target"

  if ! grep -q 'ksu_no_custom_rc' "$target"; then
echo "ℹ️ ksu_no_custom_rc not referenced in $target"
return 0
  fi

  if grep -qE '^[[:space:]]*(extern[[:space:]]+)?bool[[:space:]]+ksu_no_custom_rc\b|^[[:space:]]*static[[:space:]]+bool[[:space:]]+ksu_no_custom_rc\b' "$target"; then
echo "✅ ksu_no_custom_rc already declared in $target"
return 0
  fi

  local root_dir
  root_dir="$(dirname "$(dirname "$target")")"

  grep -q '#include <linux/types.h>' "$target" || sed -i '1i#include <linux/types.h>' "$target"

  if grep -RqsE '^[[:space:]]*bool[[:space:]]+ksu_no_custom_rc\b|^[[:space:]]*static[[:space:]]+bool[[:space:]]+ksu_no_custom_rc\b' "$root_dir" --include='*.c' --include='*.h' 2>/dev/null; then
sed -i '/#include <linux\/types.h>/a extern bool ksu_no_custom_rc;' "$target"
echo "✅ Added extern bool ksu_no_custom_rc to $target"
  else
sed -i '/#include <linux\/types.h>/a static bool ksu_no_custom_rc = false;' "$target"
echo "✅ Added local static bool ksu_no_custom_rc = false to $target"
  fi
}

fix_sukisu_app_profile_c() {
  local target="$1"
  [ -f "$target" ] || return 0

  echo "Fixing SukiSU app_profile compatibility in: $target"

  python3 - "$target" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text = path.read_text()

patterns = [
    r'\n[ \t]*if[ \t]*\([ \t]*cred->euid\.val[ \t]*==[ \t]*0[ \t]*\)[ \t]*\{\n[ \t]*pr_warn\("Already root, don\'t escape!\\n"\);\n[ \t]*goto out_abort_creds;\n[ \t]*\}\n',
    r'\n[ \t]*if[ \t]*\([ \t]*uid_eq\([ \t]*cred->euid[ \t]*,[ \t]*GLOBAL_ROOT_UID[ \t]*\)[ \t]*\)[ \t]*\{\n[ \t]*pr_warn\("Already root, don\'t escape!\\n"\);\n[ \t]*goto out_abort_creds;\n[ \t]*\}\n',
]

for pattern in patterns:
    text = re.sub(pattern, "\n", text, flags=re.S)

lines = text.splitlines()
new_lines = []

for line in lines:
    if re.match(r"^[ \t]*disable_seccomp[ \t]*\(\);[ \t]*$", line):
        prev1 = new_lines[-1] if len(new_lines) >= 1 else ""
        prev2 = new_lines[-2] if len(new_lines) >= 2 else ""

        if "TIF_SECCOMP" in prev1 or "TIF_SECCOMP" in prev2:
            new_lines.append(line)
        else:
            indent = re.match(r"^([ \t]*)", line).group(1)
            new_lines.append(indent + "if (likely(test_thread_flag(TIF_SECCOMP)))")
            new_lines.append(indent + "    disable_seccomp();")
    else:
        new_lines.append(line)

text = "\n".join(new_lines) + ("\n" if text.endswith("\n") else "")

text = re.sub(
    r'\n[ \t]*for_each_thread[ \t]*\([ \t]*p[ \t]*,[ \t]*t[ \t]*\)[ \t]*\{\n[ \t]*ksu_set_task_tracepoint_flag[ \t]*\([ \t]*t[ \t]*\);[ \t]*\n[ \t]*\}\n',
    "\n",
    text,
    flags=re.S,
)

path.write_text(text)

PY

  if grep -n "Already root, don't escape" "$target"; then
echo "::error::Already-root early abort still remains in $target"
exit 1
  fi

  if awk '
/^[[:space:]]*disable_seccomp[[:space:]]*\(\);/ {
  if (prev !~ /TIF_SECCOMP/ && prev2 !~ /TIF_SECCOMP/) {
    print FNR ":" $0
    bad = 1
  }
}
{ prev2 = prev; prev = $0 }
END { exit bad ? 1 : 0 }
  ' "$target"; then
:
  else
echo "::error::Unguarded disable_seccomp() still remains in $target"
exit 1
  fi

  if grep -nE 'ksu_set_task_tracepoint_flag[[:space:]]*\(' "$target"; then
echo "::error::ksu_set_task_tracepoint_flag() still remains in $target"
exit 1
  fi

  echo "✅ Fixed $target"
}

fix_sukisu_dispatch_c() {
  local target="$1"
  [ -f "$target" ] || return 0

  echo "Fixing SukiSU dispatch SUSFS compatibility in: $target"

  neutralize_ksu_late_loaded "$target"

  if ! grep -q '#include <linux/namei.h>' "$target"; then
if grep -q '#include <linux/thread_info.h>' "$target"; then
  sed -i '/#include <linux\/thread_info.h>/a #include <linux/namei.h>' "$target"
elif grep -q '^#include <linux/' "$target"; then
  sed -i '0,/^#include <linux\//s//#include <linux\/namei.h>\n&/' "$target"
else
  sed -i '1i#include <linux/namei.h>' "$target"
fi
  fi

  if ! grep -q '#include <linux/susfs.h>' "$target"; then
if grep -q '#include <linux/namei.h>' "$target"; then
  sed -i '/#include <linux\/namei.h>/a #include <linux/susfs.h>' "$target"
elif grep -q '#include <linux/thread_info.h>' "$target"; then
  sed -i '/#include <linux\/thread_info.h>/a #include <linux/susfs.h>' "$target"
elif grep -q '^#include <linux/' "$target"; then
  sed -i '0,/^#include <linux\//s//#include <linux\/susfs.h>\n&/' "$target"
else
  sed -i '1i#include <linux/susfs.h>' "$target"
fi
  fi

  if grep -qE 'SUSFS_MAGIC|CMD_SUSFS_|susfs_' "$target"; then
if ! grep -q '#include <linux/susfs.h>' "$target"; then
  echo "::error::SUSFS symbols are used but <linux/susfs.h> is missing in $target"
  exit 1
fi
  fi

  echo "✅ Fixed $target"
}

fix_sukisu_sucompat_api() {
  local base="$1"
  [ -d "$base" ] || return 0

  local c="$base/feature/sucompat.c"
  local h="$base/feature/sucompat.h"

  echo "Fixing SukiSU sucompat API in: $base"

  [ -f "$c" ] || { echo "ℹ️ sucompat.c not found in $base, skipping"; return 0; }

  # Some SukiSU trees already provide userspace_stack_buffer() as a
  # static inline in include/util.h. Remove any legacy local definition from
  # sucompat.c in that case to avoid a same-translation-unit redefinition.
  if [ -f "$base/include/util.h" ] && \
     grep -qE '(^|[[:space:]])static[[:space:]]+inline[[:space:]]+void[[:space:]]*__user[[:space:]]*\*[[:space:]]*userspace_stack_buffer[[:space:]]*\(' "$base/include/util.h"; then
    python3 - "$c" <<'PYDEDUP'
from pathlib import Path
import re, sys
p = Path(sys.argv[1])
s = p.read_text()
pattern = re.compile(r'(?m)^static\s+void\s*__user\s*\*\s*userspace_stack_buffer\s*\([^)]*\)\s*\{')
m = pattern.search(s)
if m:
    brace = s.find('{', m.start())
    depth = 0
    end = None
    for i in range(brace, len(s)):
        if s[i] == '{': depth += 1
        elif s[i] == '}':
            depth -= 1
            if depth == 0:
                end = i + 1
                break
    if end is None:
        raise SystemExit('Unbalanced userspace_stack_buffer() definition in ' + str(p))
    while end < len(s) and s[end] in ' \t': end += 1
    if end < len(s) and s[end] == '\n': end += 1
    s = s[:m.start()] + s[end:]
    p.write_text(s)
    print('  Removed duplicate local userspace_stack_buffer(); using include/util.h inline helper')
PYDEDUP
  fi

  # Compatibility for SukiSU revisions where sucompat.c calls
  # userspace_stack_buffer() but no definition exists in either source or util.h.
  if grep -q 'userspace_stack_buffer[[:space:]]*(' "$c" && \
     ! grep -qE '(^|[[:space:]])(static[[:space:]]+)?[^;]*userspace_stack_buffer[[:space:]]*\([^;]*\)[[:space:]]*\{' "$c" && \
     ! { [ -f "$base/include/util.h" ] && grep -qE '(^|[[:space:]])(static[[:space:]]+)?[^;]*userspace_stack_buffer[[:space:]]*\([^;]*\)[[:space:]]*\{' "$base/include/util.h"; }; then
    echo "  Restoring missing userspace_stack_buffer() helper in: $c"
    grep -q '#include <linux/uaccess.h>' "$c" || sed -i '1i#include <linux/uaccess.h>' "$c"
    grep -q '#include <asm/processor.h>' "$c" || sed -i '1i#include <asm/processor.h>' "$c"
    python3 - "$c" <<'PYHELPER'
from pathlib import Path
import re, sys

p = Path(sys.argv[1])
s = p.read_text()
if re.search(r'(?m)^\s*(?:static\s+)?[^;\n]*\buserspace_stack_buffer\s*\([^;{}]*\)\s*\{', s):
    raise SystemExit(0)

helper = """/* SukiSU compatibility helper: copy data to the current userspace stack. */
static void __user *userspace_stack_buffer(const void *data, size_t len)
{
    unsigned long sp = current_user_stack_pointer();
    void __user *dst;

    if (sp < len)
        return NULL;

    dst = (void __user *)(sp - len);
    if (copy_to_user(dst, data, len))
        return NULL;

    return dst;
}

"""
matches = list(re.finditer(r'(?m)^#include[^\n]*\n', s))
if matches:
    pos = matches[-1].end()
    s = s[:pos] + "\n" + helper + s[pos:]
else:
    s = helper + s
p.write_text(s)
PYHELPER
  fi
  [ -f "$h" ] || { echo "ℹ️ sucompat.h not found in $base, skipping"; return 0; }

  grep -q '#include <linux/jump_label.h>' "$c" || sed -i '1i#include <linux/jump_label.h>' "$c"
  grep -q '#include <linux/version.h>' "$c" || sed -i '1i#include <linux/version.h>' "$c"
  grep -q '#include <linux/namei.h>' "$c" || sed -i '1i#include <linux/namei.h>' "$c"

  if grep -qE 'CONFIG_KSU_SUSFS|susfs_|SUSFS_' "$c"; then
grep -q '#include <linux/susfs_def.h>' "$c" || sed -i '1i#include <linux/susfs_def.h>' "$c"
  fi

  if ! grep -qE '#include "sucompat.h"|#include "feature/sucompat.h"' "$c"; then
sed -i '1i#include "sucompat.h"' "$c"
  fi

  if grep -qE '^[[:space:]]*bool[[:space:]]+ksu_su_compat_enabled[[:space:]]+__read_mostly[[:space:]]*=[[:space:]]*true[[:space:]]*;' "$c"; then
sed -i 's/^[[:space:]]*bool[[:space:]]\+ksu_su_compat_enabled[[:space:]]\+__read_mostly[[:space:]]*=[[:space:]]*true[[:space:]]*;/DEFINE_STATIC_KEY_TRUE(ksu_su_compat_enabled);/' "$c"
  elif grep -qE '^[[:space:]]*bool[[:space:]]+ksu_su_compat_enabled[[:space:]]*=[[:space:]]*true[[:space:]]*;' "$c"; then
sed -i 's/^[[:space:]]*bool[[:space:]]\+ksu_su_compat_enabled[[:space:]]*=[[:space:]]*true[[:space:]]*;/DEFINE_STATIC_KEY_TRUE(ksu_su_compat_enabled);/' "$c"
  fi

  if ! grep -qE 'DEFINE_STATIC_KEY_(TRUE|FALSE)\(ksu_su_compat_enabled\)' "$c"; then
if grep -q '#define SU_PATH' "$c"; then
  sed -i '/#define SU_PATH/i DEFINE_STATIC_KEY_TRUE(ksu_su_compat_enabled);' "$c"
else
  sed -i '1a DEFINE_STATIC_KEY_TRUE(ksu_su_compat_enabled);' "$c"
fi
  fi

  perl -0pi -e 's/\*value\s*=\s*ksu_su_compat_enabled\s*\?\s*1\s*:\s*0\s*;/if (static_key_enabled(\&ksu_su_compat_enabled))\n        *value = 1;\n    else\n        *value = 0;/g' "$c" || true
  perl -0pi -e 's/(?<![_a-zA-Z])ksu_su_compat_enabled\s*=\s*enable\s*;/if (enable)\n        static_branch_enable(\&ksu_su_compat_enabled);\n    else\n        static_branch_disable(\&ksu_su_compat_enabled);/g' "$c" || true
  perl -0pi -e 's/(if\s*\(\s*enable\s*\)\s*static_branch_enable\(\&ksu_su_compat_enabled\);\s*else\s*static_branch_disable\(\&ksu_su_compat_enabled\);\s*){2,}/$1/gs' "$c" || true

  grep -q '#include <linux/version.h>' "$h" || sed -i '1i#include <linux/version.h>' "$h"
  grep -q '#include <linux/fs.h>' "$h" || sed -i '1i#include <linux/fs.h>' "$h"
  grep -q '#include <linux/jump_label.h>' "$h" || sed -i '1i#include <linux/jump_label.h>' "$h"

  sed -i 's/^extern bool ksu_su_compat_enabled;/extern struct static_key_true ksu_su_compat_enabled;/' "$h" || true

  if ! grep -qE 'extern[[:space:]]+struct[[:space:]]+static_key_(true|false)[[:space:]]+ksu_su_compat_enabled[[:space:]]*;' "$h"; then
if grep -q 'void ksu_sucompat_init' "$h"; then
  sed -i '/void ksu_sucompat_init/i extern struct static_key_true ksu_su_compat_enabled;' "$h"
else
  sed -i '1a extern struct static_key_true ksu_su_compat_enabled;' "$h"
fi
  fi

  if grep -qE '^[[:space:]]*long[[:space:]]+ksu_handle_faccessat_sucompat[[:space:]]*\(' "$c" && ! grep -q 'ksu_handle_faccessat_sucompat' "$h"; then
echo 'long ksu_handle_faccessat_sucompat(int orig_nr, struct pt_regs *regs);' >> "$h"
  fi

  if grep -qE '^[[:space:]]*long[[:space:]]+ksu_handle_stat_sucompat[[:space:]]*\(' "$c" && ! grep -q 'ksu_handle_stat_sucompat' "$h"; then
echo 'long ksu_handle_stat_sucompat(int orig_nr, struct pt_regs *regs);' >> "$h"
  fi

  if grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_faccessat[[:space:]]*\(' "$c" && ! grep -q 'ksu_handle_faccessat(int \*dfd' "$h"; then
echo 'int ksu_handle_faccessat(int *dfd, const char __user **filename_user, int *mode, int *__unused_flags);' >> "$h"
  fi

  if grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_stat_user[[:space:]]*\(' "$c" && ! grep -q 'ksu_handle_stat_user(int \*dfd' "$h"; then
    # Keep the prototype inside the header guard.  Appending after the final
    # #endif makes the next run concatenate it onto #endif and breaks the
    # preprocessor (the exact failure seen on OP13R).
    python3 - "$h" <<'PY2'
from pathlib import Path
import sys
h = Path(sys.argv[1])
text = h.read_text()
proto = 'int ksu_handle_stat_user(int *dfd, const char __user **filename_user, int *flags);'
# Remove a stray prototype if an earlier run left one outside the guard.
lines = [ln for ln in text.splitlines() if ln.strip() != proto]
# Also repair the exact malformed form produced by the old append logic.
lines = [ln.replace('#endifint ksu_handle_stat_user(int *dfd, const char __user **filename_user, int *flags);', '#endif') for ln in lines]
# Insert before the last preprocessor #endif (the header guard terminator).
idx = None
for i in range(len(lines) - 1, -1, -1):
    if lines[i].strip().startswith('#endif'):
        idx = i
        break
if idx is None:
    lines.append(proto)
else:
    lines.insert(idx, proto)
h.write_text('\n'.join(lines).rstrip() + '\n')
PY2
  fi

  if grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_stat[[:space:]]*\(' "$c" && ! grep -q 'ksu_handle_stat(int \*dfd' "$h"; then
if grep -qE 'ksu_handle_stat[[:space:]]*\([[:space:]]*int[[:space:]]+\*dfd,[[:space:]]*struct filename[[:space:]]+\*\*' "$c"; then
  cat >> "$h" <<'HEOF'

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0) && defined(CONFIG_KSU_SUSFS)
int ksu_handle_stat(int *dfd, struct filename **filename, int *flags);
#endif
HEOF
else
  echo 'int ksu_handle_stat(int *dfd, const char __user **filename_user, int *flags);' >> "$h"
fi
  fi

  sed -i 's/long ksu_handle_execve_sucompat(const char __user \*\*filename_user, int orig_nr, struct pt_regs \*regs);/long ksu_handle_execve_sucompat(const char __user **filename_user, int orig_nr, const struct pt_regs *regs);/' "$h" || true

  # ---------------------------------------------------------------------------
  # Fix SukiSU v4.1.x sulog API mismatch.
  #
  # Newer SukiSU declares:
  #   ksu_sulog_capture_sucompat(..., struct user_arg_ptr *argv_user, ...)
  #
  # Some SUSFS/SukiSU compatibility patches leave older code like:
  #   const char __user *const __user *argv_user = ...
  #   ksu_sulog_capture_sucompat(path, NULL, GFP_KERNEL);
  #
  # That fails with:
  #   incompatible pointer types passing 'const char __user *const __user *'
  #   to parameter of type 'struct user_arg_ptr *'
  #
  # Wrap the raw native argv pointer into struct user_arg_ptr.
  # ---------------------------------------------------------------------------

  # Hard fallback before sucompat argv_user fixer.
  perl -0pi -e 's/ksu_sulog_capture_sucompat\s*\(\s*\*filename_user\s*,\s*argv_user\s*,\s*GFP_KERNEL\s*\)/ksu_sulog_capture_sucompat(path, NULL, GFP_KERNEL)/g' "$c"

  if grep -q 'ksu_sulog_capture_sucompat(\*filename_user, argv_user, GFP_KERNEL)' "$c"; then
echo "  Fixing ksu_sulog_capture_sucompat argv_user type in: $c"

python3 - "$c" <<'PY'
from pathlib import Path
import re
import sys

if len(sys.argv) < 2:
    print("::error::Missing target file argument")
    sys.exit(1)

p = Path(sys.argv[1])

if not p.exists():
    print(f"::error::Target file does not exist: {p}")
    sys.exit(1)

s = p.read_text()

if "#include <linux/errno.h>" not in s:
    s = "#include <linux/errno.h>\n" + s

if "#include <linux/fs.h>" not in s:
    s = "#include <linux/fs.h>\n" + s

if "#include <linux/binfmts.h>" not in s:
    s = "#include <linux/binfmts.h>\n" + s

s = re.sub(
    r"return\s+ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;",
    "return -ENOSYS;",
    s,
    flags=re.S,
)

p.write_text(s)

PY
  fi

  if ! grep -qE 'DEFINE_STATIC_KEY_(TRUE|FALSE)\(ksu_su_compat_enabled\)' "$c"; then
echo "::error::ksu_su_compat_enabled static_key definition missing in $c"
exit 1
  fi

  if grep -q 'extern bool ksu_su_compat_enabled' "$h"; then
echo "::error::Old bool declaration remains in $h"
exit 1
  fi

  # Hard fallback for older SukiSU execve sucompat handler shape.
  # This handles:
  #   ksu_sulog_capture_sucompat(*filename_user, argv_user, GFP_KERNEL)
  perl -0pi -e 's/ksu_sulog_capture_sucompat\s*\(\s*\*filename_user\s*,\s*argv_user\s*,\s*GFP_KERNEL\s*\)/ksu_sulog_capture_sucompat(path, NULL, GFP_KERNEL)/g' "$c"

  if grep -q 'ksu_sulog_capture_sucompat(\*filename_user, argv_user, GFP_KERNEL)' "$c"; then
echo "::error::Old incompatible ksu_sulog_capture_sucompat argv_user call remains in $c"
grep -n 'ksu_sulog_capture_sucompat' "$c" || true
exit 1
  fi

  if grep -q 'ksu_sulog_capture_sucompat(\*filename_user, &argv_arg_ptr, GFP_KERNEL)' "$c"; then
if ! grep -q 'struct user_arg_ptr argv_arg_ptr;' "$c"; then
  echo "::error::argv_arg_ptr is used but not declared in $c"
  grep -nE 'argv_arg_ptr|ksu_sulog_capture_sucompat' "$c" || true
  exit 1
fi

if ! grep -q '#include <linux/binfmts.h>' "$c"; then
  echo "::error::struct user_arg_ptr compatibility include is missing in $c"
  grep -nE 'linux/binfmts.h|argv_arg_ptr|ksu_sulog_capture_sucompat' "$c" || true
  exit 1
fi

if grep -q 'argv_arg_ptr.is_compat = false;' "$c" && \
   ! grep -q '#ifdef CONFIG_COMPAT' "$c"; then
  echo "::error::argv_arg_ptr.is_compat is unguarded by CONFIG_COMPAT in $c"
  grep -nE 'CONFIG_COMPAT|argv_arg_ptr|ksu_sulog_capture_sucompat' "$c" || true
  exit 1
fi
  fi

  if ! grep -qE 'ksu_handle_faccessat_sucompat|ksu_handle_faccessat[[:space:]]*\(' "$c"; then
echo "::error::No faccessat sucompat handler found in $c"
exit 1
  fi

  if ! grep -qE 'ksu_handle_stat_sucompat|ksu_handle_stat[[:space:]]*\(' "$c"; then
echo "::error::No stat sucompat handler found in $c"
exit 1
  fi

  # Cleanup: silence harmless unused argv_user warning in sucompat.c.
  # Some SukiSU/SUSFS compatibility paths keep argv_user for ABI/logging compatibility.
  # Use a guarded path because this function may run with set -u before sucompat_c exists.
  local _sucompat_cleanup_c="${sucompat_c:-$base/feature/sucompat.c}"
  if [ -f "$_sucompat_cleanup_c" ]; then
    perl -0pi -e 's/(const\s+char\s+__user\s+\*const\s+__user\s+\*argv_user\s*=\s*\(const\s+char\s+__user\s+\*const\s+__user\s+\*\)PT_REGS_PARM2\(regs\);\n)(?!\s*\(void\)argv_user;)/$1    (void)argv_user;\n/g' "$_sucompat_cleanup_c" 2>/dev/null || true
  fi

  echo "✅ sucompat API fixed in: $base"
}


# Remove the obsolete ksud stop-hook call independently of the execveat API
# variant. SUSFS may leave this call in either the KernelSU source tree or the
# common/drivers mirror, even when ksud_integration.c does not match the newer
# SukiSU signature used by the execveat compatibility fixer above.
fix_ksu_stop_ksud_execve_hook() {
  local root="$1"
  local init_c="$root/core/init.c"
  [ -f "$init_c" ] || return 0

  if grep -RqsE '^[[:space:]]*(static[[:space:]]+)?(void|int|bool)[[:space:]]+ksu_stop_ksud_execve_hook[[:space:]]*\(' \
      "$root" --include='*.c' --include='*.h' 2>/dev/null; then
    echo "Keeping ksu stop-hook call: implementation/prototype exists under $root"
  else
    if grep -qE '^[[:space:]]*ksu_stop_ksud_execve_hook[[:space:]]*\([[:space:]]*\)[[:space:]]*;' "$init_c"; then
      sed -i '/^[[:space:]]*ksu_stop_ksud_execve_hook[[:space:]]*([[:space:]]*)[[:space:]]*;/d' "$init_c"
      echo "Removed undeclared ksu_stop_ksud_execve_hook() from $init_c"
    fi
  fi
}

fix_sukisu_forced_execveat_link_symbols() {
  local base="$1"
  [ -d "$base" ] || return 0

  local sucompat_c="$base/feature/sucompat.c"
  local sucompat_h="$base/feature/sucompat.h"
  local ksud_integration_c="$base/runtime/ksud_integration.c"

  echo "Force-fixing SukiSU execveat/link symbols in: $base"
  # Reconcile the upstream SUSFS execve-handler API hunk with SukiSU's own API.
  # SukiSU uses (const char *path, struct user_arg_ptr *argv); the upstream
  # KernelSU declaration uses fd/filename/argv/envp/flags and is not compatible.
  python3 - "$base" <<'PYKSUD'
from pathlib import Path
import re
import sys

base = Path(sys.argv[1])
c = base / "runtime/ksud_integration.c"
h = base / "runtime/ksud.h"
if c.is_file():
    source = c.read_text()
    custom = re.search(
        r'\bvoid\s+ksu_handle_execveat_ksud\s*\(\s*const\s+char\s*\*\s*path\s*,\s*struct\s+user_arg_ptr\s*\*\s*argv\s*\)',
        source,
    )
    if custom:
        # This stop-hook belongs to the upstream API migration and is absent
        # from this SukiSU tree; keeping the call creates an implicit declaration.
        source = re.sub(r'^[ \t]*ksu_stop_ksud_execve_hook\(\);[ \t]*\n', '', source, flags=re.M)
        c.write_text(source)
        # The SUSFS patch can also replace the SukiSU two-argument call in
        # feature/sucompat.c with the upstream five-argument API. Restore the
        # SukiSU call shape and derive the path from struct filename.
        sucompat = base / "feature/sucompat.c"
        if sucompat.is_file():
            compat_source = sucompat.read_text()
            compat_source, call_count = re.subn(
                r'\(void\)\s*ksu_handle_execveat_ksud\s*\(\s*fd\s*,\s*filename_ptr\s*,\s*argv\s*,\s*envp\s*,\s*flags\s*\)\s*;',
                '(void)ksu_handle_execveat_ksud((filename_ptr && *filename_ptr) ? (*filename_ptr)->name : NULL, argv);',
                compat_source,
            )
            if call_count:
                sucompat.write_text(compat_source)
                print(f"Restored {call_count} SukiSU execveat call(s) in feature/sucompat.c")
        if h.is_file():
            header = h.read_text()
            proto = "void ksu_handle_execveat_ksud(const char *path, struct user_arg_ptr *argv);"
            pattern = r'\bint\s+ksu_handle_execveat_ksud\s*\([^;]*\);'
            if re.search(pattern, header, flags=re.S):
                header = re.sub(pattern, proto, header, count=1, flags=re.S)
            elif not re.search(r'\bvoid\s+ksu_handle_execveat_ksud\s*\(', header):
                header = header.rstrip() + "\n\n" + proto + "\n"
            h.write_text(header)
            print("Aligned ksud.h with the existing SukiSU execve handler API")

# The SUSFS compatibility patch can add this stop-hook call to core/init.c,
# although the selected SukiSU revision does not implement or declare the hook.
# Remove only the orphan call; retain it automatically if this SukiSU tree has
# a real declaration/implementation (for example, a future upstream revision).
        init_c = base / "core/init.c"
        if init_c.is_file():
            has_stop_hook = False
            for candidate in base.rglob("*"):
                if candidate.suffix not in (".c", ".h") or not candidate.is_file():
                    continue
                try:
                    candidate_text = candidate.read_text(errors="replace")
                except OSError:
                    continue
                if re.search(r"\b(?:static\s+)?(?:void|int|bool)\s+ksu_stop_ksud_execve_hook\s*\(", candidate_text):
                    has_stop_hook = True
                    break
            if not has_stop_hook:
                init_source = init_c.read_text()
                init_source, removed = re.subn(
                    r"^[ \t]*ksu_stop_ksud_execve_hook\s*\(\s*\)\s*;[ \t]*\n",
                    "", init_source, flags=re.M,
                )
                if removed:
                    init_c.write_text(init_source)
                    print(f"Removed {removed} undeclared SukiSU stop-hook call(s) from {init_c}")
        print("Removed the incompatible upstream-only ksud stop-hook call")
PYKSUD
  # Hard fallback: fix wrong ksu_handle_execveat_init stub signature in ksud_integration.c.
  # Some compatibility paths accidentally create:
  #   void ksu_handle_execveat_init(void)
  # but the SukiSU execveat flow expects:
  #   int ksu_handle_execveat_init(struct filename *, struct user_arg_ptr *, struct user_arg_ptr *)
  python3 - "$ksud_integration_c" <<'PY'
from pathlib import Path
import re
import sys

p = Path(sys.argv[1])
s = p.read_text()

good_sig = "int ksu_handle_execveat_init(struct filename *filename, struct user_arg_ptr *argv_user, struct user_arg_ptr *envp_user)"

good_body = """int ksu_handle_execveat_init(struct filename *filename, struct user_arg_ptr *argv_user, struct user_arg_ptr *envp_user)
{
    /*
     * Compatibility stub for SukiSU/SUSFS execveat integration.
     * Real sucompat handling may live in kernel/feature/sucompat.c on some trees.
     */
    (void)filename;
    (void)argv_user;
    (void)envp_user;
    return 0;
}
"""

# Replace the known bad stub:
#   void ksu_handle_execveat_init(void) { ... }
s = re.sub(
    r'void\s+ksu_handle_execveat_init\s*\(\s*void\s*\)\s*\{[^{}]*(?:\{[^{}]*\}[^{}]*)*\}',
    good_body,
    s,
    flags=re.S,
)

# If no compatible body exists, append one.
if good_sig not in s:
    s = s.rstrip() + "\n\n" + good_body + "\n"

p.write_text(s)
PY


  if [ -f "$sucompat_c" ]; then
grep -q '#include <linux/errno.h>' "$sucompat_c" || sed -i '1i#include <linux/errno.h>' "$sucompat_c"
grep -q '#include <linux/fs.h>' "$sucompat_c" || sed -i '1i#include <linux/fs.h>' "$sucompat_c"
grep -q '#include <linux/binfmts.h>' "$sucompat_c" || sed -i '1i#include <linux/binfmts.h>' "$sucompat_c"

# Hard fallback: remove old direct ksu_syscall_table calls from sucompat.c.
perl -0pi -e 's/\bret\s*=\s*ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;/ret = 0;/g; s/\breturn\s+ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;/return 0;/g' "$sucompat_c"

if grep -q 'ksu_syscall_table' "$sucompat_c"; then
  python3 - "$sucompat_c" <<'PY2'
from pathlib import Path
import re
import sys

p = Path(sys.argv[1])
s = p.read_text()

s = re.sub(
r'\bret\s*=\s*ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;',
'ret = 0;',
s,
flags=re.S,
)

s = re.sub(
r'return\s+ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;',
'return -ENOSYS;',
s,
flags=re.S,
)

p.write_text(s)
PY2
fi

if ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat[[:space:]]*\(' "$sucompat_c"; then
  cat >> "$sucompat_c" <<'CEOF'

/*
 * SukiSU/SUSFS compatibility shim.
 *
 * Some SUSFS patchsets expect KernelSU-style execveat hooks, while newer
 * SukiSU Ultra trees may not expose these exact symbols. Returning 0 keeps
 * the normal kernel execveat path unchanged.
 */
int ksu_handle_execveat(int *fd, struct filename **filename_ptr,
                    struct user_arg_ptr *argv, struct user_arg_ptr *envp,
                    int *flags)
{
return 0;
}
CEOF
fi

if ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat_sucompat[[:space:]]*\(' "$sucompat_c"; then
  cat >> "$sucompat_c" <<'CEOF'

int ksu_handle_execveat_sucompat(int *fd, struct filename **filename_ptr,
                             struct user_arg_ptr *argv, struct user_arg_ptr *envp,
                             int *flags)
{
return 0;
}
CEOF
fi
  fi

  if [ -f "$sucompat_h" ]; then
grep -q '#include <linux/binfmts.h>' "$sucompat_h" || sed -i '1i#include <linux/binfmts.h>' "$sucompat_h"
grep -q '#include <linux/fs.h>' "$sucompat_h" || sed -i '1i#include <linux/fs.h>' "$sucompat_h"

# Only add the shim prototype when sucompat.c does NOT already define the function.
# SUSFS v2.2.0 defines ksu_handle_execveat*() in sucompat.c with `void *argv, void *envp`,
# and these are called only internally (no external caller needs a header prototype).
# Adding our `struct user_arg_ptr *` prototype here would conflict with that definition.
if ! grep -q 'ksu_handle_execveat(int \*fd' "$sucompat_h" \
   && ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat[[:space:]]*\(' "$sucompat_c"; then
  cat >> "$sucompat_h" <<'HEOF'

int ksu_handle_execveat(int *fd, struct filename **filename_ptr,
                    struct user_arg_ptr *argv, struct user_arg_ptr *envp,
                    int *flags);
HEOF
fi

if ! grep -q 'ksu_handle_execveat_sucompat(int \*fd' "$sucompat_h" \
   && ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat_sucompat[[:space:]]*\(' "$sucompat_c"; then
  cat >> "$sucompat_h" <<'HEOF'

int ksu_handle_execveat_sucompat(int *fd, struct filename **filename_ptr,
                             struct user_arg_ptr *argv, struct user_arg_ptr *envp,
                             int *flags);
HEOF
fi
  fi

  if [ -f "$ksud_integration_c" ]; then
if grep -q 'ksu_handle_execveat_init[[:space:]]*(' "$ksud_integration_c"; then
  # Skip the stub if ksu_handle_execveat_init() is already DEFINED anywhere in the tree.
  # SUSFS v2.2.0 defines it in feature/sucompat.c, so a second body here would be a
  # duplicate-symbol link error. (ksud_integration.c only carries an extern decl on v2.2.0.)
  if ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat_init[[:space:]]*\(' "$ksud_integration_c" \
     && ! grep -RqsE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat_init[[:space:]]*\(' "$base" --include='*.c'; then
    cat >> "$ksud_integration_c" <<'CEOF'

/*
 * SukiSU/SUSFS compatibility shim.
 *
 * Some SUSFS patchsets expect ksu_handle_execveat_init(), while this SukiSU
 * Ultra tree may only declare or call it. Provide the missing body.
 */
int ksu_handle_execveat_init(struct filename *filename, struct user_arg_ptr *argv_user, struct user_arg_ptr *envp_user)
{
    (void)filename;
    (void)argv_user;
    (void)envp_user;
    return 0;
}
CEOF
  fi
fi
  fi

  # Final local cleanup after Python rewrite.
  perl -0pi -e 's/\bret\s*=\s*ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;/ret = 0;/g; s/\breturn\s+ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;/return 0;/g' "$sucompat_c" 2>/dev/null || true

  if [ -f "$sucompat_c" ]; then
  # Hard fallback before validation: remove old direct ksu_syscall_table calls from sucompat.c.
  perl -0pi -e 's/\bret\s*=\s*ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;/ret = 0;/g; s/\breturn\s+ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;/return 0;/g' "$sucompat_c"

if grep -q 'ksu_syscall_table' "$sucompat_c"; then
  echo "::error::ksu_syscall_table reference still remains in $sucompat_c"
  grep -n 'ksu_syscall_table' "$sucompat_c" || true
  exit 1
fi

if ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat[[:space:]]*\(' "$sucompat_c"; then
  echo "::error::ksu_handle_execveat implementation missing in $sucompat_c"
  exit 1
fi

if ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat_sucompat[[:space:]]*\(' "$sucompat_c"; then
  echo "::error::ksu_handle_execveat_sucompat implementation missing in $sucompat_c"
  exit 1
fi
  fi

  # Hard fallback before execveat_init validation: normalize bad void stub to int stub.
  if [ -f "$ksud_integration_c" ]; then
    python3 - "$ksud_integration_c" <<'PY'
from pathlib import Path
import re
import sys

p = Path(sys.argv[1])
s = p.read_text()

good_sig = "int ksu_handle_execveat_init(struct filename *filename, struct user_arg_ptr *argv_user, struct user_arg_ptr *envp_user)"
good_body = """int ksu_handle_execveat_init(struct filename *filename, struct user_arg_ptr *argv_user, struct user_arg_ptr *envp_user)
{
    (void)filename;
    (void)argv_user;
    (void)envp_user;
    return 0;
}
"""

s = re.sub(
    r'void\s+ksu_handle_execveat_init\s*\(\s*void\s*\)\s*\{[^{}]*\}',
    good_body,
    s,
    flags=re.S,
)

if "ksu_handle_execveat_init(" in s and good_sig not in s:
    s = s.rstrip() + "\n\n" + good_body + "\n"

p.write_text(s)
PY
  fi

  if [ -f "$ksud_integration_c" ] && grep -q 'ksu_handle_execveat_init[[:space:]]*(' "$ksud_integration_c"; then
# The definition may live in ksud_integration.c (older trees) OR feature/sucompat.c
# (SUSFS v2.2.0). Accept either — only fail if it's defined nowhere in the tree.
if ! grep -RqsE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat_init[[:space:]]*\(' "$base" --include='*.c'; then
  echo "::error::ksu_handle_execveat_init referenced but no definition found under $base"
  grep -rn 'ksu_handle_execveat_init' "$base" --include='*.c' || true
  exit 1
fi
  fi

  echo "✅ forced execveat/link symbol compatibility fixed in: $base"
}


fix_sukisu_syscall_event_bridge() {
  local target="$1"
  [ -f "$target" ] || return 0

  local base
  base="$(dirname "$(dirname "$target")")"
  local sucompat_c="$base/feature/sucompat.c"

  echo "Fixing syscall_event_bridge sucompat API in: $target"

  grep -q '#include <linux/jump_label.h>' "$target" || sed -i '1i#include <linux/jump_label.h>' "$target"

  sed -i \
-e 's/if[[:space:]]*([[:space:]]*!ksu_su_compat_enabled[[:space:]]*)/if (!static_key_enabled(\&ksu_su_compat_enabled))/g' \
-e 's/else[[:space:]]*if[[:space:]]*([[:space:]]*ksu_su_compat_enabled[[:space:]]*)/else if (static_key_enabled(\&ksu_su_compat_enabled))/g' \
"$target" || true

  perl -0pi -e 's/ksu_handle_execve_sucompat\(([^,]+),\s*orig_nr,\s*\(struct\s+pt_regs\s*\*\)\s*regs\)/ksu_handle_execve_sucompat($1, orig_nr, regs)/g' "$target" || true

  # SUSFS v2.2.0: the enable patch changes the setuid handler definition from the old
  # 2-arg  ksu_handle_setresuid(old_uid, new_uid)
  # to the 3-arg ksu_handle_setresuid(uid_t ruid, uid_t euid, uid_t suid)
  # (only the first arg, ruid, is actually consumed; the handler gates on the zygote SID).
  # SukiSU's tracepoint bridge still emits the OLD 2-arg call, which no longer compiles.
  # Rewrite the bridge call to the 3-arg form using the post-syscall creds. Guarded on the
  # 3-arg definition actually being present, so this stays a no-op on SUSFS v2.1.0.
  if grep -RqsE 'int[[:space:]]+ksu_handle_setresuid[[:space:]]*\([^)]*\beuid\b[^)]*\bsuid\b' \
       "$(dirname "$(dirname "$target")")" --include='*.c'; then
    echo "  setresuid: migrating bridge call to 3-arg v2.2.0 signature"
    perl -0pi -e 's/ksu_handle_setresuid\s*\(\s*old_uid\s*,\s*current_uid\(\)\.val\s*\)/ksu_handle_setresuid(current_uid().val, current_euid().val, current_uid().val)/g' "$target" || true
    # The pre-syscall old_uid local is now unused; keep it but silence -Wunused.
    perl -0pi -e 's/\buid_t\s+old_uid\s*=\s*current_uid\(\)\.val;/uid_t old_uid __maybe_unused = current_uid().val;/g' "$target" || true

    if grep -qE 'ksu_handle_setresuid\s*\(\s*old_uid\s*,' "$target"; then
      echo "::error::Old 2-arg ksu_handle_setresuid bridge call remains in $target"
      grep -n 'ksu_handle_setresuid' "$target" || true
      exit 1
    fi
  fi

  [ -f "$sucompat_c" ] || {
echo "ℹ️ sucompat.c not found for bridge base $base, skipping API migration"
return 0
  }

  local has_old_stat=false
  local has_old_faccess=false
  local has_new_stat_user=false
  local has_new_stat_filename=false
  local has_new_faccess=false

  grep -qE '^[[:space:]]*long[[:space:]]+ksu_handle_stat_sucompat[[:space:]]*\(' "$sucompat_c" && has_old_stat=true
  grep -qE '^[[:space:]]*long[[:space:]]+ksu_handle_faccessat_sucompat[[:space:]]*\(' "$sucompat_c" && has_old_faccess=true
  grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_faccessat[[:space:]]*\(' "$sucompat_c" && has_new_faccess=true

  if grep -qE 'ksu_handle_stat[[:space:]]*\([[:space:]]*int[[:space:]]+\*dfd,[[:space:]]*struct filename[[:space:]]+\*\*' "$sucompat_c"; then
    has_new_stat_filename=true
  elif grep -qE 'ksu_handle_stat[[:space:]]*\([[:space:]]*int[[:space:]]+\*dfd,[[:space:]]*const char __user[[:space:]]+\*\*' "$sucompat_c"; then
    has_new_stat_user=true
  fi

  # Linux 6.1 / OP13R: the VFS handler takes struct filename **, while the
  # syscall-event bridge has a userspace filename pointer. Never pass the
  # userspace pointer to the VFS handler.
  if [ "$has_new_stat_filename" = true ] && [ "$has_new_stat_user" = false ] && \
     ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_stat_user[[:space:]]*\(' "$sucompat_c"; then
    cat >> "$sucompat_c" <<'OP13R_STAT_USER_EOF'

/* OP13R/Linux 6.1: userspace stat compatibility handler. */
int ksu_handle_stat_user(int *dfd, const char __user **filename_user, int *flags)
{
    (void)dfd;
    (void)flags;

    if (unlikely(!filename_user))
        return 0;

    {
        char path[sizeof(su_path) + 1] = {0};

        if (strncpy_from_user(path, *filename_user, sizeof(path) - 1) < 0)
            return 0;

        if (unlikely(!memcmp(path, su_path, sizeof(su_path))))
            *filename_user = sh_user_path();
    }

    return 0;
}
OP13R_STAT_USER_EOF
    echo "  stat: added OP13R ksu_handle_stat_user() bridge handler"
    has_new_stat_user=true
  fi

  if [ "$has_old_stat" = true ]; then
    echo "  stat: keeping old ksu_handle_stat_sucompat bridge API"
  elif [ "$has_new_stat_user" = true ]; then
    perl -0pi -e 's/ksu_handle_stat_sucompat\s*\(\s*orig_nr\s*,\s*\(struct\s+pt_regs\s*\*\)\s*regs\s*\)/ksu_handle_stat_user((int *)\&PT_REGS_PARM1(regs), (const char __user **)\&PT_REGS_PARM2(regs), (int *)\&PT_REGS_SYSCALL_PARM4(regs))/g' "$target" || true
    perl -0pi -e 's/ksu_handle_stat\s*\(\s*dfd\s*,\s*filename_user\s*,\s*flags\s*\)/ksu_handle_stat_user(dfd, filename_user, flags)/g' "$target" || true
    echo "  stat: normalized syscall bridge to ksu_handle_stat_user()"
  elif grep -q 'ksu_handle_stat_sucompat' "$target"; then
    echo "::warning::stat bridge uses legacy ksu_handle_stat_sucompat() and no compatible replacement was found"
  fi

  if grep -q 'ksu_handle_faccessat_sucompat' "$target"; then
if [ "$has_old_faccess" = true ]; then
  echo "  faccessat: keeping old ksu_handle_faccessat_sucompat bridge call"
elif [ "$has_new_faccess" = true ]; then
  perl -0pi -e 's{return\s+ksu_handle_faccessat_sucompat\s*\(\s*orig_nr\s*,\s*\(struct\s+pt_regs\s*\*\)\s*regs\s*\)\s*;}{dfd = (int *)\&PT_REGS_PARM1(regs);\n    filename_user = (const char __user **)\&PT_REGS_PARM2(regs);\n    mode = (int *)\&PT_REGS_PARM3(regs);\n    ksu_handle_faccessat(dfd, filename_user, mode, NULL);\n    return ksu_syscall_table[orig_nr](regs);}gx' "$target" || true
fi
  fi

  echo "✅ Fixed $target"
}

fix_sukisu_uapi_compatibility() {
  # extension.h embeds this command structure by value, so a forward declaration
  # is insufficient. Define it before the use and guard the copy in supercall.h.
  local ext="$COMMON_KERNEL_FOLDER/include/uapi/extension.h"
  local sc="$COMMON_KERNEL_FOLDER/include/uapi/supercall.h"

  if [ -f "$ext" ] && grep -qE 'struct[[:space:]]+ksu_add_try_umount_cmd[[:space:]]+add[[:space:]]*;' "$ext"; then
    if [ -f "$sc" ] && ! grep -q 'KSU_ADD_TRY_UMOUNT_CMD_DEFINED' "$sc"; then
      perl -0pi -e 's{(^[\t ]*struct[\t ]+ksu_add_try_umount_cmd[\t ]*\{.*?^[\t ]*\};)}{#ifndef KSU_ADD_TRY_UMOUNT_CMD_DEFINED\n#define KSU_ADD_TRY_UMOUNT_CMD_DEFINED\n$1\n#endif}ms' "$sc"
    fi

    if ! grep -q 'KSU_ADD_TRY_UMOUNT_CMD_DEFINED' "$ext"; then
      grep -qE '^#include[[:space:]]*[<"]linux/types\.h[>"]' "$ext" || sed -i '1i#include <linux/types.h>' "$ext"
      perl -0pi -e 's{(^#define[\t ]+[A-Za-z0-9_]+[\t ]*\n)}{$1#ifndef KSU_ADD_TRY_UMOUNT_CMD_DEFINED\n#define KSU_ADD_TRY_UMOUNT_CMD_DEFINED\nstruct ksu_add_try_umount_cmd {\n    __aligned_u64 arg;\n    __u32 flags;\n    __u8 mode;\n};\n#endif\n}m' "$ext"
    fi
  fi

  # Some SukiSU revisions retain a call to the removed dynamic-manager loader.
  # Keep it only if a real implementation exists; add the missing prototype for
  # a global implementation, otherwise drop the obsolete call.
  local target root def
  for target in "$KSU_FOLDER/kernel/core/init.c" "$COMMON_KERNEL_FOLDER/drivers/kernelsu/core/init.c"; do
    [ -f "$target" ] || continue
    grep -qE 'ksu_dynamic_manager_load[[:space:]]*\(' "$target" || continue
    def=""
    for root in "$KSU_FOLDER/kernel" "$COMMON_KERNEL_FOLDER/drivers/kernelsu"; do
      [ -d "$root" ] || continue
      def="$(grep -R -nE '^[[:space:]]*(static[[:space:]]+)?void[[:space:]]+ksu_dynamic_manager_load[[:space:]]*\([^;]*\)[[:space:]]*\{' "$root" --include='*.c' 2>/dev/null | head -n 1 || true)"
      [ -n "$def" ] && break
    done

    if [ -n "$def" ]; then
      if [[ "$def" == "$target:"* ]]; then
        if ! sed -n '1,/ksu_dynamic_manager_load[[:space:]]*();/p' "$target" | grep -qE '^[[:space:]]*(static[[:space:]]+)?void[[:space:]]+ksu_dynamic_manager_load[[:space:]]*\('; then
          if [[ "$def" == *'static void'* ]]; then
            sed -i '1i static void ksu_dynamic_manager_load(void);' "$target"
          else
            sed -i '1i void ksu_dynamic_manager_load(void);' "$target"
          fi
        fi
      elif [[ "$def" != *'static void'* ]]; then
        sed -i '1i extern void ksu_dynamic_manager_load(void);' "$target"
      else
        sed -i '/ksu_dynamic_manager_load[[:space:]]*();/d' "$target"
      fi
    else
      sed -i '/ksu_dynamic_manager_load[[:space:]]*();/d' "$target"
    fi
  done
}

fix_sukisu_linker_symbols() {
  echo "Applying SukiSU linker-symbol compatibility cleanup..."

  for kbuild in \
"$KSU_FOLDER/kernel/Kbuild" \
"$COMMON_KERNEL_FOLDER/drivers/kernelsu/Kbuild"; do
if [ -f "$kbuild" ]; then
  if [ -f "$(dirname "$kbuild")/infra/symbol_resolver.c" ] && ! grep -q 'infra/symbol_resolver\.o' "$kbuild"; then
    echo 'kernelsu-objs += infra/symbol_resolver.o' >> "$kbuild"
  fi
  if [ -f "$(dirname "$kbuild")/hook/arm64/patch_memory.c" ] && ! grep -q 'hook/arm64/patch_memory\.o' "$kbuild"; then
    echo 'kernelsu-objs += hook/arm64/patch_memory.o' >> "$kbuild"
  fi
  # SUSFS 10_enable_susfs_for_ksu.patch can remove this object even though
  # SELinux Hide still calls ksu_lsm_hook()/ksu_lsm_unhook(). Keep it linked on
  # every supported kernel version whenever this source implements both APIs.
  lsm_src="$(dirname "$kbuild")/hook/lsm_hook.c"
  if [ -f "$lsm_src" ] && \
     grep -qE '^[[:space:]]*(int|void)[[:space:]]+ksu_lsm_hook[[:space:]]*\(' "$lsm_src" && \
     grep -qE '^[[:space:]]*(int|void)[[:space:]]+ksu_lsm_unhook[[:space:]]*\(' "$lsm_src" && \
     ! grep -q 'hook/lsm_hook\.o' "$kbuild"; then
    echo 'kernelsu-objs += hook/lsm_hook.o' >> "$kbuild"
    echo "Restored hook/lsm_hook.o in $kbuild for SELinux Hide linkage"
  fi
fi
  done

  for target in \
"$KSU_FOLDER/kernel/core/init.c" \
"$COMMON_KERNEL_FOLDER/drivers/kernelsu/core/init.c"; do
if [ -f "$target" ]; then
  perl -0pi -e 's/^[ \t]*ksu_init_symbol_resolver[ \t]*\([^;]*\);[ \t]*\n//mg' "$target" || true
  sed -i '/ksu_init_symbol_resolver[[:space:]]*(/d' "$target" || true
  perl -0pi -e 's/^[ \t]*ksu_spoof_version[ \t]*\([^;]*\);[ \t]*\n//mg' "$target" || true
  sed -i '/ksu_spoof_version[[:space:]]*(/d' "$target" || true
fi
  done

  for kbuild in \
"$KSU_FOLDER/kernel/Makefile" \
"$KSU_FOLDER/kernel/Kbuild" \
"$COMMON_KERNEL_FOLDER/drivers/kernelsu/Makefile" \
"$COMMON_KERNEL_FOLDER/drivers/kernelsu/Kbuild"; do
[ -f "$kbuild" ] && sed -i -e '/uts_spoof\.o/d' -e '/feature\/uts_spoof\.o/d' "$kbuild" || true
  done

  for target in \
"$KSU_FOLDER/kernel/supercall/dispatch.c" \
"$COMMON_KERNEL_FOLDER/drivers/kernelsu/supercall/dispatch.c"; do
if [ -f "$target" ]; then
  perl -0pi -e 's/return[ \t]+ksu_set_spoof_version[ \t]*\([^;]*\);/return -EINVAL;/g' "$target" || true
  perl -0pi -e 's/^[ \t]*ksu_set_spoof_version[ \t]*\([^;]*\);[ \t]*$/return -EINVAL;/mg' "$target" || true
fi
  done


  for target in \
"$KSU_FOLDER/kernel/feature/uts_spoof.c" \
"$COMMON_KERNEL_FOLDER/drivers/kernelsu/feature/uts_spoof.c"; do
[ -f "$target" ] && mv "$target" "$target.disabled" || true
  done

  fix_sukisu_uapi_compatibility

  echo "✅ SukiSU linker-symbol compatibility cleanup completed"
}

# =============================================================================
# Patch KernelSU tree
# =============================================================================

cd "$KSU_FOLDER"


patch -p1 --forward < "$SUSFS_FOLDER/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch" || true

# The latest upstream SUSFS enable-patch carries an upstream KernelSU execve-handler
# migration in ksud_integration.c. SukiSU maintains its own handler API, so that one
# hunk can legitimately reject even when the existing SukiSU implementation already
# performs the init-second-stage and first-Zygote work. Accept only that exact case;
# all other rejects remain fatal.
resolve_sukisu_ksud_api_reject() {
  local rej="$1"
  local target="${rej%.rej}"

  [ -f "$rej" ] || return 0
  case "$target" in
    kernel/runtime/ksud_integration.c) ;;
    *) return 0 ;;
  esac

  if grep -qE '^[[:space:]]*void[[:space:]]+ksu_handle_execveat_ksud[[:space:]]*\([[:space:]]*const char[[:space:]]*\*[[:space:]]*path' "$target" \
     && grep -q 'ksu_selinux_hide_handle_second_stage();' "$target" \
     && grep -q 'apply_kernelsu_rules();' "$target" \
     && grep -q 'on_post_fs_data();' "$target" \
     && grep -q 'ksu_stop_ksud_execve_hook();' "$target" \
     && grep -q 'ksu_handle_execveat_ksud(int \*fd' "$rej"; then
    echo "Keeping SukiSU's existing execve-handler API; skipping upstream-only SUSFS hunk: $rej"
    rm -f "$rej"
    return 0
  fi

  echo "::error::Cannot safely reconcile SUSFS ksud integration reject: $rej"
  echo "The source does not match the known SukiSU handler variant; refusing to discard the reject."
  cat "$rej"
  exit 1
}

EXPECTED_SUKISU_REJECTS=(
  "kernel/core/init.c.rej"
  "kernel/feature/selinux_hide.c.rej"
  "kernel/runtime/boot_event.c.rej"
  "kernel/supercall/dispatch.c.rej"
  "kernel/policy/app_profile.c.rej"
  "kernel/hook/syscall_event_bridge.c.rej"
  "kernel/feature/sucompat.c.rej"
  "kernel/feature/sucompat.h.rej"
)

resolve_sukisu_ksud_api_reject "kernel/runtime/ksud_integration.c.rej"

# The current SUSFS enable-patch may try to replace SukiSU's legacy two-argument
# setresuid handler with the upstream three-argument zygote/SUSFS implementation.
# These are different hook APIs; do not apply the upstream handler over the SukiSU
# implementation. Ignore only this exact API-mismatch reject, and keep the existing
# source intact. Any other setuid-hook reject remains fatal.
resolve_sukisu_setuid_api_reject() {
  local rej="kernel/hook/setuid_hook.c.rej"
  local target="kernel/hook/setuid_hook.c"

  [ -f "$rej" ] || return 0

  if [ -f "$target" ] \
     && grep -qE 'ksu_handle_setresuid[[:space:]]*\([[:space:]]*uid_t[[:space:]]+old_uid[[:space:]]*,[[:space:]]*uid_t[[:space:]]+new_uid[[:space:]]*\)' "$target" \
     && grep -qE '^\+int ksu_handle_setresuid\(uid_t ruid, uid_t euid, uid_t suid\)' "$rej" \
     && grep -q 'susfs_zygote_sid' "$rej" \
     && grep -q 'susfs_zygote_next_sid' "$rej"; then
    echo "Keeping SukiSU's existing two-argument setresuid hook; skipping incompatible upstream SUSFS zygote-handler hunk: $rej"
    rm -f "$rej"
    return 0
  fi

  echo "::error::Cannot safely reconcile SUSFS setuid-hook reject: $rej"
  echo "The source does not match the known SukiSU two-argument API; refusing to discard the reject."
  cat "$rej"
  exit 1
}

resolve_sukisu_setuid_api_reject

resolve_susfs_policy_and_priority_rejects() {
  python3 - <<'PYFIX'
from pathlib import Path
import re

allow_rej = Path("kernel/policy/allowlist.c.rej")
allow_src = Path("kernel/policy/allowlist.c")
if allow_rej.exists():
    rej = allow_rej.read_text(errors="replace")
    if ("ksu_uid_should_umount" not in rej or
        "ksu_is_manager_appid_valid" not in rej or
        not allow_src.is_file()):
        raise SystemExit("Cannot safely reconcile SUSFS allowlist reject")
    src = allow_src.read_text()
    pattern = re.compile(
        r"(?m)^[ \t]*if \(likely\(ksu_is_manager_appid_valid\(\)\) && "
        r"unlikely\(ksu_get_manager_appid\(\) == uid % PER_USER_RANGE\)\) \{\n"
        r"[ \t]*// we should not umount on manager!\n"
        r"[ \t]*return false;\n[ \t]*\}\n?"
    )
    if pattern.search(src):
        src = pattern.sub("", src, count=1)
        allow_src.write_text(src)
    elif "ksu_is_manager_appid_valid" in src:
        raise SystemExit("Allowlist source differs from expected SUSFS hunk")
    allow_rej.unlink()
    print("Resolved SUSFS allowlist reject")

pkg_rej = Path("kernel/manager/pkg_observer.c.rej")
pkg_src = Path("kernel/manager/pkg_observer.c")
if pkg_rej.exists():
    rej = pkg_rej.read_text(errors="replace")
    if ("susfs_parse_priority_app_strings();" not in rej or
        "ksu_defer_track_throne" not in rej or
        not pkg_src.is_file()):
        raise SystemExit("Cannot safely reconcile SUSFS package-observer reject")
    src = pkg_src.read_text()
    match = re.search(r"(?m)^(static\s+void\s+ksu_defer_track_throne\s*\(void\)\s*\{)", src)
    if not match:
        raise SystemExit("Cannot find ksu_defer_track_throne() in package observer")
    body_start = match.end()
    body_end = src.find("\n}", body_start)
    if body_end < 0:
        raise SystemExit("Cannot find end of ksu_defer_track_throne()")
    body = src[body_start:body_end]
    if "susfs_parse_priority_app_strings();" not in body:
        src = src[:body_start] + "\n\tsusfs_parse_priority_app_strings();" + src[body_start:]
        pkg_src.write_text(src)
    pkg_rej.unlink()
    print("Resolved SUSFS package-observer reject")
PYFIX
}

resolve_susfs_policy_and_priority_rejects

if [ -n "$(find . -name '*.rej' -print -quit)" ]; then
  echo "KernelSU patch produced reject files:"
  find . -name '*.rej' -exec echo "=== {} ===" \; -exec cat {} \;

  for rej in "${EXPECTED_SUKISU_REJECTS[@]}"; do
if [ -f "$rej" ]; then
  echo "Removing expected SukiSU/SUSFS reject: $rej"
  rm -f "$rej"
fi
  done
fi

# ---------------------------------------------------------------------------
# SukiSU commit skew (Kconfig/Kbuild).
#
# The susfs4ksu enable-patch (10_enable_susfs_for_ksu.patch) is regenerated
# against a newer SukiSU tree that already carries CONFIG_KSU_X86_PATCH_SYSCALL_DISPATCHER.
# Its Kconfig/Kbuild hunks use that config's stanza as their anchor, so they
# REJECT on SukiSU commits that predate it (e.g. the current pinned KSU driver):
#   - kernel/Kbuild.rej  : hunk only DELETES the X86-dispatcher ccflags block,
#                          which is absent here -> nothing to apply, drop it.
#   - kernel/Kconfig.rej : hunk ADDS the whole 'menu "KernelSU - SUSFS"' block.
#                          If we don't re-inject it, none of the CONFIG_KSU_SUSFS*
#                          symbols exist and SUSFS is SILENTLY COMPILED OUT.
# Recover both idempotently (same philosophy as the mm/memory.c reject below).
# ---------------------------------------------------------------------------
if [ -f kernel/Kconfig.rej ]; then
  if ! grep -q 'menu "KernelSU - SUSFS"' kernel/Kconfig; then
    echo "Re-injecting SUSFS Kconfig menu (enable-patch hunk rejected on this SukiSU commit)"
    # Reconstruct the added block from the reject: keep '+' (added) and ' ' (context)
    # lines between '+menu "KernelSU - SUSFS"' and the closing '+endmenu', drop '-' lines.
    awk '
      /^\+menu "KernelSU - SUSFS"/ { f = 1 }
      f {
        if (/^-/) next
        line = $0
        sub(/^[+ ]/, "", line)
        print line
        if ($0 ~ /^\+endmenu/) exit
      }
    ' kernel/Kconfig.rej > kernel/.susfs_menu.kconfig

    if ! grep -q 'config KSU_SUSFS' kernel/.susfs_menu.kconfig; then
      echo "::error::Could not extract SUSFS menu block from kernel/Kconfig.rej"
      cat kernel/Kconfig.rej
      exit 1
    fi

    # Splice the block in immediately before the KernelSU menu's closing endmenu.
    awk '
      FNR == NR { blk = blk $0 ORS; next }
      /^endmenu[[:space:]]*$/ && !done { printf "%s", blk; done = 1 }
      { print }
    ' kernel/.susfs_menu.kconfig kernel/Kconfig > kernel/Kconfig.tmp
    mv kernel/Kconfig.tmp kernel/Kconfig
    rm -f kernel/.susfs_menu.kconfig

    if ! grep -q 'config KSU_SUSFS' kernel/Kconfig; then
      echo "::error::Failed to inject SUSFS menu into kernel/Kconfig"
      exit 1
    fi
  fi
  rm -f kernel/Kconfig.rej
fi

if [ -f kernel/Kbuild.rej ]; then
  # This SukiSU tree legitimately rejects the SUSFS hunk that removes these objects.
  if grep -qF -- '-kernelsu-objs += hook/lsm_hook.o' kernel/Kbuild.rej && \
     grep -qF -- '-kernelsu-objs += hook/syscall_event_bridge.o' kernel/Kbuild.rej && \
     grep -qF -- '-kernelsu-objs += infra/symbol_resolver.o' kernel/Kbuild.rej; then
    echo "Removing expected SukiSU Kbuild reject: kernel/Kbuild.rej"
    rm -f kernel/Kbuild.rej
  elif grep -q 'CONFIG_KSU_X86_PATCH_SYSCALL_DISPATCHER' kernel/Kbuild; then
    sed -i '/ifeq (\$(CONFIG_KSU_X86_PATCH_SYSCALL_DISPATCHER),y)/,/^endif/d' kernel/Kbuild
    rm -f kernel/Kbuild.rej
  fi
fi

if [ -n "$(find . -name '*.rej' -print -quit)" ]; then
  echo "::error::Unexpected KernelSU-side .rej files remain:"
  find . -name '*.rej' -exec echo "=== {} ===" \; -exec cat {} \;
  exit 1
fi

fix_sukisu_init_c               "kernel/core/init.c"

# SUSFS v2.3.0 and later remove the legacy app-profile init path from kernelsu_init().
# Some SukiSU revisions retain the old call after the SUSFS hunk is applied,
# but the corresponding declaration is intentionally absent. Do not restore
# the obsolete call; remove it from both the primary KSU tree and mirror.
if [[ "${SUSVER:-}" == "v2.3.0" || "${SUSVER:-}" == "v2.4.0" ]]; then
  sed -i '/^[[:space:]]*ksu_app_profile_init[[:space:]]*();[[:space:]]*$/d' kernel/core/init.c 2>/dev/null || true
fi
ensure_susfs_init_call          "kernel/core/init.c"
ensure_sukisu_inline_hook_init  "kernel/core/init.c"
fix_sukisu_boot_event_c         "kernel/runtime/boot_event.c"
fix_sukisu_ksud_integration_c   "kernel/runtime/ksud_integration.c"
fix_sukisu_app_profile_c        "kernel/policy/app_profile.c"
fix_sukisu_dispatch_c           "kernel/supercall/dispatch.c"
fix_sukisu_sucompat_api         "kernel"
fix_sukisu_forced_execveat_link_symbols "kernel"
fix_ksu_stop_ksud_execve_hook "$KSU_FOLDER/kernel"
fix_sukisu_syscall_event_bridge "kernel/hook/syscall_event_bridge.c"
fix_sukisu_linker_symbols

# =============================================================================
# Patch common/drivers/kernelsu mirror
# =============================================================================

cd "$COMMON_KERNEL_FOLDER"

echo "Applying SukiSU compatibility fixes..."

sed -i '/DEFINE_MEMBER(netlink_kernel_cfg, cb_mutex)/d' drivers/kernelsu/kpm/super_access.c 2>/dev/null || true

if [ -f drivers/kernelsu/hook/lsm_hook.c ]; then
  if [ "${ANDROID_VER_LOCAL:-}" = "android14" ] && [ "${KERNEL_VER_LOCAL:-}" = "6.1" ]; then
    # Android 14 / 6.1 uses the lsm_id-based security_add_hooks() API.
    sed -i \
      's/security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), "ksu");/security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), \&ksu_lsmid);/' \
      drivers/kernelsu/hook/lsm_hook.c || true
    grep -q "static struct lsm_id ksu_lsmid" drivers/kernelsu/hook/lsm_hook.c || \
      sed -i '/security_add_hooks.*ksu_lsmid/i\    static struct lsm_id ksu_lsmid = { .name = "ksu", .id = LSM_ID_UNDEF };' \
      drivers/kernelsu/hook/lsm_hook.c || true
  else
    # Android 13 / 5.15 uses the legacy string-based security_add_hooks() API.
    sed -i \
      's/security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), \&ksu_lsmid);/security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), "ksu");/' \
      drivers/kernelsu/hook/lsm_hook.c || true
    sed -i '/^[[:space:]]*static struct lsm_id ksu_lsmid[[:space:]]*=/d' \
      drivers/kernelsu/hook/lsm_hook.c || true
  fi
fi


sed -i 's/is_zygote_normal_app_uid(new_uid)/is_appuid(new_uid)/' drivers/kernelsu/hook/setuid_hook.c 2>/dev/null || true
# Only stub out ksu_handle_extra_susfs_work() when susfs_extra_works is NOT provided by the
# SUSFS source (SUSFS v2.1.0). On v2.2.0 the symbol exists in fs/susfs.c and drives the
# deferred umount/hide work, so it MUST stay enabled.
if ! grep -RqsE '\bsusfs_extra_works\b' "$COMMON_KERNEL_FOLDER/fs/susfs.c" 2>/dev/null; then
  sed -i 's/ksu_handle_extra_susfs_work();/\/\/ ksu_handle_extra_susfs_work();/' drivers/kernelsu/hook/setuid_hook.c 2>/dev/null || true
else
  echo "SUSFS v2.2.0: keeping ksu_handle_extra_susfs_work() enabled (susfs_extra_works present)"
fi

if [ -f drivers/kernelsu/core/init.c ]; then
  grep -q "feature/sucompat.h" drivers/kernelsu/core/init.c 2>/dev/null || \
sed -i '/#include "ksu.h"/a #include "feature/sucompat.h"' drivers/kernelsu/core/init.c 2>/dev/null || true

  grep -q "hook/setuid_hook.h" drivers/kernelsu/core/init.c 2>/dev/null || \
sed -i '/#include "ksu.h"/a #include "hook/setuid_hook.h"' drivers/kernelsu/core/init.c 2>/dev/null || true
fi

fix_sukisu_init_c               "drivers/kernelsu/core/init.c"

if [[ "${SUSVER:-}" == "v2.3.0" || "${SUSVER:-}" == "v2.4.0" ]]; then
  sed -i '/^[[:space:]]*ksu_app_profile_init[[:space:]]*();[[:space:]]*$/d' drivers/kernelsu/core/init.c 2>/dev/null || true
fi
ensure_susfs_init_call          "drivers/kernelsu/core/init.c"
ensure_sukisu_inline_hook_init  "drivers/kernelsu/core/init.c"
fix_sukisu_boot_event_c         "drivers/kernelsu/runtime/boot_event.c"
fix_sukisu_ksud_integration_c   "drivers/kernelsu/runtime/ksud_integration.c"
fix_sukisu_app_profile_c        "drivers/kernelsu/policy/app_profile.c"
fix_sukisu_dispatch_c           "drivers/kernelsu/supercall/dispatch.c"
fix_sukisu_sucompat_api         "drivers/kernelsu"
fix_sukisu_forced_execveat_link_symbols "drivers/kernelsu"
fix_ksu_stop_ksud_execve_hook "$COMMON_KERNEL_FOLDER/drivers/kernelsu"
fix_sukisu_syscall_event_bridge "drivers/kernelsu/hook/syscall_event_bridge.c"
fix_sukisu_linker_symbols

mkdir -p drivers/kernelsu/kpm/uapi include/uapi

cp "$KERNEL_PLATFORM_FOLDER/KernelSU/uapi/"*.h drivers/kernelsu/kpm/uapi/ 2>/dev/null || true
cp "$KERNEL_PLATFORM_FOLDER/KernelSU/uapi/"*.h include/uapi/ 2>/dev/null || true

KLOG_SRC="$(find "$KERNEL_PLATFORM_FOLDER/KernelSU" -name "klog.h" -type f 2>/dev/null | head -n 1 || true)"

if [ -n "$KLOG_SRC" ]; then
  for dest in drivers/kernelsu drivers/kernelsu/core drivers/kernelsu/feature drivers/kernelsu/hook drivers/kernelsu/selinux drivers/kernelsu/sulog; do
mkdir -p "$dest"
cp "$KLOG_SRC" "$dest/" 2>/dev/null || true
  done
fi

if [ -f drivers/kernelsu/Kbuild ]; then
  grep -q 'srctree)/$(src)' drivers/kernelsu/Kbuild || \
sed -i '1i\ccflags-y += -I$(srctree)/$(src)' drivers/kernelsu/Kbuild

  grep -q "kpm/uapi" drivers/kernelsu/Kbuild || \
sed -i '/^obj-\$(CONFIG_KPM) += kpm\/compact.o/i\ccflags-\$(CONFIG_KPM) += -I$(srctree)/$(src)/kpm/uapi -I$(srctree)/include/uapi' drivers/kernelsu/Kbuild

  # --- android16-6.12 / 6.13 GKI include fix ---
  # Kbuild changed $(src) semantics on 6.12/6.13, so the manager's own
  # -I$(KSU_KERNEL_DIR)/include (KSU_KERNEL_DIR = $(srctree)/$(src)) fails to resolve
  # for the symlinked drivers/kernelsu → 'util.h' (drivers/kernelsu/include/util.h) not
  # found compiling su_mount_ns.c / sucompat.c / supercall.c. Anchor an include on the
  # Kbuild's own absolute directory ($(MDIR) = $(dir $(abspath $(lastword ...)))), which
  # is immune to the $(src) breakage. Builds fine on older kernels too (additive -I).
  if ! grep -q 'susfs-fix-abs-include' drivers/kernelsu/Kbuild; then
if grep -qE '^MDIR := \$\(dir \$\(abspath' drivers/kernelsu/Kbuild; then
  sed -i '/^MDIR := \$(dir \$(abspath/a ccflags-y += -I$(MDIR) -I$(MDIR)include # susfs-fix-abs-include' drivers/kernelsu/Kbuild
else
  printf '\nKSU_ABS_DIR := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))\nccflags-y += -I$(KSU_ABS_DIR) -I$(KSU_ABS_DIR)include # susfs-fix-abs-include\n' >> drivers/kernelsu/Kbuild
fi
echo "Applied MDIR-based KSU include-path fix (6.12+) to drivers/kernelsu/Kbuild"
  fi
fi

# Keep KernelSU architecture headers together. Search the actual kernel-side
# checkout and the platform tree, while excluding userspace/nolibc headers.
ARCH_SEARCH_ROOTS=()
[ -d "$KERNEL_PLATFORM_FOLDER/KernelSU" ] && ARCH_SEARCH_ROOTS+=("$KERNEL_PLATFORM_FOLDER/KernelSU")
[ -d "$KERNEL_PLATFORM_FOLDER/drivers/kernelsu" ] && ARCH_SEARCH_ROOTS+=("$KERNEL_PLATFORM_FOLDER/drivers/kernelsu")
ARCH_SEARCH_ROOTS+=("$KERNEL_PLATFORM_FOLDER")

find_arch_header() {
  local header="$1" root found
  for root in "${ARCH_SEARCH_ROOTS[@]}"; do
    found="$(find -L "$root" \
      -path '*/userspace/*' -prune -o \
      -path '*/nolibc/*' -prune -o \
      -path '*/tools/include/nolibc/*' -prune -o \
      -path '*/.git/*' -prune -o \
      -type f -name "$header" -print 2>/dev/null | head -n 1 || true)"
    if [ -n "$found" ]; then
      printf '%s\n' "$found"
      return 0
    fi
  done
  return 1
}

ARCH_H="$(find_arch_header arch.h || true)"
ARCH_ARM64_H="$(find_arch_header arch-arm64.h || true)"
ARCH_COMPILER_H=""
ARCH_CRT_H=""
if [ -n "$ARCH_ARM64_H" ]; then
  ARCH_COMPILER_H="$(find "$(dirname "$ARCH_ARM64_H")" -maxdepth 3 -type f -name compiler.h -print 2>/dev/null | head -n 1 || true)"
  ARCH_CRT_H="$(find "$(dirname "$ARCH_ARM64_H")" -maxdepth 4 -type f -name crt.h -print 2>/dev/null | head -n 1 || true)"
fi
if [ -z "$ARCH_COMPILER_H" ]; then
  ARCH_COMPILER_H="$(find_arch_header compiler.h || true)"
fi
if [ -z "$ARCH_CRT_H" ]; then
  ARCH_CRT_H="$(find_arch_header crt.h || true)"
fi

for dest in feature hook infra selinux supercall core runtime; do
  dest_dir="drivers/kernelsu/$dest"
  [ -d "$dest_dir" ] || continue
  if [ -n "$ARCH_H" ] && grep -q '"arch-arm64.h"' "$ARCH_H"; then
    cp "$ARCH_H" "$dest_dir/arch.h" 2>/dev/null || true
  fi
  if [ -n "$ARCH_ARM64_H" ]; then
    cp "$ARCH_ARM64_H" "$dest_dir/arch-arm64.h" 2>/dev/null || true
  fi
  if [ -n "$ARCH_COMPILER_H" ] && [ -f "$dest_dir/arch-arm64.h" ] && grep -q '"compiler.h"' "$dest_dir/arch-arm64.h"; then
    cp "$ARCH_COMPILER_H" "$dest_dir/compiler.h" 2>/dev/null || true
    # Avoid the kernel's fallthrough macro being expanded inside nolibc's
    # __has_attribute() test when this header is included by kernel code.
    sed -i 's/__nolibc_has_attribute(fallthrough)/__nolibc_has_attribute(__fallthrough__)/g' "$dest_dir/compiler.h" 2>/dev/null || true
  fi
  if [ -n "$ARCH_CRT_H" ] && [ -f "$dest_dir/arch-arm64.h" ] && grep -q '"crt.h"' "$dest_dir/arch-arm64.h"; then
    cp "$ARCH_CRT_H" "$dest_dir/crt.h" 2>/dev/null || true
  fi
done

if [ -n "$ARCH_H" ] && grep -q '"arch-arm64.h"' "$ARCH_H"; then
  for dest in feature hook infra selinux supercall core runtime; do
    if [ -f "drivers/kernelsu/$dest/arch.h" ] && [ ! -f "drivers/kernelsu/$dest/arch-arm64.h" ]; then
      echo "::error::KernelSU arch.h requires arch-arm64.h, but no kernel-side copy was found in the platform/SukiSU tree."
      exit 1
    fi
  done
fi

if [ -n "$ARCH_ARM64_H" ] && grep -q '"compiler.h"' "$ARCH_ARM64_H"; then
  for dest in feature hook infra selinux supercall core runtime; do
    if [ -f "drivers/kernelsu/$dest/arch-arm64.h" ] && [ ! -f "drivers/kernelsu/$dest/compiler.h" ]; then
      echo "::error::arch-arm64.h requires compiler.h, but the matching kernel-side header could not be located."
      exit 1
    fi
  done
fi

if [ -n "$ARCH_ARM64_H" ] && grep -q '"crt.h"' "$ARCH_ARM64_H"; then
  for dest in feature hook infra selinux supercall core runtime; do
    if [ -f "drivers/kernelsu/$dest/arch-arm64.h" ] && [ ! -f "drivers/kernelsu/$dest/crt.h" ]; then
      echo "::error::arch-arm64.h requires crt.h, but the matching kernel-side header could not be located."
      exit 1
    fi
  done
fi

KSU_CRED_DEF='extern struct cred *ksu_cred;'

while IFS= read -r f; do
  grep -qF "$KSU_CRED_DEF" "$f" || sed -i "1i\\$KSU_CRED_DEF" "$f"
done < <(grep -rl "ksu_cred" drivers/kernelsu/ --include="*.c" 2>/dev/null || true)

if grep -q "allow_shell" drivers/kernelsu/policy/allowlist.c 2>/dev/null; then
  if ! grep -q "extern bool allow_shell" drivers/kernelsu/policy/allowlist.c; then
sed -i '1i\#include <linux/types.h>\nextern bool allow_shell;' drivers/kernelsu/policy/allowlist.c
  fi
fi

if grep -q "KERNEL_SU_VERSION" drivers/kernelsu/supercall/dispatch.c 2>/dev/null; then
  grep -q "#define KERNEL_SU_VERSION" drivers/kernelsu/supercall/dispatch.c || \
sed -i "1i\\#ifndef KERNEL_SU_VERSION\n#define KERNEL_SU_VERSION ${KSUVER:-40787}\n#endif" drivers/kernelsu/supercall/dispatch.c
fi

if [ -f drivers/kernelsu/runtime/ksud.c ]; then
  grep -q "ksu_init_rc_hook_key_false" drivers/kernelsu/runtime/ksud.c || \
sed -i '1i\#include <linux/jump_label.h>\nDEFINE_STATIC_KEY_FALSE(ksu_init_rc_hook_key_false);\nDEFINE_STATIC_KEY_FALSE(ksu_input_hook_key_false);' drivers/kernelsu/runtime/ksud.c
fi

sed -i 's/extern struct static_key_true ksu_is_init_rc_hook_enabled;/DEFINE_STATIC_KEY_FALSE(ksu_is_init_rc_hook_enabled);/' fs/stat.c 2>/dev/null || true
sed -i 's/extern struct static_key_true ksu_is_input_hook_enabled;/DEFINE_STATIC_KEY_FALSE(ksu_is_input_hook_enabled);/' drivers/input/input.c 2>/dev/null || true

if [ -f fs/read_write.c ]; then
  grep -q "DEFINE_STATIC_KEY_FALSE.*ksu_is_init_rc_hook_enabled" fs/read_write.c || \
sed -i 's/DEFINE_STATIC_KEY_FALSE(ksu_is_init_rc_hook_enabled);/extern struct static_key_true ksu_is_init_rc_hook_enabled;/' fs/read_write.c 2>/dev/null || true
fi

if [ "$ANDROID_VER_LOCAL" = "android15" ] && [ "$KERNEL_VER_LOCAL" = "6.6" ]; then
  if ! grep -qxF '#include <trace/hooks/fs.h>' ./fs/namespace.c; then
sed -i '/#include <trace\/hooks\/blk.h>/a #include <trace/hooks/fs.h>' ./fs/namespace.c
  fi
fi

fake_patched=0

if [ "$ANDROID_VER_LOCAL" = "android15" ] && [ "$KERNEL_VER_LOCAL" = "6.6" ]; then
  if ! grep -qxF $'\tunsigned int nr_subpages = __PAGE_SIZE / PAGE_SIZE;' ./fs/proc/task_mmu.c; then
sed -i \
  -e '/int ret = 0, copied = 0;/a \\tunsigned int nr_subpages \= __PAGE_SIZE \/ PAGE_SIZE;' \
  -e '/int ret = 0, copied = 0;/a \\tpagemap_entry_t \*res = NULL;' \
  ./fs/proc/task_mmu.c
fake_patched=1
  fi

  if ! grep -qxF '#include <linux/dma-buf.h>' ./fs/proc/base.c; then
sed -i '/#include <linux\/cpufreq_times.h>/a #include <linux\/dma-buf.h>' ./fs/proc/base.c
  fi
fi

if [ "$ANDROID_VER_LOCAL" = "android12" ] && [ "$KERNEL_VER_LOCAL" = "5.10" ]; then
  grep -qxF $'\tif (!vma_pages(vma))' ./fs/proc/task_mmu.c || fake_patched=1
fi

if [ "$ANDROID_VER_LOCAL" = "android13" ] && [ "$KERNEL_VER_LOCAL" = "5.15" ]; then
  grep -qxF $'\tif (!vma_pages(vma))' ./fs/proc/task_mmu.c || fake_patched=1
fi

if [ "$ANDROID_VER_LOCAL" = "android14" ] && [ "$KERNEL_VER_LOCAL" = "6.1" ]; then
  grep -qxF $'\tif (!vma_pages(vma))' ./fs/proc/task_mmu.c || fake_patched=1

  if ! grep -qxF '#include <linux/dma-buf.h>' ./fs/proc/base.c; then
sed -i '/#include <linux\/cpufreq_times.h>/a #include <linux\/dma-buf.h>' ./fs/proc/base.c
  fi
fi

SELINUXFS_REL="security/selinux/selinuxfs.c"
SELINUXFS_PATH="$COMMON_KERNEL_FOLDER/$SELINUXFS_REL"
SELINUXFS_BACKUP=""

if [ -f "$SELINUXFS_PATH" ]; then
  SELINUXFS_BACKUP="${RUNNER_TEMP:-/tmp}/selinuxfs.c.before_susfs.$$"
  cp -a "$SELINUXFS_PATH" "$SELINUXFS_BACKUP"
fi

SUSFS_BRANCH_LOCAL="${SUSFS_KERNEL_BRANCH_LOCAL:-${SUSFS_KERNEL_BRANCH:-gki-${ANDROID_VER_LOCAL}-${KERNEL_VER_LOCAL}}}"
SUSFS_PATCH="$SUSFS_FOLDER/kernel_patches/50_add_susfs_in_${SUSFS_BRANCH_LOCAL}.patch"

echo "Using SUSFS kernel patch branch: $SUSFS_BRANCH_LOCAL"
echo "Using SUSFS kernel patch file: $SUSFS_PATCH"

if [ ! -f "$SUSFS_PATCH" ]; then
  echo "::error::SUSFS patch not found: $SUSFS_PATCH"
  echo "Available SUSFS patches:"
  find "$SUSFS_FOLDER/kernel_patches" -maxdepth 1 -type f -name '50_add_susfs_in_*.patch' -print | sort
  exit 1
fi

if ! patch -p1 --forward < "$SUSFS_PATCH"; then
  handled_rejects=0

  if [ -f mm/memory.c.rej ] && grep -q 'CONFIG_KSU_SUSFS_SUS_MAP' mm/memory.c.rej; then
echo "Handling known SUSFS mm/memory.c include reject..."

if grep -q '#include <linux/susfs_def.h>' mm/memory.c; then
  echo "SUSFS header already present in mm/memory.c"
elif grep -q '#include <linux/vmalloc.h>' mm/memory.c; then
  sed -i '/#include <linux\/vmalloc.h>/a #ifdef CONFIG_KSU_SUSFS_SUS_MAP\n#include <linux\/susfs_def.h>\n#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP' mm/memory.c
elif grep -q '#include <linux/mm.h>' mm/memory.c; then
  sed -i '/#include <linux\/mm.h>/a #ifdef CONFIG_KSU_SUSFS_SUS_MAP\n#include <linux\/susfs_def.h>\n#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP' mm/memory.c
else
  echo "::error::Could not find a safe include anchor in mm/memory.c"
  cat mm/memory.c.rej
  exit 1
fi

rm -f mm/memory.c.rej
handled_rejects=1
  fi

  if [ -f fs/proc/task_mmu.c.rej ] && grep -q 'CONFIG_KSU_SUSFS_SUS_MAP' fs/proc/task_mmu.c.rej; then
echo "Handling known SUSFS fs/proc/task_mmu.c show_smaps_rollup reject..."

if grep -q 'SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file))' fs/proc/task_mmu.c; then
  echo "SUSFS show_smaps_rollup logic already present in task_mmu.c"
  rm -f fs/proc/task_mmu.c.rej
  handled_rejects=1
else
  python3 <<'PY'
from pathlib import Path
import re
import sys

path = Path("fs/proc/task_mmu.c")

if not path.exists():
    print("::error::fs/proc/task_mmu.c does not exist")
    sys.exit(1)

text = path.read_text()

function_match = re.search(
    r"static\s+int\s+show_smaps_rollup\s*\([^)]*\)\s*\{",
    text,
)

if not function_match:
    print("::error::Could not find show_smaps_rollup() in fs/proc/task_mmu.c")
    sys.exit(1)

start = function_match.start()
tail = text[start:]

target_pattern = re.compile(
    r"(?P<indent>[ \t]+)smap_gather_stats\(vma,\s*&mss,\s*last_vma_end\);\n"
    r"(?P=indent)last_vma_end\s*=\s*vma->vm_end;",
)

match = target_pattern.search(tail)

if not match:
    print("::error::Could not find target smap_gather_stats block inside show_smaps_rollup()")
    sys.exit(1)

indent = match.group("indent")

replacement = (
    "#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
    + indent + "if (!vma->vm_file || !(SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))) {\n"
    + indent + "\tsmap_gather_stats(vma, &mss, last_vma_end);\n"
    + indent + "\tlast_vma_end = vma->vm_end;\n"
    + indent + "}\n"
    + "#else\n"
    + indent + "smap_gather_stats(vma, &mss, last_vma_end);\n"
    + indent + "last_vma_end = vma->vm_end;\n"
    + "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP"
)

absolute_start = start + match.start()
absolute_end = start + match.end()

new_text = text[:absolute_start] + replacement + text[absolute_end:]

path.write_text(new_text)

print("Applied SUSFS show_smaps_rollup fallback patch")

PY

  if ! grep -q 'SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file))' fs/proc/task_mmu.c; then
    echo "::error::Fallback patch did not modify fs/proc/task_mmu.c correctly"
    cat fs/proc/task_mmu.c.rej
    exit 1
  fi

  rm -f fs/proc/task_mmu.c.rej
  handled_rejects=1
fi
  fi

  if [ -f fs/exec.c.rej ] && grep -qF '#include <linux/susfs_def.h>' fs/exec.c.rej && \
     grep -qF '#include <linux/rseq.h>' fs/exec.c.rej && \
     grep -qF '#include <linux/ksm.h>' fs/exec.c.rej; then
    echo "Handling known SUSFS fs/exec.c susfs_def.h include reject..."
    python3 <<'PYEXEC'
from pathlib import Path
import sys

p = Path("fs/exec.c")
if not p.exists():
    raise SystemExit("::error::fs/exec.c is missing while resolving SUSFS include reject")
s = p.read_text()
if "#include <linux/susfs_def.h>" not in s:
    # Prefer the same nearby include used by the patch; fall back only to
    # existing Linux header lines in this file if the Android 16 tree moved it.
    anchors = [
        "#include <linux/dma-buf.h>",
        "#include <linux/ksm.h>",
        "#include <linux/rseq.h>",
        "#include <linux/binfmts.h>",
    ]
    anchor = next((a for a in anchors if a in s), None)
    if anchor is None:
        raise SystemExit("::error::Could not find a safe Linux-header anchor in fs/exec.c")
    include = "#ifdef CONFIG_KSU_SUSFS\n#include <linux/susfs_def.h>\n#endif"
    s = s.replace(anchor, anchor + "\n" + include, 1)
if "#include <linux/susfs_def.h>" not in s:
    raise SystemExit("::error::Failed to add SUSFS header to fs/exec.c")
p.write_text(s)
PYEXEC
    if grep -qF '#include <linux/susfs_def.h>' fs/exec.c; then
      rm -f fs/exec.c.rej
      handled_rejects=1
    else
      echo "::error::Failed to resolve the known fs/exec.c SUSFS reject"
      cat fs/exec.c.rej
      exit 1
    fi
  fi

  if [ -f fs/namespace.c.rej ] && grep -q 'CL_COPY_MNT_NS BIT(25)' fs/namespace.c.rej && grep -q 'susfs_is_current_ksu_domain' fs/namespace.c.rej; then
    echo "Handling known SUSFS fs/namespace.c include/declaration reject..."

    if ! grep -qF '#include <linux/susfs_def.h>' fs/namespace.c; then
      if grep -qF '#include <linux/mnt_idmapping.h>' fs/namespace.c; then
        sed -i '/#include <linux\/mnt_idmapping.h>/a #ifdef CONFIG_KSU_SUSFS\n#include <linux/susfs_def.h>\n#endif // #ifdef CONFIG_KSU_SUSFS' fs/namespace.c
      else
        echo "::error::Could not find a safe include anchor in fs/namespace.c"
        cat fs/namespace.c.rej
        exit 1
      fi
    fi

    if ! grep -qF 'extern bool susfs_is_current_ksu_domain(void);' fs/namespace.c || \
       ! grep -qF 'extern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;' fs/namespace.c || \
       ! grep -qF '#define CL_COPY_MNT_NS BIT(25)' fs/namespace.c; then
      python3 - <<'PYNS'
from pathlib import Path
p = Path("fs/namespace.c")
s = p.read_text()
# This Android 13 vendor tree may omit trace/hooks/blk.h, so use a stable
# file-scope anchor when the upstream include anchor is unavailable.
if "extern bool susfs_is_current_ksu_domain(void);" not in s:
    block = """#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT
extern bool susfs_is_current_ksu_domain(void);
extern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;
#ifndef CL_COPY_MNT_NS
#define CL_COPY_MNT_NS BIT(25) /* used by copy_mnt_ns() */
#endif
#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT

"""
    if "#include <trace/hooks/blk.h>" in s:
        anchor = "#include <trace/hooks/blk.h>"
        s = s.replace(anchor, anchor + "\n\n" + block, 1)
    else:
        anchors = ["/* Maximum number of mounts in a mount namespace */",
                   "unsigned int sysctl_mount_max __read_mostly = 100000;"]
        anchor = next((item for item in anchors if item in s), None)
        if anchor is None:
            raise SystemExit("::error::Could not find a stable file-scope anchor in fs/namespace.c")
        s = s.replace(anchor, block + anchor, 1)
else:
    if "extern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;" not in s:
        anchor = "extern bool susfs_is_current_ksu_domain(void);"
        s = s.replace(anchor, anchor + "\nextern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;", 1)
    if "#define CL_COPY_MNT_NS BIT(25)" not in s:
        anchor = "extern bool susfs_is_current_ksu_domain(void);"
        s = s.replace(anchor, "#ifndef CL_COPY_MNT_NS\n#define CL_COPY_MNT_NS BIT(25) /* used by copy_mnt_ns() */\n#endif\n" + anchor, 1)
p.write_text(s)
PYNS
    fi

    if grep -qF '#include <linux/susfs_def.h>' fs/namespace.c && \
       grep -qF 'extern bool susfs_is_current_ksu_domain(void);' fs/namespace.c && \
       grep -qF 'extern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;' fs/namespace.c && \
       grep -qF '#define CL_COPY_MNT_NS BIT(25)' fs/namespace.c; then
      rm -f fs/namespace.c.rej
      handled_rejects=1
    else
      echo "::error::Failed to resolve the known fs/namespace.c SUSFS reject safely"
      cat fs/namespace.c.rej
      exit 1
    fi
  fi

  if [ -n "$(find . -name "*.rej" -print -quit)" ]; then
echo "::error::SUSFS patch failed. Remaining reject files:"
find . -name "*.rej" -exec echo "=== {} ===" \; -exec cat {} \;
exit 1
  fi

  if [ "$handled_rejects" != "1" ]; then
echo "::error::SUSFS patch failed and no known fallback matched."
exit 1
  fi
fi

# Ensure task_mmu.c sees SUSFS inode helper macros even when the patch's
# include hunk did not apply to this kernel tree.
if [ -f fs/proc/task_mmu.c ] && ! grep -qF '#include <linux/susfs_def.h>' fs/proc/task_mmu.c; then
  python3 <<'PYTASKMMU'
from pathlib import Path
import re
import sys

path = Path("fs/proc/task_mmu.c")
text = path.read_text()
if "#include <linux/susfs_def.h>" in text:
    raise SystemExit(0)

# Place the guarded include after the existing Linux-header block. This avoids
# depending on a specific include that differs across Android 13 vendor trees.
matches = list(re.finditer(r"(?m)^#include\s+[<\"]linux/[^>\"]+[>\"]\s*$", text))
if not matches:
    print("::error::Could not find a Linux-header anchor in fs/proc/task_mmu.c")
    sys.exit(1)
last = matches[-1]
insert = "\n#ifdef CONFIG_KSU_SUSFS\n#include <linux/susfs_def.h>\n#endif // CONFIG_KSU_SUSFS\n"
text = text[:last.end()] + insert + text[last.end():]
path.write_text(text)
PYTASKMMU
fi

if [ -f fs/proc/task_mmu.c ]; then
  if grep -Eq 'SUSFS_IS_INODE_(OPEN_REDIRECT|SUS_MAP)' fs/proc/task_mmu.c && ! grep -qF '#include <linux/susfs_def.h>' fs/proc/task_mmu.c; then
    echo "::error::SUSFS inode macros are used in task_mmu.c but susfs_def.h is missing"
    exit 1
  fi
fi

if [ -f fs/namei.c ] && grep -q 'set_nameidata(nd, old_dfd, fake_filename, NULL)' fs/namei.c; then
  nd_decl=$(awk '/void[ \t]+set_nameidata[ \t]*\(/ { f = 1 }
                 f { printf "%s ", $0; if (/\)/) exit }' fs/namei.c)
  nd_commas=$(printf '%s' "$nd_decl" | tr -cd ',' | wc -c)

  if [ -z "$nd_decl" ]; then
echo "::error::susfs added 4-arg set_nameidata() calls but no set_nameidata() declaration was found in fs/namei.c"
exit 1
  elif [ "$nd_commas" -eq 2 ]; then
sed -i 's/set_nameidata(nd, old_dfd, fake_filename, NULL)/set_nameidata(nd, old_dfd, fake_filename)/g' fs/namei.c

if grep -q 'set_nameidata(nd, old_dfd, fake_filename, NULL)' fs/namei.c; then
  echo "::error::Failed to drop the root argument from susfs's set_nameidata() calls in fs/namei.c"
  exit 1
fi

echo "Dropped susfs's 5.14+ root argument from set_nameidata() OPEN_REDIRECT calls (tree declares the 3-arg form)"
  else
echo "fs/namei.c declares the 4-arg set_nameidata(); leaving susfs OPEN_REDIRECT calls as-is"
  fi
fi

if [ "$fake_patched" = "1" ]; then
  if [ "$ANDROID_VER_LOCAL" = "android15" ] && [ "$KERNEL_VER_LOCAL" = "6.6" ]; then
sed -i \
  -e '/unsigned int nr_subpages \= __PAGE_SIZE \/ PAGE_SIZE;/d' \
  -e '/pagemap_entry_t \*res = NULL;/d' \
  ./fs/proc/task_mmu.c || true
  fi

  if [ "$ANDROID_VER_LOCAL" = "android12" ] && [ "$KERNEL_VER_LOCAL" = "5.10" ]; then
sed -i -e 's/goto show_pad;/return 0;/' ./fs/proc/task_mmu.c || true
  fi

  if [ "$ANDROID_VER_LOCAL" = "android13" ] && [ "$KERNEL_VER_LOCAL" = "5.15" ]; then
sed -i -e 's/goto show_pad;/return 0;/' ./fs/proc/task_mmu.c || true
  fi

  if [ "$ANDROID_VER_LOCAL" = "android14" ] && [ "$KERNEL_VER_LOCAL" = "6.1" ]; then
sed -i -e 's/goto show_pad;/return 0;/' ./fs/proc/task_mmu.c || true
  fi
fi

if [ "$ANDROID_VER_LOCAL" = "android16" ] && [ "$KERNEL_VER_LOCAL" = "6.12" ]; then
  SELINUXFS="$COMMON_KERNEL_FOLDER/security/selinux/selinuxfs.c"

  if [ -f "$SELINUXFS" ] && [ -n "${SELINUXFS_BACKUP:-}" ] && [ -f "$SELINUXFS_BACKUP" ]; then
cp -a "$SELINUXFS_BACKUP" "$SELINUXFS"
  elif [ -f "$SELINUXFS" ]; then
sed -i \
  -e '/ksu_selinux_hide_enabled/d' \
  -e '/fake_status/d' \
  -e '/initialize_fake_status/d' \
  -e '/fake_status_initialize_key/d' \
  -e 's/my_sel_open_handle_status/sel_open_handle_status/g' \
  "$SELINUXFS" || true
  fi
fi

fix_sukisu_dispatch_c           "drivers/kernelsu/supercall/dispatch.c"
fix_sukisu_sucompat_api         "drivers/kernelsu"
fix_sukisu_syscall_event_bridge "drivers/kernelsu/hook/syscall_event_bridge.c"
fix_sukisu_linker_symbols

# =============================================================================
# Final safety sweep
# =============================================================================

# Final deduplication after all KernelSU source sync/copy operations. Some
# device workflows overwrite the earlier patched sucompat.c during staging.
if [ -f drivers/kernelsu/include/util.h ] && \
   grep -qE '(^|[[:space:]])static[[:space:]]+inline[[:space:]]+void[[:space:]]*__user[[:space:]]*\*[[:space:]]*userspace_stack_buffer[[:space:]]*\(' drivers/kernelsu/include/util.h && \
   [ -f drivers/kernelsu/feature/sucompat.c ]; then
  python3 - drivers/kernelsu/feature/sucompat.c <<'PYFINALDEDUP'
from pathlib import Path
import re, sys
p = Path(sys.argv[1])
s = p.read_text()
pattern = re.compile(r'(?m)^\s*static\s+void\s*__user\s*\*\s*userspace_stack_buffer\s*\([^)]*\)\s*\{')
m = pattern.search(s)
if m:
    brace = s.find('{', m.start())
    depth = 0
    end = None
    for i in range(brace, len(s)):
        if s[i] == '{': depth += 1
        elif s[i] == '}':
            depth -= 1
            if depth == 0:
                end = i + 1
                break
    if end is None:
        raise SystemExit('Unbalanced userspace_stack_buffer() definition in ' + str(p))
    while end < len(s) and s[end] in ' \t': end += 1
    if end < len(s) and s[end] == '\n': end += 1
    s = s[:m.start()] + s[end:]
    p.write_text(s)
    print('Removed duplicate userspace_stack_buffer() from ' + str(p))
PYFINALDEDUP
fi

echo "Running final SukiSU targeted safety sweep..."

if [ -f drivers/kernelsu/core/init.c ]; then
  # SUSFS may reintroduce this obsolete call after the earlier compatibility
  # pass. The selected SukiSU init.c does not declare this hook, so remove the
  # standalone invocation from the exact tree that the compiler builds.
  sed -i '/^[[:space:]]*ksu_stop_ksud_execve_hook[[:space:]]*([[:space:]]*)[[:space:]]*;[[:space:]]*$/d' drivers/kernelsu/core/init.c

  if grep -nE '^[[:space:]]*ksu_stop_ksud_execve_hook[[:space:]]*\([[:space:]]*\)[[:space:]]*;' drivers/kernelsu/core/init.c; then
    echo "::error::Could not remove obsolete ksu_stop_ksud_execve_hook() call from drivers/kernelsu/core/init.c"
    exit 1
  fi

  if grep -nE 'ksu_init_symbol_resolver[[:space:]]*\(|ksu_spoof_version[[:space:]]*\(' drivers/kernelsu/core/init.c; then
echo "::error::Unsupported SukiSU call still exists in drivers/kernelsu/core/init.c"
exit 1
  fi

  if ! grep -q 'susfs_init[[:space:]]*();' drivers/kernelsu/core/init.c; then
echo "::error::susfs_init() was not inserted into drivers/kernelsu/core/init.c"
exit 1
  fi

  # SUSFS v2.2.0: assert the inline hook init calls are wired whenever their definitions
  # exist in the tree. If a future SukiSU refactor keeps the functions but our anchor stops
  # matching (so ensure_sukisu_inline_hook_init silently no-ops), fail loud here rather than
  # ship a kernel whose SUSFS umount/sucompat never initialises. Stays a no-op on v2.1.0,
  # where these symbols are absent.
  for _fn in ksu_sucompat_init ksu_setuid_hook_init; do
if grep -RqsE "\b(void|int)([[:space:]]+__[a-z_]+)*[[:space:]]+${_fn}[[:space:]]*\(" \
     drivers/kernelsu --include='*.c' 2>/dev/null; then
  if ! grep -qE "\b${_fn}[[:space:]]*\(" drivers/kernelsu/core/init.c; then
    echo "::error::${_fn}() is defined but never called from drivers/kernelsu/core/init.c (v2.2.0 inline hook wiring missing)"
    exit 1
  fi
  echo "✅ ${_fn}() call present in drivers/kernelsu/core/init.c"
fi
  done
fi

if [ -f drivers/kernelsu/policy/app_profile.c ]; then
  if grep -n "Already root, don't escape" drivers/kernelsu/policy/app_profile.c; then
echo "::error::Already-root early abort still exists in drivers/kernelsu/policy/app_profile.c"
exit 1
  fi

  if awk '
/^[[:space:]]*disable_seccomp[[:space:]]*\(\);/ {
  if (prev !~ /TIF_SECCOMP/ && prev2 !~ /TIF_SECCOMP/) {
    print FNR ":" $0
    bad = 1
  }
}
{ prev2 = prev; prev = $0 }
END { exit bad ? 1 : 0 }
  ' drivers/kernelsu/policy/app_profile.c; then
:
  else
echo "::error::Unguarded disable_seccomp() still exists in drivers/kernelsu/policy/app_profile.c"
exit 1
  fi

  if grep -nE 'ksu_set_task_tracepoint_flag[[:space:]]*\(' drivers/kernelsu/policy/app_profile.c; then
echo "::error::ksu_set_task_tracepoint_flag() still exists in drivers/kernelsu/policy/app_profile.c"
exit 1
  fi
fi

if [ -f drivers/kernelsu/supercall/dispatch.c ]; then
  if grep -nE 'ksu_set_spoof_version[[:space:]]*\(' drivers/kernelsu/supercall/dispatch.c; then
echo "::error::ksu_set_spoof_version call still exists in drivers/kernelsu/supercall/dispatch.c"
exit 1
  fi

  if grep -qE 'SUSFS_MAGIC|CMD_SUSFS_|susfs_' drivers/kernelsu/supercall/dispatch.c; then
if ! grep -q '#include <linux/susfs.h>' drivers/kernelsu/supercall/dispatch.c; then
  echo "::error::drivers/kernelsu/supercall/dispatch.c uses SUSFS symbols but is missing #include <linux/susfs.h>"
  exit 1
fi
  fi
fi

if [ -f drivers/kernelsu/runtime/ksud_integration.c ]; then
  if grep -q 'ksu_no_custom_rc' drivers/kernelsu/runtime/ksud_integration.c && \
 ! grep -qE '^[[:space:]]*(extern[[:space:]]+)?bool[[:space:]]+ksu_no_custom_rc\b|^[[:space:]]*static[[:space:]]+bool[[:space:]]+ksu_no_custom_rc\b' drivers/kernelsu/runtime/ksud_integration.c; then
echo "::error::ksu_no_custom_rc is referenced but not declared in drivers/kernelsu/runtime/ksud_integration.c"
exit 1
  fi

  if [ -f drivers/kernelsu/runtime/ksud_integration.c ]; then
python3 - drivers/kernelsu/runtime/ksud_integration.c <<'PY'
from pathlib import Path
import re
import sys

p = Path(sys.argv[1])
s = p.read_text()

good_sig = "int ksu_handle_execveat_init(struct filename *filename, struct user_arg_ptr *argv_user, struct user_arg_ptr *envp_user)"
good_body = """int ksu_handle_execveat_init(struct filename *filename, struct user_arg_ptr *argv_user, struct user_arg_ptr *envp_user)
{
    (void)filename;
    (void)argv_user;
    (void)envp_user;
    return 0;
}
"""

s = re.sub(
    r'void\s+ksu_handle_execveat_init\s*\(\s*void\s*\)\s*\{[^{}]*\}',
    good_body,
    s,
    flags=re.S,
)

if "ksu_handle_execveat_init(" in s and good_sig not in s:
    s = s.rstrip() + "\n\n" + good_body + "\n"

p.write_text(s)
PY
  fi

  if grep -q 'ksu_handle_execveat_init[[:space:]]*(' drivers/kernelsu/runtime/ksud_integration.c && \
 ! grep -RqsE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat_init[[:space:]]*\(' drivers/kernelsu --include='*.c'; then
echo "::error::ksu_handle_execveat_init is referenced but no function body exists anywhere under drivers/kernelsu"
grep -n 'ksu_handle_execveat_init' drivers/kernelsu/runtime/ksud_integration.c || true
exit 1
  fi
fi

for kbuild in drivers/kernelsu/Kbuild drivers/kernelsu/Makefile; do
  if [ -f "$kbuild" ]; then
if grep -nE 'uts_spoof\.o|feature/uts_spoof\.o' "$kbuild"; then
  echo "::error::uts_spoof.o is still enabled in $kbuild"
  exit 1
fi
  fi
done

for bridge in \
  "$KSU_FOLDER/kernel/hook/syscall_event_bridge.c" \
  "$COMMON_KERNEL_FOLDER/drivers/kernelsu/hook/syscall_event_bridge.c"; do
  if [ -f "$bridge" ]; then
bridge_base="$(dirname "$(dirname "$bridge")")"
bridge_sucompat_c="$bridge_base/feature/sucompat.c"

if grep -q 'ksu_handle_stat_sucompat' "$bridge"; then
  if ! grep -qE '^[[:space:]]*long[[:space:]]+ksu_handle_stat_sucompat[[:space:]]*\(' "$bridge_sucompat_c" 2>/dev/null; then
    echo "::error::Bridge calls ksu_handle_stat_sucompat but implementation is missing: $bridge"
    exit 1
  fi
fi
if grep -q 'ksu_handle_stat_user' "$bridge"; then
  if ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_stat_user[[:space:]]*\(' "$bridge_sucompat_c" 2>/dev/null; then
    echo "::error::Bridge calls ksu_handle_stat_user but implementation is missing: $bridge"
    exit 1
  fi
fi

if grep -q 'ksu_handle_faccessat_sucompat' "$bridge"; then
  if ! grep -qE '^[[:space:]]*long[[:space:]]+ksu_handle_faccessat_sucompat[[:space:]]*\(' "$bridge_sucompat_c" 2>/dev/null; then
    echo "::error::Bridge calls ksu_handle_faccessat_sucompat but implementation is missing: $bridge"
    exit 1
  fi
fi

echo "✅ syscall_event_bridge API validated: $bridge"
  fi
done

for sucompat_h in \
  "$KSU_FOLDER/kernel/feature/sucompat.h" \
  "$COMMON_KERNEL_FOLDER/drivers/kernelsu/feature/sucompat.h"; do
  if [ -f "$sucompat_h" ]; then
if grep -qE 'ksu_handle_faccessat_sucompat|ksu_handle_stat_sucompat' "$sucompat_h"; then
  echo "ℹ️ Old sucompat declarations present in $sucompat_h; allowed when matching implementations exist"
fi

if ! grep -qE 'ksu_handle_faccessat|ksu_handle_stat|ksu_handle_execve' "$sucompat_h"; then
  echo "::error::No sucompat API declarations found in $sucompat_h"
  exit 1
fi

echo "✅ sucompat.h API validated: $sucompat_h"
  fi
done

# Final sucompat.h guard validation.  This catches malformed declarations such as
# "#endifint ..." before the compiler reaches drivers/kernelsu/core/init.c.
for sucompat_h in \
  "$KSU_FOLDER/kernel/feature/sucompat.h" \
  "$COMMON_KERNEL_FOLDER/drivers/kernelsu/feature/sucompat.h"; do
  if [ -f "$sucompat_h" ]; then
    if grep -qE '#endif[[:space:]]*int[[:space:]]+ksu_handle_stat_user' "$sucompat_h"; then
      echo "::error::Malformed ksu_handle_stat_user prototype remains in $sucompat_h"
      sed -n '1,120p' "$sucompat_h"
      exit 1
    fi
    if ! tail -n 20 "$sucompat_h" | grep -q '^#endif[[:space:]]*$'; then
      echo "::error::sucompat.h header guard is not terminated cleanly: $sucompat_h"
      tail -n 30 "$sucompat_h"
      exit 1
    fi
  fi
done

for sucompat_c in \
  "$KSU_FOLDER/kernel/feature/sucompat.c" \
  "$COMMON_KERNEL_FOLDER/drivers/kernelsu/feature/sucompat.c"; do
  if [ -f "$sucompat_c" ]; then
if ! grep -qE 'DEFINE_STATIC_KEY_(TRUE|FALSE)\(ksu_su_compat_enabled\)' "$sucompat_c"; then
  echo "::error::ksu_su_compat_enabled static_key definition missing in $sucompat_c"
  exit 1
fi

# Hard fallback for older SukiSU execve sucompat handler shape.
# This handles:
#   ksu_sulog_capture_sucompat(*filename_user, argv_user, GFP_KERNEL)
perl -0pi -e 's/ksu_sulog_capture_sucompat\s*\(\s*\*filename_user\s*,\s*argv_user\s*,\s*GFP_KERNEL\s*\)/ksu_sulog_capture_sucompat(path, NULL, GFP_KERNEL)/g' "$sucompat_c"

if grep -q 'ksu_sulog_capture_sucompat(\*filename_user, argv_user, GFP_KERNEL)' "$sucompat_c"; then
  echo "::error::Old incompatible ksu_sulog_capture_sucompat argv_user call remains in $sucompat_c"
  grep -n 'ksu_sulog_capture_sucompat' "$sucompat_c" || true
  exit 1
fi

if grep -q 'ksu_sulog_capture_sucompat(\*filename_user, &argv_arg_ptr, GFP_KERNEL)' "$sucompat_c"; then
  if ! grep -q 'struct user_arg_ptr argv_arg_ptr;' "$sucompat_c"; then
    echo "::error::argv_arg_ptr is used but not declared in $sucompat_c"
    grep -nE 'argv_arg_ptr|ksu_sulog_capture_sucompat' "$sucompat_c" || true
    exit 1
  fi

  if ! grep -q '#include <linux/binfmts.h>' "$sucompat_c"; then
    echo "::error::struct user_arg_ptr compatibility include is missing in $sucompat_c"
    grep -nE 'linux/binfmts.h|argv_arg_ptr|ksu_sulog_capture_sucompat' "$sucompat_c" || true
    exit 1
  fi

  if grep -q 'argv_arg_ptr.is_compat = false;' "$sucompat_c" && \
     ! grep -q '#ifdef CONFIG_COMPAT' "$sucompat_c"; then
    echo "::error::argv_arg_ptr.is_compat is unguarded by CONFIG_COMPAT in $sucompat_c"
    grep -nE 'CONFIG_COMPAT|argv_arg_ptr|ksu_sulog_capture_sucompat' "$sucompat_c" || true
    exit 1
  fi
fi

# Hard fallback before validation: remove old direct ksu_syscall_table calls from sucompat.c.
perl -0pi -e 's/\bret\s*=\s*ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;/ret = 0;/g; s/\breturn\s+ksu_syscall_table\s*\[[^\]]+\]\s*\([^;]*\)\s*;/return 0;/g' "$sucompat_c"

if grep -q 'ksu_syscall_table' "$sucompat_c"; then
  echo "::error::ksu_syscall_table reference remains in $sucompat_c"
  grep -n 'ksu_syscall_table' "$sucompat_c" || true
  exit 1
fi

if grep -q 'ksu_handle_execveat[[:space:]]*(' "$COMMON_KERNEL_FOLDER/fs/exec.c" 2>/dev/null; then
  if ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat[[:space:]]*\(' "$sucompat_c"; then
    echo "::error::fs/exec.c calls ksu_handle_execveat but implementation is missing in $sucompat_c"
    grep -nE 'ksu_handle_execveat|ksu_handle_execveat_sucompat' "$sucompat_c" || true
    exit 1
  fi
fi

if grep -q 'ksu_handle_execveat_sucompat[[:space:]]*(' "$COMMON_KERNEL_FOLDER/fs/exec.c" 2>/dev/null; then
  if ! grep -qE '^[[:space:]]*int[[:space:]]+ksu_handle_execveat_sucompat[[:space:]]*\(' "$sucompat_c"; then
    echo "::error::fs/exec.c calls ksu_handle_execveat_sucompat but implementation is missing in $sucompat_c"
    grep -nE 'ksu_handle_execveat|ksu_handle_execveat_sucompat' "$sucompat_c" || true
    exit 1
  fi
fi

echo "✅ sucompat.c API/static_key validated: $sucompat_c"
  fi
done

# SUSFS defconfig — ONLY the CONFIG_KSU_SUSFS_* symbols that actually exist in the
# SUSFS version being built. v2.2.0 dropped the granular v1.5.x options
# (HAS_MAGIC_MOUNT, AUTO_ADD_*, SUS_OVERLAYFS, TRY_UMOUNT, SUS_SU); writing those
# does nothing (olddefconfig silently discards unknown symbols). The assert below
# fails the build if any symbol here is not defined in the KSU Kconfig, so this
# list can never silently drift again.
{
  cat <<'EOF'
CONFIG_KSU_SUSFS=y
CONFIG_KSU_SUSFS_SUS_PATH=y
CONFIG_KSU_SUSFS_SUS_MOUNT=y
CONFIG_KSU_SUSFS_SUS_KSTAT=y
CONFIG_KSU_SUSFS_ENABLE_LOG=y
CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y
CONFIG_KSU_SUSFS_OPEN_REDIRECT=y
CONFIG_KSU_SUSFS_SUS_MAP=y
EOF
} >> "$COMMON_KERNEL_FOLDER/arch/arm64/configs/gki_defconfig"

sed -i '/^CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=/d' \
  "$COMMON_KERNEL_FOLDER/arch/arm64/configs/gki_defconfig" || true
if [ "${OP_HIDE_KSU_SUSFS_SYMBOLS:-false}" = "true" ]; then
  echo "CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y" \
    >> "$COMMON_KERNEL_FOLDER/arch/arm64/configs/gki_defconfig"
  echo "SUSFS: HIDE_KSU_SUSFS_SYMBOLS enabled (OP_HIDE_KSU_SUSFS_SYMBOLS=true)"
else
  echo "CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=n" \
    >> "$COMMON_KERNEL_FOLDER/arch/arm64/configs/gki_defconfig"
fi

# SUSFS uname spoofing — opt-in via OP_SPOOF_UNAME (workflow input 'spoof_uname',
# default off, since some apps read uname). Written explicitly so the value is
# deterministic regardless of what the base defconfig carried.
sed -i '/^CONFIG_KSU_SUSFS_SPOOF_UNAME=/d' \
  "$COMMON_KERNEL_FOLDER/arch/arm64/configs/gki_defconfig" || true
if [ "${OP_SPOOF_UNAME:-false}" = "true" ]; then
  echo "CONFIG_KSU_SUSFS_SPOOF_UNAME=y" >> "$COMMON_KERNEL_FOLDER/arch/arm64/configs/gki_defconfig"
  echo "SUSFS: SPOOF_UNAME enabled (OP_SPOOF_UNAME=true)"
else
  echo "CONFIG_KSU_SUSFS_SPOOF_UNAME=n" >> "$COMMON_KERNEL_FOLDER/arch/arm64/configs/gki_defconfig"
fi

# --- Assert every SUSFS defconfig symbol is real for this SUSFS version ---
# Guards against susfs renaming/removing options between versions (would otherwise
# be silently dropped by olddefconfig and the feature quietly never enabled).
_DEFCONFIG="$COMMON_KERNEL_FOLDER/arch/arm64/configs/gki_defconfig"
_KSU_KCONFIG=""
for _k in "$KSU_FOLDER/kernel/Kconfig" "$COMMON_KERNEL_FOLDER/drivers/kernelsu/Kconfig"; do
  [ -f "$_k" ] && { _KSU_KCONFIG="$_k"; break; }
done
if [ -n "$_KSU_KCONFIG" ]; then
  _susfs_missing=0
  while IFS= read -r _line; do
    _sym="${_line%%=*}"; _sym="${_sym#CONFIG_}"
    grep -qE "^[[:space:]]*config[[:space:]]+${_sym}([[:space:]]|\$)" "$_KSU_KCONFIG" && continue
    echo "::warning::SUSFS defconfig sets CONFIG_${_sym} but no 'config ${_sym}' exists in $_KSU_KCONFIG — it would be dropped by olddefconfig"
    _susfs_missing=$((_susfs_missing + 1))
  done < <(grep -E '^CONFIG_KSU_SUSFS' "$_DEFCONFIG")
  if [ "$_susfs_missing" -gt 0 ]; then
    echo "::error::$_susfs_missing SUSFS defconfig option(s) are not defined in the KSU Kconfig for this SUSFS version — update the SUSFS defconfig block in apply_susfs_patches.sh"
    exit 1
  fi
  echo "✅ All SUSFS defconfig options are defined in $_KSU_KCONFIG"
else
  echo "::warning::Could not locate KSU Kconfig to verify SUSFS defconfig options"
fi

# Final linker compatibility pass for the Android 14 / 6.1 built-in SukiSU tree.
# Keep SUSFS references backed by symbols in objects that are definitely linked.
python3 - "$COMMON_KERNEL_FOLDER" "$KSU_FOLDER/kernel" <<'PYLINKERFINAL'
from pathlib import Path
import re
import sys

common = Path(sys.argv[1])
ksu_root = Path(sys.argv[2])
ksu_build = common / "drivers/kernelsu"

# These are jump-label keys referenced by SUSFS-patched core kernel files.
# Put their single definitions in fs/stat.c (a built kernel object), not in a
# potentially separate/unlinked copy of the SukiSU checkout.
keys = (
    "ksu_is_init_rc_hook_enabled",
    "ksu_is_input_hook_enabled",
    "is_first_zygote",
)
def key_definition(text, symbol):
    return re.search(
        r"(?m)^\s*(?:DEFINE_STATIC_KEY_(?:TRUE|FALSE)\s*\(\s*" + re.escape(symbol) +
        r"\s*\)|(?:struct\s+static_key_(?:true|false)|bool)\s+" + re.escape(symbol) +
        r"\s*(?:__aligned\([^)]*\))?\s*(?:=[^;]*|;))\s*$", text
    )

def strip_key_definitions(path, symbols):
    try:
        text = path.read_text(errors="ignore")
    except OSError:
        return
    lines = text.splitlines(keepends=True)
    kept = []
    changed = False
    for line in lines:
        remove = False
        if not re.match(r"^\s*extern\b", line):
            for symbol in symbols:
                token = re.escape(symbol)
                macro_definition = re.search(
                    r"\bDEFINE_STATIC_KEY_(?:TRUE|FALSE)\s*\([^)]*\b" + token + r"\b[^)]*\)\s*;?", line
                )
                typed_definition = re.search(
                    r"(?:^|[;{}])\s*(?:struct\s+static_key_(?:true|false)|bool)\s+" + token +
                    r"\b[^;]*;", line
                )
                if macro_definition or typed_definition:
                    remove = True
                    break
        if remove:
            changed = True
        else:
            kept.append(line)
    if changed:
        path.write_text("".join(kept))

stat_c = common / "fs/stat.c"
if stat_c.is_file():
    # Remove definitions from SukiSU files and the input hook file first, so
    # there is one authoritative definition for each global key.
    for root in (ksu_build, ksu_root, common / "drivers/input"):
        if not root.is_dir():
            continue
        for source in root.rglob("*.c"):
            try:
                if source.resolve() == stat_c.resolve():
                    continue
            except OSError:
                pass
            strip_key_definitions(source, keys)

    integration = ksu_build / "runtime/ksud_integration.c"
    if integration.is_file():
        strip_key_definitions(integration, ("is_first_zygote",))
        integration_text = integration.read_text(errors="ignore")
        if re.search(r"(?m)^\s*DEFINE_STATIC_KEY_(?:TRUE|FALSE)\s*\([^)]*\bis_first_zygote\b[^)]*\)", integration_text) or re.search(r"(?m)^\s*(?:struct\s+static_key_(?:true|false)|bool)\s+is_first_zygote\b[^;]*;", integration_text):
            raise SystemExit("Duplicate is_first_zygote definition remains in drivers/kernelsu/runtime/ksud_integration.c")

    stat_text = stat_c.read_text(errors="ignore")
    additions = []
    for symbol in keys:
        if not key_definition(stat_text, symbol):
            additions.append(f"DEFINE_STATIC_KEY_TRUE({symbol});")
    if additions:
        if "#include <linux/jump_label.h>" not in stat_text:
            stat_text = "#include <linux/jump_label.h>\n" + stat_text
        stat_text = stat_text.rstrip() + "\n\n/* SukiSU/SUSFS linker compatibility keys */\n" + "\n".join(additions) + "\n"
        stat_c.write_text(stat_text)
        print("Placed missing SukiSU/SUSFS jump-label key definitions in fs/stat.c: " + ", ".join(x[len("DEFINE_STATIC_KEY_TRUE("):-2] for x in additions))

# Ensure the translation unit defining ksu_syscall_table is linked into the
# actual drivers/kernelsu composite object using the active Kbuild variable.
if ksu_build.is_dir():
    kbuild = next((p for p in (ksu_build / "Kbuild", ksu_build / "Makefile") if p.is_file()), None)
    if kbuild:
        definitions = []
        for source in ksu_build.rglob("*.c"):
            try:
                text = source.read_text(errors="ignore")
            except OSError:
                continue
            # Must be a non-static storage definition, not an extern or use.
            if re.search(r"(?m)^\s*(?!extern\b|static\b)[\w\s*]+\bksu_syscall_table\s*(?:\[[^\]]*\])?\s*=", text):
                definitions.append(source)
        if definitions:
            source = definitions[0]
            obj = source.relative_to(ksu_build).with_suffix(".o").as_posix()
            kbtext = kbuild.read_text(errors="ignore")
            # Remove this object from the legacy alias if present, preserving
            # any other object tokens on the same line.
            lines = []
            for line in kbtext.splitlines():
                if re.match(r"\s*kernelsu-objs\s*\+?=", line) and re.search(r"(?<![\w./-])" + re.escape(obj) + r"(?![\w./-])", line):
                    line = re.sub(r"(?<![\w./-])" + re.escape(obj) + r"(?![\w./-])", "", line)
                    line = re.sub(r"\s+", " ", line).rstrip()
                    if not re.match(r"\s*kernelsu-objs\s*\+?=\s*$", line):
                        lines.append(line)
                else:
                    lines.append(line)
            kbtext = "\n".join(lines) + "\n"
            if not re.search(r"(?m)^\s*kernelsu-y\s*\+?=.*(?<![\w./-])" + re.escape(obj) + r"(?![\w./-])", kbtext):
                kbtext = kbtext.rstrip() + "\nkernelsu-y += " + obj + "\n"
                kbuild.write_text(kbtext)
                print(f"Linked ksu_syscall_table definition object with kernelsu-y: {obj}")
        else:
            print("WARNING: no global ksu_syscall_table definition found under drivers/kernelsu")

# Newer SukiSU trees may retain a declaration/reference but no linked implementation
# of this legacy tracepoint helper. Only a real function definition counts.
setuid_hook = ksu_build / "hook/setuid_hook.c"
if setuid_hook.is_file():
    all_ksu_text = "\n".join(p.read_text(errors="ignore") for p in ksu_build.rglob("*.[ch]") if p.is_file())
    symbol = "ksu_clear_task_tracepoint_flag_if_needed"
    definition = re.compile(
        r"(?m)^[ \t]*(?:static[ \t]+)?[\w\s*]+?\b" + re.escape(symbol) +
        r"[ \t]*\([^;{}]*\)[ \t\n]*\{"
    )
    # The helper can exist in an unlinked legacy source file and still fail at final
    # link. Remove the obsolete call from the object actually built, regardless of
    # whether an unlinked copy of the helper definition is present elsewhere.
    original = setuid_hook.read_text(errors="ignore")
    updated = re.sub(
        r"(?m)^[ \t]*" + re.escape(symbol) + r"[ \t]*\([^;]*\);[ \t]*(?:\n|$)",
        "",
        original,
    )
    if updated != original:
        setuid_hook.write_text(updated)
        print("Removed obsolete ksu_clear_task_tracepoint_flag_if_needed() call from built hook/setuid_hook.c")
PYLINKERFINAL

# Finalize execveat init symbol ownership after all compatibility rewrites.
# SukiSU/SUSFS variants may define this in sucompat.c or ksud_integration.c,
# but never in both. Remove duplicate bodies before the linker sees the objects.
python3 - <<'PYEXECVEAT_SYMBOLS'
from pathlib import Path
import re

roots = [Path("kernel"), Path("drivers/kernelsu")]
name = "ksu_handle_execveat_init"

def function_definitions(text, symbol):
    pat = re.compile(r'(?m)^[ \t]*(?:static[ \t]+)?int[ \t]+' + re.escape(symbol) + r'[ \t]*\([^;{}]*\)[ \t\n]*\{')
    found = []
    for m in pat.finditer(text):
        brace = text.find("{", m.start(), m.end())
        depth = 0
        end = None
        for i in range(brace, len(text)):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    end = i + 1
                    break
        if end is not None:
            found.append((m.start(), end))
    return found

for root in roots:
    if not root.is_dir():
        continue
    compat = root / "feature/sucompat.c"
    integration = root / "runtime/ksud_integration.c"
    if not integration.is_file():
        continue
    itext = integration.read_text()
    idefs = function_definitions(itext, name)
    cdefs = function_definitions(compat.read_text(), name) if compat.is_file() else []

    if cdefs:
        for start, end in reversed(idefs):
            itext = itext[:start] + itext[end:]
        if idefs:
            integration.write_text(itext)
            print(f"Removed {len(idefs)} duplicate {name} definition(s) from {integration}; sucompat.c owns the symbol")
    elif len(idefs) > 1:
        # Keep one implementation in ksud_integration.c and remove extra bodies.
        for start, end in reversed(idefs[1:]):
            itext = itext[:start] + itext[end:]
        integration.write_text(itext)
        print(f"Removed {len(idefs)-1} duplicate {name} definition(s) from {integration}")

    final_idefs = function_definitions(integration.read_text(), name)
    final_cdefs = function_definitions(compat.read_text(), name) if compat.is_file() else []
    if len(final_idefs) + len(final_cdefs) > 1:
        raise SystemExit(f"Duplicate {name} definitions remain under {root}: sucompat={len(final_cdefs)}, ksud_integration={len(final_idefs)}")
PYEXECVEAT_SYMBOLS

echo "✅ SUSFS patches applied successfully"
echo "::endgroup::"
