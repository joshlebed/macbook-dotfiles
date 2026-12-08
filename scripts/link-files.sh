#!/bin/bash
# ============================================================================
# Unified File Linking Script
# ============================================================================
#
# Reads file-mappings.yaml and creates symlinks, copies, and plist imports.
# Works on both macOS and Linux.
#
# Usage:
#   ./scripts/link-files.sh              # Apply all mappings
#   ./scripts/link-files.sh --dry-run    # Preview without changes
#   ./scripts/link-files.sh --verify     # Check current status
#
# ============================================================================

# ============================================================================
# CONFIGURATION
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$(dirname "$SCRIPT_DIR")"
MAPPINGS_FILE="$CONFIG_DIR/config/file-mappings.yaml"
FILTERS_FILE="$CONFIG_DIR/config/preference-filters.yaml"
NORMALIZER="$SCRIPT_DIR/lib/normalize-plist.py"
MERGER="$SCRIPT_DIR/lib/merge-plist.py"

# System python3 (Xcode CLT), so plist handling works before Homebrew exists.
PYTHON="/usr/bin/python3"

# Detect OS
if [[ "$(uname)" == "Darwin" ]]; then
    CURRENT_OS="macos"
else
    CURRENT_OS="linux"
fi

# Options
DRY_RUN=false
VERIFY_ONLY=false
FILTER_TYPE=""

# Counters
TOTAL_OK=0
TOTAL_CREATED=0
TOTAL_SKIPPED=0
TOTAL_FAILED=0

# ============================================================================
# LOGGING
# ============================================================================

GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
DIM='\033[2m'
NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[OK]${NC} $1"; }
log_warning() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_skip() { echo -e "${DIM}[SKIP]${NC} $1"; }
log_create() { echo -e "${GREEN}[CREATE]${NC} $1"; }
log_dry() { echo -e "${CYAN}[DRY-RUN]${NC} $1"; }

log_section() {
    echo ""
    echo -e "${MAGENTA}── $1 ──${NC}"
}

# ============================================================================
# ARGUMENT PARSING
# ============================================================================

show_help() {
    cat << EOF
Unified File Linking Script

Usage: $(basename "$0") [OPTIONS]

Options:
    -h, --help       Show this help message
    -n, --dry-run    Preview changes without applying them
    -v, --verify     Check status of all mappings (no changes)
    -t, --type TYPE  Only process mappings of TYPE (symlink|copy|retired)

Detected OS: $CURRENT_OS

EOF
    exit 0
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            -h|--help) show_help ;;
            -n|--dry-run) DRY_RUN=true; shift ;;
            -v|--verify) VERIFY_ONLY=true; shift ;;
            -t|--type) FILTER_TYPE="$2"; shift 2 ;;
            *) log_error "Unknown option: $1"; exit 1 ;;
        esac
    done
}

# ============================================================================
# PATH HELPERS
# ============================================================================

expand_path() {
    echo "${1/#\~/$HOME}"
}

