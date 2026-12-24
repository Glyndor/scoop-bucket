#!/usr/bin/env bash
#
# Tests for the shell inside .github/workflows/update.yml.
#
# That workflow decides, on every scheduled run, whether to commit to `main`,
# and it commits without a pull request, so its decisions are the last thing
# standing between a bad render and `scoop install`. Three of them are ours
# rather than GitHub's:
#
#   - the generator's exit code becomes `partial`, and only an unexpected code
#     aborts the run; exit 3 (some products skipped) must carry on so the
#     products that did render still reach users
#   - `changed` decides whether anything is committed at all
#   - an emptied bucket/ must never be committed
#
# The `run:` blocks are extracted from the workflow and executed as they ship,
# rather than copied here. A copy would pass while the workflow rots.
#
# Not covered, and not coverable without the Actions engine: the `if:`
# conditions wiring these outputs to the later steps, and the createCommitOnBranch
# call itself. Those are asserted by reading the workflow, not by running it.
#
# The extractor and the sandbox are in tests/fixtures/publication/update-fixture.sh,
# shared with the other suites of this folder.
#
# Requires: python3, git, jq.

HERE_FIXTURE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../fixtures/publication" && pwd)"
# shellcheck disable=SC1091
. "$HERE_FIXTURE/update-fixture.sh"
pass=0
fail=0

check "the render step was extracted from the workflow" "1" \
	"$(grep -c 'render-manifests.sh' "$RENDER")"
check "the validate step was extracted from the workflow" "1" \
	"$(grep -c 'check-manifests.sh' "$VALIDATE")"
check "the commit step was extracted from the workflow" "2" \
	"$(grep -c 'createCommitOnBranch' "$COMMIT")"

# --- the commit runs as the updater app, not as GITHUB_TOKEN -----------------
#
# main has required status checks and a direct push carries none, so the
# commit only lands through a bypass actor, and the app is the only one GitHub
# accepts. A commit step back on github.token would fail on every scheduled
# run with a rule violation, and nothing else here would say why.
check "the updater app token is minted before the commit" "1" \
	"$(grep -c 'uses: actions/create-github-app-token@' "$WORKFLOW")"
# shellcheck disable=SC2016 # the ${{ }} is Actions syntax to grep for, not shell expansion
check "the commit step authenticates with the app token" "1" \
	"$(grep -c 'GH_TOKEN: ${{ steps.app.outputs.token }}' "$WORKFLOW")"
check "and no step commits with github.token" "0" \
	"$(awk '/name: Commit the update to main/,/run: \|/' "$WORKFLOW" | grep -c 'github.token')"

# The token is narrowed where it is minted. Left out, it carries every permission
# the installation has, and nothing in this tree can see what those are.
mint="$(awk '/uses: actions\/create-github-app-token@/,/^$/' "$WORKFLOW")"
check "the app token is asked for with contents: write" "1" \
	"$(printf '%s\n' "$mint" | grep -c '^ *permission-contents: write$')"
check "and with no other permission" "1" \
	"$(printf '%s\n' "$mint" | grep -c '^ *permission-[a-z-]*:')"

# --- the app is named by its client id ---------------------------------------
#
# actions/create-github-app-token deprecated `app-id` in v3.5.0 and prints a
# warning on every run. The client id is a public identifier held in a variable,
# so the step names the app with it and nothing else. Each function counts the
# lines of the mint step that break one rule; the real workflow must count 0
# for the two refusals and 1 for the form that passes.
mint_step() { awk '/uses: actions\/create-github-app-token@/,/^$/' "$1"; }
# shellcheck disable=SC2016 # the ${{ }} is Actions syntax to grep for, not shell expansion
client_id_lines() { mint_step "$1" | grep -c '^ *client-id: ${{ vars.UPDATER_CLIENT_ID }}$' || true; }
app_id_lines() { mint_step "$1" | grep -c '^ *app-id:' || true; }
secret_client_id_lines() { mint_step "$1" | grep -c 'client-id:.*secrets\.' || true; }

check "the updater app is named by client-id from vars.UPDATER_CLIENT_ID" "1" \
	"$(client_id_lines "$WORKFLOW")"
