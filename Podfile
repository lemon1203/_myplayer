platform :ios, '16.0'
use_frameworks!

install! 'cocoapods', :deterministic_uuids => false

target 'MyPlayer' do
  # 内核一：libVLC（默认）
  pod 'MobileVLCKit', '~> 3.6'

  # 内核二：FFmpeg（bilibili/ijkplayer 的预编译 framework）
  # VLC 播不稳的 RTMP 直播源改由它播。
  # 两者都是动态 framework，可共存，不会像静态库那样 duplicate symbol。
  pod 'ijkplayer', '1.1.3'
end

post_install do |installer|
  installer.pods_project.targets.each do |t|
    t.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '16.0'
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
      config.build_settings['CODE_SIGNING_REQUIRED'] = 'NO'
      config.build_settings['ENABLE_BITCODE'] = 'NO'
    end
  end
end
