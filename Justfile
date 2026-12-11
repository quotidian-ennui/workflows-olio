set positional-arguments
set unstable
set script-interpreter := ['/usr/bin/env', 'bash', '-eo', 'pipefail']
ROOT_README := justfile_directory() / "README.md"

# show recipes
[private]
@help:
    just --list --list-prefix "  "

[doc("Show next version as proposed by git-semver")]
[group('release')]
[script]
next:
    #shellcheck disable=SC2148
    VERSION_REGEXP_MAJOR='s#^([0-9]+)\.([0-9]+)\.([0-9]+).*$#\1#'
    VERSION_REGEXP_MINOR='s#^([0-9]+)\.([0-9]+)\.([0-9]+).*$#\2#'
    VERSION_REGEXP_PATCH='s#^([0-9]+)\.([0-9]+)\.([0-9]+).*$#\3#'
    bumpMinor() {
      local version="$1"
      local majorVersion
      local minorVersion
      majorVersion=$(echo "$version " | sed -E "$VERSION_REGEXP_MAJOR")
      minorVersion=$(echo "$version " | sed -E "$VERSION_REGEXP_MINOR")
      minorVersion=$((minorVersion + 1))
      echo "$majorVersion.$minorVersion.0"
    }

    bumpPatch() {
      local version="$1"
      local majorVersion
      local minorVersion
      local patchVersion

      majorVersion=$(echo "$version" | sed -E "$VERSION_REGEXP_MAJOR")
      minorVersion=$(echo "$version" | sed -E "$VERSION_REGEXP_MINOR")
      patchVersion=$(echo "$version" | sed -E "$VERSION_REGEXP_PATCH")
      patchVersion=$((patchVersion + 1))
      echo "$majorVersion.$minorVersion.$patchVersion"
    }

    lastTag=$(git tag -l | sort -rV | head -n1)
    lastTaggedVersion=${lastTag#"v"}
    majorVersion=$(echo "$lastTaggedVersion" | sed -E "$VERSION_REGEXP_MAJOR")
    semver_arg=""
    if [[ -z "$majorVersion" || "$majorVersion" = "0" ]]; then
      semver_arg="--stable=false"
    fi

    # git semver only works if this branch has the latest tag in its history.
    # FATA[0000] Latest tag is not on HEAD...
    computedVersion=$(git semver next "$semver_arg" 2>/dev/null || true)
    if [[ -n "$computedVersion" ]]; then
      if [[ "$computedVersion" == "$lastTaggedVersion" ]]; then
        bumpPatch "$lastTaggedVersion"
      else
        echo "$computedVersion"
      fi
    else
      closestAncestorTag=$(git describe --abbrev=0)
      closestTagVersion=${closestAncestorTag#"v"}
      bumpPatch "$closestTagVersion"
    fi

[doc('run autodoc')]
[group('housekeeping')]
[script]
autodoc:
    #shellcheck disable=SC2148
    mapfile -t workflow_files < <(find ".github/workflows" -type f -name "*.yml")
    for workflow_file in "${workflow_files[@]}"; do
      workflow="$(basename "$workflow_file")"
      workflow_name="${workflow%%.yml}"
      workflow_doc="./docs/$workflow_name.md"
      if [[ -f "$workflow_doc" ]]; then
        auto-doc --colMaxWords 100 --reusable --filename "$workflow_file" --output "$workflow_doc"
      else
        echo "Skip $workflow because no documentation"
      fi
    done

[doc("Show proposed release notes")]
[group("release")]
[script]
changelog *args="--unreleased":
    #shellcheck disable=SC2148
    if [[ -s "cliff.toml" ]]; then
      git cliff "$@"
    else
      git cliff --config "~/.config/git-cliff/default-cliff.toml" "$@"
    fi

[doc('auto-generate tag and release')]
[group('release')]
[script]
please-release push="github":
    #shellcheck disable=SC2148
    next="$(just next)"
    just release "$next" "{{ push }}"

alias autotag := please-release

[doc('Tag & release')]
[group('release')]
[script]
release tag push="localonly":
    #shellcheck disable=SC2148
    check_uptodate() {
      default_branch=$(git remote show "origin" | grep 'HEAD branch' | cut -d' ' -f5)
      remote_hash=$(git ls-remote origin "refs/heads/$default_branch" | cut -f1)
      local_hash=$(git rev-parse "$(git branch --show-current)")
      if [[ "$remote_hash" != "$local_hash" ]]; then
        echo "⚠️ Remote hash differs, are we up to date?"
        exit 1
      fi
    }

    git diff --quiet || (echo "⚠️ git is dirty" && exit 1)
    check_uptodate
    push="{{ push }}"
    next=$(echo "{{ tag }}" | sed -E 's/^v?/v/')
    git tag "$next" -m"release $next"
    case "$push" in
      push|github|gh)
        git push --tags
        ;;
      *)
        ;;
    esac

[doc('Update top-level README documentation')]
[group("housekeeping")]
[script]
readme:
    #shellcheck disable=SC2148
    set -eo pipefail

    readonly ROOT_README="{{ ROOT_README }}"
    readonly START_MARKER='<!-- README_GENERATOR_START -->'
    readonly END_MARKER='<!-- README_GENERATOR_END -->'
    readonly AWK_UPDATE_SCRIPT='
        $0 == start {
          print
          if (length(content) > 0) {
            printf "%s", content
          }
          in_block = 1
          next
        }
        $0 == end {
          in_block = 0
          print
          next
        }
        !in_block { print }
    '
    mapfile -t nested_readmes < <(find ./docs -type f -name "*.md" -printf '%p\n' | sort)

    if [[ "${#nested_readmes[@]}" -gt 0 ]]; then
      table="| Action | Description |"$'\n'"| -------- | ------------- |"$'\n'
      for readme_path in "${nested_readmes[@]}"; do
        item_name="${readme_path%.md}"
        item_name="${item_name##*/}"
        description=$(awk '
          /^# / && !seen_h1 { seen_h1 = 1; next }
          seen_h1 && NF && !/^[#<!>|]/ && !/^\[!/ && !/^```/ { print; exit }
        ' "$readme_path" | sed 's/|/\&#124;/g')
        table+="| [${item_name}](${readme_path}) | ${description} |"$'\n'
      done

      temp_file=$(mktemp --tmpdir readme.XXXXXX.md)
      trap 'rm -f "$temp_file"' EXIT

      awk -v start="$START_MARKER" -v end="$END_MARKER" -v content="$table" \
        "$AWK_UPDATE_SCRIPT" "$ROOT_README" > "$temp_file"

      if [[ -s "$temp_file" ]]; then
        mv "$temp_file" "$ROOT_README"
      fi
      trap - EXIT
    fi

[doc("Assert every workflow_call workflow has an associated doc in ./docs")]
[group("housekeeping")]
[script]
check-workflow-docs:
    set -eo pipefail

    missing=0
    mapfile -t reusable_workflows < <(grep -lE '^[[:space:]]*workflow_call[[:space:]]*:' ./.github/workflows/*.yml)
    for workflow in "${reusable_workflows[@]}"; do
      workflow_doc="./docs/$(basename "${workflow%.yml}").md"
      if [[ ! -f "$workflow_doc" ]]; then
        echo "Missing doc for $workflow: expected $workflow_doc"
        missing=1
      fi
    done
    exit "$missing"

[doc('readme / check-workflow-docs / autodoc')]
[group("housekeeping")]
housekeeping: readme check-workflow-docs autodoc