check "and the mint step carries no app-id" "0" "$(app_id_lines "$WORKFLOW")"
check "and reads no client id from a secret" "0" "$(secret_client_id_lines "$WORKFLOW")"

# Planted mint steps, written here rather than copied from the workflow, so each
# case holds whatever the shipped file holds. Each one carries one identifier
# line; the control carries the form that passes, and must count 1.
planted() { # <name> <the one identifier line of the mint step> -> path of the planted step
	local f="$WORK/planted-$1.yml"
	# shellcheck disable=SC2016 # the ${{ }} is Actions syntax written to the planted file, not expanded
	printf '%s\n' \
		'      - name: Mint a token for the updater app' \
		'        id: app' \
		'        uses: actions/create-github-app-token@acaece7d8da19e4b5d04e168913c70a76932682e # v3.5.0' \
		'        with:' \
		"          $2" \
		'          private-key: ${{ secrets.UPDATER_APP_PRIVATE_KEY }}' \
		'          permission-contents: write' \
		'' > "$f"
	printf '%s' "$f"
}
# shellcheck disable=SC2016 # the ${{ }} is Actions syntax to grep for, not shell expansion
check "the planted control with the passing form counts 1" "1" \
	"$(client_id_lines "$(planted control 'client-id: ${{ vars.UPDATER_CLIENT_ID }}')")"
# shellcheck disable=SC2016 # the ${{ }} is Actions syntax, not shell expansion
check "a planted app-id is refused" "1" \
	"$(app_id_lines "$(planted app-id 'app-id: ${{ vars.UPDATER_APP_ID }}')")"
# shellcheck disable=SC2016
check "a planted client id read from a secret is refused" "1" \
	"$(secret_client_id_lines "$(planted secret 'client-id: ${{ secrets.UPDATER_CLIENT_ID }}')")"
check "a planted client id written in the file is refused" "0" \
	"$(client_id_lines "$(planted literal 'client-id: Iv23liPlantedClientId')")"

# --- exit code becomes `partial` -------------------------------------------

sandbox "$WORK/a" 0 yes
rc=0; run_step "$RENDER" "$WORK/a" || rc=$?
check "a clean render exits 0" "0" "$rc"
check "and reports partial=0" "0" "$(output partial)"
check "and reports changed=1 when the manifest moved" "1" "$(output changed)"

sandbox "$WORK/b" 0 no
rc=0; run_step "$RENDER" "$WORK/b" || rc=$?
check "an unchanged render reports changed=0" "0" "$(output changed)"
check "and says so in the log" "1" "$(grep -c 'No manifest changed' "$WORK/out")"

sandbox "$WORK/c" 3 yes
rc=0; run_step "$RENDER" "$WORK/c" || rc=$?
check "exit 3 does NOT abort the step" "0" "$rc"
check "and reports partial=1" "1" "$(output partial)"
check "and still reports the products that rendered" "1" "$(output changed)"

# Anything else is a failure before any product was reached, and must stop the
# run rather than be mistaken for a partial success.
sandbox "$WORK/d" 5 no
rc=0; run_step "$RENDER" "$WORK/d" || rc=$?
check "an unexpected exit code aborts the step" "5" "$rc"
check "and sets no partial output" "" "$(output partial)"
check "and sets no changed output" "" "$(output changed)"

sandbox "$WORK/e" 1 no
rc=0; run_step "$RENDER" "$WORK/e" || rc=$?
check "exit 1 also aborts rather than committing" "1" "$rc"

# --- the empty-bucket guard ----------------------------------------------------

