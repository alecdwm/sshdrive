#!/bin/sh
# Build, sign, notarize and package a release of SSH Drive
# (docs/design/packaging.md, docs/release.md).
#
# Every step needs Xcode, `codesign`, `hdiutil` and `notarytool`. With MAC_HOST set the
# script drives that Mac over ssh exactly as scripts/mac-build.sh does. Without it, or
# with RELEASE_LOCAL=1, it runs the same commands on the machine it is started on, which
# is what .github/workflows/release.yml does on a macOS runner. Nothing here mutates git
# on either side.
#
# What it does, in order:
#
#   1. sync the tree to the Mac and regenerate the Xcode project
#      (RELEASE_LOCAL=1: no sync; the checkout is built where it is)
#   2. xcodebuild -configuration Release, unsigned (see mac-build.sh for why)
#   3. embed the helper binaries from Resources/helper, before signing seals them
#   4. sign inside out with the Developer ID Application identity and the hardened
#      runtime, embedding the Developer ID provisioning profile when one authorises the
#      signing certificate
#   5. codesign --verify --deep --strict and spctl --assess on the app
#   6. build the DMG with hdiutil: the app plus an /Applications symlink
#   7. xcrun notarytool submit --wait, then stapler staple on the DMG and on the app
#   8. sha256 beside the DMG, and the cask's sha256 line printed
#
# Step 7 takes its credentials in one of two ways, in this order:
#
#   an App Store Connect API key   NOTARY_KEY (a .p8 path on the build machine),
#                                  NOTARY_KEY_ID and NOTARY_ISSUER. NOTARY_KEY defaults to
#                                  the single ~/Developer/AuthKey_*.p8 there when there is
#                                  exactly one. This is the route that works headlessly.
#   a notarytool keychain profile  NOTARY_PROFILE (default sshdrive-notary), used only
#                                  when the three variables above are unset and the
#                                  profile already exists. `notarytool store-credentials`
#                                  cannot create one over ssh - it needs to write to the
#                                  login keychain interactively and fails with "User
#                                  interaction is not allowed" even with the keychain
#                                  unlocked - so the profile has to be made at the
#                                  console, and the API key is the headless route.
#
# With neither available the run stops after the DMG, printing what is missing, and exits
# 0 - unless RELEASE_REQUIRE_NOTARIZATION=1, where it fails instead. The same pairing
# applies to the provisioning profile and RELEASE_REQUIRE_PROFILE. Both default to 1 when
# CI is set, because an unnotarized DMG or a build without keychain-access-groups is not
# something to publish by accident.
#
# The .p8 key stays on the build machine. It is never copied into this repo, into the
# bundle or into the DMG.
#
# Usage:
#   scripts/release.sh                  everything above
#   scripts/release.sh build            1-5 only (a signed Release app, no DMG)
#   scripts/release.sh dmg              1-6 (a signed Release app and a DMG, no notarize)
#   scripts/release.sh notarize         7-8 against the DMG already built
#   scripts/release.sh install          install the Release app already built into
#                                       /Applications, the way the cask's upgrade path
#                                       does (stop, replace, re-register the login item).
#                                       Also runs after `all` when RELEASE_INSTALL=1.
#
# Environment, or .env at the repository root (scripts/env.sh, .env.example):
#   RELEASE_LOCAL                   1 to run every step on this machine instead of over
#                                   ssh. Implied by an empty MAC_HOST. MAC_DIR is then the
#                                   repository root and no sync happens.
#   MAC_HOST, MAC_DIR, XCODEGEN     as in scripts/mac-build.sh
#   VERSION                         the release version; default: the VERSION file at the
#                                   repo root, which scripts/set-version.sh stamps into
#                                   the project, the helper crate and the cask
#   SIGN_IDENTITY                   the Developer ID Application certificate's SHA-1.
#                                   Required by every step but `install`
#   RELEASE_PROFILE                 the Developer ID provisioning profile, on whichever
#                                   machine builds. Default:
#                                   ~/Developer/SSH_Drive_Developer_ID.provisionprofile,
#                                   else the single match of
#                                   ~/Developer/SSH_Drive*Developer*ID*.provisionprofile.
#                                   Embedded only if it authorises SIGN_IDENTITY.
#   RELEASE_REQUIRE_PROFILE         1 to fail rather than sign without
#                                   keychain-access-groups. Default 1 under CI.
#   RELEASE_REQUIRE_NOTARIZATION    1 to fail rather than stop cleanly when there are no
#                                   notarization credentials. Default 1 under CI.
#   NOTARY_KEY, NOTARY_KEY_ID, NOTARY_ISSUER
#                                   App Store Connect API key (preferred)
#   NOTARY_PROFILE                  notarytool keychain profile; default sshdrive-notary
#   UNLOCK_KEYCHAIN/KEYCHAIN_PASSWORD  as in scripts/mac-build.sh
#   KEYCHAIN_PATH                   the keychain to unlock; default the login keychain.
#                                   CI passes the temporary keychain it imported the
#                                   certificate into.
#   RELEASE_INSTALL                 when 1, `scripts/release.sh` (with no argument, i.e.
#                                   `all`) also runs the `install` step at the end

