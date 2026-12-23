#!/bin/sh
# tools/lint-ratchet.sh — compare `blood lint --json` warnings against a base commit.
#
#   tools/lint-ratchet.sh [options] [FILE...]
#
#   --blood BIN        Blood compiler binary (default: blood)
#   --base REF         Base git commit or ref to compare against (required)
#   --head REF         Head git commit or ref for diff selection (default: HEAD)
#   --scope DIR        Restrict diff-selected .blood files to DIR (repeatable)
#   --db-dir DIR       Directory for scratch K2 stores (default: temporary directory)
#   --include-advice   Ratchet advice findings in addition to warnings (default: warnings only)
#   --summary FILE     Write a compact Markdown summary to FILE
#   --emit-head-json F Lint HEAD only and write the validated JSON report to F (exit 0 or 2)
#   --emit-base-json F Lint BASE only and write the validated JSON report to F (exit 0 or 2)
#   --head-json FILE   Compare using a pre-computed HEAD JSON report (does not invoke blood)
#   --base-json FILE   Compare using a pre-computed BASE JSON report (requires --head-json)
#   -h, --help         Show this help
#
# Temporary migration wrapper (compat: expires: 2027-01-17, #9705; delete once K2 admits
# `blood lint --ratchet --base <ref>` against a git ref/snapshot or this helper is ported to a
# seed-built Blood tool): `--ratchet` and `--base` were removed from `lint` in `VERB_SPECS`
# (`compiler/drive/cli_parse.blood`) and are rejected as `UnknownFlag` because K2 has no second
# branch snapshot to pin yet, and `blood fmt` is not a CLI verb.
#
# Semantics match `claim_plan` and `pkg_walk_names` (`compiler/drive_core/workspace/manifest.blood`):
#   - Diff mode skips dot-prefixed entries, manifests, `unloaded` pathspecs, and files
#     unclaimed by a member's `batches` (on both head and base) so `blood lint` never aborts
#     with `not_found` on intentionally unloaded fixtures.
#   - Counts findings per `(rule, file, def_name)` multiset (line shifts do not trigger noise;
#     including `file` when present keeps same-named `priv` items in distinct files apart,
#     and missing `span` values stay keyed by `def_name` instead of being dropped).
#   - Renames (`R*`) map the base file path to the head file path before comparing; in diff
#     mode, 1->N subfolder splits (`dir/foo.blood` -> `dir/foo/*.blood`) map added children's
#     non-empty `def_name` findings onto the nearest `D*`, line-deleting `M*`, or
#     line-deleting `R*` ancestor bucket (including `D*` in the base lint) while keeping real
#     head paths in regression output.
#   - Lints HEAD first; if HEAD has zero active findings, skips checking out and linting BASE.
#   - When the checkout is clean (matching HEAD) and BASE has files to check, lints HEAD and then
#     BASE inside a single detached worktree path sharing one `--db`, so K2 can reuse HEAD's
#     checked store incrementally instead of cold-checking the full closure twice. Dirty or
#     explicitly mismatched checkouts keep linting the live working tree with a separate base DB.
#   - Validates a single JSON report object and matches `blood`'s exit code (0 iff 0 warnings,
#     1 iff >=1 warning), failing closed with exit 2 otherwise.
#
# Exit status: 0 ratchet clean, 1 new finding(s) introduced, 2 usage/tool/git/compiler error.
set -eu
LC_ALL=C
export LC_ALL

usage() {
    awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "$0"
}

die() {
    printf 'lint-ratchet: %s\n' "$*" >&2
    exit 2
}

abs_from_cwd() {
    case $1 in
        /*) printf '%s\n' "$1" ;;
        *)  printf '%s/%s\n' "$orig_pwd" "$1" ;;
    esac
}

is_safe_path() {
    case $1 in
        '' | /* | -* | .. | ../* | */.. | */../* | *[!A-Za-z0-9._/-]*) return 1 ;;
        *) return 0 ;;
    esac
}

check_safe_path() {
    is_safe_path "$1" || die "refusing path with unsupported characters: $1"
}

orig_pwd=$(pwd -P)
blood_bin=blood
base_ref=''
head_ref=HEAD
db_dir=''
include_advice=0
summary_file=''
emit_head_json=''
emit_base_json=''
head_json_in=''
base_json_in=''
scopes=''
nl='
'

while [ $# -gt 0 ]; do
    case $1 in
        --blood)
            [ $# -ge 2 ] || die "--blood needs a value"
            blood_bin=$2
            shift 2
            ;;
        --base)
            [ $# -ge 2 ] || die "--base needs a value"
            base_ref=$2
            shift 2
            ;;
        --head)
            [ $# -ge 2 ] || die "--head needs a value"
            head_ref=$2
            shift 2
            ;;
        --scope)
            [ $# -ge 2 ] || die "--scope needs a value"
            s=$2
            while :; do
                case $s in
                    */) s=${s%/} ;;
                    ./*) s=${s#./} ;;
                    *) break ;;
                esac
            done
            [ "$s" != "." ] || die "--scope '.' is invalid; omit --scope to scan the whole repo"
            check_safe_path "$s"
            scopes="$scopes$s$nl"
            shift 2
            ;;
        --db-dir)
            [ $# -ge 2 ] || die "--db-dir needs a value"
            db_dir=$(abs_from_cwd "$2")
            shift 2
            ;;
        --include-advice)
            include_advice=1
            shift
            ;;
        --summary)
            [ $# -ge 2 ] || die "--summary needs a value"
            summary_file=$(abs_from_cwd "$2")
            shift 2
            ;;
        --emit-head-json)
            [ $# -ge 2 ] || die "--emit-head-json needs a value"
            [ -n "$2" ] || die "--emit-head-json needs a non-empty path"
            emit_head_json=$(abs_from_cwd "$2")
            shift 2
            ;;
        --emit-base-json)
            [ $# -ge 2 ] || die "--emit-base-json needs a value"
            [ -n "$2" ] || die "--emit-base-json needs a non-empty path"
            emit_base_json=$(abs_from_cwd "$2")
            shift 2
            ;;
        --head-json)
            [ $# -ge 2 ] || die "--head-json needs a value"
            [ -n "$2" ] || die "--head-json needs a non-empty path"
            head_json_in=$(abs_from_cwd "$2")
            shift 2
            ;;
        --base-json)
            [ $# -ge 2 ] || die "--base-json needs a value"
            [ -n "$2" ] || die "--base-json needs a non-empty path"
            base_json_in=$(abs_from_cwd "$2")
            shift 2
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1"
            ;;
        *)
            break
            ;;
    esac
done

[ -n "$base_ref" ] || die "--base REF is required"
if [ -n "$emit_head_json" ] && [ -n "$emit_base_json" ]; then
    die "--emit-head-json and --emit-base-json are mutually exclusive"
fi
if [ -n "$base_json_in" ] && [ -z "$head_json_in" ]; then
    die "--base-json requires --head-json"
fi
if [ -n "$head_json_in" ] && { [ -n "$emit_head_json" ] || [ -n "$emit_base_json" ]; }; then
    die "--head-json/--base-json cannot be combined with --emit-*-json"
fi
command -v git >/dev/null 2>&1 || die "git not found on PATH"
command -v jq >/dev/null 2>&1 || die "jq not found on PATH"
command -v awk >/dev/null 2>&1 || die "awk not found on PATH"
if [ -z "$head_json_in" ]; then
    if case $blood_bin in */*) true ;; *) false ;; esac; then
        [ -x "$blood_bin" ] || die "blood binary is not executable: $blood_bin"
    else
        blood_bin=$(command -v "$blood_bin" 2>/dev/null) || die "blood binary not found on PATH: $blood_bin"
    fi
    blood_bin=$(CDPATH='' cd -- "$(dirname -- "$blood_bin")" && pwd)/$(basename -- "$blood_bin")
