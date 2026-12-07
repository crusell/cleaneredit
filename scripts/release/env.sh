# Release settings (no secrets). Source before a release: `source scripts/release/env.sh` (docs/RELEASE.md).
# Same Developer ID team and notarization profile as CleanerShot; the Sparkle key is CleanerEdit's own.
export CE_TEAM_ID=W6GD3S4634
export CE_SIGN_IDENTITY="Developer ID Application: Cristoffer Crusell (W6GD3S4634)"
export CE_NOTARY_PROFILE=cshot-notary
# The appcast is attached to every GitHub release; this URL always serves the latest one.
export CE_FEED_URL=https://github.com/crusell/cleaneredit/releases/latest/download/appcast.xml
# Keychain account of the private EdDSA key (generate_keys --account cleaneredit).
export CE_SPARKLE_ACCOUNT=cleaneredit
# Public half printed by generate_keys. Set it once the key exists; build-release.sh refuses to build without it.
export CE_SPARKLE_PUBLIC_ED_KEY=gAsNd2XqwNxh2HaT+SR5Q2GnGBw+5GS+hc/TVBS982w=