set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$REPO_ROOT/scripts/env.sh"

MAC_HOST="${MAC_HOST:-}"
XCODEGEN="${XCODEGEN:-xcodegen}"
SCHEME="${SCHEME:-SSH Drive}"
CONFIGURATION=Release

# Where the build steps run. Locally, the tree that is built is this checkout, so there is
# nothing to sync and MAC_DIR is the repository root; over ssh, MAC_DIR is a path on
# MAC_HOST and is left unquoted in the commands below so the remote shell expands its ~.
# Neither form survives a path with a space in it.
if [ "${RELEASE_LOCAL:-0}" = "1" ] || [ -z "$MAC_HOST" ]; then
	if [ "$(uname -s)" != "Darwin" ]; then
		echo "release.sh: this machine is not a Mac. Set MAC_HOST to one, in .env or the environment (.env.example)" >&2
		exit 1
	fi
	RELEASE_LOCAL=1
	MAC_DIR="${MAC_DIR:-$REPO_ROOT}"
	mac() { sh -c "$1"; }
else
	RELEASE_LOCAL=0
	MAC_DIR="${MAC_DIR:-~/sshdrive}"
	mac() { ssh -o BatchMode=yes "$MAC_HOST" "$1"; }
fi

# The Developer ID Application certificate in the Mac's login keychain, by SHA-1 hash
# rather than by name: two certificates can share a name, and `codesign` then refuses with
# "ambiguous (matches multiple identities)". Every step but `install` signs with it.
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ] && [ "${1:-all}" != "install" ]; then
	echo "release.sh: set SIGN_IDENTITY to the SHA-1 of the Developer ID Application certificate" >&2
	exit 1
fi
TEAM_ID="${TEAM_ID:-RWGDZAYBM8}"
NOTARY_PROFILE="${NOTARY_PROFILE:-sshdrive-notary}"
NOTARY_KEY="${NOTARY_KEY:-}"
NOTARY_KEY_ID="${NOTARY_KEY_ID:-}"
NOTARY_ISSUER="${NOTARY_ISSUER:-}"
UNLOCK_KEYCHAIN="${UNLOCK_KEYCHAIN:-1}"
KEYCHAIN_PASSWORD="${KEYCHAIN_PASSWORD:-}"
# Unquoted where it is used, so a leading ~ is expanded by the shell that runs the unlock.
KEYCHAIN_PATH="${KEYCHAIN_PATH:-~/Library/Keychains/login.keychain-db}"
# Resolved against the build machine's home directory below when left empty.
RELEASE_PROFILE="${RELEASE_PROFILE:-}"

