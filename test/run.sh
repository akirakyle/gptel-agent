#!/bin/sh
# Run the gptel-agent ERT test suite in batch mode.
#
# Usage:
#   test/run.sh [ERT-SELECTOR]
#
# ERT-SELECTOR is an optional regexp matching test names (default: all tests).
#
# The Emacs binary is chosen from $EMACS if set, otherwise the workspace's
# guilemacs (../../guilemacs/bin/guilemacs relative to this package), falling
# back to `emacs' on PATH.  Dependency load-paths are resolved as siblings of
# the package directory under elisp-pkgs.
set -eu

here=$(cd "$(dirname "$0")" && pwd)   # .../gptel-agent/test
pkg=$(dirname "$here")                # .../gptel-agent
pkgs=$(dirname "$pkg")                # .../elisp-pkgs
ws=$(dirname "$pkgs")                 # .../<workspace>

if [ -z "${EMACS:-}" ]; then
  if [ -x "$ws/guilemacs/bin/guilemacs" ]; then
    EMACS="$ws/guilemacs/bin/guilemacs"
  else
    EMACS=emacs
  fi
fi

if [ "$#" -ge 1 ]; then
  selector="\"$1\""
else
  selector="t"
fi

# The yaml worktree is named after its bare repo (yaml.el.git -> yaml.el),
# which is what `scripts/workspace create' produces; older workspaces were
# provisioned by hand as plain `yaml'.  Missing it is not a soft failure:
# gptel-agent's frontmatter parser hard-requires yaml.
if [ -d "$pkgs/yaml.el" ]; then
  yaml="$pkgs/yaml.el"
else
  yaml="$pkgs/yaml"
fi

set -- \
  --batch \
  -L "$pkgs/gptel" -L "$pkg" \
  -L "$pkgs/compat" -L "$pkgs/transient/lisp" -L "$yaml" \
  -l "$here/gptel-agent-tools-tests.el" \
  -l "$here/gptel-agent-agents-tests.el" \
  --eval "(ert-run-tests-batch-and-exit $selector)"

echo "Running gptel-agent tests with: $EMACS" >&2
exec "$EMACS" "$@"
