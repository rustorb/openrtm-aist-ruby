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
   `release` (optionally with required reviewers).

## Each release

1. Set `OpenRTM::VERSION` in `lib/openrtm/version.rb` and merge to `main`.
2. Publish a GitHub Release with tag `vX.Y.Z` on `main`.
   The workflow builds the gem, checks that the tag matches the version, pushes
   it to RubyGems and attaches it to the release.