fi

ratchet_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tools/workspace-manifest.sh
. "$ratchet_dir/workspace-manifest.sh"

repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a git repository"
cd "$repo_root"
repo_root=$(pwd -P)

base_sha=$(git rev-parse --verify -q "$base_ref^{commit}") || die "unknown base ref: $base_ref (fetch it first)"
head_sha=$(git rev-parse --verify -q "$head_ref^{commit}") || die "unknown head ref: $head_ref"

if from_sha=$(git merge-base "$base_sha" "$head_sha" 2>/dev/null); then
    :
elif git cat-file commit "$head_sha" | sed -n '/^$/q; s/^parent //p' | grep -qx "$base_sha"; then
    from_sha=$base_sha
else
    printf 'lint-ratchet: warning: no merge base of %s and %s; comparing trees directly\n' "$base_ref" "$head_ref" >&2
    from_sha=$base_sha
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/blood-lint-ratchet.XXXXXX") || die "cannot create temporary directory"
base_wt=''
active_child=''
emit_stage=''
cleanup() {
    if [ -n "$active_child" ]; then
        kill -TERM "$active_child" 2>/dev/null || :
        wait "$active_child" 2>/dev/null || :
        active_child=''
    fi
    if [ -n "$emit_stage" ]; then
        rm -f -- "$emit_stage" || :
        emit_stage=''
    fi
    if [ -n "$base_wt" ] && [ -d "$base_wt" ]; then
        chmod -R u+w "$base_wt" 2>/dev/null || :
        git -C "$repo_root" worktree remove --force "$base_wt" >/dev/null 2>&1 || rm -rf "$base_wt" || :
    fi
    chmod -R u+w "$tmp" 2>/dev/null || :
    rm -rf "$tmp" || :
}
# Per-signal re-raise keeps `128+sig` exit status under POSIX `dash` (which otherwise
# resumes after running a signal trap that does not exit or re-raise).
trap cleanup EXIT
trap 'cleanup; trap - HUP EXIT; kill -HUP $$' HUP
trap 'cleanup; trap - INT EXIT; kill -INT $$' INT
trap 'cleanup; trap - TERM EXIT; kill -TERM $$' TERM

if [ -n "$db_dir" ]; then
    mkdir -p "$db_dir"
    head_db=$db_dir/head
    base_db=$db_dir/base
else
    head_db=$tmp/head-db
    base_db=$tmp/base-db
fi

in_scope() {
    [ -n "$scopes" ] || return 0
    _p=$1
    _rest=$scopes
    while [ -n "$_rest" ]; do
        _s=${_rest%%"$nl"*}
        _rest=${_rest#*"$nl"}
        [ -n "$_s" ] || continue
        case $_p in
            "$_s" | "$_s"/*) return 0 ;;
        esac
    done
    return 1
}

# Strip outer quotes emitted by `git -c core.quotePath=true` solely for prefix matching
# against `--scope` (whose values are restricted to [A-Za-z0-9._/-], never escaped by Git),
# keeping the raw path intact so in-scope quoted paths still fail `check_safe_path`.
in_scope_raw() {
    [ -n "$scopes" ] || return 0
    _raw=$1
    case $_raw in
        \"*\")
            _raw=${_raw#\"}
            _raw=${_raw%\"}
            ;;
    esac
    in_scope "${_raw#./}"
}

is_manifest_file() {
    case $1 in
        package.blood | */package.blood | workspace.blood) return 0 ;;
        *) return 1 ;;
    esac
}

has_dot_segment() {
    case "/$1" in
        */.*) return 0 ;;
        *) return 1 ;;
    esac
}

# Manifest evaluator shared by `workspace.blood` (`mode=workspace`) and `package.blood`
# (`mode=package`), mirroring `pkg_decode` and `pkg_workspace_decode` in
# `compiler/drive_core/workspace/manifest/parse.blood` (which decode `blood.parse_data_expr` output).
printf '%s\n' "$workspace_manifest_prefix_awk" > "$tmp/manifest-loaded.awk"
cat >> "$tmp/manifest-loaded.awk" <<'AWK_EOF'
function glob_match(pat, text,    pn, tn, pi, ti, star, match_at) {
    pn = length(pat)
    tn = length(text)
    pi = 1; ti = 1; star = 0; match_at = 1
    while (ti <= tn) {
        if (pi <= pn && substr(pat, pi, 1) == "*") {
            star = pi; match_at = ti; pi++
        } else if (pi <= pn && substr(pat, pi, 1) == substr(text, ti, 1)) {
            pi++; ti++
        } else if (star > 0) {
            pi = star + 1; match_at++; ti = match_at
        } else {
            return 0
        }
    }
    while (pi <= pn && substr(pat, pi, 1) == "*") pi++
    return (pi > pn) ? 1 : 0
}

function manifest_match(spec, path,    base) {
    if (index(spec, "*") > 0) return glob_match(spec, path)
    base = spec
    if (substr(base, length(base), 1) == "/") base = substr(base, 1, length(base) - 1)
    if (path == base) return 1
    if (length(path) > length(base) && substr(path, 1, length(base) + 1) == base "/") return 1
    return 0
}

function pkg_spec_at(base, spec,    cut, i, tail, bl, tl) {
    if (substr(spec, 1, 2) == "./") return substr(spec, 3)
    cut = 0
    if (base != "" && index(base, "..") == 0) {
        bl = length(base)
        for (i = 1; i <= length(spec); i++) {
            if (substr(spec, i, 1) != "/") continue
            tail = substr(spec, 1, i - 1)
            tl = length(tail)
            if (base == tail || (bl > tl && substr(base, bl - tl) == "/" tail)) {
                cut = i
            }
        }
    }
    return (cut == 0) ? spec : substr(spec, cut + 1)
}

function emit(kind, val) {
    ntok++
    tk[ntok] = kind
    tv[ntok] = val
}

