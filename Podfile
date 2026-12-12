platform :ios, '15.0'
use_frameworks!

install! 'cocoapods', :deterministic_uuids => false

target 'MyPlayer' do
  # 播放内核：VLCKit 内置 ffmpeg，支持 RTMP / RTSP / HTTP-FLV / HLS
  pod 'MobileVLCKit', '~> 3.6'
end

post_install do |installer|
  installer.pods_project.targets.each do |t|
    t.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
      config.build_settings['CODE_SIGNING_REQUIRED'] = 'NO'
      config.build_settings['ENABLE_BITCODE'] = 'NO'
    end
  end
end
