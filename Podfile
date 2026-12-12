platform :ios, '16.0'
use_frameworks!

install! 'cocoapods', :deterministic_uuids => false

target 'MyPlayer' do
  # 已移除第三方播放库（MobileVLCKit / ijkplayer）。
  # 播放全部使用系统框架：
  #   RTMP/FLV 直播 → LivePlayer（RTMP 解析 + VideoToolbox + AVSampleBufferDisplayLayer）
  #   HLS/点播/本地 → AVStreamView（AVPlayer）
  # 保留这个 Podfile 与空 target，是为了继续生成 xcworkspace（CI 用 workspace 构建）。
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
