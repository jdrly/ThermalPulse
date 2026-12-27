#!/bin/zsh
# Package the signed, notarized build/ThermalPulse.app (from build.sh) as
# build/ThermalPulse-<version>.dmg, then sign, notarize and staple the DMG.
set -eu
root=${0:A:h:h}
cd $root
app=build/ThermalPulse.app
profile=${NOTARY_PROFILE:-swgl-notary}
identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning |
  grep '"Developer ID Application' | grep -v CSSMERR | head -1 | awk '{print $2}')}

xcrun stapler validate $app
version=$(plutil -extract CFBundleShortVersionString raw $app/Contents/Info.plist)
dmg=build/ThermalPulse-$version.dmg

stage=$(mktemp -d)
trap 'rm -rf $stage' EXIT
ditto $app $stage/ThermalPulse.app
ln -s /Applications $stage/Applications
hdiutil create -volname ThermalPulse -srcfolder $stage -format UDZO -ov $dmg

codesign --force --timestamp --sign $identity $dmg
xcrun notarytool submit $dmg --keychain-profile $profile --wait
xcrun stapler staple $dmg
spctl --assess --type open --context context:primary-signature --verbose $dmg
echo "built $dmg"