function read_str_list(pos, prefix,    n, p) {
    n = 0
    p = pos
    if (p <= ntok && tk[p] == "[") {
        p++
        while (p <= ntok && tk[p] != "]") {
            if (tk[p] == "S") {
                n++
                lists[prefix, n] = tv[p]
            }
            p++
        }
        if (p > ntok || tk[p] != "]") {
            bad_syntax = 1
            list_n[prefix] = n
            return p
        }
        p++
    }
    list_n[prefix] = n
    return p
}

{
    if (mode == "workspace" && wm_state < 3 && !wm_bad) {
        if (!wm_feed_line($0, NR == 1)) wm_bad = 1
    }
    buf = buf $0 "\n"
}

END {
    buf = wm_strip_prefix(buf)
    len = length(buf)
    i = 1
    while (i <= len) {
        i = wm_skip_trivia(buf, len, i)
        if (i > len) break
        c = substr(buf, i, 1)
        if (c == "\"") {
            i++; s = ""; closed = 0
            while (i <= len) {
                ch = substr(buf, i, 1)
                if (ch == "\\" && i < len) {
                    s = s substr(buf, i + 1, 1); i += 2
                } else if (ch == "\"") {
                    closed = 1; i++; break
                } else {
                    s = s ch; i++
                }
            }
            if (!closed) bad_syntax = 1
            emit("S", s)
        } else if (c == "{" || c == "}" || c == "[" || c == "]" || c == ":" || c == "," || c == ".") {
            emit(c, c); i++
        } else {
            w = c; i++
            while (i <= len) {
                ch = substr(buf, i, 1)
                if (index(ws "{}[]:.,\"/", ch) > 0) break
                w = w ch; i++
            }
            emit("W", w)
        }
    }

    if (mode == "workspace") {
        if (wm_bad || wm_state != 3) {
            print "lint-ratchet: workspace.blood must start with Workspace { or .Workspace {" > "/dev/stderr"
            exit 2
        }
        found_members = 0
        list_n["members"] = 0
        depth = 0
        p = 1
        while (p <= ntok) {
            if (tk[p] == "{") { depth++; p++; continue }
            if (tk[p] == "}") { depth--; if (depth < 0) bad_syntax = 1; p++; continue }
            if (depth == 1 && tk[p] == "W" && tv[p] == "members" && p + 2 <= ntok && tk[p + 1] == ":" && tk[p + 2] == "[") {
                found_members = 1
                p = read_str_list(p + 2, "members")
                continue
            }
            p++
        }
        if (bad_syntax || depth != 0 || !found_members) {
            if (!found_members) print "lint-ratchet: workspace.blood missing members: [...]" > "/dev/stderr"
            else print "lint-ratchet: malformed workspace.blood syntax" > "/dev/stderr"
            exit 2
        }
        for (m = 1; m <= list_n["members"]; m++) print lists["members", m]
        exit 0
    }

    pkg_src = ""
    nbatches = 0
    list_n["unloaded"] = 0
    depth = 0
    p = 1
    while (p <= ntok) {
        if (tk[p] == "{") {
            depth++; p++; continue
        }
        if (tk[p] == "}") {
            depth--; if (depth < 0) bad_syntax = 1; p++; continue
        }
        if (depth == 1 && tk[p] == "W" && p + 2 <= ntok && tk[p + 1] == ":") {
            field = tv[p]
            if (field == "src" && tk[p + 2] == "S") {
                pkg_src = tv[p + 2]; p += 3; continue
            }
            if (field == "unloaded" && tk[p + 2] == "[") {
                p = read_str_list(p + 2, "unloaded"); continue
            }
            if (field == "batches" && tk[p + 2] == "[") {
                p += 3
                bbr = 1
                while (p <= ntok && bbr > 0) {
                    if (tk[p] == "[") { bbr++; p++; continue }
                    if (tk[p] == "]") { bbr--; p++; continue }
                    if (bbr == 1 && tk[p] == "{") {
                        nbatches++
                        inc_k = "inc_" nbatches
                        exc_k = "exc_" nbatches
                        list_n[inc_k] = 0
                        list_n[exc_k] = 0
                        bd = 1; p++
                        while (p <= ntok && bd > 0) {
                            if (tk[p] == "{") { bd++; p++; continue }
                            if (tk[p] == "}") { bd--; p++; continue }
                            if (bd == 1 && tk[p] == "W" && p + 2 <= ntok && tk[p + 1] == ":" && tk[p + 2] == "[") {
                                if (tv[p] == "include") { p = read_str_list(p + 2, inc_k); continue }
                                if (tv[p] == "exclude") { p = read_str_list(p + 2, exc_k); continue }
                            }
                            p++
                        }
                        if (bd != 0) bad_syntax = 1
                        continue
                    }
                    p++
                }
                if (bbr != 0) bad_syntax = 1
                continue
            }
        }
        p++
    }
    if (bad_syntax || depth != 0) {
        print "lint-ratchet: malformed package.blood syntax" > "/dev/stderr"
        exit 2
    }

    rel = pkg_src
    if (rel != "" && substr(rel, length(rel), 1) == "/") rel = substr(rel, 1, length(rel) - 1)
    if (rel == "" || rel == ".") {
        src_root = (member_dir == ".") ? "" : member_dir
    } else if (member_dir == ".") {
        src_root = rel
    } else {
        src_root = member_dir "/" rel
    }
    if (src_root != "" && cand != src_root && substr(cand, 1, length(src_root) + 1) != src_root "/") {
        print "unloaded"; exit 0
    }

    for (u = 1; u <= list_n["unloaded"]; u++) {
        if (manifest_match(pkg_spec_at(load_base, lists["unloaded", u]), cand)) { print "unloaded"; exit 0 }
    }
    if (nbatches == 0) { print "loaded"; exit 0 }
    for (b = 1; b <= nbatches; b++) {
        inc_k = "inc_" b
        exc_k = "exc_" b
        omitted = 0
        for (j = 1; j <= list_n[exc_k]; j++) {
            if (manifest_match(pkg_spec_at(load_base, lists[exc_k, j]), cand)) { omitted = 1; break }
        }
        if (omitted) continue
        for (j = 1; j <= list_n[inc_k]; j++) {
            if (manifest_match(pkg_spec_at(load_base, lists[inc_k, j]), cand)) { print "loaded"; exit 0 }
        }
    }
    print "unloaded"; exit 0
}
AWK_EOF

# Returns 0 if DIR/workspace.blood exists as a regular file and parsed, 1 if absent or a
# directory; dies (exit 2) on symlink, non-regular entry, or parse error.
load_ws_patterns() {
    _dir=$1
    _out=$2
    : > "$_out"
    if [ -L "$_dir/workspace.blood" ]; then
        die "refusing symlinked workspace manifest: $_dir/workspace.blood"
    fi
    if [ -d "$_dir/workspace.blood" ]; then
        return 1
    fi
    if [ -e "$_dir/workspace.blood" ] && [ ! -f "$_dir/workspace.blood" ]; then
        die "refusing non-regular workspace manifest: $_dir/workspace.blood"
    fi
    [ -f "$_dir/workspace.blood" ] || return 1
    if ! is_regular_workspace_manifest "$_dir/workspace.blood"; then
        die "failed to parse $_dir/workspace.blood (must be NUL-free valid UTF-8 <= 16 MiB starting with Workspace { or .Workspace {)"
    fi
    _ws_rc=0
    LC_ALL=C awk -v mode=workspace -v bom="$workspace_manifest_bom" -v ws="$workspace_manifest_ws" -f "$tmp/manifest-loaded.awk" "$_dir/workspace.blood" > "$_out" || _ws_rc=$?
    if [ "$_ws_rc" -ne 0 ]; then
        die "failed to parse $_dir/workspace.blood (awk exit $_ws_rc)"
    fi
    return 0
}

