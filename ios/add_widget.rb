require 'xcodeproj'

project = Xcodeproj::Project.open(File.join(__dir__, 'Runner.xcodeproj'))
exit 0 if project.targets.any? { |t| t.name == 'SpeedWidget' }
runner = project.targets.find { |t| t.name == 'Runner' }
widget = project.new_target(:app_extension, 'SpeedWidget', :ios, '18.0')
widget.add_build_configuration('Profile', :release)

shared = project.main_group.new_group('Shared', 'Shared').new_file('SpeedAttributes.swift')
source = project.main_group.new_group('SpeedWidget', 'SpeedWidget').new_file('SpeedWidget.swift')
widget.add_file_references([shared, source])
runner.add_file_references([shared])

id = runner.build_configurations.first.build_settings['PRODUCT_BUNDLE_IDENTIFIER']
widget.build_configurations.each do |c|
  c.build_settings.merge!(
    'PRODUCT_BUNDLE_IDENTIFIER' => "#{id}.SpeedWidget",
    'PRODUCT_NAME' => 'SpeedWidget',
    'INFOPLIST_FILE' => 'SpeedWidget/Info.plist',
    'SWIFT_VERSION' => '5.0',
    'IPHONEOS_DEPLOYMENT_TARGET' => '18.0',
    'TARGETED_DEVICE_FAMILY' => '1,2',
    'SKIP_INSTALL' => 'YES'
  )
end

runner.add_dependency(widget)
embed = runner.new_copy_files_build_phase('Embed App Extensions')
embed.symbol_dst_subfolder_spec = :plug_ins
embed.add_file_reference(widget.product_reference)
  .settings = { 'ATTRIBUTES' => ['RemoveHeadersOnCopy'] }
# Phải đứng trước "Thin Binary" của Flutter để tránh lỗi dependency cycle.
thin = runner.build_phases.index { |p| p.display_name == 'Thin Binary' }
runner.build_phases.move(embed, thin) if thin
project.save
