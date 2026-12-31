# Shared by the local release scripts. Run from the repository root.
repo=trufae/pmai
export GH_REPO=$repo
die() { echo "$*" >&2; exit 1; }

check_checkout() {
  local changes current
  changes=$(git status --porcelain)
  current=$(git rev-parse HEAD)
  [[ -z "$changes" && "$current" == "$head" ]] || die "Expected clean checkout of $head."
}

# A missing run can mean GitHub hasn't registered the push yet. Never
# substitute the latest green run from another commit.
wait_run() {
  local workflow=$1 ref=$2 run status url deadline=$((SECONDS + 7200))
  echo "Waiting for $workflow on $ref at $head"
  while (( SECONDS < deadline )); do
    run=$(gh run list --workflow "$workflow" --commit "$head" --event push \
      --json headBranch,status,conclusion,url \
      --jq "map(select(.headBranch == \"$ref\"))[0]"' | select(. != null) |
        [if .status == "completed" then .conclusion else .status end, .url] | join(" ")')
    read -r status url <<< "$run"
    case "$status" in
      success) echo "$workflow passed $url"; return ;;
      ''|queued|in_progress|requested|waiting|pending) sleep 20 ;;
      *) die "$workflow: $run. Resolve the failed run before continuing." ;;
    esac
  done
  die "Timed out waiting for $workflow at $head."
}

check_origin() {
  case "$(git remote get-url --push origin)" in
    git@github.com:$repo.git|https://github.com/$repo.git|https://github.com/$repo) ;;
    *) die "Expected origin to push to github.com/$repo." ;;
  esac
}

check_main() {
  local remote
  remote=$(git ls-remote origin refs/heads/main "refs/tags/$tag")
  [[ "$remote" == "$head"$'\t'refs/heads/main ]] || die "Sync main with origin and check that tag $tag is unused."
  if git show-ref --verify --quiet "refs/tags/$tag"; then die "Local tag $tag already exists."; fi
  [[ $(git branch --show-current) == main ]] || die "Start on main."
  check_checkout
}

check_tag() {
  local local_commit remote
  local_commit=$(git rev-parse "refs/tags/$tag^{commit}")
  remote=$(gh api "repos/$repo/commits/$tag" --jq .sha)
  [[ "$local_commit" == "$head" && "$remote" == "$head" ]] || die "Expected local and remote tag $tag at $head."
}

# Shared local iOS distribution steps. The caller supplies an output directory.
archive_ios() {
  local scheme=$1 out=$2
  local archive="$out/$scheme.xcarchive"
  xcodebuild -project PocketMai.xcodeproj -scheme "$scheme" -configuration Release \
    -destination 'generic/platform=iOS' -allowProvisioningUpdates -archivePath "$archive" archive
  cat > "$out/ExportOptions.plist" <<'PLIST'
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
}

upload_ios() {
  local scheme=$1 out=$2
  local archive="$out/$scheme.xcarchive"
  echo "Uploading $archive to App Store Connect."
  xcodebuild -exportArchive -allowProvisioningUpdates -archivePath "$archive" \
    -exportPath "$out/export" -exportOptionsPlist "$out/ExportOptions.plist"
}