# A release that signs without keychain-access-groups runs, mounts and syncs and cannot
# reach a stored password or key passphrase, and an unnotarized DMG is refused by
# Gatekeeper on every other Mac. Both are useful states to build by hand and neither is
# publishable, so under CI they are failures unless the caller says otherwise.
RELEASE_REQUIRE_PROFILE="${RELEASE_REQUIRE_PROFILE:-${CI:+1}}"
RELEASE_REQUIRE_PROFILE="${RELEASE_REQUIRE_PROFILE:-0}"
RELEASE_REQUIRE_NOTARIZATION="${RELEASE_REQUIRE_NOTARIZATION:-${CI:+1}}"
RELEASE_REQUIRE_NOTARIZATION="${RELEASE_REQUIRE_NOTARIZATION:-0}"

# One version for the whole product. The Info.plists carry $(MARKETING_VERSION), so the
# app's own version comes from project.yml, which is stamped from this same file; the
# check refuses to build a tree where any of them has drifted.
"$REPO_ROOT/scripts/set-version.sh" --check
VERSION="${VERSION:-$(tr -d ' \t\r\n' <"$REPO_ROOT/VERSION")}"
DMG_NAME="SSH-Drive-${VERSION}.dmg"

WHAT="${1:-all}"

# ---------------------------------------------------------------- 1. sync and generate

if [ "$WHAT" != "notarize" ] && [ "$WHAT" != "install" ]; then
	if [ "$RELEASE_LOCAL" = "0" ]; then
		echo "==> syncing $REPO_ROOT to $MAC_HOST:$MAC_DIR"
		# The same exclusions as scripts/mac-build.sh: helper/target and .build hold Linux
		# objects, and an excluded .build is not deleted, so the Mac's own survives; .env
		# is this machine's settings.
		rsync -a --delete --exclude .git --exclude helper/target --exclude .build --exclude .env \
			"$REPO_ROOT/" "$MAC_HOST:$MAC_DIR/"
	fi

	echo "==> generating the Xcode project"
	mac "cd $MAC_DIR && $XCODEGEN generate"
fi

# ---------------------------------------------------------------- 2-5. build and sign

