#!/bin/zsh
# Build ThermalPulse.app (with embedded ThermalPulseHelper LaunchDaemon) into build/,
# signed with a Developer ID under the hardened runtime, notarized and stapled,
# then install it to /Applications.
set -eu
root=${0:A:h:h}
cd $root
identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning |
  grep '"Developer ID Application' | grep -v CSSMERR | head -1 | awk '{print $2}')}
if [[ -z $identity ]]; then
  echo "no Developer ID Application identity, signing ad hoc without notarization" >&2
  identity=-
  NOTARIZE=0
fi
profile=${NOTARY_PROFILE:-swgl-notary}

swift build -c release --arch arm64
bin=$(swift build -c release --arch arm64 --show-bin-path)

app=build/ThermalPulse.app
rm -rf $app
mkdir -p $app/Contents/MacOS $app/Contents/Resources $app/Contents/Library/LaunchDaemons
cp $bin/ThermalPulse $app/Contents/MacOS/
cp $bin/ThermalPulseHelper $app/Contents/MacOS/
cp Resources/Info.plist $app/Contents/
cp Resources/LaunchDaemons/cz.jandrly.ThermalPulse.helper.plist $app/Contents/Library/LaunchDaemons/

icon=$(mktemp -d)
xcrun actool Resources/AppIcon.icon --compile $icon --platform macosx \
  --minimum-deployment-target 27.0 --app-icon AppIcon \
  --output-partial-info-plist $icon/partial.plist >/dev/null
cp $icon/Assets.car $icon/AppIcon.icns $app/Contents/Resources/
rm -rf $icon

codesign --force --timestamp --options runtime \
  --identifier cz.jandrly.ThermalPulse.helper \
  --sign $identity $app/Contents/MacOS/ThermalPulseHelper
codesign --force --timestamp --options runtime --sign $identity $app
codesign --verify --deep --strict --verbose=2 $app
codesign --verify --strict --verbose=2 $app/Contents/MacOS/ThermalPulseHelper

if [[ ${NOTARIZE:-1} == 1 ]]; then
  zip=build/ThermalPulse.zip
  rm -f $zip
  ditto -c -k --keepParent $app $zip
  xcrun notarytool submit $zip --keychain-profile $profile --wait
  xcrun stapler staple $app
  xcrun stapler validate $app
  spctl --assess --type execute --verbose $app
  rm -f $zip
fi

if [[ ${INSTALL:-1} == 1 ]]; then
  pkill -x ThermalPulse || true
  rm -rf /Applications/ThermalPulse.app
  ditto $app /Applications/ThermalPulse.app
  open /Applications/ThermalPulse.app
  echo "installed /Applications/ThermalPulse.app"
fi
