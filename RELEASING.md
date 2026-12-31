# Releasing TTYrant

`main` holds the next minor version, and every pull request targets it unless this
page says otherwise. A branch `release/X.Y` holds the patches to a minor version
that is out. Only the latest minor version gets patches.

| Tag | Released from |
|---|---|
| `vX.Y.0` | `main` |
| `vX.Y.1`, `vX.Y.2`, ... | `release/X.Y` |

Pushing the tag starts `.github/workflows/release.yml`, which tests, builds, signs
and publishes the release. The tag is the version, so no commit sets it. The
workflow refuses a tag that is not on its branch or not above every earlier
version. Only repository admins can push `v*` tags.

## Label pull requests for the release notes

GitHub writes the release notes from the merged pull requests and groups them by label
(`.github/release.yml`). Give each pull request exactly one of these, also one into
`release/X.Y`:

| Label | Section | For |
|---|---|---|
| `feature` | New features | Something the app could not do before |
| `enhancement` | Enhancements | Something it already did, now better |
| `bug` | Bug fixes | Something that did not work as it should |
| `internal` | Left out | Nothing a user would notice: CI, tests, refactoring, docs |

The labels of the issue it fixes do not count. The `label` check fails without exactly
one. A pull request merged without any lands under "Other changes"; a label added after
the merge still counts until the version is tagged. The title is the line in the notes,
so write it for users.

## Release a minor version

CI has no SQL Server. First run the SQL Server driver's tests on what is to be tagged, as
[CONTRIBUTING.md](CONTRIBUTING.md) says, against 2022 and 2025, and `AzureSQLTests` against an Azure SQL database.

```sh
git fetch origin
git tag -a v0.4.0 -m "TTYrant 0.4.0" origin/main
git push origin v0.4.0
```

Once it is published, cut its branch from the tag, at the latest when the first
patch is needed:

```sh
git push origin 'v0.4.0^{commit}:refs/heads/release/0.4'
```

Then delete the previous minor version's branch, which gets no more patches. First
check that every fix on it is also in the new version, and that no pull request
into it is open:

```sh
git log --oneline v0.3.0..origin/release/0.3
gh pr list --base release/0.3
```

The ruleset "release branches: no deletion" blocks the deletion, and nobody can
bypass it. Disable it, delete the branch, and enable it again at once, even if the
deletion fails: until then, any release branch can be deleted.

```sh
ruleset=$(gh api 'repos/{owner}/{repo}/rulesets' \
  --jq '.[] | select(.name == "release branches: no deletion") | .id')
gh api -X PUT "repos/{owner}/{repo}/rulesets/$ruleset" -f enforcement=disabled --jq .enforcement
git push origin --delete release/0.3
gh api -X PUT "repos/{owner}/{repo}/rulesets/$ruleset" -f enforcement=active --jq .enforcement
```

The last command must print `active`.

## Release a patch

1. Merge the fix into `main` with a pull request, as usual.
2. Cherry-pick the merged commit onto a branch from `release/X.Y`, and open a pull
   request into `release/X.Y`:

   ```sh
   git fetch origin
   git worktree add --no-track -b bugfix/<description>-in-0.4 ../ttyrant-<suffix> origin/release/0.4
   cd ../ttyrant-<suffix>
   git cherry-pick -x <commit on main>
   git push -u origin HEAD
   gh pr create --base release/0.4 --label bug
   ```

   `-x` adds a line naming the commit on `main`. Keep it when the pull request is
   squashed.
3. When the fixes are in, tag the branch:

   ```sh
   git fetch origin
   git tag -a v0.4.1 -m "TTYrant 0.4.1" origin/release/0.4
   git push origin v0.4.1
   ```

### When the fix does not fit both branches

- If the cherry-pick conflicts, or applies but breaks the build or a test, adapt it
  in the pull request into `release/X.Y` and say there what differs from `main`.
- If it needs other work from `main`, write a smaller fix for `release/X.Y`
  instead of bringing that work along.
- If the bug is only in `release/X.Y`, fix it there alone and say so in the pull
  request. GitHub closes issues only for pull requests into `main`, so close the
  issue by hand.
- If the patch cannot wait for `main`, fix `release/X.Y` first and open an issue
  for `main` in the next minor version's milestone, so that version does not bring
  the bug back.

Where the bug can be tested, put a test for it on both branches.

### No new file versions in a patch

A patch never adds a migration to a `FileFormat` (see
`Sources/TTYrantKit/FileFormat.swift`). `main` may already use the next version
number for a different change. The next minor version would then take the patch's
file for its own and skip a migration the file needs. Fix the bug without changing
the format, or release the next minor version sooner.

## When the check for security releases fails

`.github/workflows/vendored.yml` runs `Tools/check-vendored.py` every day, for `main`
and for the newest published version, which is what people have installed. It fails
when a library built into the app has an advisory or a release that nobody has looked
at, or sits on a release line that is out of support, and GitHub mails whoever last
changed its schedule. The run's summary lists what it found, for each of the two. Run
it yourself with `Tools/check-vendored.py`; `--root` reads another checkout.

Read each thing it lists, then do one of two:

- **It concerns the app:** update the library, as a patch if the published version has
  it (see "Release a patch"). For OpenSSL, libpq, Connector/C and FreeTDS that is the
  `Tools/build-*.sh` of each, and the other three are built again after OpenSSL.
  The published version stays red until the patch is tagged, not just merged: that is
  the reminder that a release is due.
- **It does not:** add a line to `Vendor/reviewed-advisories.txt`: the ID as the check
  prints it, and the reason. Write "Fixed in Sparkle 2.11.1." and the check holds us to
  that version or a later one. Any other reason counts for every version from then on,
  so say what it rests on, such as the option we never set. shiki-swift is our own copy
  and has no version, so it cannot be "fixed in" one: say what our copy has.

The published version is read with the list of `main` too, so a line goes into `main`
only, and never needs a patch. A reason that is not "Fixed in" a version then speaks for
the published version as well: check it against that code, not only against `main`.

The check does not judge by an advisory's version range: those are written by hand, and
one of Sparkle's says only "All". So an advisory fixed long ago still needs its line.

Other failures:

- **A release line is out of support** (`openssl-3.6-unsupported`). Advisories no longer
  say whether such a line is affected, so "nothing found" means nothing for it. Move to
  a supported line.
- **A repository is archived** (`archived-kkos/oniguruma`). Nothing new will be published
  there. Give the library another source in `LIBRARIES`, then add the line.
- **A source did not answer, or answered in another form.** Run it again. If it still
  fails, the source has moved or changed: fix the script. Do not take the source out
  without another one for that library.
- **A folder in `Vendor` or a package the script does not know.** Add it to `LIBRARIES`
  in the script, with where its security fixes are published. A library that the
  published version does not have yet is left out there, and the report says so.
- **A version it cannot read.** A `VERSIONS` or `VENDORED.md` file changed its wording:
  change the pattern in `LIBRARIES` to match.