# Returns 0 if file P under checkout DIR is loaded by a workspace member's package.blood.
# Sets `load_reject_reason` to `outside` or `unloaded` when returning 1.
is_loaded_file_at() {
    _dir=$1
    _p=$2
    _pat_file=$3
    _has_file=$4
    load_reject_reason=outside
    if has_dot_segment "$_p" || is_manifest_file "$_p"; then
        load_reject_reason=unloaded
        return 1
    fi
    case $_p in
        */workspace.blood)
            if ! has_symlink_parent_under "$_dir" "$_p" && is_regular_workspace_manifest "$_dir/$_p"; then
                load_reject_reason=unloaded
                return 1
            fi
            ;;
    esac
    _member=''
    _best_len=0
    if [ "$_has_file" -eq 0 ]; then
        _member='.'
    else
        while IFS= read -r _pat; do
            [ -n "$_pat" ] || continue
            _cand_m=''
            case $_pat in
                '**' | *'/**')
                    _prefix=''
                    [ "$_pat" != '**' ] && _prefix=${_pat%/**}
                    _walk_d=${_p%/*}
                    while [ -n "$_walk_d" ] && [ "$_walk_d" != "$_p" ]; do
                        if [ -n "$_prefix" ] && [ "$_walk_d" = "$_prefix" ]; then
                            break
                        fi
                        _in_pre=0
                        if [ -z "$_prefix" ]; then
                            _in_pre=1
                        else
                            case "$_walk_d" in
                                "$_prefix"/*) _in_pre=1 ;;
                            esac
                        fi
                        if [ "$_in_pre" -eq 1 ] && ! has_dot_segment "$_walk_d" && [ -f "$_dir/$_walk_d/package.blood" ]; then
                            _cand_m=$_walk_d
                            break
                        fi
                        case $_walk_d in
                            */*) _walk_d=${_walk_d%/*} ;;
                            *) _walk_d='' ;;
                        esac
                    done
                    ;;
                *'/*')
                    _prefix=${_pat%/*}
                    case $_p in
                        "$_prefix"/*/*)
                            _rest=${_p#"$_prefix"/}
                            _pkg=${_rest%%/*}
                            if ! has_dot_segment "$_pkg" && [ -f "$_dir/$_prefix/$_pkg/package.blood" ]; then
                                _cand_m="$_prefix/$_pkg"
                            fi
                            ;;
                    esac
                    ;;
                *)
                    case $_p in
                        "$_pat"/*)
                            _cand_m=$_pat
                            ;;
                    esac
                    ;;
            esac
            if [ -n "$_cand_m" ] && [ "${#_cand_m}" -gt "$_best_len" ]; then
                _member=$_cand_m
                _best_len=${#_cand_m}
            fi
        done < "$_pat_file"
        [ -n "$_member" ] || return 1
    fi

    # Skip descendants beneath a genuine nested workspace strictly inside $_member.
    _anc=${_p%/*}
    while [ -n "$_anc" ] && [ "$_anc" != "$_p" ] && [ "$_anc" != "$_member" ]; do
        if ! has_symlink_parent_under "$_dir" "$_anc/workspace.blood" && is_regular_workspace_manifest "$_dir/$_anc/workspace.blood"; then
            load_reject_reason=unloaded
            return 1
        fi
        case $_anc in
            */*) _anc=${_anc%/*} ;;
            *) _anc='' ;;
        esac
    done

    _manifest="$_dir/$_member/package.blood"
    [ "$_member" = "." ] && _manifest="$_dir/package.blood"
    if [ ! -f "$_manifest" ]; then
        if [ "$_has_file" -eq 0 ]; then return 0; fi
        return 1
    fi

    _load_base=''
    if [ "$_has_file" -eq 0 ] && [ "$_member" = "." ]; then
        _load_base=$_dir
    fi
    _awk_rc=0
    _verdict=$(LC_ALL=C awk -v mode=package -v cand="$_p" -v member_dir="$_member" -v load_base="$_load_base" \
        -v bom="$workspace_manifest_bom" -v ws="$workspace_manifest_ws" -f "$tmp/manifest-loaded.awk" "$_manifest") || _awk_rc=$?
    if [ "$_awk_rc" -ne 0 ]; then
        die "failed to evaluate $_manifest for $_p (awk exit $_awk_rc)"
    fi
    case $_verdict in
        loaded) return 0 ;;
        unloaded)
            load_reject_reason=unloaded
            return 1
            ;;
        *)
            die "unexpected verdict evaluating $_manifest for $_p: $_verdict"
            ;;
    esac
}

head_ws_patterns=$tmp/head-ws-patterns
has_head_ws=0
if load_ws_patterns "$repo_root" "$head_ws_patterns"; then
    has_head_ws=1
fi

head_files=$tmp/head-files
base_files=$tmp/base-files
rename_tsv=$tmp/renames.tsv
split_tsv=$tmp/splits.tsv
: > "$head_files"
: > "$base_files"
: > "$rename_tsv"
: > "$split_tsv"
skipped_scope=0
skipped_outside=0
skipped_unloaded=0
skipped_missing=0
tab=$(printf '\t')

consider_head_diff_path() {
    _cp=$1
    if [ ! -f "$_cp" ]; then
        skipped_missing=$((skipped_missing + 1))
        return 1
    fi
    if ! is_loaded_file_at "$repo_root" "$_cp" "$head_ws_patterns" "$has_head_ws"; then
        if [ "$load_reject_reason" = unloaded ]; then
            skipped_unloaded=$((skipped_unloaded + 1))
        else
            skipped_outside=$((skipped_outside + 1))
        fi
        return 1
    fi
    return 0
}

has_deleted_lines() {
    _hd_old=$1
    _hd_new=$2
    _hd_line=$(git -c core.quotePath=true diff --numstat --no-renames --no-ext-diff --no-textconv \
        "$from_sha:$_hd_old" "$head_sha:$_hd_new") \
        || die "failed to inspect diff deletions for $_hd_old"
    [ -n "$_hd_line" ] || return 1
    _hd_rest=${_hd_line#*"$tab"}
    _hd_del=${_hd_rest%%"$tab"*}
    case $_hd_del in
        '' | *[!0-9]* | 0) return 1 ;;
        *) return 0 ;;
    esac
}

lookup_rename() {
    _lr_old=$1
    lookup_rename_target=''
    while IFS= read -r _lr_line || [ -n "$_lr_line" ]; do
        case $_lr_line in
            "$_lr_old$tab"*)
                lookup_rename_target=${_lr_line#*"$tab"}
                return 0
                ;;
        esac
    done < "$rename_tsv"
    return 1
}

if [ $# -gt 0 ]; then
    root_prefix=${repo_root%/}/
    for raw in "$@"; do
        [ -n "$raw" ] || check_safe_path "$raw"
        abs_p=$(abs_from_cwd "$raw")
        case $abs_p in
            */) ;;
            *)
                if _dir=$(CDPATH='' cd -- "$(dirname -- "$abs_p")" 2>/dev/null && pwd -P); then
                    abs_p=${_dir%/}/$(basename -- "$abs_p")
                fi
                ;;
        esac
        case $abs_p in
            "$root_prefix"*) p=${abs_p#"$root_prefix"} ;;
            *) die "target file is outside repository: $raw" ;;
        esac
        check_safe_path "$p"
        case $p in
            *.blood) ;;
            *) die "explicit target must be a .blood file: $raw" ;;
        esac
        [ -f "$p" ] || die "target file does not exist in checkout: $p"
        printf '%s\n' "$p" >> "$head_files"
        if git cat-file -e "$from_sha:$p" 2>/dev/null; then
            printf '%s\n' "$p" >> "$base_files"
        fi
    done