if [ "$WHAT" = "all" ] || [ "$WHAT" = "build" ] || [ "$WHAT" = "dmg" ]; then
	echo "==> xcodebuild ($SCHEME, Release, unsigned; signing happens below)"
	mac "cd $MAC_DIR && xcodebuild \
		-project 'SSH Drive.xcodeproj' \
		-scheme '$SCHEME' \
		-configuration Release \
		-derivedDataPath build \
		CODE_SIGN_IDENTITY=- \
		CODE_SIGNING_REQUIRED=NO \
		CODE_SIGNING_ALLOWED=NO \
		ENABLE_HARDENED_RUNTIME=NO \
		DEVELOPMENT_TEAM= \
		CODE_SIGN_STYLE=Manual \
		build"

	# The helper binaries go in before the signature, because signing the app seals
	# whatever is inside it (docs/design/change-detection.md, docs/design/packaging.md).
	echo "==> embedding the helper"
	mac "sh -eu -c '
		cd $MAC_DIR
		APP=\"build/Build/Products/Release/SSH Drive.app\"
		if [ -f Resources/helper/manifest.json ]; then
			mkdir -p \"\$APP/Contents/Resources/helper\"
			ditto Resources/helper \"\$APP/Contents/Resources/helper\"
			ls \"\$APP/Contents/Resources/helper\"
		else
			echo \"WARNING: no Resources/helper/manifest.json; this release ships no helper\"
			echo \"         (run scripts/build-helper.sh, or take CI'\''s artifacts)\"
		fi
	'"

	if [ "$UNLOCK_KEYCHAIN" = "1" ]; then
		echo "==> unlocking $KEYCHAIN_PATH for codesign"
		# The password is on no command line, where the process list would show it. It
		# goes to the shell that runs the unlock as a word for `security -i`, which reads
		# its commands from stdin and takes a word in double quotes with \ and " escaped
		# (measured on macOS 27.2, 2026-12-15).
		printf '"%s"\n' "$(printf %s "$KEYCHAIN_PASSWORD" | sed 's/[\\"]/\\&/g')" |
			mac "IFS= read -r password; printf 'unlock-keychain -p %s \"%s\"\\n' \"\$password\" $KEYCHAIN_PATH | security -i"
	fi

	# Release signing. The differences from mac-build.sh's `signed` mode, all of them
	# deliberate:
	#
	#   Developer ID, not Apple Development   the only identity Gatekeeper accepts off
	#                                         the network, and the only one notarization
	#                                         takes.
	#   --timestamp (not --timestamp=none)    notarization rejects a signature with no
	#                                         secure timestamp. This needs the Mac to
	#                                         reach timestamp.apple.com.
	#   the appex's *release* entitlements    no com.apple.developer.fileprovider.testing-mode:
	#                                         it is a debug-only key
	#                                         (docs/design/components.md) and a release
	#                                         build has no profile granting it.
	#   the agent keeps keychain-access-groups
	#                                         which is the whole reason the bundle embeds
	#                                         a Developer ID profile.
	#   still no com.apple.application-identifier on the agent
	#                                         an executable carrying one may only be
	#                                         launched as an app, and AMFI refuses to let
	#                                         launchd start it.
	# Resolve the Developer ID profile, and check that it actually authorises this
	# signature before embedding it.
	#
	# AMFI matches the *certificate*: a profile carries the DeveloperCertificates it was
	# created for, and one made against a different Developer ID Application certificate
	# than the one signing here is not merely ignored - every restricted entitlement in
	# the bundle becomes unsatisfied, amfid answers "No matching profile found" (-413) and
	# the agent is SIGKILLed at exec. Such a build notarizes perfectly and then will not
	# launch, which is the worst possible order to find out in (measured on macOS 26.4,
	# 2026-09-05). So it is checked here, before signing.
	#
	# The glob deliberately requires both "Developer" and "ID" in the name: the other
	# profile in that directory is SSH_Drive_FileProvider_Testing, which grants
	# com.apple.developer.fileprovider.testing-mode - a debug-only key that must never be
	# embedded in, or signed into, a release.
	RESOLVED_PROFILE="$(mac "sh -c '
		p=\"$RELEASE_PROFILE\"
		if [ -z \"\$p\" ]; then
			p=\"\$HOME/Developer/SSH_Drive_Developer_ID.provisionprofile\"
			if [ ! -f \"\$p\" ]; then
				set -- \$HOME/Developer/SSH_Drive*Developer*ID*.provisionprofile
				if [ \$# -eq 1 ] && [ -f \"\$1\" ]; then p=\"\$1\"; else p=; fi
			fi
		fi
		[ -f \"\$p\" ] && printf %s \"\$p\"
	'" || true)"
	PROFILE_CERTS=""
	if [ -n "$RESOLVED_PROFILE" ]; then
		# No profile is a state the caller is told about, not one that kills the run
		# here, so neither of these two substitutions may fail under set -e.
		PROFILE_CERTS="$(mac \
			"security cms -D -i '$RESOLVED_PROFILE' | plutil -convert xml1 -o - - | \
			 python3 -c 'import hashlib,plistlib,sys; print(\" \".join(hashlib.sha1(c).hexdigest().upper() for c in plistlib.loads(sys.stdin.buffer.read()).get(\"DeveloperCertificates\",[])))'" || true)"
	fi
	EMBED_PROFILE=""
	case " $PROFILE_CERTS " in
	*" $(printf %s "$SIGN_IDENTITY" | tr 'a-f' 'A-F') "*) EMBED_PROFILE="$RESOLVED_PROFILE" ;;
	esac
	if [ -z "$EMBED_PROFILE" ]; then
		if [ "$RELEASE_LOCAL" = "1" ]; then WHERE="this machine"; else WHERE="$MAC_HOST"; fi
		echo
		echo "	WARNING -------------------------------------------------------"
		if [ -z "$RESOLVED_PROFILE" ]; then
			echo "	No Developer ID provisioning profile found on $WHERE at"
			echo "	  ~/Developer/SSH_Drive_Developer_ID.provisionprofile"
			echo "	(or a single ~/Developer/SSH_Drive*Developer*ID*.provisionprofile)."
			echo "	RELEASE_PROFILE names one explicitly."
		else
			echo "	$RESOLVED_PROFILE does not authorise the signing identity."
			echo "	  signing certificate: $SIGN_IDENTITY"
			echo "	  profile certificates: ${PROFILE_CERTS:-(none)}"
			echo "	Re-create the Developer ID profile at developer.apple.com for"
			echo "	org.shirls.sshdrive, selecting the certificate above. A profile"
			echo "	naming a different Developer ID certificate does not merely fail to"
			echo "	help: it makes AMFI kill the agent at exec (-413)."
		fi
		echo "	Without it the build signs WITHOUT keychain-access-groups: it runs,"
		echo "	mounts and syncs, and no stored password or key passphrase is usable"
		echo "	(docs/design/components.md)."
		echo "	---------------------------------------------------------------"
		echo
		if [ "$RELEASE_REQUIRE_PROFILE" = "1" ]; then
			echo "	RELEASE_REQUIRE_PROFILE=1: refusing to build a release nobody can" >&2
			echo "	store a password in. Set it to 0 to build one anyway." >&2
			exit 1
		fi
	fi

	echo "==> signing Release with $SIGN_IDENTITY"
	mac "sh -eu -c '
		cd $MAC_DIR
		APP=\"build/Build/Products/Release/SSH Drive.app\"
		IDENTITY=\"$SIGN_IDENTITY\"
		APP_PROFILE=\"$EMBED_PROFILE\"
		WORK=/tmp/sshdrive-release
		rm -rf \$WORK && mkdir -p \$WORK

		cp Apps/Agent/SSHDrive.entitlements \$WORK/agent.plist
		cp Apps/FileProvider/SSHDriveFileProvider.entitlements \$WORK/ext.plist

		# The caller has already decided whether this profile authorises this identity;
		# an empty APP_PROFILE means it does not, and the restricted entitlement goes.
		if [ -n \"\$APP_PROFILE\" ] && [ -f \"\$APP_PROFILE\" ]; then
			cp \"\$APP_PROFILE\" \"\$APP/Contents/embedded.provisionprofile\"
			echo \"embedded \$APP_PROFILE\"
		else
			echo \"signing without keychain-access-groups (no usable Developer ID profile)\"
			/usr/libexec/PlistBuddy -c \"Delete :keychain-access-groups\" \$WORK/agent.plist
			rm -f \"\$APP/Contents/embedded.provisionprofile\"
		fi
		rm -f \"\$APP/Contents/PlugIns/SSHDriveFileProvider.appex/Contents/embedded.provisionprofile\"

		# Every Mach-O in the bundle needs a Developer ID signature with the hardened
		# runtime and a timestamp or the notary service rejects the whole app, and the
		# darwin helper arrives ad-hoc signed from build-helper.sh. Signing changes its
		# bytes, so the manifest is rebuilt afterwards; the helper hashes its own
		# executable at run time, so its --version line moves with it.
		HELPERS=\"\$APP/Contents/Resources/helper\"
		if [ -d \"\$HELPERS\" ]; then
			for h in \"\$HELPERS\"/sshdrive-helper-*-darwin-*; do
				[ -f \"\$h\" ] || continue
				codesign --force --sign \"\$IDENTITY\" --options runtime --timestamp \
					--identifier org.shirls.sshdrive.helper \"\$h\"
				echo \"signed \$(basename \"\$h\")\"
			done
			HELPER_OUT=\"\$HELPERS\" scripts/build-helper.sh --manifest >/dev/null
		fi

		# Inside out: the CLI, askpass and the appex first, then the app.
		codesign --force --sign \"\$IDENTITY\" --options runtime --timestamp \
			--identifier org.shirls.sshdrive.cli \"\$APP/Contents/MacOS/sshdrive\"
		codesign --force --sign \"\$IDENTITY\" --options runtime --timestamp \
			--identifier org.shirls.sshdrive.askpass \"\$APP/Contents/MacOS/sshdrive-askpass\"
		codesign --force --sign \"\$IDENTITY\" --options runtime --timestamp \
			--identifier org.shirls.sshdrive.fileprovider --entitlements \$WORK/ext.plist \
			\"\$APP/Contents/PlugIns/SSHDriveFileProvider.appex\"
		codesign --force --sign \"\$IDENTITY\" --options runtime --timestamp \
			--identifier org.shirls.sshdrive --entitlements \$WORK/agent.plist \"\$APP\"

		echo \"--- codesign --verify --deep --strict\"
		codesign --verify --deep --strict --verbose=2 \"\$APP\"
		echo \"--- spctl --assess\"
		# Unnotarized, this says \"rejected (source=Unnotarized Developer ID)\" and that
		# is the expected pre-notarization state, not a failure of the run.
		spctl --assess --type execute -v \"\$APP\" || true
		echo \"--- identities and entitlements\"
		for x in \"\$APP\" \"\$APP/Contents/MacOS/sshdrive\" \
			\"\$APP/Contents/PlugIns/SSHDriveFileProvider.appex\"; do
			echo \"### \$x\"
			codesign -dvv \"\$x\" 2>&1 | grep -E \"^(Identifier|Authority|TeamIdentifier|Timestamp|Runtime)\" || true
			codesign -d --entitlements - --xml \"\$x\" 2>/dev/null | plutil -p - || echo \"(no entitlements)\"
		done
	'"
fi

# ---------------------------------------------------------------- 6. the DMG

if [ "$WHAT" = "all" ] || [ "$WHAT" = "dmg" ]; then
	# The app and a symlink to /Applications, so the window is a drag-and-drop install for
	# anyone who opens it by hand. The cask uses the app directly and never sees the
	# window (docs/design/packaging.md).
	#
	# UDZO is the compressed read-only format every cask expects; `hdiutil create -srcfolder`
	# on a staging directory is used rather than attaching and detaching a read-write
	# image, because a headless machine has no Finder to lay icons out with and the layout
	# would not survive anyway.
	echo "==> building $DMG_NAME"
	mac "sh -eu -c '
		cd $MAC_DIR
		APP=\"build/Build/Products/Release/SSH Drive.app\"
		STAGE=/tmp/sshdrive-dmg
		rm -rf \$STAGE && mkdir -p \$STAGE
		ditto \"\$APP\" \"\$STAGE/SSH Drive.app\"
		ln -s /Applications \"\$STAGE/Applications\"
		mkdir -p dist
		rm -f \"dist/$DMG_NAME\"
		hdiutil create -volname \"SSH Drive\" -srcfolder \$STAGE \
			-fs HFS+ -format UDZO -imagekey zlib-level=9 -quiet \"dist/$DMG_NAME\"
		rm -rf \$STAGE
		# The disk image is signed too, not only the app inside it. A stapled but unsigned
		# DMG is refused by Gatekeeper on the download path: spctl -a -t open --context
		# context:primary-signature answers \"rejected / source=no usable signature\"
		# whatever the stapled ticket says (measured on macOS 26.4, 2026-09-05). Homebrew
		# does not care -
		# it reads the app out of the image - but a person who double-clicks the download
		# does.
		codesign --force --sign \"$SIGN_IDENTITY\" --timestamp \"dist/$DMG_NAME\"
		ls -l \"dist/$DMG_NAME\"
		hdiutil verify \"dist/$DMG_NAME\" >/dev/null && echo \"hdiutil verify: ok\"
	'"
fi

# ---------------------------------------------------------------- 7-8. notarize

if [ "$WHAT" = "all" ] || [ "$WHAT" = "notarize" ]; then
	echo "==> notarization"

	# Route 1: an App Store Connect API key. Preferred, because it is the only one that
	# can be set up without sitting at the machine.
	if [ -n "$NOTARY_KEY_ID" ] && [ -n "$NOTARY_ISSUER" ] && [ -z "$NOTARY_KEY" ]; then
		# Exactly one ~/Developer/AuthKey_*.p8 on the build machine, or nothing: two keys
		# is an ambiguity the caller has to resolve, not a guess this script should make.
		NOTARY_KEY="$(mac \
			'set -- $HOME/Developer/AuthKey_*.p8; [ $# -eq 1 ] && [ -f "$1" ] && printf %s "$1"' \
			2>/dev/null || true)"
	fi

	NOTARY_ARGS=""
	NOTARY_ROUTE=""
	if [ -n "$NOTARY_KEY" ] && [ -n "$NOTARY_KEY_ID" ] && [ -n "$NOTARY_ISSUER" ]; then
		NOTARY_ARGS="--key '$NOTARY_KEY' --key-id '$NOTARY_KEY_ID' --issuer '$NOTARY_ISSUER'"
		NOTARY_ROUTE="App Store Connect API key $NOTARY_KEY_ID ($NOTARY_KEY)"
	elif mac \
		"xcrun notarytool history --keychain-profile '$NOTARY_PROFILE' >/dev/null 2>&1"; then
		NOTARY_ARGS="--keychain-profile '$NOTARY_PROFILE'"
		NOTARY_ROUTE="notarytool keychain profile $NOTARY_PROFILE"
	fi

	if [ -z "$NOTARY_ARGS" ]; then
		cat <<EOF

	------------------------------------------------------------------
	Notarization skipped: no credentials.

	The DMG is built and signed with the Developer ID identity, and is
	the expected pre-notarization state: Gatekeeper will refuse it on
	another Mac with "Apple could not verify ... free of malware".

	Give it either of these and re-run \`scripts/release.sh notarize\`.

	1. An App Store Connect API key (works headlessly; preferred).
	   Put the .p8 on the machine that builds, for example at
	   ~/Developer/AuthKey_<KEYID>.p8, and run:

	     NOTARY_KEY_ID=<KEYID> NOTARY_ISSUER=<ISSUER-UUID> \\
	         scripts/release.sh notarize

	   NOTARY_KEY defaults to the single ~/Developer/AuthKey_*.p8
	   there; pass it explicitly if there is more than one.

	2. A notarytool keychain profile named "$NOTARY_PROFILE". This one
	   must be created **at the Mac's console**, not over ssh: the
	   command below writes to the login keychain and fails with "User
	   interaction is not allowed" from an ssh session even when the
	   keychain is unlocked.

	     xcrun notarytool store-credentials "$NOTARY_PROFILE" \\
	         --apple-id "<apple-id-email>" \\
	         --team-id "$TEAM_ID" \\
	         --password "<app-specific-password>"
	------------------------------------------------------------------

EOF
		if [ "$RELEASE_REQUIRE_NOTARIZATION" = "1" ]; then
			echo "==> RELEASE_REQUIRE_NOTARIZATION=1: an unnotarized DMG is not a release." >&2
			exit 1
		fi
		echo "==> stopping cleanly after the DMG. Nothing else failed."
		exit 0
	fi

	echo "==> notarizing with the $NOTARY_ROUTE"
	# The app is submitted and stapled first, then the DMG is rebuilt around the stapled
	# app and notarized in its own right: stapling a DMG staples the image, not the app
	# inside it, so a copy dragged out of an un-rebuilt DMG would carry no ticket.
	mac "sh -eu -c '
		cd $MAC_DIR
		APP=\"build/Build/Products/Release/SSH Drive.app\"
		# notarytool exits 0 whatever the verdict. Anything but Accepted stops the
		# release here, with Apple'\''s own log printed, because stapling a rejected
		# submission fails later with an unrelated CloudKit error.
		notarize() {
			out=\$(xcrun notarytool submit \"\$1\" $NOTARY_ARGS --wait 2>&1)
			echo \"\$out\"
			case \"\$out\" in
			*\"status: Accepted\"*) ;;
			*)
				id=\$(printf %s \"\$out\" | sed -n \"s/^ *id: //p\" | head -1)
				echo \"--- notarization of \$1 was not accepted; the notary log:\"
				[ -z \"\$id\" ] || xcrun notarytool log \"\$id\" $NOTARY_ARGS || true
				exit 1
				;;
			esac
		}
		mkdir -p dist
		rm -f dist/SSH-Drive-app.zip
		/usr/bin/ditto -c -k --keepParent \"\$APP\" dist/SSH-Drive-app.zip
		notarize dist/SSH-Drive-app.zip
		xcrun stapler staple \"\$APP\"
		xcrun stapler validate \"\$APP\"
		rm -f dist/SSH-Drive-app.zip

		STAGE=/tmp/sshdrive-dmg
		rm -rf \$STAGE && mkdir -p \$STAGE
		ditto \"\$APP\" \"\$STAGE/SSH Drive.app\"
		ln -s /Applications \"\$STAGE/Applications\"
		rm -f \"dist/$DMG_NAME\"
		hdiutil create -volname \"SSH Drive\" -srcfolder \$STAGE \
			-fs HFS+ -format UDZO -imagekey zlib-level=9 -quiet \"dist/$DMG_NAME\"
		rm -rf \$STAGE
		codesign --force --sign \"$SIGN_IDENTITY\" --timestamp \"dist/$DMG_NAME\"

		notarize \"dist/$DMG_NAME\"
		xcrun stapler staple \"dist/$DMG_NAME\"
		xcrun stapler validate \"dist/$DMG_NAME\"
		echo \"--- spctl on the stapled app\"
		spctl --assess --type execute -v \"\$APP\"
		echo \"--- spctl on the stapled DMG, the way a download is checked\"
		spctl --assess --type open --context context:primary-signature -v \"dist/$DMG_NAME\"
	'"
fi

# ---------------------------------------------------------------- the sha256 the cask needs

if [ "$WHAT" != "build" ] && [ "$WHAT" != "install" ]; then
	echo "==> sha256"
	mac "sh -eu -c '
		cd $MAC_DIR
		shasum -a 256 \"dist/$DMG_NAME\" | tee \"dist/$DMG_NAME.sha256\"
		echo
		echo \"packaging/cask/sshdrive.rb wants:\"
		echo \"  version \\\"$VERSION\\\"\"
		echo \"  sha256 \\\"\$(shasum -a 256 \"dist/$DMG_NAME\" | cut -d\" \" -f1)\\\"\"
	'"
fi

# ---------------------------------------------------------------- install: the upgrade path

INSTALL_NOW=0
if [ "$WHAT" = "install" ]; then
	INSTALL_NOW=1
elif [ "$WHAT" = "all" ] && [ "${RELEASE_INSTALL:-0}" = "1" ]; then
	INSTALL_NOW=1
fi

if [ "$INSTALL_NOW" = "1" ]; then
	# Installs the Release app already built (build/Build/Products/Release) into
	# /Applications, the way the cask's `uninstall`/`postflight` upgrade path does it:
	# stop the currently installed agent, kill it outright, replace the bundle,
	# `unregister` + `open -g` to bring the login item back, then print the same lines a
	# person would check by hand. This is how the upgrade path is exercised without a
	# cask to upgrade through.
	if [ "$RELEASE_LOCAL" = "1" ]; then WHERE="this machine"; else WHERE="$MAC_HOST"; fi
	echo "==> installing the Release build on $WHERE"
	mac "sh -eu -c '
		cd $MAC_DIR
		APP=\"build/Build/Products/Release/SSH Drive.app\"
		INSTALLED=\"/Applications/SSH Drive.app\"
		if [ -d \"\$INSTALLED\" ]; then
			\"\$INSTALLED/Contents/MacOS/sshdrive\" agent stop || true
		fi
		launchctl kill TERM gui/\$(id -u)/org.shirls.sshdrive.agent || true
		sleep 2
		rm -rf \"\$INSTALLED\"
		ditto \"\$APP\" \"\$INSTALLED\"
		SSHDRIVE_AGENT_ROLE=unregister \"\$INSTALLED/Contents/MacOS/SSH Drive\"
		sleep 2
		open -g \"\$INSTALLED\"
		sleep 6
		echo \"--- launchd state\"
		launchctl print gui/\$(id -u)/org.shirls.sshdrive.agent | grep \"state =\"
		echo \"--- sshdrive doctor (keychain / login item / extension)\"
		\"\$INSTALLED/Contents/MacOS/sshdrive\" doctor | grep -E \"keychain|login item|extension\"
	'"
fi

echo "==> done ($WHAT)"