# Require the validate step to reject an empty bucket with its own diagnostic.
# This exercises the real manifest gate extracted from the publication workflow.
sandbox "$WORK/f" 0 no
# The validate step runs after the generator, so empty the directory here
# rather than through the stub, because this step never invokes it.
rm -f "$WORK/f"/bucket/*.json
rc=0; run_step "$VALIDATE" "$WORK/f" || rc=$?
check "an emptied bucket/ fails validation" "1" "$rc"
# The script names the directory by absolute path, which is more use in a
# runner log than the literal "bucket/" this asserted when the check was inline.
check "and the error says why" "1" \
	"$(grep -c 'no manifests found under' "$WORK/out")"
check "and names the directory it looked in" "1" \
	"$(grep -c "$WORK/f/bucket" "$WORK/out")"

# The mirror image, in two halves. Unlike the Homebrew tap, this repo's
# validation is jq, which is present here, so the whole step runs for real.
# The fixture has to be a manifest the gate accepts, which since the allowlist
# means an org release url and a 64 character lowercase hex hash: a placeholder
# would now be refused for its shape and this case would pass for the wrong
# reason.
sandbox "$WORK/g" 0 no
cat > "$WORK/g/bucket/podup.json" <<'JSON'
{
  "version": "1.0.0",
  "description": "stub",
  "homepage": "https://github.com/Glyndor/podup",
  "license": "MIT",
  "architecture": {
    "64bit": {
      "url": "https://github.com/Glyndor/podup/releases/download/v1.0.0/podup-windows-x86_64.exe",
      "hash": "0000000000000000000000000000000000000000000000000000000000000000",
      "bin": [["podup-windows-x86_64.exe", "podup"]]
    }
  }
}
JSON
rc=0; run_step "$VALIDATE" "$WORK/g" || rc=$?
check "a complete manifest passes validation" "0" "$rc"
check "and the empty-bucket error is not raised" "0" \
	"$(grep -c 'no manifests found under bucket/' "$WORK/out")"

# A manifest that is present but missing a required field must fail on its own
# terms, not be mistaken for an empty bucket.
sandbox "$WORK/h" 0 no
printf '{"version":"1.0.0"}\n' > "$WORK/h/bucket/podup.json"
rc=0; run_step "$VALIDATE" "$WORK/h" || rc=$?
check "an incomplete manifest fails validation" "1" "$rc"
# One line per missing field, so this asks whether the message appeared at all
# rather than counting them: the count is a property of the fixture, not of the
# behaviour under test.
check "and the error names the missing field, not an empty bucket" "1" \
	"$(grep -q 'missing required top-level field' "$WORK/out" && echo 1 || echo 0)"

# --- the commit step uses createCommitOnBranch, not git push -----------------
# Twin of the tap test: the workflow commits straight to main, with no PR
# review between the commit and `scoop install`. The only thing between a
# refactor that swaps the GraphQL mutation for a plain `git push` and an
# unsigned commit hitting main is this test: a plain `git push` would push
# the re-rendered manifests, but main's `require-signed-commits` rule
# rejects the unsigned commit in CI, and the bot does not recover until the
# next manual run.
#
# Strategy mirrors the tap: stub `gh` on PATH so the step's
# `gh api graphql --input -` call captures its stdin instead of hitting the
# network; assert on the captured payload's shape. If someone replaces the
# call with anything that does not go through `gh api graphql`, the stub
# is never invoked and the assertions go red.

# Stub `gh`: log args + stdin, exit 0.
stub_gh() { # $1=dir
	local dir="$1"
	mkdir -p "$dir"
	cat > "$dir/gh" <<'GHSTUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$STUB_DIR/.args"
cat > "$STUB_DIR/.stdin"
exit 0
GHSTUB
	chmod +x "$dir/gh"
}

stub_gh "$WORK/gh"
sandbox "$WORK/h" 0 yes	# the generator changes the manifest so commit is non-empty

# The commit step's body uses REPO and GH_TOKEN; pass dummies and the stub on
# PATH. The `|| true` swallows the subshell's exit code: a mutated step that
# drops the GraphQL call fails here for lack of a remote, and we assert on
# what the step tried to do, not on its success.
( cd "$WORK/h" && \
	PATH="$WORK/gh:$PATH" \
	STUB_DIR="$WORK/gh" \
	REPO="Glyndor/scoop-bucket" \
	GH_TOKEN="dummy" \
	bash "$COMMIT" ) > "$WORK/out" 2>&1 || true

check "the commit step invokes gh (not git push)" "yes" \
	"$(test -s "$WORK/gh/.args" && echo yes || echo no)"
check "and the invocation is 'gh api graphql'" "yes" \
	"$(grep -q 'api graphql' "$WORK/gh/.args" 2>/dev/null && echo yes || echo no)"
check "and the payload uses createCommitOnBranch" "yes" \
	"$(grep -q 'createCommitOnBranch' "$WORK/gh/.stdin" 2>/dev/null && echo yes || echo no)"
check "and pins expectedHeadOid" "yes" \
	"$(grep -q 'expectedHeadOid' "$WORK/gh/.stdin" 2>/dev/null && echo yes || echo no)"
# $branch is literal on purpose: jq does not expand inside the GraphQL
# query string, so the captured payload contains the literal text
# `branchName:$branch`. Single quotes preserve it for grep -F.
# shellcheck disable=SC2016
check "and references branch main in the GraphQL argument" "yes" \
	"$(branch_re='branchName:$branch'; grep -qF "$branch_re" "$WORK/gh/.stdin" 2>/dev/null && echo yes || echo no)"

# The checks above only look for NAMES in the query. What matters is the values
# the step sends: a mutation whose parent is not the checked-out HEAD, or whose
# branch or repository is wrong, would still contain every one of those words
# (measured: replacing the head with a constant left every check above green).
payload="$WORK/gh/.stdin"
check "the expected parent is the HEAD the step rendered from" \
	"$(git -C "$WORK/h" rev-parse HEAD)" "$(jq -r '.variables.head' "$payload" 2>/dev/null)"
check "and the branch it commits to is main" "main" \
	"$(jq -r '.variables.branch' "$payload" 2>/dev/null)"
check "and the repository is the one the job runs in" "Glyndor/scoop-bucket" \
	"$(jq -r '.variables.repo' "$payload" 2>/dev/null)"

# The query must tie each argument to the variable that carries its value.
# shellcheck disable=SC2016 # $head, $branch and $repo are GraphQL variables, literal on purpose
{
	check "expectedHeadOid is bound to the head variable" "yes" \
		"$(grep -qF 'expectedHeadOid:$head' "$payload" && echo yes || echo no)"
	check "the branch name is bound to the branch variable" "yes" \
		"$(grep -qF 'branchName:$branch' "$payload" && echo yes || echo no)"
	check "the repository is bound to the repo variable" "yes" \
		"$(grep -qF 'repositoryNameWithOwner:$repo' "$payload" && echo yes || echo no)"
}

# --- two updates racing for the same parent -------------------------------------
#
# expectedHeadOid is the only thing that stops a slow run from overwriting a
# faster one. Play GitHub's side with a stub that keeps the branch head in a
# file, accepts a mutation only when it names the current head, and advances the
# head when it accepts one. Run the step twice from the same checkout: the
# second names a head that is no longer current.
race_gh() { # $1=dir
	mkdir -p "$1"
	cat > "$1/gh" <<'RACE'
#!/usr/bin/env bash
payload="$(cat)"
exec 9>"$STUB_DIR/.lock"
flock 9
# The head is read from the variable the QUERY binds to expectedHeadOid, not from
# a variable name assumed here: a query that pins another value and leaves
# variables.head correct must not look right.
bound="$(jq -r '.query' <<<"$payload" | sed -nE 's/.*expectedHeadOid:\$([A-Za-z_]+).*/\1/p')"
if [ -z "$bound" ]; then
	echo "gh: the query does not bind expectedHeadOid to a variable." >&2
	exit 1
