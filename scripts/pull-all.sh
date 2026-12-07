#!/bin/zsh

# pull-all.sh
# Version: 1.3
# Author: robert.altman@optum.com
# Description: Intelligently updates all git repositories by fetching from all remotes
#              and fast-forwarding local branches that track origin/*. For the current
#              branch, uses git merge --ff-only. For other branches, directly updates
#              refs. Skips branches that don't track origin or are already up-to-date.

# Disable xtrace to prevent variable assignment output
setopt noxtrace

# Never block on credential prompts (a bad remote should fail, not hang)
export GIT_TERMINAL_PROMPT=0

# Define color codes for terminal output
COLOR_GREEN="\e[32m"         # Used for success messages and instructions
COLOR_RED="\e[31m"           # Used for error messages and warnings
COLOR_YELLOW="\e[33m"        # Used for help text, lists, and informational content
COLOR_MAGENTA="\e[35m"       # Available for general use
COLOR_CYAN="\e[36m"          # Available for general use
COLOR_BLUE="\e[34m"          # Available for general use; does not show on screen well
COLOR_BRIGHTYELLOW="\e[93m"  # Used for highlighting important actions and status
COLOR_RESET="\e[0m"          # Used to reset color formatting

# Function to print colored output
print_colored() {
    local color=$1
    local message=$2
    # %b expands the escape sequences in the color/message without treating
    # the message as a format string (a literal % in a path stays safe).
    printf '%b%b%b\n' "$color" "$message" "$COLOR_RESET"
}

# Return text wrapped in a color, then switch back to the surrounding color
# (default: reset). Meant to be embedded in a print_colored message.
colorize() {
    local color=$1
    local text=$2
    local restore_color=${3:-$COLOR_RESET}
    printf '%s%s%s' "$color" "$text" "$restore_color"
}

# Associative array to track repository results
typeset -A repo_status
typeset -A repo_summary_branch