else
    added_files=$tmp/added-files
    mod_files=$tmp/mod-files
    del_files=$tmp/del-files
    : > "$added_files"
    : > "$mod_files"
    : > "$del_files"
    git -c core.quotePath=true diff --name-status --find-renames "$from_sha" "$head_sha" -- '*.blood' > "$tmp/diff"
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        status=${line%%"$tab"*}
        rest=${line#*"$tab"}
        case $status in
            D*)
                if is_safe_path "$rest" && ! is_manifest_file "$rest"; then
                    printf '%s\n' "$rest" >> "$del_files"
                fi
                continue
                ;;
            R*)
                old_p=${rest%%"$tab"*}
                new_p=${rest#*"$tab"}
                if ! in_scope_raw "$new_p"; then
                    skipped_scope=$((skipped_scope + 1))
                    continue
                fi
                check_safe_path "$new_p"
                is_manifest_file "$new_p" && continue
                consider_head_diff_path "$new_p" || continue
                printf '%s\n' "$new_p" >> "$head_files"
                if ! in_scope_raw "$old_p" && ! is_safe_path "$old_p"; then
                    continue
                fi
                check_safe_path "$old_p"
                if ! is_manifest_file "$old_p"; then
                    printf '%s\n' "$old_p" >> "$base_files"
                    printf '%s\t%s\n' "$old_p" "$new_p" >> "$rename_tsv"
                fi
                ;;
            C*)
                new_p=${rest#*"$tab"}
                if ! in_scope_raw "$new_p"; then
                    skipped_scope=$((skipped_scope + 1))
                    continue
                fi
                check_safe_path "$new_p"
                is_manifest_file "$new_p" && continue
                consider_head_diff_path "$new_p" || continue
                printf '%s\n' "$new_p" >> "$head_files"
                ;;
            A* | M* | T*)
                p=$rest
                if ! in_scope_raw "$p"; then
                    skipped_scope=$((skipped_scope + 1))
                    continue
                fi
                check_safe_path "$p"
                is_manifest_file "$p" && continue
                consider_head_diff_path "$p" || continue
                printf '%s\n' "$p" >> "$head_files"
                case $status in
                    A*) printf '%s\n' "$p" >> "$added_files" ;;
                    M*)
                        printf '%s\n' "$p" >> "$base_files"
                        printf '%s\n' "$p" >> "$mod_files"
                        ;;
                    T*) printf '%s\n' "$p" >> "$base_files" ;;
                esac
                ;;
            *)
                die "unexpected git diff status '$status' for: $rest"
                ;;
        esac
    done < "$tmp/diff"

    # Map added `dir/foo/<rel>.blood` files to their nearest ancestor `dir/foo.blood` when
    # that file was deleted (`D*`), or modified/renamed (`M*`/`R*`) with at least one deleted
    # line. `M*`/`R*` candidates only include entries accepted into `head_files` and
    # `base_files`, keeping baseline credit conserved across the parent and its split children.
    if [ -s "$added_files" ] && { [ -s "$del_files" ] || [ -s "$mod_files" ] || [ -s "$rename_tsv" ]; }; then
        split_ok=$tmp/split-del-ok
        split_no=$tmp/split-del-no
        : > "$split_ok"
        : > "$split_no"
        while IFS= read -r _ap; do
            [ -n "$_ap" ] || continue
            _anc=$_ap
            _bucket=''
            while :; do
                case $_anc in
                    */*) _anc=${_anc%/*} ;;
                    *) break ;;
                esac
                _cand="${_anc}.blood"
                if grep -Fxq -- "$_cand" "$del_files"; then
                    printf '%s\n' "$_cand" >> "$base_files"
                    _bucket=$_cand
                    break
                fi
                if grep -Fxq -- "$_cand" "$mod_files"; then
                    _cand_head=$_cand
                elif lookup_rename "$_cand"; then
                    _cand_head=$lookup_rename_target
                else
                    continue
                fi
                if grep -Fxq -- "$_cand" "$split_ok"; then
                    _bucket=$_cand_head
                    break
                elif grep -Fxq -- "$_cand" "$split_no"; then
                    continue
                elif has_deleted_lines "$_cand" "$_cand_head"; then
                    printf '%s\n' "$_cand" >> "$split_ok"
                    _bucket=$_cand_head
                    break
                else
                    printf '%s\n' "$_cand" >> "$split_no"
                fi
            done
            if [ -n "$_bucket" ]; then
                printf '%s\t%s\n' "$_ap" "$_bucket" >> "$split_tsv"
            fi
        done < "$added_files"
    fi
fi

if [ "$skipped_scope" -gt 0 ]; then
    printf 'lint-ratchet: skipped %d .blood file(s) outside --scope\n' "$skipped_scope"
fi
if [ "$skipped_outside" -gt 0 ]; then
    printf 'lint-ratchet: skipped %d .blood file(s) outside root workspace\n' "$skipped_outside"
fi
if [ "$skipped_unloaded" -gt 0 ]; then
    printf 'lint-ratchet: skipped %d unloaded/unclaimed/hidden .blood file(s)\n' "$skipped_unloaded"
fi
if [ "$skipped_missing" -gt 0 ]; then
    printf 'lint-ratchet: skipped %d .blood file(s) absent from checkout\n' "$skipped_missing"
fi

sort -u -o "$head_files" "$head_files"
sort -u -o "$base_files" "$base_files"

n_head=$(wc -l < "$head_files" | tr -d ' ')
n_base=$(wc -l < "$base_files" | tr -d ' ')

write_summary() {
    [ -n "$summary_file" ] || return 0
    cat > "$summary_file"
}

kind_label=warning
if [ "$include_advice" -eq 1 ]; then
    kind_label=finding
fi

write_emit_json() {
    _src=$1
    _dst=$2
    [ ! -d "$_dst" ] || die "output path is a directory: $_dst"
    _dst_dir=$(dirname -- "$_dst")
    mkdir -p -- "$_dst_dir" || die "cannot create directory for $_dst"
    emit_stage=$(mktemp "$_dst_dir/.lint-ratchet.XXXXXX") || die "cannot create staging file in $_dst_dir"
    if ! cp -- "$_src" "$emit_stage" || ! mv -f -- "$emit_stage" "$_dst"; then
        rm -f -- "$emit_stage"
        emit_stage=''
        die "cannot write lint report to $_dst"
    fi
    emit_stage=''
}

validate_lint_json() {
    _vfile=$1
    [ -f "$_vfile" ] || return 1
    jq -es '
        length == 1 and
        (.[0] | type == "object" and
            (.findings | type == "array") and
            all(.findings[]; type == "object" and
                (.rule | type == "string") and
                (.severity | type == "string") and
                ((.severity | ascii_downcase) == "warning" or (.severity | ascii_downcase) == "advice") and
                ((.def_name == null) or (.def_name | type == "string")) and
                ((.message == null) or (.message | type == "string")) and
                ((.suggestion == null) or (.suggestion | type == "string")) and
                ((.span == null) or ((.span | type == "object") and
                    ((.span.file == null) or (.span.file | type == "string")) and
                    ((.span.line == null) or (.span.line | type == "number")) and
                    ((.span.col == null) or (.span.col | type == "number"))))) and
            ((has("count") | not) or (.count == (.findings | length))) and
            ((has("warnings") | not) or
                (.warnings == ([.findings[] | select((.severity | ascii_downcase) == "warning")] | length))) and
            ((has("advice") | not) or
                (.advice == ([.findings[] | select((.severity | ascii_downcase) == "advice")] | length))))
    ' "$_vfile" >/dev/null 2>&1
}

empty_report='{"count":0,"warnings":0,"advice":0,"findings":[],"diagnostics":[]}'

if [ "$n_head" -eq 0 ]; then
    if [ -n "$emit_head_json" ] || [ -n "$emit_base_json" ]; then
        printf '%s\n' "$empty_report" > "$tmp/empty.json"
        if [ -n "$emit_head_json" ]; then
            write_emit_json "$tmp/empty.json" "$emit_head_json"
            printf 'lint-ratchet: emitted empty head report (0 in-workspace changed .blood files)\n' >&2
        else
            write_emit_json "$tmp/empty.json" "$emit_base_json"
            printf 'lint-ratchet: emitted empty base report (0 in-workspace changed .blood files)\n' >&2
        fi
        exit 0
    fi
    if [ -n "$head_json_in" ]; then
        [ -f "$head_json_in" ] || die "--head-json file not found: $head_json_in"
        cp -- "$head_json_in" "$tmp/head.json" || die "cannot read --head-json: $head_json_in"
        validate_lint_json "$tmp/head.json" || die "--head-json is not a valid single lint report: $head_json_in"
        _hf_len=$(jq -sr '.[0].findings | length' "$tmp/head.json")
        if [ "$_hf_len" -gt 0 ]; then
            die "--head-json contains $_hf_len finding(s) even though 0 in-workspace changed .blood files were selected"
        fi
    fi
    msg="ok: lint ratchet clean vs $base_ref (0 in-workspace changed .blood files)"
    printf '%s\n' "$msg"
    {
        printf '### Lint ratchet\n'
        printf -- '- **Status:** pass\n'
        printf -- '- **Base:** `%s` (`%s`)\n' "$base_ref" "$from_sha"
        printf -- '- **Result:** %s\n' "$msg"
    } | write_summary
    exit 0
fi

# Run `blood --db DB lint --json <files>` inside DIR and strictly validate:
#   1. Exactly one JSON object on stdout with a well-typed `findings` array (and consistent
#      optional `warnings` counter), via `jq -es` so concatenated documents never pass.
#   2. Exit status matches `render_lint_with_contexts`: 0 iff 0 warnings, 1 iff >=1 warning.
run_lint() {
    _label=$1
    _dir=$2
    _db=$3
    _list_file=$4
    _out_json=$5
    _err_log=$6
    _store_mode=$7

    set --
    while IFS= read -r _f; do
        [ -n "$_f" ] || continue
        set -- "$@" "$_f"
    done < "$_list_file"

    _t0=$(date +%s 2>/dev/null || :)
    _rc=0
    (cd "$_dir" && exec "$blood_bin" --db "$_db" lint --json "$@") > "$_out_json" 2> "$_err_log" &
    active_child=$!
    wait "$active_child" || _rc=$?
    active_child=''
    _t1=$(date +%s 2>/dev/null || :)
    case "$_t0:$_t1" in
        *: | :* | *[!0-9:]*) ;;
        *)
            _elapsed=$(( _t1 - _t0 ))
            printf 'lint-ratchet-timing: phase=%s elapsed_s=%d store=%s exit=%d\n' \
                "$_label" "$_elapsed" "$_store_mode" "$_rc" >&2
            ;;
    esac

    if ! validate_lint_json "$_out_json"; then
        printf 'lint-ratchet: %s lint did not produce a valid single lint report (exit %d)\n' "$_label" "$_rc" >&2
        if [ -s "$_err_log" ]; then
            cat "$_err_log" >&2
        fi
        if [ -s "$_out_json" ]; then
            if jq -es 'length == 1 and (.[0].diagnostics | type == "array")' "$_out_json" >/dev/null 2>&1; then
                jq -sr '.[0].diagnostics[]' "$_out_json" >&2 || :
            elif jq -es 'length == 1 and (.[0].error | type == "string")' "$_out_json" >/dev/null 2>&1; then
                jq -sr '.[0].error' "$_out_json" >&2 || :
            else
                head -c 2000 "$_out_json" >&2
                printf '\n' >&2
            fi
        fi
        exit 2
    fi

    _warn_count=$(jq -sr '.[0].findings | map(select((.severity | ascii_downcase) == "warning")) | length' "$_out_json")
    _rc_ok=0
    if [ "$_rc" -eq 0 ] && [ "$_warn_count" -eq 0 ]; then
        _rc_ok=1
    elif [ "$_rc" -eq 1 ] && [ "$_warn_count" -gt 0 ]; then
        _rc_ok=1
    fi
    if [ "$_rc_ok" -ne 1 ]; then
        printf 'lint-ratchet: %s lint exited %d with %s warning(s) (expected 0 with 0 warnings, or 1 with >=1 warning)\n' \
            "$_label" "$_rc" "$_warn_count" >&2
        if [ -s "$_err_log" ]; then
            cat "$_err_log" >&2
        fi
        exit 2
    fi
}

omit_apps=0
if [ "$has_head_ws" -eq 1 ]; then
    if [ ! -d "$repo_root/apps" ] || [ -z "$(find "$repo_root/apps" -mindepth 1 -maxdepth 1 2>/dev/null | head -n 1)" ]; then
        omit_apps=1
    fi
fi

# Mirror an omitted/empty `apps/` directory (sparse CI checkouts) so detached worktrees see
# the same package closure as the live checkout.
mirror_omitted_apps() {
    if [ "$omit_apps" -eq 1 ]; then
        rm -rf "$1/apps"
        mkdir -p "$1/apps"
    fi
}

# Reuse one detached worktree path and K2 store across HEAD and BASE when the live checkout
# is clean and matches `head_sha`: K2 matches stores by canonical checkout root, so switching
# the same worktree to BASE lets `blood lint` reuse HEAD's unchanged query products.
reuse_wt=0
if [ "$n_base" -gt 0 ] && [ -z "$emit_head_json" ] && [ -z "$emit_base_json" ] && [ -z "$head_json_in" ]; then
    cur_head=$(git rev-parse --verify -q HEAD 2>/dev/null || :)
    if [ -n "$cur_head" ] && [ "$head_sha" = "$cur_head" ]; then
        # Force --untracked-files=all (overriding status.showUntrackedFiles=no), reject
        # --assume-unchanged (lowercase) and any --skip-worktree (S) path except absent apps/*
        # entries mirrored by omit_apps, and reject ignored .blood / blood-lint.json files so
        # the detached worktree matches the live package closure identically.
        if wt_status=$(git status --porcelain --untracked-files=all 2>/dev/null) && [ -z "$wt_status" ]; then
            if git -c core.quotePath=false ls-files -v > "$tmp/ls-files" 2>/dev/null; then
                reuse_ok=1
                if grep -q '^[a-z]' "$tmp/ls-files"; then
                    reuse_ok=0
                fi
                if [ "$reuse_ok" -eq 1 ]; then
                    while IFS= read -r _sline; do
                        [ -n "$_sline" ] || continue
                        _sp=${_sline#S }
                        case "$_sp" in
                            apps/*)
                                if [ "$omit_apps" -ne 1 ] || [ -e "$repo_root/$_sp" ] || [ -L "$repo_root/$_sp" ]; then
                                    reuse_ok=0; break
                                fi
                                ;;
                            *)
                                reuse_ok=0; break
                                ;;
                        esac
                    done <<EOF_SKIP
$(grep '^S ' "$tmp/ls-files" || :)
EOF_SKIP
                fi
                if [ "$reuse_ok" -eq 1 ]; then
                    ign_inputs=$(git ls-files --others --ignored --exclude-standard -- '*.blood' 'blood-lint.json' '*/blood-lint.json' 2>/dev/null || printf 'ERR')
                    if [ "$ign_inputs" = "ERR" ]; then
                        reuse_ok=0
                    elif [ -n "$ign_inputs" ]; then
                        if [ "$omit_apps" -eq 1 ]; then
                            ign_inputs=$(printf '%s\n' "$ign_inputs" | grep -v '^apps/' || :)
                        fi
                        [ -z "$ign_inputs" ] || reuse_ok=0
                    fi
                fi
                [ "$reuse_ok" -eq 1 ] && reuse_wt=1
            fi
        fi
    fi
