Pod::Spec.new do |s|
  s.name             = 'flutter_native_video_player'
  s.version          = '0.1.0'
  s.summary          = 'Bounded short video playback for Flutter feeds with AVPlayer.'
  s.homepage         = 'https://flutter.dev'
  s.license          = { :file => '../LICENSE' }
  s.author           = 'Flutter Native Video Player contributors'
  s.source           = { :path => '.' }
  s.source_files     = 'flutter_native_video_player/Sources/flutter_native_video_player/**/*.swift'
  s.resource_bundles = { 'flutter_native_video_player_privacy' => ['flutter_native_video_player/Sources/flutter_native_video_player/PrivacyInfo.xcprivacy'] }
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
end
