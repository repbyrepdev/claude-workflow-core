#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# (#2645) The runtime half of the bash-4 contract.
#
# Every bash file in this plugin must run on bash 3.2, whatever its shebang:
# on stock macOS both /bin/bash and `#!/usr/bin/env bash` resolve to 3.2, so a
# shebang is no promise. A file may use bash 4+ only by declaring it, with a
# `# bash4-required: <reason>` comment, AND by sourcing this file as its first
# command (after `set` lines), before any bash-4 code is parsed:
#
#   #!/usr/bin/env bash
#   # bash4-required: associative arrays index the cache by key
#   set -euo pipefail
#   . "$(dirname "${BASH_SOURCE[0]}")/../_lib/require-bash4.sh"
#
# _lib/bash4-features-check.sh accepts bash-4 features only in such a file.
# Under an older bash this stops the script with a clear message and a
# non-zero exit, instead of letting it die on a parse error, or worse, run
# wrong. Written for bash 3.2 itself, which is the shell it has to stop.
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
	echo "${0##*/}: needs bash 4+, and this is bash ${BASH_VERSION:-unknown}: brew install bash, then put it first on PATH" >&2
	exit 1
fi