# Update a single repository
update_repository() {
    local repo_path="$1"

    if ! pushd "$repo_path" > /dev/null 2>&1; then
        print_colored "${COLOR_RED}" "  ERROR: Cannot access directory"
        repo_status["$repo_path"]="ERROR: Cannot access directory"
        return 0
    fi
    
    print_colored "${COLOR_GREEN}" "$(pwd)"
    
    # Check if this is a secondary git worktree (skip if so)
    # Secondary worktrees have .git as a FILE containing "gitdir:" pointer
    if [ -f .git ] && grep -q "gitdir:" .git 2>/dev/null; then
        print_colored "${COLOR_CYAN}" "  (Skipped: secondary git worktree — managed by parent repository)"
        popd > /dev/null
        repo_status["$repo_path"]="skipped_worktree"
        return 0
    fi
    
    # Check if origin remote exists
    if ! git remote | grep -q "^origin$"; then
        print_colored "${COLOR_RED}" "  ERROR: origin remote not found"
        popd > /dev/null
        repo_status["$repo_path"]="ERROR: origin remote not found"
        return 0
    fi

    # Fetch origin (required). --prune clears stale remote-tracking refs that
    # can block new branches (e.g. origin/test vs origin/test/foo).
    local fetch_out
    if ! fetch_out="$(git fetch --prune origin 2>&1)"; then
        print_colored "${COLOR_RED}" "  ERROR: git fetch failed"
        print_colored "${COLOR_RED}" "$(printf '%s\n' "$fetch_out" | sed 's/^/    /')"
        popd > /dev/null
        repo_status["$repo_path"]="ERROR: git fetch failed"
        return 0
    fi

    # Fetch other remotes (best effort: a failure here is only a warning)
    local other_remote
    for other_remote in $(git remote | grep -vx 'origin'); do
        if ! fetch_out="$(git fetch --prune "$other_remote" 2>&1)"; then
            print_colored "${COLOR_YELLOW}" "  ⚠ Warning: fetch failed for remote '$other_remote' (continuing)"
            print_colored "${COLOR_YELLOW}" "$(printf '%s\n' "$fetch_out" | sed 's/^/    /')"
        fi
    done
    
    # Get current branch (empty if detached HEAD)
    local current_branch
    current_branch="$(git symbolic-ref --short HEAD 2>/dev/null)"
    print_colored "${COLOR_CYAN}" "  Current branch: ${current_branch:-<detached HEAD>}"
    repo_summary_branch["$repo_path"]="$current_branch"

    # Track if there were any errors
    typeset error_occurred="false"
    typeset error_message=""

    # Enumerate local branches that track origin/* using process substitution
    while read -r local_branch upstream_branch; do
        # Skip if no upstream or upstream is not origin/*
        [[ -z "$upstream_branch" ]] && continue
        [[ "$upstream_branch" != origin/* ]] && continue
        
        # Get the remote branch name
        local remote_branch="${upstream_branch#origin/}"
        
        # Check if remote branch exists
        if ! git rev-parse --verify "origin/$remote_branch" >/dev/null 2>&1; then
            continue
        fi
        
        # Get commit hashes
        typeset local_commit="$(git rev-parse "$local_branch" 2>/dev/null)" 
        typeset remote_commit="$(git rev-parse "origin/$remote_branch" 2>/dev/null)"
        
        # Skip if already up to date
        if [[ "$local_commit" == "$remote_commit" ]]; then
            print_colored "${COLOR_CYAN}" "  ✓ Up-to-date: $local_branch"
            continue
        fi
        
        # Show which branch we're updating
        print_colored "${COLOR_MAGENTA}" "  Branch needs update: $local_branch -> $upstream_branch"
        
        # Differentiate between current branch and others
        if [[ "$local_branch" == "$current_branch" ]]; then
            # Case 3: Current branch - use fast-forward merge
            print_colored "${COLOR_CYAN}" "  Updating current branch: $local_branch"
            if git merge --ff-only "origin/$remote_branch"; then
                print_colored "${COLOR_GREEN}" "  ✓ Updated current branch: $local_branch"
            else
                print_colored "${COLOR_RED}" "  ⚠ Cannot fast-forward current branch: $local_branch (diverged)"
                error_occurred="true"
                error_message="Cannot fast-forward current branch: $local_branch (diverged)"
            fi
        else
            # Case 2: Non-current branch - update ref directly
            if git update-ref "refs/heads/$local_branch" "origin/$remote_branch" "$local_commit" 2>/dev/null; then
                print_colored "${COLOR_GREEN}" "  ✓ Updated branch: $local_branch"
            else
                print_colored "${COLOR_RED}" "  ⚠ Failed to update branch: $local_branch"
                error_occurred="true"
                error_message="Failed to update branch: $local_branch"
            fi
        fi
    done < <(git for-each-ref --format='%(refname:short) %(upstream:short)' refs/heads/)
    
    # Return to previous directory
    popd > /dev/null
    
    # Store result in array
    if [[ "$error_occurred" == "true" ]]; then
        repo_status["$repo_path"]="$error_message"
    else
        repo_status["$repo_path"]="success"
    fi
    
    return 0
}

# Check for optional subdirectory parameter
if [ $# -eq 1 ]; then
    subdirectory="$1"
    # Check for help request
    if [ "$subdirectory" = "help" ] || [ "$subdirectory" = "-h" ] || [ "$subdirectory" = "--help" ]; then
        print_colored "${COLOR_YELLOW}" "Usage: $0 [subdirectory]"
        print_colored "${COLOR_YELLOW}" "Examples:"
        print_colored "${COLOR_YELLOW}" "  $0          # Update all git repositories"
        print_colored "${COLOR_YELLOW}" "  $0 team     # Update only repositories in ./team directory"
        exit 0
    fi
    if [ ! -d "$subdirectory" ]; then
        print_colored "${COLOR_RED}" "Error: Subdirectory '$subdirectory' not found."
        exit 1
    fi
    print_colored "${COLOR_BRIGHTYELLOW}" "Starting pull-all script for subdirectory: $subdirectory"
    search_path="./$subdirectory"
elif [ $# -eq 0 ]; then
    print_colored "${COLOR_BRIGHTYELLOW}" "Starting pull-all script for all directories"
    search_path="."
else
    print_colored "${COLOR_RED}" "Usage: $0 [subdirectory]"
    print_colored "${COLOR_YELLOW}" "Examples:"
    print_colored "${COLOR_YELLOW}" "  $0          # Update all git repositories"
    print_colored "${COLOR_YELLOW}" "  $0 team     # Update only repositories in ./team directory"
    exit 1
fi

# Find independently checked-out git repositories. Once a repository root is
# found, prune that whole tree so nested repositories are left to their owner:
# submodules, vendored repos, and package-manager checkouts such as SwiftPM's
# .build/checkouts should not be updated as peer repositories.
find "$search_path" -type d -exec test -d "{}/.git" \; -print0 -prune | while IFS= read -r -d '' repo_path; do
    update_repository "$repo_path"
done

# Print summary
print_colored "${COLOR_BRIGHTYELLOW}" ""
print_colored "${COLOR_BRIGHTYELLOW}" "Summary:"
print_colored "${COLOR_BRIGHTYELLOW}" "-----------"

for repo_path in "${(@ok)repo_status[@]}"; do
    result="${repo_status[$repo_path]}"
    branch_name="${repo_summary_branch[$repo_path]}"
    if [[ "$result" == "success" ]]; then
        if [[ -n "$branch_name" ]]; then
            print_colored "${COLOR_GREEN}" "$repo_path: success; on branch $branch_name"
        else
            print_colored "${COLOR_GREEN}" "$repo_path: success; on branch <detached HEAD>"
        fi
    elif [[ "$result" == "skipped_worktree" ]]; then
        print_colored "${COLOR_CYAN}" "$repo_path: skipped (secondary worktree)"
    else
        # Only the word ERROR is red; the rest of the line keeps default color
        print_colored "${COLOR_RESET}" "$repo_path: $(colorize "$COLOR_RED" "ERROR"): ${result#ERROR: }"
    fi
done

# Exit non-zero if any repository failed
for repo_path in "${(@k)repo_status}"; do
    [[ "${repo_status[$repo_path]}" == "success" || "${repo_status[$repo_path]}" == "skipped_worktree" ]] || exit 1
done