fi

head_dir=$repo_root
if [ "$reuse_wt" -eq 1 ]; then
    base_wt=$tmp/ratchet-wt
    git worktree add --detach --quiet "$base_wt" "$head_sha" >/dev/null 2>&1 \
        || die "failed to create detached worktree for $head_sha"
    mirror_omitted_apps "$base_wt"
    head_dir=$base_wt
fi

head_json=$tmp/head.json
head_err=$tmp/head.err
if [ -z "$emit_base_json" ]; then
    if [ -n "$head_json_in" ]; then
        [ -f "$head_json_in" ] || die "--head-json file not found: $head_json_in"
        cp -- "$head_json_in" "$head_json" || die "cannot read --head-json: $head_json_in"
        validate_lint_json "$head_json" || die "--head-json is not a valid single lint report: $head_json_in"
    else
        run_lint head "$head_dir" "$head_db" "$head_files" "$head_json" "$head_err" fresh
    fi

    if [ -n "$emit_head_json" ]; then
        write_emit_json "$head_json" "$emit_head_json"
        printf 'lint-ratchet: emitted head report for %s file(s)\n' "$n_head" >&2
        exit 0
    fi

    head_advice=$(jq -sr '[.[0].findings[] | select((.severity | ascii_downcase) != "warning")] | length' "$head_json")
    if [ "$include_advice" -eq 1 ]; then
        head_active=$(jq -sr '.[0].findings | length' "$head_json")
    else
        head_active=$(jq -sr '[.[0].findings[] | select((.severity | ascii_downcase) == "warning")] | length' "$head_json")
    fi

    # Fast path: zero active findings on HEAD guarantees zero regressions without linting BASE.
    if [ "$head_active" -eq 0 ]; then
        msg="ok: lint ratchet clean vs $base_ref (0 ${kind_label}(s) in $n_head file(s); $head_advice advice)"
        printf '%s\n' "$msg"
        {
            printf '### Lint ratchet\n'
            printf -- '- **Status:** pass\n'
            printf -- '- **Base:** `%s` (`%s`)\n' "$base_ref" "$from_sha"
            printf -- '- **Files checked:** %s\n' "$n_head"
            printf -- '- **Result:** %s\n' "$msg"
        } | write_summary
        exit 0
    fi
