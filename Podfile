platform :ios, '16.0'
use_frameworks!

install! 'cocoapods', :deterministic_uuids => false

target 'MyPlayer' do
  # 播放内核：libVLC
  # 注意：不要在这里再加 ffmpeg-kit —— MobileVLCKit 内部已静态链接一份 ffmpeg，
  # 两份同时存在会在链接阶段报 duplicate symbol。
  # 若要走 FFmpeg 自建管线，必须整体移除 MobileVLCKit，二选一。
  pod 'MobileVLCKit', '~> 3.6'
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
