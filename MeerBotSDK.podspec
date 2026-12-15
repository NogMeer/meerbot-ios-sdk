Pod::Spec.new do |s|
  s.name = 'MeerBotSDK'
  s.version = '0.12.1'
  s.summary = 'Нативный SDK мобильного чата MeerBot'
  s.homepage = 'https://github.com/NogMeer/meerbot-ios-sdk'
  s.author = 'MeerBot'
  s.license = { :type => 'Unspecified' }
  s.platform = :ios, '15.0'
  s.swift_version = '5.9'
  s.source = { :git => "#{s.homepage}.git", :tag => s.version.to_s }
  s.source_files = 'Sources/MeerBotSDK/**/*.swift'
  s.resource_bundles = { 'MeerBotSDK_Privacy' => ['Sources/MeerBotSDK/PrivacyInfo.xcprivacy'] }
end
