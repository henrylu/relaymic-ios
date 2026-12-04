# 生成规范的 Xcode 工程。手写 pbxproj 容易出现结构错误并让 xcodebuild 崩溃，
# 因此在构建机上用 xcodeproj 库生成。
require "xcodeproj"

abort("Usage: ruby generate_project.rb <output.xcodeproj>") unless ARGV[0]
project_path = ARGV[0]

sources = %w[RelayMicApp.swift RelayMicClient.swift ContentView.swift]
resources = %w[ca.pem]
webrtc = "Vendor/WebRTC.xcframework"

project = Xcodeproj::Project.new(project_path)
project.root_object.attributes["LastUpgradeCheck"] = "1600"
project.root_object.attributes["LastSwiftUpdateCheck"] = "1600"

targets = {}
%w[RelayMic].each do |name|
  target = project.new_target(:application, name, :ios, "16.0")
  targets[name] = target

  group = project.main_group.new_group(name, ".")
  sources.each { |file| group.new_file(file) }
  resources.each { |file| group.new_file(file) }
  group.new_file("Info.plist")
  # 必须引用 .xcframework 容器本身（而不是内部的 .framework 子目录），
  # Xcode 才会按目标平台自动选择切片并配置模块搜索路径。
  framework_ref = group.new_file("#{webrtc}")
  framework_ref.last_known_file_type = "wrapper.xcframework"
  framework_ref.name = "WebRTC.xcframework"

  source_phase = target.source_build_phase
  sources.each { |file| source_phase.add_file_reference(group[file]) }

  resources_phase = target.resources_build_phase
  resources.each { |file| resources_phase.add_file_reference(group[file]) }
  # Asset Catalog 包含 App 图标，由 actool 编译并自动写入 CFBundleIcons。
  assets = group.new_file("Assets.xcassets")
  assets.last_known_file_type = "folder.assetcatalog"
  resources_phase.add_file_reference(assets)

  frameworks_phase = target.frameworks_build_phase
  frameworks_phase.add_file_reference(framework_ref)

  embed_phase = target.new_copy_files_build_phase("Embed Frameworks")
  embed_phase.dst_subfolder_spec = "10"
  build_file = embed_phase.add_file_reference(framework_ref)
  build_file.settings = { "ATTRIBUTES" => ["CodeSignOnCopy", "RemoveHeadersOnCopy"] }

  target.build_configurations.each do |config|
    config.build_settings["PRODUCT_BUNDLE_IDENTIFIER"] = "com.relaymic.ios"
    config.build_settings["PRODUCT_NAME"] = "$(TARGET_NAME)"
    config.build_settings["GENERATE_INFOPLIST_FILE"] = "NO"
    config.build_settings["INFOPLIST_FILE"] = "Info.plist"
    config.build_settings["CODE_SIGN_STYLE"] = "Automatic"
    config.build_settings["DEVELOPMENT_TEAM"] = ""
    config.build_settings["ENABLE_BITCODE"] = "NO"
    config.build_settings["MARKETING_VERSION"] = "1.0"
    # 图标通过 Asset Catalog 提供（见工作流生成的 Assets.xcassets）。
    config.build_settings["ASSETCATALOG_COMPILER_APPICON_NAME"] = "AppIcon"
    config.build_settings["CURRENT_PROJECT_VERSION"] = "1"
    config.build_settings["TARGETED_DEVICE_FAMILY"] = "1"
    config.build_settings["SWIFT_VERSION"] = "5.0"
    config.build_settings["LD_RUNPATH_SEARCH_PATHS"] = ["$(inherited)", "@executable_path/Frameworks"]
  end
end

project.save(project_path)

# 不使用 configure_with_targets（参数含义在不同版本间有差异），
# 只用已验证存在的基础方法。归档只需要 Build 动作里包含 target。
target = targets["RelayMic"]
scheme = Xcodeproj::XCScheme.new
scheme.add_build_target(target)
scheme.set_launch_target(target)
scheme.save_as(project_path, "RelayMic", true)
puts "Generated #{project_path}"
puts "XCScheme methods: #{(Xcodeproj::XCScheme.public_instance_methods(false)).sort.join(', ')}"
