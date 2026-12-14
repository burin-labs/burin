#!/bin/sh
# The ONE program every test-published shell stub actually execs.
#
# This file is checked in and never written at runtime. That is the whole
# point: `execve` fails with ETXTBSY ("Text file busy") whenever the inode it
# is handed is open for writing by ANY process, and closing your own handle
# does not clear that — a concurrently forked child inherits a duplicate of
# the write descriptor and keeps the inode's writer count raised until it
# execs. See `burin_tui_util::test_exec` for the full mechanism.
#
# A stub published by `test_exec` is a SYMLINK to this file, so the exec
# target is an inode no test process ever opened for writing. The stub's
# behavior lives beside the symlink in a plain data file that is only ever
# READ, and reading an inode never raises its writer count.
#
# `$0` is the path the caller passed to `execve`, NOT this file: the kernel
# hands the interpreter the script path as written, symlink unresolved. So a
# stub invoked as `/tmp/xyz/gh` finds its body at `/tmp/xyz/.gh.stub-body`.
case "$0" in
    */*)
        __burin_stub_dir=${0%/*}
        __burin_stub_name=${0##*/}
        ;;
    *)
        __burin_stub_dir=.
        __burin_stub_name=$0
        ;;
esac

__burin_stub_body="${__burin_stub_dir}/.${__burin_stub_name}.stub-body"

if [ ! -f "${__burin_stub_body}" ]; then
    # Fail loudly rather than as a confusing "command produced no output".
    echo "burin test stub: no body at ${__burin_stub_body} (invoked as $0)" >&2
    exit 127
fi

# Source the body rather than exec it, under a shell whose `$0` is the path the
# caller actually invoked. Stubs derive sibling capture files from `$0` (see
# `"$0.args"` in the app crate's fake harn), so a body that saw the body file's
# own path would silently write its captures somewhere the test never looks.
# `sh -c COMMAND NAME ARGS...` sets `$0` to NAME and `$1..` to ARGS, which makes
# the body observationally identical to the hand-written script it replaced.
BURIN_TEST_STUB_BODY="${__burin_stub_body}"
export BURIN_TEST_STUB_BODY
exec /bin/sh -c '. "$BURIN_TEST_STUB_BODY"' "$0" "$@"
