Pod::Spec.new do |s|
  s.name             = 'patchlane_flutter'
  s.version          = '0.7.1'
  s.summary          = 'Code push for Flutter apps.'
  s.homepage         = 'https://github.com/Patchlane-app/patchlane-sdk'
  s.license          = { :type => 'See LICENSE of the SDK' }
  s.author           = 'Digital Global Growth'
  s.source           = { :path => '.' }
  s.source_files     = 'patchlane_flutter/Sources/patchlane_flutter/**/*'
  s.dependency 'Flutter'
  s.framework        = 'DeviceCheck'
  s.platform         = :ios, '15.0'
  s.swift_version    = '5.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
end
