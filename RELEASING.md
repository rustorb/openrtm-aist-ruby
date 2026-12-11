# Releasing

The gem `openrtm-aist` is pushed to RubyGems by `.github/workflows/release.yml`
with trusted publishing: no API key is stored in the repository.

## Once, before the first release

1. On rubygems.org, open *Settings → Trusted publishers* (pending trusted
   publisher, as the gem is not there yet) and add a GitHub Actions publisher:
   - gem name: `openrtm-aist`
   - repository owner: `rustorb`, repository name: `openrtm-aist-ruby`
   - workflow filename: `release.yml`
   - environment: `release`
2. In this repository's *Settings → Environments*, create the environment
   `release` (optionally with required reviewers), and give it the variable
   `RUBYGEMS_OWNER_ID`: the account ID shown on the rubygems.org *Pending
   Trusted Publishers* page. RubyGems needs it to create a new gem by trusted
   publishing; once the gem exists it is not used.

If a release run fails at the push, fix the cause and run the workflow from
*Actions → Release → Run workflow* on `main` with *publish* checked: it pushes
the gem of `main` unless that version is already on RubyGems.

## Each release

1. Set `OpenRTM::VERSION` in `lib/openrtm/version.rb` and merge to `main`.
2. Publish a GitHub Release with tag `vX.Y.Z` on `main`.
   The workflow builds the gem, checks that the tag matches the version, pushes
   it to RubyGems and attaches it to the release.