fi
want="$(jq -r --arg v "$bound" '.variables[$v] // empty' <<<"$payload")"
current="$(cat "$STUB_DIR/.remote-head")"
if [ "$want" != "$current" ]; then
	echo "gh: Expected branch to point to \"$want\" but it did not." >&2
	exit 1
fi
echo "advanced-by-$$" > "$STUB_DIR/.remote-head"
echo "$want" >> "$STUB_DIR/.accepted"
exit 0
RACE
	chmod +x "$1/gh"
}

race_gh "$WORK/race"
git -C "$WORK/h" rev-parse HEAD > "$WORK/race/.remote-head"
: > "$WORK/race/.accepted"
run_race() {
	( cd "$WORK/h" && PATH="$WORK/race:$PATH" STUB_DIR="$WORK/race" REPO="Glyndor/scoop-bucket" \
		GH_TOKEN="dummy" bash "$COMMIT" ) > "$WORK/out" 2>&1
}

# The stub itself must be able to tell: a query pinning another variable is
# refused even though variables.head carries the current head.
good_head="$(cat "$WORK/race/.remote-head")"
# shellcheck disable=SC2016 # GraphQL variable names, literal on purpose
mismatch="$(jq -cn --arg h "$good_head" '{query:"mutation($head:GitObjectID!,$zero:GitObjectID!){createCommitOnBranch(input:{expectedHeadOid:$zero})}",variables:{head:$h,zero:"0000000000000000000000000000000000000000"}}')"
rc=0; printf '%s' "$mismatch" | STUB_DIR="$WORK/race" "$WORK/race/gh" >/dev/null 2>&1 || rc=$?
check "the race stub refuses a query that pins a different variable than head" "1" "$rc"
check "and the branch did not move" "$good_head" "$(cat "$WORK/race/.remote-head")"

