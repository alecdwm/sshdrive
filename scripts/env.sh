# Sourced by mac-build.sh and release.sh once REPO_ROOT is set.
#
# Reads the settings of the machine the script is started on from .env at the repository
# root, which git ignores; .env.example lists them. Each line is NAME=value, and the value
# is everything after the first = as written: no quotes, no expansion. A blank line and a
# line starting with # are skipped. A variable the environment already has keeps its
# value, even an empty one, and nothing read here is exported.

if [ -f "$REPO_ROOT/.env" ]; then
	while IFS= read -r __env_line || [ -n "$__env_line" ]; do
		case "$__env_line" in
		'' | '#'*) continue ;;
		esac
		__env_name="${__env_line%%=*}"
		case "$__env_name" in
		"$__env_line" | '' | [0-9]* | *[!A-Za-z0-9_]*)
			echo "$REPO_ROOT/.env: not a NAME=value line: $__env_line" >&2
			exit 1
			;;
		esac
		eval "[ -n \"\${$__env_name+set}\" ]" || eval "$__env_name=\${__env_line#*=}"
	done <"$REPO_ROOT/.env"
	unset __env_line __env_name
fi