get_source_path() {
    local source="$1"
    if [[ "$source" = /* ]]; then
        echo "$source"
    else
        echo "$CONFIG_DIR/$source"
    fi
}

# ============================================================================
# STATUS CHECKING
# ============================================================================

symlink_is_correct() {
    local target="$1"
    local source="$2"
    [[ -L "$target" ]] && [[ "$(readlink "$target")" == "$source" ]]
}

files_identical() {
    [[ -f "$1" ]] && [[ -f "$2" ]] && cmp -s "$1" "$2"
}

# ============================================================================
# LINKING FUNCTIONS
# ============================================================================

ensure_parent_dir() {
    local target="$1"
    local dir=$(dirname "$target")
    [[ -d "$dir" ]] || mkdir -p "$dir"
}

backup_existing() {
    local target="$1"
    if [[ -e "$target" ]] && [[ ! -L "$target" ]]; then
        local backup
        backup=$(timestamped_backup_path "$target")
        mv "$target" "$backup"
        return 0
    elif [[ -L "$target" ]]; then
        rm "$target"
        return 0
    fi
    return 1
}

timestamped_backup_path() {
    local target="$1"
    local timestamp
    local backup
    local counter=1

    timestamp=$(date +%Y%m%d-%H%M%S)
    backup="${target}.old.${timestamp}"

    while [[ -e "$backup" ]]; do
        backup="${target}.old.${timestamp}.${counter}"
        ((counter++))
    done

    echo "$backup"
}

create_symlink() {
    local source="$1" target="$2"
    local name=$(basename "$target")

    [[ -e "$source" ]] || { log_warning "Source missing: $source"; ((TOTAL_FAILED++)); return 1; }

    if symlink_is_correct "$target" "$source"; then
        [[ "$VERIFY_ONLY" == true ]] && log_success "symlink: $name" || log_skip "Already linked: $name"
        ((TOTAL_OK++)); return 0
    fi

    if [[ "$VERIFY_ONLY" == true ]]; then
        [[ -e "$target" ]] && log_warning "symlink: $name (wrong target)" || log_error "symlink: $name (missing)"
        ((TOTAL_FAILED++)); return 1
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_dry "Would symlink: $name"; ((TOTAL_CREATED++)); return 0
    fi

    ensure_parent_dir "$target"
    backup_existing "$target"
    ln -s "$source" "$target"
    [[ "$CURRENT_OS" == "macos" ]] && chflags nouchg "$target" 2>/dev/null || true
    log_create "Symlinked: $name"; ((TOTAL_CREATED++))
}

# ----------------------------------------------------------------------------
# Retired mappings
# ----------------------------------------------------------------------------
#
# Deleting a mapping from file-mappings.yaml only stops *creating* the symlink.
# Every machine that already ran the old mapping keeps the link, now dangling
# or pointing at a file the repo no longer wants there. The `retired:` section
# lists those targets so the next link-files.sh run cleans them up everywhere.
#
# Deliberately narrow: only a symlink that points into this repo is removed. A
# real file, or a link to somewhere else, is someone else's and is left alone.
#
# If the link was sitting on top of a file tracked by a git checkout (the
# agnoster theme inside ~/.oh-my-zsh was exactly this), the tracked file is
# restored so that checkout is clean again -- a dirty oh-my-zsh checkout is
# what makes `omz update` fail.
retire_symlink() {
    local target="$1"
    local name=$(basename "$target")
    local dir=$(dirname "$target")
    local dest=""

    [[ -L "$target" ]] && dest=$(readlink "$target")

    if [[ "$dest" != "$CONFIG_DIR"/* ]]; then
        [[ "$VERIFY_ONLY" == true ]] && log_success "retired: $name (gone)" || log_skip "Already retired: $name"
        ((TOTAL_OK++)); return 0
    fi

    if [[ "$VERIFY_ONLY" == true ]]; then
        log_warning "retired: $name (stale symlink -> $dest)"
        ((TOTAL_FAILED++)); return 1
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_dry "Would remove stale symlink: $target"; ((TOTAL_CREATED++)); return 0
    fi

    rm "$target"
    if git -C "$dir" cat-file -e "HEAD:./$name" 2>/dev/null; then
        if git -C "$dir" checkout HEAD -- "$name" 2>/dev/null; then
            log_create "Removed stale symlink, restored tracked file: $name"
            clear_failed_stash_pop "$dir" "$name" "$dest"
        else
            log_warning "Removed stale symlink: $name (could not restore tracked file; check git status in $dir)"
        fi
    else
        log_create "Removed stale symlink: $name"
    fi
    ((TOTAL_CREATED++))
}

# If a pull already tripped over the link, removing it is not enough. `omz
# update` autostashes, pulls, then pops the stash; the pop conflicts with
# upstream's change to the same file and leaves two more things behind:
#
#   - upstream's copy parked beside the link as "<name>~Updated upstream",
#     unmerged in the index. An unmerged index fails every later pull ("needs
#     merge"), so this is what keeps `omz update` broken after the link is gone.
#   - the autostash itself, which a conflicted pop does not drop.
#
# Same narrowness as retire_symlink: a parked copy is deleted only if it is
# identical to the tracked file just restored, and the stash is dropped only
# if the link is the single thing in it.
clear_failed_stash_pop() {
    local dir="$1" name="$2" dest="$3"
    local sides side path

    # Collected up front, not streamed into the loop: `git diff` holds
    # index.lock while it runs, and the `git rm` below needs that lock.
    sides=$(git -C "$dir" diff --name-only --diff-filter=U --relative -- "$name~*" 2>/dev/null)

    while IFS= read -r side; do
        [[ -n "$side" ]] || continue
        if ! git -C "$dir" rm -q --cached -- "$side" 2>/dev/null; then
            log_warning "Could not clear unmerged path: $dir/$side (check git status in $dir)"
            continue
        fi
        [[ -e "$dir/$side" ]] || continue
        if cmp -s "$dir/$side" "$dir/$name"; then
            rm -f "$dir/$side"
            log_create "Removed conflict leftover: $side"
        else
            log_warning "Kept conflict leftover, it differs from $name: $dir/$side"
        fi
    done <<< "$sides"

    path="$(git -C "$dir" rev-parse --show-prefix 2>/dev/null)$name"
    if stash_holds_only_link "$dir" "$path" "$dest"; then
        git -C "$dir" stash drop -q 'stash@{0}' &&
            log_create "Dropped autostash that held only the stale symlink"
    fi
}

# True when the newest stash in $dir changes exactly one thing: $path (relative
# to the repo root) becoming a link to $dest. Anything else in it -- another
# file, something staged, untracked files (^3) -- and the stash is not ours.
stash_holds_only_link() {
    local dir="$1" path="$2" dest="$3"

    git -C "$dir" rev-parse -q --verify 'stash@{0}^3' >/dev/null 2>&1 && return 1
    [[ "$(git -C "$dir" diff --name-only 'stash@{0}^1' 'stash@{0}' 2>/dev/null)" == "$path" ]] || return 1
    case "$(git -C "$dir" diff --name-only 'stash@{0}^1' 'stash@{0}^2' 2>/dev/null)" in
        ""|"$path") ;;
        *) return 1 ;;
    esac
    [[ "$(git -C "$dir" cat-file -p "stash@{0}:$path" 2>/dev/null)" == "$dest" ]]
}

# ----------------------------------------------------------------------------
# Preference plists
# ----------------------------------------------------------------------------
#
# Plists are NOT copied. The repo stores a normalized, *filtered* plist (see
# scripts/export-preferences.sh), so it describes only the tracked settings —
# it is not a whole-domain replacement. Writing it over the system file would
# delete every filtered key and, worse, would be silently reverted: cfprefsd
# caches domains in memory and can flush its stale copy back over the file.
#
# Instead: read the live domain, overlay the tracked keys, and `defaults import`
# the union so cfprefsd is the one doing the write.

plist_domain_from_source() { basename "$1" .plist; }

plist_matches() {
    local domain="$1" repo_file="$2"
    local sys_raw sys_norm
    sys_raw=$(mktemp); sys_norm=$(mktemp)
    local rc=1
    if defaults export "$domain" "$sys_raw" 2>/dev/null &&
       "$PYTHON" "$NORMALIZER" --filters "$FILTERS_FILE" --domain "$domain" \
            --in "$sys_raw" --out "$sys_norm" 2>/dev/null; then
        cmp -s "$sys_norm" "$repo_file" && rc=0
    fi
    rm -f "$sys_raw" "$sys_norm"
    return $rc
}

# Apps that own a domain will flush their in-memory state over anything we
# write when they quit. Warn rather than silently lose the import.
warn_if_running() {
    local domain="$1"
    local app_name
    case "$domain" in
        com.sindresorhus.Velja) app_name="Velja" ;;
        com.stonerl.Thaw) app_name="Thaw" ;;
        com.knollsoft.Rectangle) app_name="Rectangle" ;;
        com.contextsformac.Contexts) app_name="Contexts" ;;
        *) return 0 ;;
    esac
    if pgrep -x "$app_name" >/dev/null 2>&1; then
        log_warning "$app_name is running — quit it first or it will overwrite this on exit"
        return 1
    fi
    return 0
}

apply_plist() {
    local source="$1" target="$2"
    local name=$(basename "$target")
    local domain
    domain=$(plist_domain_from_source "$source")

    [[ -f "$source" ]] || { log_warning "Source missing: $source"; ((TOTAL_FAILED++)); return 1; }

    if plist_matches "$domain" "$source"; then
        [[ "$VERIFY_ONLY" == true ]] && log_success "plist: $name" || log_skip "Already applied: $name"
        ((TOTAL_OK++)); return 0
    fi

    if [[ "$VERIFY_ONLY" == true ]]; then
        log_warning "plist: $name (settings differ)"
        ((TOTAL_FAILED++)); return 1
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_dry "Would import: $name (domain $domain)"; ((TOTAL_CREATED++)); return 0
    fi

    warn_if_running "$domain"

    local base merged
    base=$(mktemp); merged=$(mktemp)
    defaults export "$domain" "$base" 2>/dev/null || : > "$base"

    if ! "$PYTHON" "$MERGER" --base "$base" --overlay "$source" --out "$merged" 2>/dev/null; then
        log_warning "Failed to merge: $name"; ((TOTAL_FAILED++))
        rm -f "$base" "$merged"; return 1
    fi

    if defaults import "$domain" "$merged"; then
        # Drop cfprefsd's cache so the next reader sees what we just wrote.
        killall cfprefsd 2>/dev/null || true
        log_create "Imported: $name"; ((TOTAL_CREATED++))
    else
        log_warning "Failed to import: $name"; ((TOTAL_FAILED++))
        rm -f "$base" "$merged"; return 1
    fi
    rm -f "$base" "$merged"
}

copy_file() {
    local source="$1" target="$2"
    local name=$(basename "$target")

    [[ -f "$source" ]] || { log_warning "Source missing: $source"; ((TOTAL_FAILED++)); return 1; }

    if files_identical "$source" "$target"; then
        [[ "$VERIFY_ONLY" == true ]] && log_success "copy: $name" || log_skip "Already up to date: $name"
        ((TOTAL_OK++)); return 0
    fi

    if [[ "$VERIFY_ONLY" == true ]]; then
        [[ -e "$target" ]] && log_warning "copy: $name (differs)" || log_error "copy: $name (missing)"
        ((TOTAL_FAILED++)); return 1
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_dry "Would copy: $name"; ((TOTAL_CREATED++)); return 0
    fi

    ensure_parent_dir "$target"
    if [[ -f "$target" ]]; then
        local backup
        backup=$(timestamped_backup_path "$target")
        mv "$target" "$backup"
    fi
    cp "$source" "$target"
    log_create "Copied: $name"; ((TOTAL_CREATED++))
}

# ============================================================================
# YAML PARSING
# ============================================================================

process_mappings() {
    [[ -f "$MAPPINGS_FILE" ]] || { log_error "Config not found: $MAPPINGS_FILE"; exit 1; }

    local current_type=""
    local entry_source=""
    local entry_target=""
    local entry_os=""
    local in_entry=false

    process_entry() {
        # Retired entries have a target only.
        if [[ "$current_type" == "retired" ]]; then
            if [[ -n "$entry_target" ]] &&
               [[ -z "$FILTER_TYPE" || "$FILTER_TYPE" == "retired" ]] &&
               [[ -z "$entry_os" || "$entry_os" == "$CURRENT_OS" ]]; then
                retire_symlink "$(expand_path "$entry_target")"
            fi
            entry_source="" entry_target="" entry_os=""
            return
        fi

        [[ -z "$entry_source" || -z "$entry_target" ]] && return

        # Skip if OS doesn't match
        if [[ -n "$entry_os" && "$entry_os" != "$CURRENT_OS" ]]; then
            ((TOTAL_SKIPPED++))
            entry_source="" entry_target="" entry_os=""
            return
        fi

        # Skip if filtering by type
        if [[ -n "$FILTER_TYPE" && "$current_type" != "$FILTER_TYPE" ]]; then
            entry_source="" entry_target="" entry_os=""
            return
        fi

        local source=$(get_source_path "$entry_source")
        local target=$(expand_path "$entry_target")

        case "$current_type" in
            symlink)  create_symlink "$source" "$target" ;;
            copy)
                # Plists go through cfprefsd (defaults import), never cp.
                if [[ "$source" == *.plist ]]; then
                    apply_plist "$source" "$target"
                else
                    copy_file "$source" "$target"
                fi
                ;;
        esac

        entry_source="" entry_target="" entry_os=""
    }

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Skip empty lines and comments
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue

        # Detect section headers (symlinks:, copies:)
        if [[ "$line" =~ ^(symlinks|copies|retired):$ ]]; then
            # BASH_REMATCH is global and process_entry runs its own regex
            # matches, so capture the section name before calling it.
            local section="${BASH_REMATCH[1]}"
            # Process any pending entry before switching sections
            process_entry
            case "$section" in
                symlinks)  current_type="symlink"; log_section "Symlinks" ;;
                copies)    current_type="copy"; log_section "Copies" ;;
                retired)   current_type="retired"; log_section "Retired" ;;
            esac
            continue
        fi

        # Detect new entry (starts with "  - ")
        if [[ "$line" =~ ^[[:space:]]*-[[:space:]] ]]; then
            # Process previous entry
            process_entry
            in_entry=true
            # Check if source is on same line: "  - source: value"
            if [[ "$line" =~ source:[[:space:]]*(.+)$ ]]; then
                entry_source="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ target:[[:space:]]*(.+)$ ]]; then
                entry_target="${BASH_REMATCH[1]}"
            fi
            continue
        fi

        # Parse entry fields
        if [[ "$in_entry" == true ]]; then
            if [[ "$line" =~ ^[[:space:]]+source:[[:space:]]*(.+)$ ]]; then
                entry_source="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ ^[[:space:]]+target:[[:space:]]*(.+)$ ]]; then
                entry_target="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ ^[[:space:]]+os:[[:space:]]*(.+)$ ]]; then
                entry_os="${BASH_REMATCH[1]}"
            fi
            # reason field is ignored (documentation only)
        fi
    done < "$MAPPINGS_FILE"

    # Process final entry
    process_entry
}

show_summary() {
    echo ""
    echo -e "${MAGENTA}── Summary ($CURRENT_OS) ──${NC}"

    if [[ "$VERIFY_ONLY" == true ]]; then
        echo "  OK: $TOTAL_OK | Issues: $TOTAL_FAILED | Skipped (other OS): $TOTAL_SKIPPED"
        [[ $TOTAL_FAILED -eq 0 ]] && log_success "All mappings verified!" || log_warning "$TOTAL_FAILED mappings need attention"
    elif [[ "$DRY_RUN" == true ]]; then
        echo "  Would create: $TOTAL_CREATED | Already OK: $TOTAL_OK | Skipped: $TOTAL_SKIPPED"
    else
        echo "  Created: $TOTAL_CREATED | Already OK: $TOTAL_OK | Failed: $TOTAL_FAILED"
    fi
    echo ""
}

# ============================================================================
# MAIN
# ============================================================================

main() {
    parse_args "$@"

    echo ""
    if [[ "$VERIFY_ONLY" == true ]]; then
        log_info "Verifying file mappings ($CURRENT_OS)..."
    elif [[ "$DRY_RUN" == true ]]; then
        log_info "Dry run - previewing file mappings ($CURRENT_OS)..."
    else
        log_info "Processing file mappings ($CURRENT_OS)..."
    fi

    process_mappings
    show_summary
}

main "$@"