rc=0; run_race || rc=$?
check "the first update from a head is accepted" "0" "$rc"
check "and says so" "1" "$(grep -c 'Committed the' "$WORK/out")"
rc=0; run_race || rc=$?
check "a second update from the same head is refused" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
check "and does not claim to have committed" "0" "$(grep -c 'Committed the' "$WORK/out")"
check "and the branch moved exactly once" "1" "$(wc -l < "$WORK/race/.accepted")"

# --- a new product's first manifest gets committed --------------------------
# A first manifest is untracked until this commit lands, so the change gate
# and the additions payload both have to look past `git diff` to find it.
# Without that, the gate reads "no change" and the additions payload is
# empty: the new manifest never reaches `main`, and `scoop install` does not
# learn the product exists until somebody commits the file by hand.
sandbox "$WORK/i" 0 new
rc=0; run_step "$RENDER" "$WORK/i" || rc=$?
check "an untracked first manifest reports changed=1" "1" "$(output changed)"

( cd "$WORK/i" && \
	PATH="$WORK/gh:$PATH" \
	STUB_DIR="$WORK/gh" \
	REPO="Glyndor/scoop-bucket" \
	GH_TOKEN="dummy" \
	bash "$COMMIT" ) > "$WORK/out" 2>&1 || true

# Assert the payload, not the log line: the GraphQL mutation is what carries
# the new path into the commit, and a regression that only fixes the gate
# while leaving the payload on ACMR alone would still lose the manifest.
check "and the commit step lists it under additions" "1" \
	"$(jq '.variables.changes.additions | map(select(.path == "bucket/newproduct.json")) | length' "$WORK/gh/.stdin" 2>/dev/null || echo 0)"

# --- a path git would print quoted --------------------------------------------
# With the default core.quotePath git lists "bucket/caf\303\251.json" in quotes, which
# is not a file: the base64 of it failed inside an argument, was ignored, and an
# empty file named with literal quotes was committed to main.
sandbox "$WORK/u" 0 new
printf '{"version":"1"}\n' > "$WORK/u/bucket/café.json"
stub_gh "$WORK/gh-utf"
rc=0
( cd "$WORK/u" && \
	PATH="$WORK/gh-utf:$PATH" \
	STUB_DIR="$WORK/gh-utf" \
	REPO="Glyndor/scoop-bucket" \
	GH_TOKEN="dummy" \
	bash "$COMMIT" ) > "$WORK/out" 2>&1 || rc=$?
check "a non-ASCII path does not stop the commit step" "0" "$rc"
check "its path is sent as the file name, without quotes" "1" \
	"$(jq -r '.variables.changes.additions[].path' "$WORK/gh-utf/.stdin" 2>/dev/null | grep -cFx 'bucket/café.json')"