fi

base_json=$tmp/base.json
base_err=$tmp/base.err
n_base_checked=0
if [ "$n_base" -eq 0 ]; then
    printf '%s\n' "$empty_report" > "$base_json"
elif [ -n "$head_json_in" ]; then
    [ -n "$base_json_in" ] || die "--head-json requires --base-json when HEAD has active findings and base files exist"
    [ -f "$base_json_in" ] || die "--base-json file not found: $base_json_in"
    cp -- "$base_json_in" "$base_json" || die "cannot read --base-json: $base_json_in"
    validate_lint_json "$base_json" || die "--base-json is not a valid single lint report: $base_json_in"
    n_base_checked=$n_base
else
    if [ "$reuse_wt" -eq 1 ]; then
        if [ "$from_sha" != "$head_sha" ]; then
            git -C "$base_wt" checkout --detach --quiet --force "$from_sha" >/dev/null 2>&1 \
                || die "failed to switch detached worktree to $from_sha"
            git -C "$base_wt" clean -fdxq >/dev/null 2>&1 \
                || die "failed to clean detached worktree before linting $from_sha"
        fi
        mirror_omitted_apps "$base_wt"
        base_run_db=$head_db
        base_store_mode=reused
    else
        base_wt=$tmp/base-wt
        git worktree add --detach --quiet "$base_wt" "$from_sha" >/dev/null 2>&1 \
            || die "failed to create detached worktree for $from_sha"
        mirror_omitted_apps "$base_wt"
        base_run_db=$base_db
        base_store_mode=fresh
    fi
    base_ws_patterns=$tmp/base-ws-patterns
    has_base_ws=0
    if load_ws_patterns "$base_wt" "$base_ws_patterns"; then
        has_base_ws=1
    fi
    base_checked=$tmp/base-files-checked
    : > "$base_checked"
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        if [ -f "$base_wt/$f" ] && is_loaded_file_at "$base_wt" "$f" "$base_ws_patterns" "$has_base_ws"; then
            printf '%s\n' "$f" >> "$base_checked"
            n_base_checked=$((n_base_checked + 1))
        fi
    done < "$base_files"
    if [ "$n_base_checked" -eq 0 ]; then
        printf '%s\n' "$empty_report" > "$base_json"
    else
        run_lint base "$base_wt" "$base_run_db" "$base_checked" "$base_json" "$base_err" "$base_store_mode"
    fi
