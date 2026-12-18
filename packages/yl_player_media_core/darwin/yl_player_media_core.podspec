Pod::Spec.new do |s|
  s.name = 'yl_player_media_core'
  s.version = '0.3.0-dev.8'
  s.summary = 'Shared Apple native media input core.'
  s.description = 'Shared media input, cancellation, buffer ownership, and FFmpeg bridge for yl_player plugins.'
  s.homepage = 'https://pub.dev/packages/yl_player_media_core'
  s.license = { :file => '../LICENSE' }
  s.author = 'yl_player contributors'
  s.source = { :path => '.' }
  s.source_files = 'yl_player_media_core/Sources/yl_player_media_core/**/*.swift'
  s.vendored_frameworks = 'yl_player_media_core/Frameworks/YlFFmpegBridge.xcframework'
  s.frameworks = 'Foundation', 'Network', 'AVFoundation', 'AudioToolbox', 'CoreMedia', 'VideoToolbox'
  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'
  s.ios.deployment_target = '15.0'
  s.osx.deployment_target = '12.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.ios.pod_target_xcconfig = { 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
  # Pub expands symlinks. Restore the versioned layout only in the build
  # copy, after CocoaPods has selected the macOS slice.
  s.osx.script_phase = {
    :name => 'Restore versioned YlFFmpegBridge',
    :execution_position => :before_compile,
    :input_files => ['${PODS_XCFRAMEWORKS_BUILD_DIR}/yl_player_media_core/YlFFmpegBridge.framework'],
    :always_out_of_date => '1',
    :script => <<-'SCRIPT'
set -eu
cd "${PODS_XCFRAMEWORKS_BUILD_DIR:?}/yl_player_media_core/YlFFmpegBridge.framework"
mkdir -p Versions/A
if [ ! -L Versions/Current ]; then ln -s A Versions/Current; fi
for entry in Headers Modules Resources YlFFmpegBridge; do
  if [ ! -L "$entry" ]; then
    mv "$entry" Versions/A/
    ln -s "Versions/Current/$entry" "$entry"
  fi
done
SCRIPT
  }
end