check "and its contents are the file's, not empty" "$(wc -c < "$WORK/u/bucket/café.json" | tr -d ' ')" \
	"$(jq -r '.variables.changes.additions[] | select(.path == "bucket/café.json") | .contents' "$WORK/gh-utf/.stdin" 2>/dev/null | base64 -d | wc -c | tr -d ' ')"

# --- a deletion-only render --------------------------------------------------
#
# A deletion-only render is one whose only effect is removing a tracked
# manifest. The gate counted modifications and additions only
# (`--diff-filter=ACMR` plus untracked), so it reported no change, the commit
# step never ran, and the manifest for a product the bucket no longer carries
# stayed published.
#
# The gate and the payload are separate steps, so they are asserted separately:
# a fix that flips the gate while the payload still drops the deletion would
# pass a single combined assertion. The payload half needs no change here,
# because the commit step already derives its own deletions with
# `--diff-filter=D`; asserting it is what proves that.
#
# `del-multi` starts with two tracked manifests and removes one, so the bucket
# survives and this case does not also trip the empty-bucket refusal below.
sandbox "$WORK/j" 0 del-multi
rc=0; run_step "$RENDER" "$WORK/j" || rc=$?
check "a deletion-only render reports changed=1" "1" "$(output changed)"

mkdir -p "$WORK/gh-del"
cp "$WORK/gh/gh" "$WORK/gh-del/gh" 2>/dev/null || true
( cd "$WORK/j" && \
	PATH="$WORK/gh-del:$PATH" \
	STUB_DIR="$WORK/gh-del" \
	REPO="Glyndor/scoop-bucket" \
	GH_TOKEN="dummy" \
	bash "$COMMIT" ) > "$WORK/out" 2>&1 || true
check "and the commit payload lists the removed manifest under deletions" "1" \
	"$(jq '.variables.changes.deletions | map(select(.path == "bucket/podup.json")) | length' "$WORK/gh-del/.stdin" 2>/dev/null || echo 0)"

# --- a deletion that would empty the bucket is refused by name ---------------
#
# Counting deletions and stopping there turns "remove the last product" into a
# render step that succeeds and a validation step that fails, every hour, on a
# cron, with no pull request to fix it. A red nobody can clear is worse than
# the defect it reports.
sandbox "$WORK/k" 0 del
rc=0; run_step "$RENDER" "$WORK/k" || rc=$?
check "a render that would empty the bucket fails the render step" "1" "$rc"
check "and the error names the empty-bucket cause" "1" \
	"$(grep -c 'would empty the bucket' "$WORK/out" 2>/dev/null || echo 0)"
check "and sets no changed output" "" "$(output changed)"

# --- the wiring, asserted by reading the workflow ---------------------------
# These conditions are evaluated by the Actions engine, so they can be read but
# not executed here. Reading them still catches the wiring being dropped.

# The change is decided in the render job and read by the commit job, so the
# gate is spelled twice: against the step that produced the output, and
# against the job that inherits it. The render job gates the validation, the
# digest record and the upload; the commit job gates the checkout, the
# download, the digest check and the commit itself.
check "the render job's steps are gated on the change it produced" "3" \
	"$(grep -c "if: steps.render.outputs.changed == '1'" "$WORKFLOW")"
check "and the commit job's steps are gated on the change it inherits" "4" \
	"$(grep -c "if: needs.render.outputs.changed == '1'" "$WORKFLOW")"
# The mint step has no `if:` on purpose. A removed installation or an invalid
# private key used to stay invisible until the next run that had something to
# publish; reading the step's own block confirms the gate is not there.
check "the mint step has no if: so a broken credential fails the next scheduled run" "0" \
	"$(awk '/name: Mint a token/,/uses: actions\/create-github-app-token/' "$WORKFLOW" | grep -c 'if:')"
check "the failure step is gated on partial" "1" \
	"$(grep -c "if: needs.render.outputs.partial == '1'" "$WORKFLOW")"
check "the failure step is last, after the commit" "1" \
	"$(awk '/name: Commit the update/ { c = NR } /name: Fail if any product was skipped/ { f = NR } END { print (c && f && f > c) ? 1 : 0 }' "$WORKFLOW")"

echo
echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