fi

if [ -n "$emit_base_json" ]; then
    write_emit_json "$base_json" "$emit_base_json"
    printf 'lint-ratchet: emitted base report for %s file(s)\n' "$n_base_checked" >&2
    exit 0
fi

# Build path map JSON objects: { "from/path.blood": "to/path.blood", ... }.
tsv_to_json() {
    jq -Rn '
        reduce inputs as $line ({};
            if ($line | length) == 0 then .
            else ($line | split("\t")) as $p | . + {($p[0]): $p[1]}
            end)
    ' < "$1"
}
rename_json=$(tsv_to_json "$rename_tsv")
split_json=$(tsv_to_json "$split_tsv")

cat > "$tmp/compare.jq" <<'JQ_EOF'
def norm_file($f): ($f // "") | sub("^\\./"; "");
def active: if $include_advice == 1 then true else ((.severity // "" | ascii_downcase) == "warning") end;
def key_of($file): [(.rule // ""), $file, (.def_name // "")] | tojson;
def msg_key($k): [$k, (.message // "")] | tojson;
def counts($items):
    reduce $items[] as $it ({}; .[$it.k] = ((.[$it.k] // 0) + 1));

([ $base[0].findings[]
   | select(active)
   | (norm_file(.span.file)) as $raw
   | ($renames[$raw] // $raw) as $f
   | . + { f: $f, k: key_of($f) }
 ]) as $bf
|
([ $head[0].findings[]
   | select(active)
   | (norm_file(.span.file)) as $raw
   | (if (.def_name // "") != "" then ($splits[$raw] // $raw) else $raw end) as $f
   | . + { f: $f, k: key_of($f) }
 ]) as $hf
|
(counts($bf)) as $bc
|
(counts($hf)) as $hc
|
(reduce ($hc | keys_unsorted[]) as $k ({};
    if ($hc[$k] > ($bc[$k] // 0)) then . + {($k): ($hc[$k] - ($bc[$k] // 0))} else . end
 )) as $excess0
|
(reduce ($excess0 | keys_unsorted[]) as $k (0; . + $excess0[$k])) as $added
|
(reduce ($bc | keys_unsorted[]) as $k (0;
    if ($bc[$k] > ($hc[$k] // 0)) then . + ($bc[$k] - ($hc[$k] // 0)) else . end
 )) as $improved
|
(reduce $bf[] as $it ({};
    if ($excess0[$it.k] // 0) > 0 then
        ($it | msg_key($it.k)) as $mk | .[$mk] = ((.[$mk] // 0) + 1)
    else . end
 )) as $base_msgs0
|
(reduce ($hf | sort_by(.f, (if norm_file(.span.file) == .f then 0 else 1 end), norm_file(.span.file), (.span.line // 0), (.span.col // 0), (.rule // ""), (.def_name // "")))[] as $it (
    { excess: $excess0, bmsgs: $base_msgs0, regs: [] };
    if (.excess[$it.k] // 0) == 0 then .
    else
        ($it | msg_key($it.k)) as $mk
        | if (.bmsgs[$mk] // 0) > 0 then
            .bmsgs[$mk] -= 1
          else
            .regs += [$it] | .excess[$it.k] -= 1
          end
    end
 )) as $picked
|
{
    base_total: ($bf | length),
    head_total: ($hf | length),
    added: $added,
    improved: $improved,
    regressions: ($picked.regs | map(del(.f, .k)))
}
JQ_EOF

result_json=$tmp/result.json
jq -n \
    --slurpfile base "$base_json" \
    --slurpfile head "$head_json" \
    --argjson renames "$rename_json" \
    --argjson splits "$split_json" \
    --argjson include_advice "$include_advice" \
    -f "$tmp/compare.jq" > "$result_json"

base_total=$(jq -r '.base_total' "$result_json")
head_total=$(jq -r '.head_total' "$result_json")
added=$(jq -r '.added' "$result_json")
improved=$(jq -r '.improved' "$result_json")

if [ "$added" -eq 0 ]; then
    msg="ok: lint ratchet clean vs $base_ref (0 new ${kind_label}(s); $head_total total, -$improved resolved; $n_head file(s))"
    printf '%s\n' "$msg"
    {
        printf '### Lint ratchet\n'
        printf -- '- **Status:** pass\n'
        printf -- '- **Base:** `%s` (`%s`)\n' "$base_ref" "$from_sha"
        printf -- '- **Files checked:** %s (%s existed in base)\n' "$n_head" "$n_base_checked"
        printf -- '- **Result:** %s\n' "$msg"
    } | write_summary
    exit 0
fi

jq -r '
    .regressions[] |
    (if (.span.file // "") != "" then
        "\(.span.file):\(.span.line // 0):\(.span.col // 0)"
     else
        "<unknown>"
     end) as $loc |
    "\($loc): \(.severity)[\(.rule)] \(.def_name): \(.message)" +
    (if (.suggestion // null) != null then "\n  help: \(.suggestion)" else "" end)
' "$result_json"

msg="ratchet: $added new ${kind_label}(s) vs $base_ref ($base_total -> $head_total, -$improved resolved; $n_head file(s))"
printf '%s\n' "$msg"
{
    printf '### Lint ratchet\n'
    printf -- '- **Status:** fail (%s new %s(s))\n' "$added" "$kind_label"
    printf -- '- **Base:** `%s` (`%s`)\n' "$base_ref" "$from_sha"
    printf -- '- **Files checked:** %s (%s existed in base)\n' "$n_head" "$n_base_checked"
    printf -- '- **Totals:** %s -> %s (-%s resolved)\n\n' "$base_total" "$head_total" "$improved"
    printf '```text\n'
    jq -r '
        .regressions[] |
        "\(.span.file // "<unknown>"):\(.span.line // 0):\(.span.col // 0): \(.severity)[\(.rule)] \(.def_name): \(.message)"
    ' "$result_json"
    printf '```\n'
} | write_summary
exit 1